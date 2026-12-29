import XCTest
@testable import CodexUsageWidget

@MainActor
final class WidgetFeedTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000.75)
    private let header = "provider,window,slot,remaining_percent,reset_at,status,observed_at,tone\n"
    private let readings = [
        CloudReading(provider: "codex", accountID: UUID(), window: "session", remainingPercent: 49.5,
                     resetAt: Date(timeIntervalSince1970: 1_700_003_600), availability: "available"),
        CloudReading(provider: "codex", accountID: UUID(), window: "weekly", remainingPercent: 100,
                     resetAt: nil, availability: "available"),
        CloudReading(provider: "claude", accountID: UUID(), window: "daily", remainingPercent: nil,
                     resetAt: nil, availability: "unavailable")
    ]

    private var rows: [WidgetFeedRow] {
        zip(readings, [1, 2, 1]).map { WidgetFeedRow(reading: $0, observedAt: date, slot: $1) }
    }

    private func drain(_ queue: DispatchQueue) async {
        await withCheckedContinuation { continuation in
            queue.async { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testAntigravityPoolsAppendToCSVAndStayOutOfCloud() async throws {
        let json = """
        [{"provider":"antigravity","usage":{"extraRateWindows":[
          {"title":"Gemini 5-hour","window":{"windowMinutes":300,"usedPercent":3.78,"resetsAt":"2023-11-14T23:13:20Z"}},
          {"title":"Gemini weekly","window":{"windowMinutes":10080,"usedPercent":85.29}},
          {"title":"Claude/GPT 5-hour","usageKnown":false,"window":{"windowMinutes":300,"usedPercent":0}},
          {"title":"Claude/GPT weekly","window":{"windowMinutes":10080,"usedPercent":100}}
        ]}}]
        """
        let section = try MultiProviderParser.parse(Data(json.utf8), provider: .antigravity, now: date)
        var limit = UsageLimit(title: "5h", leftPercent: 50, resetText: "")
        limit.observedAt = date
        let codex = ProviderSection(provider: .codex, windows: [limit], stats: [], failureText: nil)
        let before = MultiUsageSnapshot(sections: [codex], codexSnapshot: nil, updatedAt: date)
        let after = MultiUsageSnapshot(sections: [section, codex], codexSnapshot: nil, updatedAt: date)
        var cloud = CloudSenderState()
        let original = cloud.makeReadings(before, now: date).0
        XCTAssertEqual(original.count, 1)
        XCTAssertEqual(cloud.makeReadings(after, now: date).0, original)

        let feed = WidgetFeed()
        let prefix = WidgetFeed.csv(feed.update(before, targets: WidgetFeed.providers, partial: false))
        XCTAssertEqual(prefix, header + "codex,session,1,50,,available,2023-11-14T22:13:20Z,healthy\n")
        let csv = WidgetFeed.csv(feed.update(after, targets: WidgetFeed.providers, partial: false))
        XCTAssertEqual(csv, prefix + """
        antigravity_claude_gpt,session,1,,,not_applicable,2023-11-14T22:13:20Z,
        antigravity_claude_gpt,weekly,1,0,,available,2023-11-14T22:13:20Z,critical
        antigravity_gemini,session,1,96,2023-11-14T23:13:20Z,available,2023-11-14T22:13:20Z,healthy
        antigravity_gemini,weekly,1,15,,available,2023-11-14T22:13:20Z,critical

        """)
        XCTAssertEqual(WidgetFeed.csv(feed.update(before, targets: [.codex], partial: true)), csv)
        let cachedJSON = json.replacingOccurrences(of: #""provider":"#, with: #""source":"offline","provider":"#)
        let cached = try MultiProviderParser.parse(Data(cachedJSON.utf8), provider: .antigravity, now: date)
        let cachedBatch = MultiUsageSnapshot(sections: [cached], codexSnapshot: nil, updatedAt: date)
        XCTAssertTrue(WidgetFeed().update(cachedBatch, targets: [.antigravity], partial: false)
            .allSatisfy { $0.reading.availability == "unavailable" })
        let offline = ProviderSection(provider: .antigravity, windows: [], stats: [], failureText: "Offline", failureReason: .logout)
        let failed = MultiUsageSnapshot(sections: [offline], codexSnapshot: nil, updatedAt: date)
        let rows = feed.update(failed, targets: [.antigravity], partial: true)
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(WidgetFeed.csv(Array(rows.prefix(1))), prefix)
        XCTAssertTrue(rows.dropFirst().allSatisfy {
            $0.reading.availability == "unavailable" && $0.reading.remainingPercent == nil && $0.reading.resetAt == nil
        })
    }

    func testAntigravityModelFallbackUsesLowestRemainingPerAccountAndPeriod() async throws {
        let json = """
        [{"usage":{"extraRateWindows":[
          {"title":"Gemini Flash","window":{"windowMinutes":300,"usedPercent":20}},
          {"title":"Gemini Pro","window":{"windowMinutes":300,"usedPercent":58}},
          {"title":"Gemini Pro","window":{"windowMinutes":1440,"usedPercent":99}},
          {"title":"Unknown","window":{"windowMinutes":300,"usedPercent":99}}
        ]}},{"usage":{"extraRateWindows":[
          {"title":"Sonnet","window":{"windowMinutes":300,"usedPercent":22}},
          {"title":"GPT-OSS","window":{"windowMinutes":300,"usedPercent":10}}
        ]}}]
        """
        var section = try MultiProviderParser.parse(Data(json.utf8), provider: .antigravity, now: date)
        let feed = WidgetFeed()
        func update() -> [WidgetFeedRow] {
            let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
            return feed.update(batch, targets: [.antigravity], partial: false)
        }
        let rows = update()
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(rows.map(\.slot), [1, 1, 2, 2, 1, 1, 2, 2])
        XCTAssertEqual(rows.map(\.reading.remainingPercent), [nil, nil, 78, nil, 42, nil, nil, nil])
        section.accounts[0].isStale = true
        XCTAssertEqual(update().compactMap(\.reading.remainingPercent), [78])
        section.isStale = true
        XCTAssertTrue(update().allSatisfy { $0.reading.availability == "unavailable" })
    }

    func testGeminiRetainsOnlyUnexpiredObservationsAcrossFailureAndRestart() async {
        let now = date
        let observed = now.addingTimeInterval(-8 * 3600)
        let future = now.addingTimeInterval(3600)
        var session = UsageLimit(title: "Gemini · 5h", leftPercent: 17, resetText: "")
        session.observedAt = observed
        session.resetAt = now.addingTimeInterval(-60)
        var weekly = UsageLimit(title: "Gemini · Weekly", leftPercent: 91, resetText: "")
        weekly.observedAt = observed
        weekly.resetAt = future
        let feed = WidgetFeed()
        func export(_ limits: [UsageLimit]) -> String {
            var section = ProviderSection(provider: .gemini, windows: limits, stats: [], failureText: "cached")
            section.isStale = true
            let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: now)
            return WidgetFeed.csv(feed.update(snapshot, targets: [.gemini], partial: false, now: now))
        }
        let iso = ISO8601DateFormatter()
        let stamp = iso.string(from: observed)
        let expected = "gemini,weekly,1,91,\(iso.string(from: future)),available,\(stamp),healthy"
        let cached = export([session, weekly])
        XCTAssertTrue(cached.contains("gemini,session,1,,,unavailable,\(stamp),"), cached)
        XCTAssertTrue(cached.contains(expected), cached)
        XCTAssertTrue(export([]).contains(expected))
        let other = MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: future)
        let expired = feed.update(other, targets: [.codex], partial: true, now: future)
        XCTAssertTrue(WidgetFeed.csv(expired).contains("gemini,weekly,1,,,unavailable,\(stamp),"))
    }

    func testGeminiCSVExpiresWithoutAnotherBatch() async throws {
        let suite = "GeminiExpiry-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        let folder = try temporaryFolder()
        preferences.claudeWidgetFeedFolder = folder.path
        preferences.claudeWidgetFeedEnabled = true
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        let queue = DispatchQueue(label: suite)
        let feed = WidgetFeed(queue: queue)
        let now = Date()
        var session = UsageLimit(title: "Gemini · 5h", leftPercent: 70, resetText: "")
        session.observedAt = now
        session.resetAt = now.addingTimeInterval(0.5)
        var week = UsageLimit(title: "Gemini · Weekly", leftPercent: 91, resetText: "")
        week.observedAt = now
        week.resetAt = now.addingTimeInterval(3600)
        let section = ProviderSection(provider: .gemini, windows: [session, week], stats: [], failureText: nil)
        feed.offer(MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: now), preferences: preferences)
        await drain(queue)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("gemini,session,1,70,"))
        for _ in 0..<80 {
            let csv = try String(contentsOf: file, encoding: .utf8)
            if csv.contains("gemini,session,1,,,unavailable,") {
                XCTAssertTrue(csv.contains("gemini,weekly,1,91,"))
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("CSV still contains a percentage after its reset")
    }

    // Antigravity hides the 5-hour limit while a group's weekly limit is used up.
    private func antigravitySection(_ windows: [String]) throws -> ProviderSection {
        let json = #"[{"provider":"antigravity","usage":{"extraRateWindows":["# + windows.joined(separator: ",") + "]}}]"
        return try MultiProviderParser.parse(Data(json.utf8), provider: .antigravity, now: date)
    }

    private func quota(_ title: String, _ minutes: Int, used: Double, known: Bool = true, reset: String? = nil) -> String {
        let resets = reset.map { #","resetsAt":"\#($0)""# } ?? ""
        return #"{"title":"\#(title)","usageKnown":\#(known),"window":{"windowMinutes":\#(minutes),"usedPercent":\#(used)\#(resets)}}"#
    }

    private func geminiPoolCSV(_ windows: [String]) throws -> [String] {
        let batch = MultiUsageSnapshot(sections: [try antigravitySection(windows)], codexSnapshot: nil, updatedAt: date)
        let rows = WidgetFeed().update(batch, targets: [.antigravity], partial: false, now: date)
        return WidgetFeed.csv(rows).split(separator: "\n").map(String.init).filter { $0.hasPrefix("antigravity_gemini,") }
    }

    func testAntigravitySessionIsNotApplicableWhileTheWeeklyLimitIsUsedUp() async throws {
        let notApplicable = "antigravity_gemini,session,1,,,not_applicable,2023-11-14T22:13:20Z,"
        let cases: [(String, [String])] = [
            ("unknown 5h", [quota("Gemini 5-hour", 300, used: 0, known: false), quota("Gemini weekly", 10080, used: 99.994)]),
            ("missing 5h", [quota("Gemini weekly", 10080, used: 100)]),
            ("reported 5h", [quota("Gemini 5-hour", 300, used: 4.83, reset: "2023-11-14T23:13:20Z"),
                             quota("Gemini weekly", 10080, used: 99.994, reset: "2023-11-16T22:13:20Z")])
        ]
        for (name, windows) in cases {
            let lines = try geminiPoolCSV(windows)
            XCTAssertEqual(lines.first, notApplicable, name)
            XCTAssertTrue(lines.last?.hasPrefix("antigravity_gemini,weekly,1,0,") == true, name)
            XCTAssertTrue(lines.last?.hasSuffix(",available,2023-11-14T22:13:20Z,critical") == true, name)
        }
    }

    func testAntigravityMissingSessionStaysUnavailableWithoutACurrentUsedUpWeek() async throws {
        let unavailable = "antigravity_gemini,session,1,,,unavailable,,"
        XCTAssertEqual(try geminiPoolCSV([quota("Gemini weekly", 10080, used: 50)]).first, unavailable)
        XCTAssertEqual(try geminiPoolCSV([quota("Gemini weekly", 10080, used: 99)]).first, unavailable)
        XCTAssertEqual(try geminiPoolCSV([quota("Gemini weekly", 10080, used: 100, reset: "2023-11-14T21:13:20Z")]).first, unavailable)
        XCTAssertEqual(try geminiPoolCSV([quota("Gemini weekly", 10080, used: 100, known: false),
                                          quota("Claude/GPT weekly", 10080, used: 100)]).first, unavailable)
    }

    func testAntigravityUsedUpGeminiWeekLeavesTheOtherGroupAlone() async throws {
        let section = try antigravitySection([
            quota("Gemini weekly", 10080, used: 100),
            quota("Claude/GPT 5-hour", 300, used: 20), quota("Claude/GPT weekly", 10080, used: 26)
        ])
        let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
        let csv = WidgetFeed.csv(WidgetFeed().update(batch, targets: [.antigravity], partial: false, now: date))
        XCTAssertTrue(csv.contains("antigravity_claude_gpt,session,1,80,,available,2023-11-14T22:13:20Z,healthy\n"), csv)
        XCTAssertTrue(csv.contains("antigravity_claude_gpt,weekly,1,74,,available,2023-11-14T22:13:20Z,healthy\n"), csv)
    }

    func testAntigravityNotApplicableExpiresWithTheWeeklyReset() async throws {
        let section = try antigravitySection([quota("Gemini weekly", 10080, used: 100, reset: "2023-11-14T23:13:20Z")])
        let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
        let feed = WidgetFeed()
        let before = feed.update(batch, targets: [.antigravity], partial: false, now: date)
        XCTAssertTrue(WidgetFeed.csv(before).contains("antigravity_gemini,session,1,,,not_applicable,"))
        let empty = MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: date)
        let after = feed.update(empty, targets: [.codex], partial: true, now: date.addingTimeInterval(3601))
        XCTAssertTrue(WidgetFeed.csv(after).contains("antigravity_gemini,session,1,,,unavailable,"), WidgetFeed.csv(after))
    }

    func testAntigravityPanelAndRingShowTheFiveHourLimitAsNotApplicable() async throws {
        let section = try antigravitySection([
            quota("Gemini 5-hour", 300, used: 4.83), quota("Gemini weekly", 10080, used: 99.994),
            quota("Claude/GPT 5-hour", 300, used: 20), quota("Claude/GPT weekly", 10080, used: 26)
        ])
        let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
        let rows = ServiceRowModel.rows(for: snapshot)
        XCTAssertNil(rows.first { $0.name == "Gemini" }?.five)
        XCTAssertNotNil(rows.first { $0.name == "Claude/GPT" }?.five)
        XCTAssertEqual(rows.map(\.fiveNotApplicable), rows.map { $0.name == "Gemini" })
        let bars = CollapsedUsageBar.bars(for: snapshot).filter { $0.provider == .antigravity }
        for bar in bars {
            let summary = MultiCollapsedUsageView.accessibilitySummary(for: bar, rows: rows)
            let isGemini = bar.title.hasPrefix("Gemini")
            XCTAssertEqual(summary.contains("適用外（週の上限に到達）"), isGemini, summary)
            XCTAssertEqual(bar.windows.count, isGemini ? 1 : 2)
            let card = RingDetailCardModel.make(bar: bar, now: date)
            XCTAssertEqual(card?.fiveNotApplicableText != nil, isGemini)
        }
        XCTAssertEqual(bars.count, 2)
    }

    // Response shape captured from CodexBar CLI while the Gemini weekly limit was used up.
    func testAntigravityCapturedUsedUpWeekResponse() async throws {
        let json = """
        [{"provider":"antigravity","source":"cli","usage":{"extraRateWindows":[
          {"title":"Gemini 5-hour","usageKnown":false,"window":{"windowMinutes":300,"usedPercent":4.910904169082642,"resetDescription":"You have hit your weekly limit, the 5-hour limit does not currently apply. Your weekly limit will fully refresh in 1 day, 11 hours."}},
          {"title":"Gemini weekly","window":{"windowMinutes":10080,"resetsAt":"2026-12-29T11:52:47Z","usedPercent":100,"resetDescription":"You have hit your weekly limit, it refreshes in 1 day, 11 hours."}},
          {"title":"Claude/GPT 5-hour","window":{"windowMinutes":300,"usedPercent":0}},
          {"title":"Claude/GPT weekly","window":{"windowMinutes":10080,"resetsAt":"2026-12-29T03:45:40Z","usedPercent":25.831252336502075,"resetDescription":"You have used some of your weekly limit, it will fully refresh in 1 day, 3 hours."}}]}}]
        """
        let observed = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-28T00:34:27Z"))
        let section = try MultiProviderParser.parse(Data(json.utf8), provider: .antigravity, now: observed)
        let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: observed)
        let csv = WidgetFeed.csv(WidgetFeed().update(batch, targets: [.antigravity], partial: false, now: observed))
        XCTAssertEqual(csv, header + """
        antigravity_claude_gpt,session,1,100,,available,2026-12-28T00:34:27Z,healthy
        antigravity_claude_gpt,weekly,1,74,2026-12-29T03:45:40Z,available,2026-12-28T00:34:27Z,healthy
        antigravity_gemini,session,1,,,not_applicable,2026-12-28T00:34:27Z,
        antigravity_gemini,weekly,1,0,2026-12-29T11:52:47Z,available,2026-12-28T00:34:27Z,critical

        """)
    }

    func testExactCSV() async {
        let csv = WidgetFeed.csv(rows)
        XCTAssertEqual(csv, header + """
        codex,session,1,50,2023-11-14T23:13:20Z,available,2023-11-14T22:13:20Z,healthy
        codex,weekly,2,100,,available,2023-11-14T22:13:20Z,healthy
        claude,daily,1,,,unavailable,2023-11-14T22:13:20Z,

        """)
        XCTAssertFalse(csv.contains("@"))
        for reading in readings { XCTAssertFalse(csv.lowercased().contains(reading.accountID.uuidString.lowercased())) }
    }

    func testToneUsesUnroundedRemainingPercent() async {
        let limits: [Double?] = [19.6, 34.6, 35, nil]
        let rows = limits.map { left in
            let reading = CloudReading(provider: "claude", accountID: UUID(), window: "session",
                                       remainingPercent: left, resetAt: nil, availability: left == nil ? "unavailable" : "available")
            return WidgetFeedRow(reading: reading, observedAt: nil, slot: 1)
        }
        XCTAssertEqual(WidgetFeed.csv(rows), header + """
        claude,session,1,20,,available,,critical
        claude,session,1,35,,available,,warning
        claude,session,1,35,,available,,healthy
        claude,session,1,,,unavailable,,

        """)
    }

    func testAtomicReplacementWithHeaderOnly() async throws {
        let folder = try temporaryFolder()
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        XCTAssertNil(WidgetFeed.write(rows, folder: folder.path))
        let old = try FileHandle(forReadingFrom: file)
        defer { try? old.close() }
        XCTAssertNil(WidgetFeed.write([], folder: folder.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), header)
        XCTAssertEqual(try old.readToEnd(), Data(WidgetFeed.csv(rows).utf8))
    }

    func testFolderValidation() async throws {
        XCTAssertEqual(WidgetFeed.directory("~/Documents")?.path, NSHomeDirectory() + "/Documents")
        XCTAssertNil(WidgetFeed.directory("relative"))
        XCTAssertNil(WidgetFeed.directory("~someone/Documents"))
        let folder = try temporaryFolder()
        try Data().write(to: folder.appendingPathComponent("usagerings-widget.csv"))
        XCTAssertNotNil(WidgetFeed.write([], folder: folder.appendingPathComponent("usagerings-widget.csv").path))
    }

    func testIndependentOptInAndFailureHistory() async throws {
        let suite = "WidgetFeedTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        let queue = DispatchQueue(label: "WidgetFeedTests")
        let feed = WidgetFeed(queue: queue)
        let folder = try temporaryFolder()
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        var limit = UsageLimit(title: "example@example.com · 5h", leftPercent: 49.5, resetText: "")
        limit.observedAt = date
        let snapshot = MultiUsageSnapshot(sections: [ProviderSection(provider: .codex, windows: [limit],
            stats: [], failureText: nil)], codexSnapshot: nil, updatedAt: date)
        XCTAssertFalse(preferences.claudeWidgetFeedEnabled)
        XCTAssertEqual(preferences.claudeWidgetFeedFolder, "")
        preferences.claudeWidgetFeedFolder = folder.path
        feed.offer(snapshot, preferences: preferences)
        await drain(queue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        preferences.claudeWidgetFeedEnabled = true
        let missing = folder.appendingPathComponent("missing")
        preferences.claudeWidgetFeedFolder = missing.path
        feed.offer(snapshot, preferences: preferences)
        await drain(queue)
        XCTAssertEqual(preferences.widgetFeedStatus, "フォルダが見つかりません")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        preferences.claudeWidgetFeedFolder = folder.path
        feed.offer(snapshot, preferences: preferences)
        await drain(queue)
        XCTAssertNil(preferences.widgetFeedStatus)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), header + "codex,session,1,50,,available,2023-11-14T22:13:20Z,healthy\n")
        let failed = MultiUsageSnapshot(sections: [ProviderSection(provider: .codex, windows: [],
            stats: [], failureText: "failed")], codexSnapshot: nil, updatedAt: date)
        feed.offer(failed, preferences: preferences)
        await drain(queue)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), header + "codex,session,1,,,unavailable,2023-11-14T22:13:20Z,\n")
    }

    func testMedianWriteTime() async throws {
        let folder = try temporaryFolder().path
        let rows = self.rows
        var samples = [Double]()
        for _ in 0..<100 {
            let start = DispatchTime.now().uptimeNanoseconds
            let status = WidgetFeed.write(rows, folder: folder)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            XCTAssertNil(status)
        }
        samples.sort()
        print("WidgetFeed median (100 writes): \((samples[49] + samples[50]) / 2) ms")
    }

    func testStaleClaudeAccountKeepsOwnTimeAndClearsQuota() async {
        var cached = UsageLimit(title: "5h", leftPercent: 50, resetText: "")
        cached.observedAt = date
        cached.resetAt = date.addingTimeInterval(3600)
        cached.accountIndex = 0
        let claude = ProviderSection(provider: .claude, windows: [cached], stats: [], failureText: nil,
                                     accounts: [ProviderAccount(index: 0, failureText: "timeout", isStale: true)])
        var fresh = UsageLimit(title: "5h", leftPercent: 75, resetText: "")
        fresh.observedAt = date.addingTimeInterval(60)
        let codex = ProviderSection(provider: .codex, windows: [fresh], stats: [], failureText: nil)
        let batch = MultiUsageSnapshot(sections: [codex, claude], codexSnapshot: nil, updatedAt: date.addingTimeInterval(60))
        let csv = WidgetFeed.csv(WidgetFeed().update(batch, targets: [.codex, .claude], partial: false))
        XCTAssertEqual(csv, header + """
        claude,session,1,,,unavailable,2023-11-14T22:13:20Z,
        codex,session,1,75,,available,2023-11-14T22:14:20Z,healthy

        """)
    }

    func testGrokUsesFetchTimeAndIgnoresUntargetedDisplayCache() async {
        let feed = WidgetFeed()
        let limit = UsageLimit(title: "Grok Weekly", leftPercent: 63, resetText: "")
        var grok = ProviderSection(provider: .grok, windows: [limit], stats: [], failureText: nil)
        let full = MultiUsageSnapshot(sections: [grok], codexSnapshot: nil, updatedAt: date)
        let expected = "grok,weekly,1,63,,available,2023-11-14T22:13:20Z,healthy\n"
        XCTAssertEqual(WidgetFeed.csv(feed.update(full, targets: [.grok], partial: false)), header + expected)
        let later = date.addingTimeInterval(60)
        grok.windows[0].observedAt = later
        let codex = ProviderSection(provider: .codex, windows: [UsageLimit(title: "5h", leftPercent: 25, resetText: "")],
                                    stats: [], failureText: nil)
        let merged = MultiUsageSnapshot(sections: [grok, codex], codexSnapshot: nil, updatedAt: later)
        let csv = WidgetFeed.csv(feed.update(merged, targets: [.codex], partial: true))
        XCTAssertEqual(csv, header + "codex,session,1,25,,available,2023-11-14T22:14:20Z,warning\n" + expected)
    }

    func testFirstFailureOnlyForActiveProviders() async {
        let failed = [ProviderID.claude, .grok, .codex].map {
            ProviderSection(provider: $0, windows: [], stats: [], failureText: "timeout")
        }
        let batch = MultiUsageSnapshot(sections: failed, codexSnapshot: nil, updatedAt: date)
        let csv = WidgetFeed.csv(WidgetFeed().update(batch, targets: [.claude, .grok], partial: false))
        XCTAssertEqual(csv, header + "claude,session,1,,,unavailable,,\ngrok,weekly,1,,,unavailable,,\n")
    }

    func testFailureWhileDisabledInvalidatesCachedRowsBeforePartialExport() async throws {
        let suite = "WidgetFeedTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        let queue = DispatchQueue(label: "WidgetFeedTests")
        let feed = WidgetFeed(queue: queue)
        let folder = try temporaryFolder()
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        preferences.claudeWidgetFeedFolder = folder.path
        preferences.claudeWidgetFeedEnabled = true
        var gemini = UsageLimit(title: "Gemini 5-hour", leftPercent: 96, resetText: "")
        gemini.antigravityPeriod = .session
        let pool = ProviderSection(provider: .antigravity, windows: [gemini], stats: [], failureText: nil)
        let limit = UsageLimit(title: "5h", leftPercent: 34.6, resetText: "")
        let claude = ProviderSection(provider: .claude, windows: [limit], stats: [], failureText: nil)
        feed.offer(MultiUsageSnapshot(sections: [pool, claude], codexSnapshot: nil, updatedAt: date), preferences: preferences)
        await drain(queue)
        let initial = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(initial.contains("antigravity_gemini,session,1,96,,available,"))
        XCTAssertTrue(initial.contains("claude,session,1,35,,available,"))

        preferences.claudeWidgetFeedEnabled = false
        let failures = [ProviderID.antigravity, .claude].map {
            ProviderSection(provider: $0, windows: [], stats: [], failureText: "Offline")
        }
        feed.offer(MultiUsageSnapshot(sections: failures, codexSnapshot: nil, updatedAt: date), preferences: preferences)
        await drain(queue)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), initial)

        preferences.claudeWidgetFeedEnabled = true
        let codex = ProviderSection(provider: .codex, windows: [limit], stats: [], failureText: nil)
        feed.offer(MultiUsageSnapshot(sections: [codex], codexSnapshot: nil, updatedAt: date),
                   preferences: preferences, targets: [.codex], partial: true)
        await drain(queue)
        let exported = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(exported.contains("codex,session,1,35,,available,"))
        XCTAssertEqual(exported.components(separatedBy: ",available,").count - 1, 1, exported)
    }

    func testQueuedWritesCancelledEvenIfSettingsRestored() async throws {
        let suite = "WidgetFeedTests-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        let queue = DispatchQueue(label: "WidgetFeedTests.blocked")
        let feed = WidgetFeed(queue: queue)
        let folder = try temporaryFolder()
        let other = try temporaryFolder()
        preferences.claudeWidgetFeedEnabled = true
        preferences.claudeWidgetFeedFolder = folder.path
        let empty = MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: date)
        queue.suspend()
        feed.offer(empty, preferences: preferences)
        preferences.claudeWidgetFeedEnabled = false
        preferences.claudeWidgetFeedEnabled = true
        queue.resume()
        await drain(queue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("usagerings-widget.csv").path))
        queue.suspend()
        feed.offer(empty, preferences: preferences)
        preferences.claudeWidgetFeedFolder = other.path
        preferences.claudeWidgetFeedFolder = folder.path
        queue.resume()
        await drain(queue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("usagerings-widget.csv").path))
    }

    private func profiles(_ provider: ProviderID) -> [ProviderAccount] {
        (0..<2).map { index in
            ProviderAccount(index: index, id: AccountID(provider: provider, source: "fixture", value: String(index), salt: Data()))
        }
    }

    func testPartialAccountFailureKeepsFreshQuota() async {
        for provider in [ProviderID.codex, .grok] {
            var accounts = profiles(provider)
            accounts[1].failureText = "Usage unavailable"
            accounts[1].failureReason = .providerError
            let window = provider == .codex ? "session" : "weekly"
            var limit = UsageLimit(title: window, leftPercent: 75, resetText: "")
            limit.accountIndex = 0
            let section = ProviderSection(provider: provider, windows: [limit], stats: [],
                                          failureText: "Some accounts unavailable", accounts: accounts)
            let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
            let feed = WidgetFeed()
            for _ in 0..<2 {
                let csv = WidgetFeed.csv(feed.update(snapshot, targets: [provider], partial: false))
                XCTAssertEqual(csv, header + """
                \(provider.rawValue),\(window),1,75,,available,2023-11-14T22:13:20Z,healthy
                \(provider.rawValue),\(window),2,,,unavailable,,

                """)
            }
        }
    }

    private let savedClaude = """
    claude,session,1,73,2099-01-01T00:00:00Z,available,2023-11-14T22:13:20Z,healthy
    claude,weekly,2,15,2099-01-02T00:00:00Z,available,2023-11-13T21:10:00Z,critical

    """
    private let unavailableClaude = "claude,session,1,,,unavailable,,\n"

    private func launchPreferences() throws -> PanelPreferences {
        let suite = "ClaudeLaunch-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        preferences.claudeWidgetFeedFolder = try temporaryFolder().path
        preferences.claudeWidgetFeedEnabled = true
        return preferences
    }

    private func launchCSV(_ contents: String?, thenFail: Bool = false) async throws -> String {
        let preferences = try launchPreferences()
        let file = URL(fileURLWithPath: preferences.claudeWidgetFeedFolder).appendingPathComponent("usagerings-widget.csv")
        try contents?.write(to: file, atomically: true, encoding: .utf8)
        let queue = DispatchQueue(label: "ClaudeLaunch")
        let feed = WidgetFeed(queue: queue)
        let pending = MultiUsageSnapshot(sections: [MultiUsageService.claudePendingSection], codexSnapshot: nil, updatedAt: date)
        feed.offer(pending, preferences: preferences)
        await drain(queue)
        if thenFail {
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), contents)
            let failed = ProviderSection(provider: .claude, windows: [], stats: [], failureText: "timeout")
            feed.offer(MultiUsageSnapshot(sections: [failed], codexSnapshot: nil, updatedAt: date),
                       preferences: preferences, targets: [.claude], partial: true)
            await drain(queue)
        }
        return try String(contentsOf: file, encoding: .utf8)
    }

    func testClaudeLaunchPreservesValidRowsVerbatim() async throws {
        let csv = try await launchCSV(header + savedClaude)
        XCTAssertEqual(csv, header + savedClaude)
    }

    func testClaudeLaunchRejectsExpiredRows() async throws {
        let csv = try await launchCSV(header + savedClaude.replacingOccurrences(of: "2099", with: "2020"))
        XCTAssertEqual(csv, header + unavailableClaude)
    }

    func testClaudeLaunchRejectsInvalidCSV() async throws {
        for contents in ["old,header\n" + savedClaude, header + savedClaude + "truncated\n"] {
            let csv = try await launchCSV(contents)
            XCTAssertEqual(csv, header + unavailableClaude)
        }
    }

    func testClaudeLaunchWithoutFile() async throws {
        let csv = try await launchCSV(nil)
        XCTAssertEqual(csv, header + unavailableClaude)
    }

    func testClaudeLaunchFailureReplacesSavedRows() async throws {
        let csv = try await launchCSV(header + savedClaude, thenFail: true)
        XCTAssertEqual(csv, header + unavailableClaude)
    }

    func testClaudeLaunchCallbackWritesWithoutTimer() async throws {
        let preferences = try launchPreferences()
        let file = URL(fileURLWithPath: preferences.claudeWidgetFeedFolder).appendingPathComponent("usagerings-widget.csv")
        let account = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
        let reset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let usage = ClaudeCLIUsage(runner: { _, _ in
            let json = #"[{"provider":"claude","usage":{"primary":{"usedPercent":20,"windowMinutes":300,"resetsAt":"\#(reset)"}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        })
        await usage.refreshNow([account], timeZone: .current, now: { Date() })
        let service = MultiUsageService(commandRunner: { _ in
            CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data())
        }, claudeCLI: usage)
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences)
        store.rawSnapshot = MultiUsageSnapshot(sections: [MultiUsageService.claudePendingSection], codexSnapshot: nil, updatedAt: date)
        store.applyClaudeUpdate(accounts: [account])
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let csv = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(csv.contains("claude,session,1,80,\(reset),available,"))
    }

    func testClaudeLaunchRowsNeverReturnAfterResult() async throws {
        for success in [true, false] {
            let preferences = try launchPreferences()
            let file = URL(fileURLWithPath: preferences.claudeWidgetFeedFolder).appendingPathComponent("usagerings-widget.csv")
            try (header + savedClaude).write(to: file, atomically: true, encoding: .utf8)
            let queue = DispatchQueue(label: "ClaudeRelaunch")
            let feed = WidgetFeed(queue: queue)
            let pending = MultiUsageSnapshot(sections: [MultiUsageService.claudePendingSection], codexSnapshot: nil, updatedAt: date)
            feed.offer(pending, preferences: preferences)
            await drain(queue)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), header + savedClaude)

            var window = UsageLimit(title: "5h", leftPercent: 80, resetText: "")
            window.resetAt = Date().addingTimeInterval(3600)
            let result = ProviderSection(provider: .claude, windows: success ? [window] : [], stats: [],
                                         failureText: success ? nil : "timeout")
            feed.offer(MultiUsageSnapshot(sections: [result], codexSnapshot: nil, updatedAt: Date()),
                       preferences: preferences, targets: [.claude], partial: true)
            await drain(queue)
            let current = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(current.contains(success ? "claude,session,1,80," : unavailableClaude))

            feed.offer(pending, preferences: preferences)
            await drain(queue)
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("claude,session,1,,,unavailable,"))
        }
    }

    func testClaudeCompletionBetweenFetchAndApplyWinsWithOrWithoutPreviousSnapshot() async throws {
        for hasPrevious in [false, true] {
            let preferences = try launchPreferences()
            let file = URL(fileURLWithPath: preferences.claudeWidgetFeedFolder).appendingPathComponent("usagerings-widget.csv")
            let account = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
            let usage = ClaudeCLIUsage(runner: { _, _ in
                let json = #"[{"provider":"claude","usage":{"primary":{"usedPercent":20,"windowMinutes":300}}}]"#
                return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
            })
            let service = MultiUsageService(commandRunner: { _ in
                CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data())
            }, claudeCLI: usage)
            let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences)
            let fetched = MultiUsageSnapshot(sections: [MultiUsageService.claudePendingSection], codexSnapshot: nil, updatedAt: Date())
            if hasPrevious { store.rawSnapshot = fetched }
            await usage.refreshNow([account], timeZone: .current)
            preferences.widgetFeedStatus = "callback"
            store.applyClaudeUpdate(accounts: [account])
            if hasPrevious {
                for _ in 0..<100 where preferences.widgetFeedStatus == "callback" {
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertNil(preferences.widgetFeedStatus)
                XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("claude,session,1,80,"))
            }
            preferences.widgetFeedStatus = "waiting"
            store.apply(fetched, targets: [.claude], claudeAccounts: [account])
            XCTAssertEqual(store.snapshot.sections.first { $0.provider == .claude }?.windows.first?.leftPercent, 80)
            for _ in 0..<100 where preferences.widgetFeedStatus == "waiting" {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNil(preferences.widgetFeedStatus)
            XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("claude,session,1,80,,available,"))
        }
    }

    private func claudeStore(_ preferences: PanelPreferences, accounts: [ClaudeCLIAccount]) async -> MultiUsageStore {
        struct Remote: ClaudeRateLimitRemote {
            func lines() async -> [String] { [] }
            func failureText() async -> String? { "remote B unavailable" }
        }
        let usage = ClaudeCLIUsage(runner: { _, env in
            let used = env?["CLAUDE_CONFIG_DIR"] == "/h/.claude-a" ? 20 : 60
            let json = #"[{"provider":"claude","usage":{"primary":{"usedPercent":\#(used),"windowMinutes":300}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        })
        await usage.refreshNow(accounts, timeZone: .current)
        let service = MultiUsageService(commandRunner: { _ in
            CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data())
        }, claudeRateLimitMonitor: ClaudeRateLimitMonitor(accounts: [:], remote: Remote()), claudeCLI: usage)
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences)
        store.claudeProfileMasks = { [:] }
        return store
    }

    func testClaudeRefreshKeepsFetchOrderWhenSettingsChangeBeforeApply() async throws {
        let preferences = try launchPreferences()
        preferences.setProviderVisible(true, for: .claude)
        let a = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
        let b = ClaudeCLIAccount(label: "B", configDir: "/h/.claude-b")
        ClaudeCLIAccountSettings.save([a, b], defaults: preferences.defaults)
        preferences.claudeWidgetFeedEnabled = false
        let store = await claudeStore(preferences, accounts: [a, b])
        store.refresh(only: [.claude])
        ClaudeCLIAccountSettings.save([b, a], defaults: preferences.defaults)
        for _ in 0..<200 where store.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        let section = try XCTUnwrap(store.snapshot.sections.first { $0.provider == .claude })
        let notice = try XCTUnwrap(section.claudeProfileNotices.first)
        XCTAssertEqual(notice.failureText, "remote B unavailable")
        XCTAssertEqual(section.windows.first { $0.accountIndex == notice.profile }?.leftPercent, 40)
    }

    func testHiddenClaudeIgnoresLateCallbackAfterBatchDropsRows() async throws {
        let preferences = try launchPreferences()
        let account = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
        let store = await claudeStore(preferences, accounts: [account])
        let empty = MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: Date())
        let file = URL(fileURLWithPath: preferences.claudeWidgetFeedFolder).appendingPathComponent("usagerings-widget.csv")
        func batchCSV(targets: Set<ProviderID>, partial: Bool = false) async throws -> String {
            preferences.widgetFeedStatus = "waiting"
            store.apply(empty, targets: targets, partial: partial, claudeAccounts: [account])
            for _ in 0..<100 where preferences.widgetFeedStatus == "waiting" {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNil(preferences.widgetFeedStatus)
            return try String(contentsOf: file, encoding: .utf8)
        }
        preferences.setProviderVisible(true, for: .claude)
        let initial = try await batchCSV(targets: [.claude])
        XCTAssertTrue(initial.contains("claude,session,1,80,"))
        XCTAssertEqual(store.snapshot.sections.first?.windows.first?.leftPercent, 80)
        preferences.setProviderVisible(false, for: .claude)
        let hidden = try await batchCSV(targets: [.codex])
        XCTAssertEqual(hidden, header)
        let before = store.rawSnapshot
        store.applyClaudeUpdate(accounts: [account])
        XCTAssertEqual(store.rawSnapshot, before)
        XCTAssertTrue(store.snapshot.sections.isEmpty)
        // A later partial export retains any Claude rows the callback inserted.
        let after = try await batchCSV(targets: [.codex], partial: true)
        XCTAssertEqual(after, header)
    }

    func testFailedClaudeProfilesReplacePendingPlaceholder() async {
        let feed = WidgetFeed()
        let pending = MultiUsageSnapshot(sections: [MultiUsageService.claudePendingSection], codexSnapshot: nil, updatedAt: date)
        XCTAssertEqual(feed.update(pending, targets: [.claude], partial: false).count, 1)
        var accounts = profiles(.claude)
        for i in accounts.indices { accounts[i].failureText = "timeout" }
        let failed = ProviderSection(provider: .claude, windows: [], stats: [], failureText: "failed", accounts: accounts)
        let snapshot = MultiUsageSnapshot(sections: [failed], codexSnapshot: nil, updatedAt: date)
        let csv = WidgetFeed.csv(feed.update(snapshot, targets: [.claude], partial: true))
        XCTAssertEqual(csv, header + "claude,session,1,,,unavailable,,\nclaude,session,2,,,unavailable,,\n")
    }

    func testSlotsFollowDisplayOrderAcrossFreshFeedInstances() async {
        var first = UsageLimit(title: "5h", leftPercent: 80, resetText: "")
        first.accountIndex = 0
        var second = UsageLimit(title: "5h", leftPercent: 20, resetText: "")
        second.accountIndex = 1
        let section = ProviderSection(provider: .codex, windows: [second, first], stats: [], failureText: nil,
                                      accounts: profiles(.codex).reversed())
        let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
        let a = WidgetFeed().update(batch, targets: [.codex], partial: false)
        let b = WidgetFeed().update(batch, targets: [.codex], partial: false)
        XCTAssertNotEqual(a.map(\.reading.accountID), b.map(\.reading.accountID))
        XCTAssertEqual(WidgetFeed.csv(a), WidgetFeed.csv(b))
        XCTAssertEqual(WidgetFeed.csv(a), header + """
        codex,session,1,80,,available,2023-11-14T22:13:20Z,healthy
        codex,session,2,20,,available,2023-11-14T22:13:20Z,warning

        """)
    }
}
