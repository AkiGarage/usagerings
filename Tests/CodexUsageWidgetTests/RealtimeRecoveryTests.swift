import XCTest
@testable import CodexUsageWidget

@MainActor
final class RealtimeRecoveryTests: XCTestCase {
    func testSlowProviderDoesNotStopTheOthersFromBeingFetchedAgain() async throws {
        let runner = ScriptedRunner()
        runner.hold("kimi")
        let store = makeStore(runner)
        defer { runner.release(); store.stop() }

        store.refresh()
        try await waitUntil("first zai value") { self.left(store, .zai) == 79 }
        XCTAssertTrue(store.isRefreshing)
        store.refreshDue()
        try await waitUntil("second zai value") { self.left(store, .zai) == 78 }
        XCTAssertEqual(runner.calls("kimi"), 1)
        XCTAssertEqual(runner.maximumActive("kimi"), 1)

        store.refresh()
        store.refresh()
        try await waitUntil("third zai value") { self.left(store, .zai) == 77 }
        runner.release()
        try await waitUntil("queued kimi runs once") { !store.isRefreshing }
        XCTAssertEqual(runner.calls("kimi"), 2, "The manual request is kept, once")
        XCTAssertEqual(runner.maximumActive("kimi"), 1)
    }

    func testResetRefreshRunsWhileAnotherProviderIsInFlight() async throws {
        let reset = Date(timeIntervalSince1970: 4_000_000_000)
        let runner = ScriptedRunner(reset: reset)
        runner.hold("kimi")
        let store = makeStore(runner)
        var now = reset.addingTimeInterval(-3600)
        store.resetClock = { now }
        defer { runner.release(); store.stop() }

        store.start()
        try await waitUntil("zai reset is tracked") { self.left(store, .zai) == 79 }
        now = reset.addingTimeInterval(5)
        store.scheduleResetRefresh()
        try await waitUntil("zai refetched at its reset") { self.left(store, .zai) == 78 }
        XCTAssertEqual(runner.calls("kimi"), 1)
    }

    func testResultArrivingAfterTheProviderWasHiddenIsIgnored() async throws {
        let runner = ScriptedRunner()
        runner.hold("zai")
        let preferences = makePreferences()
        preferences.setProviderVisible(true, for: .zai)
        preferences.setProviderVisible(true, for: .codex)
        let store = makeStore(runner, preferences: preferences)
        defer { runner.release(); store.stop() }

        store.refresh()
        try await waitUntil("zai starts") { runner.calls("zai") == 1 }
        preferences.setProviderVisible(false, for: .zai)
        runner.release()
        try await waitUntil("batch settles") { !store.isRefreshing }
        XCTAssertNil(store.rawSnapshot?.sections.first { $0.provider == .zai })
    }

