import XCTest
@testable import CodexUsageWidget

final class ClaudeCLIUsageTests: XCTestCase {
    private static func json(_ five: Int, _ week: Int) -> Data {
        Data("""
        [{"provider":"claude","source":"claude","usage":{"primary":{"usedPercent":\(five),"windowMinutes":300,"resetsAt":"2026-10-30T07:50:00Z"},"secondary":{"usedPercent":\(week),"windowMinutes":10080,"resetsAt":"2026-11-02T00:00:00Z"}}}]
        """.utf8)
    }
    private let salt = Data(repeating: 7, count: 32)
    private let a = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
    private let b = ClaudeCLIAccount(label: "B", configDir: "/h/.claude-b")

    private func cli(_ calls: CallLog, failB: Bool = false) -> ClaudeCLIUsage {
        ClaudeCLIUsage(runner: { args, env in
            calls.append(args, env)
            let dir = env?["CLAUDE_CONFIG_DIR"]
            if failB, dir == "/h/.claude-b" {
                return CodexUsageService.CommandResult(terminationStatus: 1, stdout: Data(), stderr: Data())
            }
            return CodexUsageService.CommandResult(terminationStatus: 0,
                stdout: dir == "/h/.claude-b" ? Self.json(0, 0) : Self.json(30, 72), stderr: Data())
        })
    }

    func testFetchesEachConfigDirSequentiallyWithEnvAndCLISource() async {
        let calls = CallLog()
        let usage = cli(calls)
        let t0 = Date()
        XCTAssertNil(usage.section(accounts: [a, b], now: t0, timeZone: .current, salt: salt), "never waits")
        for _ in 0..<200 where calls.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(calls.envs, ["/h/.claude-a", "/h/.claude-b"])
        XCTAssertTrue(calls.args.allSatisfy { $0 == ClaudeCLIUsage.arguments })
        XCTAssertEqual(calls.maxConcurrent, 1)

        let section = usage.section(accounts: [a, b], now: t0, timeZone: .current, salt: salt)!.section
        XCTAssertEqual(section.accountIndices, [0, 1])
        XCTAssertEqual(section.forAccount(0).windows.map(\.leftPercent), [70, 28])
        XCTAssertEqual(section.forAccount(1).windows.map(\.leftPercent), [100, 100])
        XCTAssertEqual(section.accounts.map(\.id), [a.accountID(salt: salt), b.accountID(salt: salt)])
        XCTAssertNotEqual(a.accountID(salt: salt), b.accountID(salt: salt))
        XCTAssertTrue(section.forAccount(1).stats.contains { $0.valueText.hasPrefix("CodexBar CLI · B") })
    }

    func testOldCacheExpiresToProxy() async {
        let usage = cli(CallLog())
        await usage.refreshNow([a], timeZone: .current)
        let later = Date().addingTimeInterval(700)
        XCTAssertNil(usage.section(accounts: [a], now: later, timeZone: .current, salt: salt))
    }

    func testLoggedOutProfileSkipsUsageAndShowsLoginUntilRecovered() async throws {
        let calls = CallLog()
        let login = StubClaudeLogin(configDir: a.configDir)
        let usage = ClaudeCLIUsage(runner: { args, env in
            calls.append(args, env)
            let data = env?["CLAUDE_CONFIG_DIR"] == "/h/.claude-a" ? Self.json(30, 72) : Self.json(4, 13)
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: data, stderr: Data())
        }, loginProbe: { dir in await login.check(dir) })
        let t0 = Date()

        await login.set(.loggedIn, executable: "/fixtures/claude-v1")
        await usage.refreshNow([a], timeZone: .current, now: { t0 })
        let before = try XCTUnwrap(usage.section(accounts: [a], now: t0, timeZone: .current)).section
        XCTAssertEqual(before.windows.map(\.leftPercent), [70, 28])

