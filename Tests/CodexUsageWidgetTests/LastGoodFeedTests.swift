import XCTest
@testable import CodexUsageWidget

@MainActor
final class LastGoodFeedTests: XCTestCase {
    func testTimeoutKeepsObservationUntilResetOrAgeLimitButLogoutClearsIt() async {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for (reason, delay, reset, expected) in [
            (UsageFailureReason.timeout, 60, 3600, true),
            (.logout, 60, 3600, false),
            (.timeout, 3601, 3600, false),
            (.timeout, 18001, 86400, false)
        ] {
            let feed = WidgetFeed()
            let now = start.addingTimeInterval(Double(delay))
            var limit = UsageLimit(title: "5h", leftPercent: 77, resetText: "")
            limit.resetAt = start.addingTimeInterval(Double(reset))
            let good = ProviderSection(provider: .codex, windows: [limit], stats: [], failureText: nil)
            let first = MultiUsageSnapshot(sections: [good], codexSnapshot: nil, updatedAt: start)
            _ = feed.update(first, targets: [.codex], partial: false, now: start)
            let failure = ProviderSection(provider: .codex, windows: [], stats: [], failureText: "failure", failureReason: reason)
            let next = MultiUsageSnapshot(sections: [failure], codexSnapshot: nil, updatedAt: now)
            let csv = WidgetFeed.csv(feed.update(next, targets: [.codex], partial: true, now: now))
            XCTAssertTrue(csv.contains(expected ? "77,2023-11-14T23:13:20Z,available,2023-11-14T22:13:20Z" : "1,,,unavailable,"), csv)
        }
    }
}

extension LastGoodFeedTests {
    func testAuthTimeoutKeepsClaudeObservationWithoutRefreshingIt() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let account = ClaudeCLIAccount(label: "A", configDir: "/fixtures/a")
        let login = StubClaudeLogin(configDir: account.configDir)
        let usage = ClaudeCLIUsage(runner: { _, _ in
            let json = #"[{"provider":"claude","usage":{"primary":{"usedPercent":30,"windowMinutes":300,"resetsAt":"2023-11-14T23:13:20Z"}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        }, loginProbe: { await login.check($0) })
        await usage.refreshNow([account], timeZone: .current, now: { start })
        let timeout = CodexUsageService.CommandResult(terminationStatus: 1, stdout: Data(), stderr: Data(), timedOut: true)
        await login.set(ClaudeCLIUsage.loginStatus(timeout, expectedDir: "/fixtures/a"))
        let feed = WidgetFeed()
        func export(_ section: ProviderSection, at date: Date) -> String {
            let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: date)
            return WidgetFeed.csv(feed.update(snapshot, targets: [.claude], partial: true, now: date))
        }
        let original = try XCTUnwrap(usage.cachedSection(accounts: [account], now: start, timeZone: .current))
        let csv = export(original.section, at: start)
        XCTAssertTrue(csv.contains("claude,session,1,70,"))
        let later = start.addingTimeInterval(300)
        await usage.refreshNow([account], timeZone: .current, now: { later })
        let result = try XCTUnwrap(usage.cachedSection(accounts: [account], now: later, timeZone: .current))
        XCTAssertEqual(result.section.windows.first?.leftPercent, 70)
        XCTAssertEqual(result.section.windows.first?.observedAt, start)
        XCTAssertTrue(result.fromCache)
        XCTAssertEqual(export(result.section, at: later), csv)
        let expiredAt = start.addingTimeInterval(900)
        let expired = try XCTUnwrap(usage.cachedSection(accounts: [account], now: expiredAt, timeZone: .current))
        XCTAssertTrue(expired.section.windows.isEmpty)
        XCTAssertEqual(export(expired.section, at: expiredAt), csv)
        await login.set(.loggedOut)
        await usage.refreshNow([account], timeZone: .current, now: { expiredAt })
        let logout = try XCTUnwrap(usage.cachedSection(accounts: [account], now: expiredAt, timeZone: .current))
        XCTAssertTrue(export(logout.section, at: expiredAt).contains("1,,,unavailable,"))
    }
}

extension LastGoodFeedTests {
    func testCodexReachesStoreAndCSVWhileKimiIsBlocked() async throws {
        let suite = "LastGoodFeed-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("usagerings-widget.csv")
        preferences.claudeWidgetFeedFolder = folder.path
        preferences.claudeWidgetFeedEnabled = true
        for provider in ProviderID.allCases {
            preferences.setProviderVisible([.codex, .kimi].contains(provider), for: provider)
        }
        let gate = DispatchSemaphore(value: 0)
        let service = MultiUsageService(commandRunner: { args in
            if args[2] == "kimi" { _ = gate.wait(timeout: .now() + 5) }
            let json = """
            [{"provider":"\(args[2])","usage":{"primary":{"usedPercent":20,"windowMinutes":300}}}]
            """
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        }, retryDelay: 0)
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences)
        store.refresh()
        func exported() -> Bool {
            (try? String(contentsOf: file, encoding: .utf8))?.contains("codex,session,1,80,,available,") == true
        }
        for _ in 0..<100 where !exported() { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertTrue(store.isRefreshing)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .codex }?.windows.first?.leftPercent, 80)
        XCTAssertTrue(exported())
        gate.signal()
        for _ in 0..<100 where store.isRefreshing { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertFalse(store.isRefreshing)
        XCTAssertTrue(exported())
    }
}

extension LastGoodFeedTests {
    func testStaleFlagAloneDoesNotProveTransientFailure() async {
        let now = Date()
        var limit = UsageLimit(title: "5h", leftPercent: 50, resetText: "")
        limit.observedAt = now.addingTimeInterval(-60)
        limit.resetAt = now.addingTimeInterval(3600)
        let account = ProviderAccount(index: 0, failureText: "unknown", isStale: true)
        let section = ProviderSection(provider: .claude, windows: [limit], stats: [], failureText: nil, accounts: [account])
        let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: now)
        let rows = WidgetFeed().update(batch, targets: [.claude], partial: false, now: now)
        XCTAssertEqual(rows.first?.reading.availability, "unavailable")
    }
}