    func testAutomaticRefreshSkipsAnIsolatedProviderAndManualRefreshTriesIt() async throws {
        let runner = ScriptedRunner()
        runner.fail("zai")
        let store = makeStore(runner)
        var now = Date()
        store.breakerClock = { now }
        defer { store.stop() }

        func cycle(_ manual: Bool = false) async throws -> Int {
            let before = runner.calls("zai")
            if manual { store.refresh() } else { store.refreshDue() }
            try await waitUntil("cycle settles") { !store.isRefreshing }
            return runner.calls("zai") - before
        }
        for _ in 0..<3 { _ = try await cycle() }
        let failureText = store.snapshot.sections.first { $0.provider == .zai }?.failureText
        XCTAssertNotNil(failureText)
        let isolated = try await cycle()
        XCTAssertEqual(isolated, 0)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .zai }?.failureText, failureText)
        let manual = try await cycle(true)
        XCTAssertGreaterThan(manual, 0)
        now = now.addingTimeInterval(121)
        let retried = try await cycle()
        XCTAssertGreaterThan(retried, 0)
    }

    func testRetainedValueTurnsStaleAfterTheGraceWithoutAnotherFetch() async throws {
        let runner = ScriptedRunner()
        let store = makeStore(runner)
        defer { store.stop() }
        store.refresh()
        try await waitUntil("first value") { !store.isRefreshing }

        let ahead = MultiUsageStore.staleGrace - 1
        store.clock = { Date().addingTimeInterval(ahead) }
        runner.fail("zai")
        store.refresh()
        try await waitUntil("failure applied") { !store.isRefreshing }
        let zai = try XCTUnwrap(store.snapshot.sections.first { $0.provider == .zai })
        XCTAssertFalse(zai.isStale)
        XCTAssertEqual(zai.windows.first?.leftPercent, 79)
        let attempts = runner.calls("zai")
        try await waitUntil("grace runs out") {
            store.snapshot.sections.first { $0.provider == .zai }?.isStale == true
        }
        XCTAssertEqual(runner.calls("zai"), attempts)
    }

    func testAccountFailureUsesTheSameGraceAndLogoutClearsAtOnce() throws {
        let now = Date()
        let id = AccountID(digest: String(repeating: "a", count: 64))!
        var window = UsageLimit(title: "5h", leftPercent: 42, resetText: "")
        window.accountIndex = 0
        window.observedAt = now
        XCTAssertEqual(MultiUsageStore.staleGrace, 300)
        let cached = ProviderSection(provider: .claude, windows: [window], stats: [], failureText: nil,
                                     accounts: [ProviderAccount(index: 0, failureText: "前回値", id: id,
                                                                isStale: true, failureReason: .timeout)])
        func shown(_ section: ProviderSection, after: TimeInterval) throws -> ProviderSection {
            let time = now.addingTimeInterval(after)
            let fresh = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: time)
            return try XCTUnwrap(MultiUsageStore.retainingStaleValues(in: fresh, previous: nil, now: time).sections.first)
        }
        XCTAssertFalse(try shown(cached, after: MultiUsageStore.staleGrace).accounts[0].isStale)
        XCTAssertEqual(try shown(cached, after: MultiUsageStore.staleGrace).accounts[0].failureText, "前回値")
        XCTAssertTrue(try shown(cached, after: MultiUsageStore.staleGrace + 1).accounts[0].isStale)

        var good = cached
        good.accounts = [ProviderAccount(index: 0, id: id)]
        let previous = MultiUsageSnapshot(sections: [good], codexSnapshot: nil, updatedAt: now)
        let loggedOut = ProviderSection(provider: .claude, windows: [], stats: [], failureText: "signed out",
                                        accounts: [ProviderAccount(index: 0, failureText: "signed out", id: id,
                                                                   failureReason: .logout)])
        let result = MultiUsageStore.retainingStaleValues(
            in: MultiUsageSnapshot(sections: [loggedOut], codexSnapshot: nil, updatedAt: now), previous: previous, now: now)
        XCTAssertTrue(result.sections[0].windows.isEmpty)
    }

    func testRecoverySignalsAreDebouncedIntoOneRefresh() async throws {
        let runner = ScriptedRunner()
        let network = FakeNetworkMonitor()
        let store = makeStore(runner, network: network)
        store.recoveryDelay = 0.05
        defer { store.stop() }

        store.start()
        XCTAssertTrue(network.isRunning)
        try await waitUntil("launch fetch") { !store.isRefreshing }
        XCTAssertEqual(runner.calls("zai"), 1)
        network.recover()
        network.recover()
        store.scheduleRecoveryRefresh()
        try await waitUntil("recovery fetch") { runner.calls("zai") == 2 && !store.isRefreshing }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(runner.calls("zai"), 2)

        store.scheduleRecoveryRefresh()
        store.stop()
        XCTAssertFalse(network.isRunning)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(runner.calls("zai"), 2)
    }

    func testFlappingNetworkGivesOneImmediateAndOneTrailingRefresh() async throws {
        let runner = ScriptedRunner()
        let network = FakeNetworkMonitor()
        let store = makeStore(runner, network: network)
        store.recoveryDelay = 0.02
        store.recoveryInterval = 1
        defer { store.stop() }

        store.start()
        try await waitUntil("launch fetch") { !store.isRefreshing }
        network.recover()
        try await waitUntil("first recovery is not delayed") { runner.calls("zai") == 2 && !store.isRefreshing }
        for _ in 0..<6 {
            network.recover()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(runner.calls("zai"), 2, "signals inside the interval wait for its end")
        try await waitUntil("one trailing recovery") { runner.calls("zai") == 3 && !store.isRefreshing }
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(runner.calls("zai"), 3)
    }

    func testDeferredRecoveryFollowsTheInjectedClock() async throws {
        let runner = ScriptedRunner()
        let store = makeStore(runner, network: FakeNetworkMonitor())
        var now = Date()
        store.recoveryClock = { now }
        store.recoveryDelay = 0.02
        defer { store.stop() }

        store.start()
        try await waitUntil("launch fetch") { !store.isRefreshing }
        store.scheduleRecoveryRefresh()
        try await waitUntil("first recovery") { runner.calls("zai") == 2 && !store.isRefreshing }
        now = now.addingTimeInterval(5)
        store.scheduleRecoveryRefresh()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(runner.calls("zai"), 2, "25 s of the default 30 s interval remain")
        now = now.addingTimeInterval(26)
        store.scheduleRecoveryRefresh()
        try await waitUntil("interval over") { runner.calls("zai") == 3 }
    }

    func testRecoveryRetriesTransientIsolationButKeepsLogoutAndMissingSetup() async throws {
        let runner = ScriptedRunner()
        runner.fail("zai")
        runner.fail("kimi", saying: "not logged in")
        runner.fail("deepseek", saying: "missing api key")
        let store = makeStore(runner, network: FakeNetworkMonitor())
        let now = Date()
        store.breakerClock = { now }
        store.recoveryDelay = 0.02
        defer { store.stop() }
        let providers = ["zai", "kimi", "deepseek"]
        func made(_ action: () -> Void) async throws -> [Bool] {
            let before = providers.map { runner.calls($0) }
            action()
            try await Task.sleep(for: .milliseconds(150))
            try await waitUntil("cycle settles") { !store.isRefreshing }
            return zip(providers, before).map { runner.calls($0) > $1 }
        }

        _ = try await made { store.start() }
        _ = try await made { store.refreshDue() }
        _ = try await made { store.refreshDue() }
        let isolated = try await made { store.refreshDue() }
        XCTAssertEqual(isolated, [false, false, false])
        let recovered = try await made { store.scheduleRecoveryRefresh() }
        XCTAssertEqual(recovered, [true, false, false])
        let manual = try await made { store.refresh() }
        XCTAssertEqual(manual, [true, true, true])
    }

    private func left(_ store: MultiUsageStore, _ provider: ProviderID) -> Double? {
        store.snapshot.sections.first { $0.provider == provider }?.windows.first?.leftPercent
    }

    private func makePreferences() -> PanelPreferences {
        PanelPreferences(defaults: UserDefaults(suiteName: "RealtimeRecoveryTests-\(UUID())")!)
    }

    private func makeStore(_ runner: ScriptedRunner, preferences: PanelPreferences? = nil,
                           network: FakeNetworkMonitor? = nil) -> MultiUsageStore {
        MultiUsageStore(service: MultiUsageService(commandRunner: { runner.run($0) }, retryDelay: 0),
                        snapshotURLs: [], preferences: preferences, networkMonitor: network)
    }

    private func waitUntil(_ message: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: @escaping () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("waitUntil timed out: \(message)", file: file, line: line)
    }
}