        await login.set(.loggedOut)
        let t1 = t0.addingTimeInterval(1)
        await usage.refreshNow([a, b], timeZone: .current, now: { t1 })
        let section = try XCTUnwrap(usage.section(accounts: [a, b], now: t1, timeZone: .current)).section
        XCTAssertEqual(calls.envs, [a.configDir, b.configDir])
        XCTAssertTrue(section.forAccount(0).windows.isEmpty)
        XCTAssertEqual(section.forAccount(0).accounts.first?.failureReason, .logout)
        XCTAssertTrue(section.forAccount(0).accounts.first?.failureText?.contains("setup-token") == true)
        XCTAssertEqual(section.forAccount(1).windows.map(\.leftPercent), [96, 87])
        let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: t1)
        let bars = CollapsedUsageBar.bars(for: snapshot, blockedPreview: nil)
        let aBar = try XCTUnwrap(bars.first { $0.id == "claude-0" })
        XCTAssertTrue(aBar.needsLogin)
        XCTAssertTrue(CollapsedUsageBar.detailText(for: aBar).contains("ログインが必要"))
        XCTAssertEqual(bars.first { $0.id == "claude-1" }?.needsLogin, false)

        await usage.refreshNow([a], timeZone: .current, now: { t1 })
        let onlyA = try XCTUnwrap(usage.section(accounts: [a], now: t1, timeZone: .current)).section
        XCTAssertEqual(onlyA.accounts.first?.failureReason, .logout, "No other accounts or quota samples are required")
        XCTAssertTrue(ServiceRowModel.rows(for: onlyA).first?.failureText?.contains("ログインが必要") == true)

        await login.set(.loggedIn, executable: "/fixtures/claude-v2")
        let t2 = t1.addingTimeInterval(1)
        await usage.refreshNow([a, b], timeZone: .current, now: { t2 })
        let recovered = try XCTUnwrap(usage.section(accounts: [a, b], now: t2, timeZone: .current)).section
        XCTAssertEqual(recovered.forAccount(0).windows.map(\.leftPercent), [70, 28])
        XCTAssertNil(recovered.forAccount(0).failureText)
        XCTAssertEqual(recovered.forAccount(1).windows.map(\.leftPercent), [96, 87])
        XCTAssertEqual(calls.rawEnvs.filter { $0?["CLAUDE_CONFIG_DIR"] == a.configDir }.compactMap { $0?["CLAUDE_CLI_PATH"] },
                       ["/fixtures/claude-v1", "/fixtures/claude-v2"])
    }

    func testUsageFailuresAreVisibleEvenWhenNeitherAccountHasAReading() async throws {
        let usage = ClaudeCLIUsage(runner: { _, environment in
            if environment?["CLAUDE_CONFIG_DIR"] == "/h/.claude-a" {
                return .init(terminationStatus: 1, stdout: Data(), stderr: Data(), timedOut: true)
            }
            return .init(terminationStatus: 1, stdout: Data(), stderr: Data("private provider output".utf8))
        })
        let now = Date()
        await usage.refreshNow([a, b], timeZone: .current, now: { now })
        let section = try XCTUnwrap(usage.section(accounts: [a, b], now: now, timeZone: .current)).section
        XCTAssertTrue(section.windows.isEmpty)
        XCTAssertEqual(section.accountInventoryComplete, false)
        XCTAssertNotNil(section.failureText, "Cloud sync must mark the previous windows unavailable")
        XCTAssertEqual(section.accounts.map(\.failureReason), [.timeout, .providerError])
        XCTAssertTrue(section.accounts[0].failureText?.contains("タイムアウト") == true)
        XCTAssertTrue(section.accounts[1].failureText?.contains("CodexBar CLI") == true)
        XCTAssertFalse(section.accounts[1].failureText?.contains("private provider output") == true)
    }

    func testLoginStatusDistinguishesLogoutFromWrongProfileAndProbeFailure() {
        func parse(_ json: String, code: Int32) -> ClaudeCLIUsage.LoginStatus {
            ClaudeCLIUsage.loginStatus(.init(terminationStatus: code, stdout: Data(json.utf8), stderr: Data()),
                                       expectedDir: a.configDir!)
        }
        XCTAssertEqual(parse(#"{"loggedIn":false,"configDirectory":"/h/.claude-a"}"#, code: 1), .loggedOut)
        XCTAssertEqual(parse(#"{"loggedIn":true,"authMethod":"claude.ai","configDirectory":"/h/.claude-a"}"#, code: 0), .loggedIn)
        XCTAssertEqual(parse(#"{"loggedIn":true,"authMethod":"claude.ai","configDirectory":"/h/.claude-b"}"#, code: 0), .unverified)
        XCTAssertEqual(parse(#"{"loggedIn":true,"authMethod":"api_key"}"#, code: 0), .unverified)
        XCTAssertEqual(parse("command failed", code: 1), .unverified)
    }

    func testDefaultAccountHasNoEnvOverride() async {
        let calls = CallLog()
        let usage = cli(calls)
        await usage.refreshNow([ClaudeCLIAccount(label: "Claude", configDir: nil)], timeZone: .current)
        XCTAssertEqual(calls.rawEnvs.count, 1)
        XCTAssertEqual(calls.rawEnvs[0], ["CLAUDE_CONFIG_DIR": ""])  // blank = strip inherited value
    }

    func testStaleValueIsMarkedPerAccountWithPreviousTime() async {
        let usage = cli(CallLog(), failB: true)
        let t0 = Date()
        await usage.refreshNow([a, b], timeZone: .current, now: { t0 })
        let fresh = usage.section(accounts: [a, b], now: t0.addingTimeInterval(60), timeZone: .current, salt: salt)!
        XCTAssertFalse(fresh.section.accounts[0].isStale)
        let old = usage.section(accounts: [a, b], now: t0.addingTimeInterval(usage.staleAge + 1), timeZone: .current, salt: salt)!
        XCTAssertTrue(old.fromCache)
        XCTAssertTrue(old.section.accounts[0].isStale)
        XCTAssertEqual(old.section.accounts[0].failureText?.hasPrefix("前回値（"), true)
        XCTAssertEqual(RingDetailCardView.staleLine(staleFailureText(old.section.accounts[0].failureText))?.hasPrefix("前回値（"), true)
    }

    func testSettingsChangeRestartsQueueAndDropsRemovedFolders() async {
        let calls = CallLog()
        let gate = Gate()
        let usage = ClaudeCLIUsage(runner: { args, env in
            calls.append(args, env)
            if env?["CLAUDE_CONFIG_DIR"] == "/h/.claude-a" { await gate.wait() }
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Self.json(10, 20), stderr: Data())
        })
        let t0 = Date()
        _ = usage.section(accounts: [a], now: t0, timeZone: .current, salt: salt)  // starts a queue blocked on A
        for _ in 0..<200 where calls.count < 1 { try? await Task.sleep(for: .milliseconds(5)) }
        _ = usage.section(accounts: [b], now: t0, timeZone: .current, salt: salt)  // settings changed: new queue for B
        for _ in 0..<200 where calls.count < 2 { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(calls.envs, ["/h/.claude-a", "/h/.claude-b"])
        await gate.open()
        try? await Task.sleep(for: .milliseconds(30))
        let result = usage.section(accounts: [b], now: t0, timeZone: .current, salt: salt)
        XCTAssertEqual(result?.section.accounts.count, 1)
        XCTAssertNil(result?.section.accounts[0].failureText)
        // The old run's late result for A was dropped.
        let back = usage.section(accounts: [a], now: t0, timeZone: .current, salt: salt)
        XCTAssertNil(back, "A's stale-generation value must not be stored")
    }

    func testOldProxyLabelMigratesToFolderAccount() {
        let proxyB = AccountID(provider: .claude, source: "proxy-account-id", value: "pb", salt: salt)
        var prefs = AccountPreferences()
        prefs.setLabel("仕事", for: proxyB)
        let folder = b.accountID(salt: salt).merging(proxyB)
        var section = ProviderSection(provider: .claude, windows: [], stats: [], failureText: nil)
        section.accounts = [ProviderAccount(index: 0, id: folder)]
        section.accountInventoryComplete = true
        prefs.reconcile(MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: Date()), salt: salt)
        XCTAssertEqual(prefs.label(for: folder), "仕事")
    }

    func testDetectionAndParsing() {
        XCTAssertEqual(ClaudeCLIAccountSettings.detected(home: "/h", isDirectory: { _ in false }),
                       [ClaudeCLIAccount(label: "Claude", configDir: nil)])
        XCTAssertEqual(ClaudeCLIAccountSettings.detected(home: "/h", isDirectory: { _ in true }).map(\.label), ["A", "B"])
        XCTAssertEqual(ClaudeCLIAccountSettings.detected(home: "/h", isDirectory: { $0.hasSuffix("-b") }).map(\.configDir), ["/h/.claude-b"])
        let parsed = ClaudeCLIAccountSettings.parse("A = ~/.claude-a\nMain = ~/.claude\n\n= x\nB ~/.claude-b", home: "/h")
        XCTAssertEqual(parsed, [ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a"), ClaudeCLIAccount(label: "Main", configDir: nil)])
        let defaults = UserDefaults(suiteName: "ClaudeCLIUsageTests-\(UUID())")!
        ClaudeCLIAccountSettings.save(parsed, defaults: defaults)
        XCTAssertEqual(ClaudeCLIAccountSettings.load(defaults: defaults, home: "/h", isDirectory: { _ in false }), parsed)
    }

    func testLicenseTextIsComplete() {
        XCTAssertTrue(Acknowledgements.codexBarLicense.contains("Copyright (c) 2026 Peter Steinberger"))
        XCTAssertTrue(Acknowledgements.codexBarLicense.contains("The above copyright notice and this permission notice shall be included"))
    }

    func testAdaptiveActivityCadenceAndImmediateOnChangeNotification() async {
        let calls = CallLog()
        let updates = CallLog()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ClaudeCLIUsage(
            runner: { args, env in
                calls.append(args, env)
                return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Self.json(25, 40), stderr: Data())
            },
            activityProbe: { dir, _ in
                // Account A was active 30s ago; Account B has been idle for an hour.
                dir == "/h/.claude-a" ? t0.addingTimeInterval(-30) : t0.addingTimeInterval(-3600)
            },
            activeRefreshInterval: 75,
            idleRefreshInterval: 180
        )
        usage.setOnChange { updates.append(["updated"], nil) }
        await usage.refreshNow([a, b], timeZone: .current, now: { t0 })
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(updates.count, 2, "each completed account notifies UI immediately")

        // At +80s: active account A is due (75s), idle account B is skipped (180s).
        _ = usage.section(accounts: [a, b], now: t0.addingTimeInterval(80), timeZone: .current, salt: salt)
        for _ in 0..<200 where calls.count < 3 { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.envs.last ?? nil, "/h/.claude-a", "only active account A refreshes at 80s")
    }

    func testRateLimit429TriggersPerAccountBackoffWithoutBlockingOtherAccount() async {
        let calls = CallLog()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ClaudeCLIUsage(runner: { args, env in
            calls.append(args, env)
            if env?["CLAUDE_CONFIG_DIR"] == "/h/.claude-a" {
                return CodexUsageService.CommandResult(terminationStatus: 1, stdout: Data(),
                                                       stderr: Data("HTTP 429 Too Many Requests".utf8))
            }
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Self.json(10, 20), stderr: Data())
        }, refreshInterval: 60)

        await usage.refreshNow([a, b], timeZone: .current, now: { t0 })
        XCTAssertEqual(calls.count, 2)
        let after429 = usage.section(accounts: [a, b], now: t0.addingTimeInterval(1), timeZone: .current, salt: salt)?.section
        XCTAssertTrue(after429?.accounts.first?.failureText?.contains("一時制限中") == true)

        // At +120s (past normal 60s interval, still inside 300s 429 backoff): only B is polled, A stays backed off.
        _ = usage.section(accounts: [a, b], now: t0.addingTimeInterval(120), timeZone: .current, salt: salt)
        for _ in 0..<200 where calls.count < 3 { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.envs.last ?? nil, "/h/.claude-b", "rate-limited A must not be probed during 5-minute backoff")
    }

    func testDuplicateProfileDirectoriesDoNotTrap() async {
        let calls = CallLog()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = ClaudeCLIUsage(
            runner: { args, env in
                calls.append(args, env)
                return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Self.json(20, 30), stderr: Data())
            },
            activityProbe: { _, _ in t0.addingTimeInterval(-10) }
        )
        let dupA = ClaudeCLIAccount(label: "A", configDir: nil)
        let dupB = ClaudeCLIAccount(label: "B", configDir: nil)
        _ = usage.section(accounts: [dupA, dupB], now: t0, timeZone: .current, salt: salt)
        for _ in 0..<200 where calls.count < 1 { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThanOrEqual(calls.count, 1)
    }

    func testDetectedAccountsRespectsShimDisabledFlagAndPreservesRevival() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("usagerings-shim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".claude-a"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".claude-b"), withIntermediateDirectories: true)
        let shimDir = tmp.appendingPathComponent(".local/share/claude-shim")
        try FileManager.default.createDirectory(at: shimDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let conf = shimDir.appendingPathComponent("accounts.conf")
        try "A_DIR=\"$HOME/.claude-a\"; B_DIR=\"$HOME/.claude-b\"\nA_DISABLED=1\n".write(to: conf, atomically: true, encoding: .utf8)
        let singleB = ClaudeCLIAccountSettings.detected(home: tmp.path, isDirectory: ClaudeCLIAccountSettings.directoryExists)
        XCTAssertEqual(singleB, [ClaudeCLIAccount(label: "B", configDir: tmp.path + "/.claude-b")])

        // Commenting out A_DISABLED=1 revives two-account auto-detection immediately.
        try "A_DIR=\"$HOME/.claude-a\"; B_DIR=\"$HOME/.claude-b\"\n# A_DISABLED=1\n".write(to: conf, atomically: true, encoding: .utf8)
        let both = ClaudeCLIAccountSettings.detected(home: tmp.path, isDirectory: ClaudeCLIAccountSettings.directoryExists)
        XCTAssertEqual(both.map(\.label), ["A", "B"])
    }

    func testSingleClaudeBAccountMapsMonitorRemoteSlotAndProfileNoticeToSlotZero() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("usagerings-mon-\(UUID().uuidString)")
        let bProjects = tmp.appendingPathComponent(".claude-b/projects")
        try FileManager.default.createDirectory(at: bProjects, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let singleB = [ClaudeCLIAccount(label: "B", configDir: tmp.appendingPathComponent(".claude-b").path)]
        let mapped = ClaudeRateLimitMonitor.accounts(home: tmp, cliAccounts: singleB)
        XCTAssertEqual(mapped.remoteSlot, 0)
        XCTAssertEqual(mapped.accounts.keys.sorted(), [0])
        XCTAssertEqual(mapped.accounts[0]?.first?.standardizedFileURL.path, bProjects.standardizedFileURL.path)

        var section = ProviderSection(provider: .claude, windows: [], stats: [], failureText: nil)
        section.claudeRemoteFailureText = "SSH host unreachable"
        section.claudeRemoteSlot = mapped.remoteSlot
        section.claudeProfileLabels = [0: "B"]
        XCTAssertEqual(section.claudeProfileNotices.count, 1)
        XCTAssertEqual(section.claudeProfileNotices.first?.profile, 0)
        XCTAssertEqual(section.claudeProfileNotices.first?.name, "Claude logs B")
        XCTAssertEqual(section.claudeProfileNotices.first?.failureText, "SSH host unreachable")
    }

    @MainActor
    func testQueuedClaudeUpdateAfterStopDoesNotRewriteSnapshot() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let account = a
        ClaudeCLIAccountSettings.save([account], defaults: defaults)
        let usage = cli(CallLog())
        let service = MultiUsageService(commandRunner: { _ in
            CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data())
        }, claudeCLI: usage, retryDelay: 0)
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: PanelPreferences(defaults: defaults))
        let initial = Date(timeIntervalSince1970: 100)
        store.rawSnapshot = MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: initial)
        store.start()
        // Keep the main actor until the real onChange has queued its task, then stop before it runs.
        let queued = DispatchSemaphore(value: 0)
        Task.detached {
            await usage.refreshNow([account], timeZone: .current)
            queued.signal()
        }
        XCTAssertEqual(queued.wait(timeout: .now() + 3), .success)
        store.stop()
        XCTAssertNotNil(usage.cachedSection(accounts: [account], now: Date(), timeZone: .current))
        await Task { @MainActor in }.value
        XCTAssertEqual(store.rawSnapshot?.updatedAt, initial)
        XCTAssertTrue(store.rawSnapshot?.sections.isEmpty == true)
    }

    @MainActor
    func testApplyClaudeUpdatePreservesSingleClaudeBRemoteSlotAndProfileLabels() async throws {
        let now = Date()
        let usage = ClaudeCLIUsage(runner: { _, _ in
            CodexUsageService.CommandResult(terminationStatus: 0, stdout: Self.json(20, 40), stderr: Data())
        })
        await usage.refreshNow([b], timeZone: .current, now: { now })
        let service = MultiUsageService(
            commandRunner: { _ in CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data()) },
            claudeCLI: usage
        )
        let store = MultiUsageStore(service: service, snapshotURLs: [])
        var initial = ProviderSection(provider: .claude, windows: [], stats: [], failureText: nil)
        initial.claudeProfileBlocks = [0: ClaudeBlock(kind: .session, resetAt: now.addingTimeInterval(3600), timeZoneKnown: true)]
        initial.claudeRemoteFailureText = "SSH host unreachable"
        initial.claudeRemoteSlot = 0
        initial.claudeProfileLabels = [0: "B"]
        store.rawSnapshot = MultiUsageSnapshot(sections: [initial], codexSnapshot: nil, updatedAt: now)

        store.applyClaudeUpdate(accounts: [b])

        let claude = try XCTUnwrap(store.snapshot.sections.first { $0.provider == .claude })
        XCTAssertEqual(claude.claudeRemoteSlot, 0)
        XCTAssertEqual(claude.claudeProfileLabels, [0: "B"])
        XCTAssertEqual(claude.claudeProfileNotices.count, 1)
        XCTAssertEqual(claude.claudeProfileNotices.first?.profile, 0)
        XCTAssertEqual(claude.claudeProfileNotices.first?.name, "Claude logs B")
        XCTAssertEqual(claude.claudeProfileNotices.first?.failureText, "SSH host unreachable")
    }
}

actor StubClaudeLogin {
    private let configDir: String?
    private var selected = ClaudeCLIUsage.LoginCheck(status: .loggedIn)

    init(configDir: String?) { self.configDir = configDir }
    func set(_ status: ClaudeCLIUsage.LoginStatus, executable: String? = nil) {
        selected = ClaudeCLIUsage.LoginCheck(status: status, executable: executable)
    }
    func check(_ configDir: String?) -> ClaudeCLIUsage.LoginCheck {
        configDir == self.configDir ? selected : ClaudeCLIUsage.LoginCheck(status: .loggedIn)
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private(set) var maxConcurrent = 0
    private var entries: [([String], [String: String]?)] = []
    func append(_ args: [String], _ env: [String: String]?) {
        lock.lock(); entries.append((args, env)); active += 1; maxConcurrent = max(maxConcurrent, active); active -= 1; lock.unlock()
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
    var args: [[String]] { lock.lock(); defer { lock.unlock() }; return entries.map(\.0) }
    var rawEnvs: [[String: String]?] { lock.lock(); defer { lock.unlock() }; return entries.map(\.1) }
    var envs: [String?] { rawEnvs.map { $0?["CLAUDE_CONFIG_DIR"] } }
}

actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
}

final class WindowLockParityTests: XCTestCase {
    func testWindowRowLockMatchesTabRingForEveryProvider() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func w(_ t: String, _ p: Double, account: Int? = nil) -> UsageLimit {
            var l = UsageLimit(title: t, leftPercent: p, resetText: "Resets in 2h")
            l.resetAt = now.addingTimeInterval(7200); l.accountIndex = account; return l
        }
        let snap = MultiUsageSnapshot(sections: [
            ProviderSection(provider: .antigravity, windows: [w("Gemini Models · 5h", 0), w("Claude and GPT models · Weekly", 70)], stats: [], failureText: nil),
            ProviderSection(provider: .zai, windows: [w("5h", 50), w("MCP monthly", 0)], stats: [], failureText: nil),
            ProviderSection(provider: .codex, windows: [w("5h", 0)], stats: [], failureText: nil),
        ], codexSnapshot: nil, updatedAt: now)
        let rows = ServiceRowModel.rows(for: snap)
        let bars = CollapsedUsageBar.bars(for: snap, blockedPreview: nil)
        let geminiRow = rows.first { $0.id == "antigravity-Gemini Models" }
        let geminiBar = bars.first { $0.id == "antigravity-Gemini Models" }
        let claudeGPTRow = rows.first { $0.id == "antigravity-Claude and GPT models" }
        XCTAssertNotNil(geminiRow?.block); XCTAssertNotNil(geminiBar?.block)
        XCTAssertNil(rows.first { $0.id.hasPrefix("zai") }?.block, "GLM MCP 0% is not a lock")
        XCTAssertNotNil(rows.first { $0.id.hasPrefix("codex") }?.block)
        XCTAssertNotNil(claudeGPTRow)
        XCTAssertNil(claudeGPTRow?.block)
    }
}