@MainActor
private final class FakeNetworkMonitor: NetworkRecoveryMonitoring {
    private var handler: (@Sendable () -> Void)?
    var isRunning: Bool { handler != nil }
    func start(onRecovery: @escaping @Sendable () -> Void) { handler = onRecovery }
    func stop() { handler = nil }
    func recover() { handler?() }
}

private final class ScriptedRunner: @unchecked Sendable {
    private let condition = NSCondition()
    private let reset: Date
    private var held: Set<String> = []
    private var failing: Set<String> = []
    private var messages: [String: String] = [:]
    private var counts: [String: Int] = [:]
    private var active: [String: Int] = [:]
    private var peak: [String: Int] = [:]

    init(reset: Date = Date(timeIntervalSince1970: 4_000_000_000)) {
        self.reset = reset
    }

    private func locked<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    func hold(_ provider: String) { locked { _ = held.insert(provider) } }
    func fail(_ provider: String) { locked { _ = failing.insert(provider) } }
    /// Fails with CLI output instead of a timeout.
    func fail(_ provider: String, saying message: String) { locked { messages[provider] = message } }
    func release() { locked { held = []; condition.broadcast() } }
    func calls(_ provider: String) -> Int { locked { counts[provider] ?? 0 } }
    func maximumActive(_ provider: String) -> Int { locked { peak[provider] ?? 0 } }

    func run(_ arguments: [String]) -> CodexUsageService.CommandResult {
        let provider = arguments[2]
        let (call, failed) = locked { () -> (Int, Bool) in
            counts[provider, default: 0] += 1
            active[provider, default: 0] += 1
            peak[provider] = max(peak[provider] ?? 0, active[provider]!)
            let call = counts[provider]!
            let deadline = Date().addingTimeInterval(5)
            while held.contains(provider) { if !condition.wait(until: deadline) { break } }
            active[provider, default: 0] -= 1
            return (call, failing.contains(provider))
        }
        if let message = locked({ messages[provider] }) {
            return .init(terminationStatus: 1, stdout: Data(), stderr: Data(message.utf8))
        }
        if failed {
            return .init(terminationStatus: 1, stdout: Data(), stderr: Data(), timedOut: true)
        }
        let resetText = ISO8601DateFormatter().string(from: reset)
        let json = #"[{"provider":"\#(provider)","usage":{"primary":{"usedPercent":\#(20 + call),"windowMinutes":300,"resetsAt":"\#(resetText)"}}}]"#
        return .init(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
    }
}
