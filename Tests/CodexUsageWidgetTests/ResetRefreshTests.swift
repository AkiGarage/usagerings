import XCTest
@testable import CodexUsageWidget

final class ResetRefreshPlannerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func key(_ p: ProviderID, _ dt: TimeInterval) -> ResetKey { ResetKey(provider: p, at: t0.addingTimeInterval(dt)) }
    private func section(_ p: ProviderID, resets: [TimeInterval], failed: Bool = false) -> ProviderSection {
        ProviderSection(provider: p, windows: resets.map { var w = UsageLimit(title: "W", leftPercent: 1, resetText: ""); w.resetAt = t0.addingTimeInterval($0); return w },
                        stats: [], failureText: failed ? "x" : nil)
    }

    func testFiresFiveSecondsAfterEarliestFutureReset() {
        let attempts = [key(.grok, 600): ResetRefreshPlanner.Attempts(), key(.zai, 60): .init()]
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0), t0.addingTimeInterval(65))
        XCTAssertEqual(ResetRefreshPlanner.due(attempts: attempts, now: t0.addingTimeInterval(65)), [key(.zai, 60)],
                       "Only the provider whose reset passed is fetched")
    }

    func testPastResetAfterWakeFiresNowThenSpacedRetriesThenStops() {
        let k = key(.grok, -3600)
        var attempts = [k: ResetRefreshPlanner.Attempts()]
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0), t0)
        attempts = ResetRefreshPlanner.recordFire([k], attempts: attempts, now: t0)
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0), t0.addingTimeInterval(31))
        attempts = ResetRefreshPlanner.recordFire([k], attempts: attempts, now: t0.addingTimeInterval(31))
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0.addingTimeInterval(31)), t0.addingTimeInterval(122))
        attempts = ResetRefreshPlanner.recordFire([k], attempts: attempts, now: t0.addingTimeInterval(122))
        XCTAssertNil(ResetRefreshPlanner.next(attempts: attempts, now: t0.addingTimeInterval(200)), "At most 3 checks per reset")
    }

    func testCodexResetJitterPreservesAttemptsUntilANewWindow() {
        let epoch: TimeInterval = 1_798_929_225
        let reset = Date(timeIntervalSince1970: epoch)
        let now = reset.addingTimeInterval(130)
        let original = ResetKey(provider: .codex, at: reset)
        let spent = ResetRefreshPlanner.Attempts(count: 3, last: now)
        var attempts = [original: spent]
        for timestamp: TimeInterval in [1_798_929_226, 1_798_929_197, 1_798_929_255, epoch + 3_601] {
            let reading = section(.codex, resets: [timestamp - t0.timeIntervalSince1970])
            attempts = ResetRefreshPlanner.track(attempts, sections: [reading], fetched: [.codex], skipped: [], now: now)
            if timestamp == epoch + 3_601 {
                XCTAssertEqual(attempts, [key(.codex, timestamp - t0.timeIntervalSince1970): .init()])
            } else {
                XCTAssertEqual(attempts, [original: spent])
                XCTAssertNil(ResetRefreshPlanner.next(attempts: attempts, now: now))
            }
        }
    }

    func testCodexResetJitterDoesNotMergeDistinctNearbyWindows() {
        let first = key(.codex, 0), second = key(.codex, 20)
        let tried = ResetRefreshPlanner.Attempts(count: 1, last: t0)
        let attempts = ResetRefreshPlanner.track([first: tried, second: .init()],
            sections: [section(.codex, resets: [1, 20])], fetched: [.codex], skipped: [], now: t0)
        XCTAssertEqual(attempts, [first: tried, second: .init()])
    }

    func testNoResetsMeansNoExtraRefresh() {
        XCTAssertNil(ResetRefreshPlanner.next(attempts: [:], now: t0))
    }

    func testFailedFetchKeepsResetSoRetriesContinue() {
        let k = key(.grok, -10)
        var attempts = ResetRefreshPlanner.recordFire([k], attempts: [k: .init()], now: t0)
        // The post-reset fetch failed and the window vanished: the reset stays tracked.
        attempts = ResetRefreshPlanner.track(attempts, sections: [section(.grok, resets: [], failed: true)], fetched: [.grok], skipped: [], now: t0)
        XCTAssertEqual(attempts[k]?.count, 1)
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0), t0.addingTimeInterval(31))
    }

    func testConclusiveNewWindowSettlesResetAndUntouchedProvidersStay() {
        let grok = key(.grok, -10), zai = key(.zai, -5)
        var attempts = ResetRefreshPlanner.recordFire([grok, zai], attempts: [:], now: t0)
        attempts = ResetRefreshPlanner.track(attempts, sections: [section(.grok, resets: [18_000]), section(.zai, resets: [])],
                                             fetched: [.grok], skipped: [], now: t0)
        XCTAssertNil(attempts[grok], "Provider shows its next window: done, no retry")
        XCTAssertEqual(attempts[key(.grok, 18_000)], .init())
        XCTAssertEqual(attempts[zai]?.count, 1, "A provider not fetched keeps its state")
    }

    func testQueuedResetIsNotConsumedWhileAFetchIsInFlight() {
        // Due during an in-flight fetch: nothing is recorded, so once that fetch is applied
        // (still echoing the old reset) it fires immediately instead of being dropped.
        let k = key(.zai, -10)
        let attempts = ResetRefreshPlanner.track([k: .init()], sections: [section(.zai, resets: [-10])], fetched: [.zai], skipped: [], now: t0)
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0), t0)
    }

    func testUnknownPastResetAndFailedFutureDataAreNotScheduled() {
        XCTAssertTrue(ResetRefreshPlanner.track([:], sections: [section(.grok, resets: [-6])],
                                              fetched: [.grok], skipped: [], now: t0).isEmpty)
        XCTAssertTrue(ResetRefreshPlanner.track([:], sections: [section(.grok, resets: [60], failed: true)],
                                              fetched: [.grok], skipped: [], now: t0).isEmpty)
    }

    func testDuplicateWindowsCoalesceAndChangedDeadlineReplacesOldOne() {
        var attempts = ResetRefreshPlanner.track([:], sections: [section(.grok, resets: [60, 60])],
                                                fetched: [.grok], skipped: [], now: t0)
        XCTAssertEqual(attempts.count, 1)
        attempts = ResetRefreshPlanner.track(attempts, sections: [section(.grok, resets: [120])],
                                             fetched: [.grok], skipped: [], now: t0)
        XCTAssertNil(attempts[key(.grok, 60)])
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: attempts, now: t0), t0.addingTimeInterval(125))
    }

    func testPartialAccountSuccessReplacesOnlyHealthyAccountDeadlines() {
        let a = AccountID(provider: .claude, source: "id", value: "synthetic-a", salt: Data(repeating: 0, count: 32))
        let b = AccountID(provider: .claude, source: "id", value: "synthetic-b", salt: Data(repeating: 0, count: 32))
        func reading(_ resetA: TimeInterval, staleB: Bool) -> ProviderSection {
            var result = section(.claude, resets: [resetA, 90])
            result.failureText = staleB ? "Some accounts unavailable" : nil
            result.windows[0].accountIndex = 0
            result.windows[1].accountIndex = 1
            result.accounts = [ProviderAccount(index: 0, id: a),
                               ProviderAccount(index: 1, failureText: staleB ? "Stale" : nil, id: b, isStale: staleB)]
            return result
        }
        let oldA = ResetKey(provider: .claude, at: t0.addingTimeInterval(60), account: .identified(a))
        let newA = ResetKey(provider: .claude, at: t0.addingTimeInterval(120), account: .identified(a))
        let keyB = ResetKey(provider: .claude, at: t0.addingTimeInterval(90), account: .identified(b))
        var attempts = ResetRefreshPlanner.track([:], sections: [reading(60, staleB: true)], fetched: [.claude], skipped: [], now: t0)
        XCTAssertNotNil(attempts[oldA], "Healthy A must schedule even while B is stale")
        XCTAssertNil(attempts[keyB], "Stale B cannot introduce a deadline")
        attempts = ResetRefreshPlanner.track(attempts, sections: [reading(60, staleB: false)], fetched: [.claude], skipped: [], now: t0)
        attempts = ResetRefreshPlanner.track(attempts, sections: [reading(120, staleB: true)], fetched: [.claude], skipped: [], now: t0)
        XCTAssertNil(attempts[oldA])
        XCTAssertNotNil(attempts[newA])
        XCTAssertNotNil(attempts[keyB], "Failed B keeps its known deadline")
        var reordered = reading(120, staleB: false)
        reordered.accounts[0] = ProviderAccount(index: 1, id: a)
        reordered.accounts[1] = ProviderAccount(index: 0, id: b)
        reordered.windows[0].accountIndex = 1
        reordered.windows[1].accountIndex = 0
        attempts = ResetRefreshPlanner.track(attempts, sections: [reordered], fetched: [.claude], skipped: [], now: t0)
        XCTAssertEqual(Set(attempts.keys), [newA, keyB], "Recovery and reordered accounts must not duplicate deadlines")
    }

    func testCodexJitterCannotBorrowAFailedAccountsBudget() {
        let a = ResetKey(provider: .codex, at: t0.addingTimeInterval(60), account: .index(0))
        let b = ResetKey(provider: .codex, at: t0.addingTimeInterval(80), account: .index(1))
        let spent = ResetRefreshPlanner.Attempts(count: 3, last: t0)
        var reading = section(.codex, resets: [79, 160], failed: true)
        reading.accounts = [ProviderAccount(index: 0), ProviderAccount(index: 1, failureReason: .timeout)]
        reading.windows[1].accountIndex = 1
        let tracked = ResetRefreshPlanner.track([a: .init(), b: spent], sections: [reading],
                                                fetched: [.codex], skipped: [], now: t0)
        XCTAssertEqual(tracked, [a: .init(), b: spent])
    }

    func testDeferredAntigravityDoesNotBlockOrSpendAnotherProvidersReset() {
        let ag = key(.antigravity, 0), other = key(.grok, 0)
        let floor = t0.addingTimeInterval(60)
        let pending = [ag: ResetRefreshPlanner.Attempts(), other: .init()]
        let first = t0.addingTimeInterval(5)
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: pending, now: t0, antigravityFloor: floor), first)
        let due = ResetRefreshPlanner.due(attempts: pending, now: first, antigravityFloor: floor)
        XCTAssertEqual(due, [other])
        let after = ResetRefreshPlanner.recordFire(due, attempts: pending, now: first)
        XCTAssertEqual(after[ag]?.count, 0)
        XCTAssertEqual(ResetRefreshPlanner.next(attempts: [ag: .init()], now: first, antigravityFloor: floor), floor)
        XCTAssertEqual(ResetRefreshPlanner.due(attempts: pending, now: floor, antigravityFloor: floor), [ag, other])
    }

    func testDayOldEchoedResetIsNeverChased() {
        let attempts = ResetRefreshPlanner.track([:], sections: [section(.claude, resets: [-90_000])], fetched: [.claude], skipped: [], now: t0)
        XCTAssertNil(ResetRefreshPlanner.next(attempts: attempts, now: t0), "No refresh loop on a stale echo")
    }

    func testHiddenProvidersAreNeverScheduled() {
        let attempts = ResetRefreshPlanner.track([key(.kimi, 60): .init()], sections: [], fetched: [], skipped: [.kimi], now: t0)
        XCTAssertTrue(attempts.isEmpty)
    }

}

@MainActor
final class ResetRefreshStoreTests: XCTestCase {
    private func makeStore(_ counts: Counts, reset: Date, slowFirst: Bool = false) -> MultiUsageStore {
        let iso = ISO8601DateFormatter()
        return MultiUsageStore(service: MultiUsageService(commandRunner: { args in
            let n = counts.next(args[2])
            guard args[2] == "zai" else {
                return CodexUsageService.CommandResult(terminationStatus: 1, stdout: Data("[]".utf8), stderr: Data())
            }
            // The provider flips to the new window only once the reset has really passed.
            let (used, at) = Date() < reset ? (100, reset) : (0, reset.addingTimeInterval(18_000))
            if slowFirst, n == 1 { Thread.sleep(forTimeInterval: 1.5) }
            let json = #"[{"provider":"zai","usage":{"primary":{"usedPercent":\#(used),"windowMinutes":300,"resetsAt":"\#(iso.string(from: at))"}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        }, retryDelay: 0), snapshotURLs: [])
    }

    private func waitForZai(_ store: MultiUsageStore, _ left: Double) async throws {
        for _ in 0..<100 {
            if store.snapshot.sections.first(where: { $0.provider == .zai })?.windows.first?.leftPercent == left { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func testResetTimeTriggersTargetedRefreshAndUpdatesDisplay() async throws {
        let counts = Counts()
        let reset = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 1)
        let store = makeStore(counts, reset: reset)
        store.resetClock = { Date().addingTimeInterval(5) } // skip the +5 s offset in tests
        store.start()
        defer { store.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .zai }?.windows.first?.leftPercent, 0)
        try await waitForZai(store, 100)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .zai }?.windows.first?.leftPercent, 100,
                       "A reset must refresh the display without waiting for the 60 s poll")
        XCTAssertEqual(counts["zai"], 2, "Initial fetch + one at the reset")
        XCTAssertEqual(counts["kimi"], 2, "Initial fetch plus its one retry; not fetched for zai's reset")
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(counts["zai"], 2, "No further checks once the new window is shown")
        XCTAssertEqual(counts["kimi"], 2)
    }

    func testResetDuringInFlightFetchIsQueuedNotDropped() async throws {
        let counts = Counts()
        let reset = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up) + 1)
        let store = makeStore(counts, reset: reset, slowFirst: true) // first fetch spans the reset
        store.resetClock = { Date().addingTimeInterval(5) }
        store.start()
        defer { store.stop() }
        try await waitForZai(store, 100)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .zai }?.windows.first?.leftPercent, 100)
        XCTAssertEqual(counts["zai"], 2, "The queued reset runs right after the in-flight fetch")
        XCTAssertEqual(counts["kimi"], 2)
    }
}

private final class Counts: @unchecked Sendable {
    private let lock = NSLock()
    private var n: [String: Int] = [:]
    subscript(_ k: String) -> Int { lock.lock(); defer { lock.unlock() }; return n[k] ?? 0 }
    func next(_ k: String) -> Int { lock.lock(); defer { lock.unlock() }; n[k, default: 0] += 1; return n[k]! }
}

@MainActor
final class ResetTimerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private enum TestFailure: Error { case gateTimedOut }

    private func makeStore(_ state: ResponseState, _ timer: ManualTimer) -> MultiUsageStore {
        let store = MultiUsageStore(service: MultiUsageService(commandRunner: { args in
            guard args[2] == "zai" else {
                return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data())
            }
            let (count, reset, gate) = state.next()
            if let gate, gate.wait(timeout: .now() + 3) == .timedOut { throw TestFailure.gateTimedOut }
            let at = ISO8601DateFormatter().string(from: reset)
            let json = #"[{"provider":"zai","usage":{"primary":{"usedPercent":\#(count == 1 ? 100 : 0),"windowMinutes":300,"resetsAt":"\#(at)"}}}]"#
            return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        }, retryDelay: 0), snapshotURLs: [])
        store.resetClock = { timer.now }
        store.resetScheduler = { timer.schedule($0, $1) }
        return store
    }

    private func settle(_ store: MultiUsageStore) async throws {
        for _ in 0..<200 {
            if !store.isRefreshing { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Fetch did not settle")
    }

    func testNewSnapshotReplacesDeadlineAndRepeatedPlanningLeavesOneTimer() async throws {
        let timer = ManualTimer(now: t0)
        let state = ResponseState(reset: t0.addingTimeInterval(60))
        let store = makeStore(state, timer)
        store.start()
        defer { store.stop() }
        try await settle(store)
        let obsolete = try XCTUnwrap(timer.latest)
        state.setReset(t0.addingTimeInterval(120))
        store.refresh(only: [.zai])
        try await settle(store)
        for _ in 0..<5 { store.scheduleResetRefresh() }
        XCTAssertEqual(timer.activeCount, 1)
        XCTAssertEqual(timer.deadline, t0.addingTimeInterval(125))
        timer.now = t0.addingTimeInterval(125)
        obsolete.fire() // cancellation can race an already enqueued callback
        XCTAssertFalse(store.isRefreshing)
        XCTAssertEqual(state.count, 2)
        timer.advance(to: t0.addingTimeInterval(125))
        try await settle(store)
        XCTAssertEqual(state.count, 3)
        XCTAssertEqual(timer.deadline, t0.addingTimeInterval(156))
    }

    func testDueTimerWaitsForInFlightFetchWithoutConsumingReset() async throws {
        let timer = ManualTimer(now: t0)
        let state = ResponseState(reset: t0.addingTimeInterval(60))
        let store = makeStore(state, timer)
        store.start()
        defer { store.stop() }
        try await settle(store)
        let gate = DispatchSemaphore(value: 0)
        state.blockNext(gate)
        defer { gate.signal() }
        store.refresh(only: [.zai])
        timer.advance(to: t0.addingTimeInterval(80))
        XCTAssertTrue(store.isRefreshing)
        gate.signal()
        try await settle(store)
        XCTAssertEqual(state.count, 2, "Reset callback must not overlap the running fetch")
        XCTAssertEqual(timer.deadline, timer.now, "Due reset is re-planned after completion")
        timer.advance(to: timer.now)
        try await settle(store)
        XCTAssertEqual(state.count, 3)
        XCTAssertEqual(timer.deadline, t0.addingTimeInterval(111))
    }

    func testInitialFetchSpanningResetSchedulesCatchUpCheck() async throws {
        let timer = ManualTimer(now: t0)
        let state = ResponseState(reset: t0.addingTimeInterval(60))
        let gate = DispatchSemaphore(value: 0)
        state.blockNext(gate)
        defer { gate.signal() }
        let store = makeStore(state, timer)
        store.start()
        defer { store.stop() }
        timer.advance(to: t0.addingTimeInterval(80))
        gate.signal()
        try await settle(store)
        XCTAssertEqual(state.count, 1)
        XCTAssertEqual(timer.deadline, timer.now)
        timer.advance(to: timer.now)
        try await settle(store)
        XCTAssertEqual(state.count, 2)
        XCTAssertEqual(store.snapshot.sections.first { $0.provider == .zai }?.windows.first?.leftPercent, 100)
        XCTAssertEqual(timer.deadline, t0.addingTimeInterval(111))
        timer.advance(to: t0.addingTimeInterval(111))
        try await settle(store)
        XCTAssertEqual(timer.deadline, t0.addingTimeInterval(202))
        timer.advance(to: t0.addingTimeInterval(202))
        try await settle(store)
        XCTAssertEqual(state.count, 4)
        XCTAssertEqual(timer.activeCount, 0)
    }

    func testLateClaudeNotificationSchedulesResetBeforeNextBatch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PanelPreferences(defaults: defaults)
        preferences.setProviderVisible(true, for: .claude)
        ClaudeCLIAccountSettings.save([ClaudeCLIAccount(label: "A", configDir: nil)], defaults: defaults)
        let timer = ManualTimer(now: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.up)))
        let announced = timer.now.addingTimeInterval(20)
        let stamp = ISO8601DateFormatter().string(from: announced)
        let gate = AsyncStream<Void>.makeStream()
        let cli = ClaudeCLIUsage(runner: { _, _ in
            for await _ in gate.stream { break }
            let json = #"[{"provider":"claude","usage":{"primary":{"usedPercent":15,"windowMinutes":300,"resetsAt":"\#(stamp)"}}}]"#
            return .init(terminationStatus: 0, stdout: Data(json.utf8), stderr: Data())
        })
        let service = MultiUsageService(commandRunner: { _ in
            .init(terminationStatus: 0, stdout: Data("[]".utf8), stderr: Data())
        }, claudeCLI: cli, retryDelay: 0)
        let store = MultiUsageStore(service: service, snapshotURLs: [], preferences: preferences)
        store.resetClock = { timer.now }
        store.resetScheduler = { timer.schedule($0, $1) }
        store.start()
        defer { gate.continuation.finish(); store.stop() }
        try await settle(store)
        XCTAssertNil(timer.deadline)
        gate.continuation.yield(())
        for _ in 0..<200 where timer.deadline == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.rawSnapshot?.sections.first { $0.provider == .claude }?.windows.first?.resetAt, announced)
        XCTAssertEqual(timer.deadline, announced.addingTimeInterval(5))
    }

    func testStopCancelsTimerAndRejectsAlreadyEnqueuedCallback() async throws {
        let timer = ManualTimer(now: t0)
        let state = ResponseState(reset: t0.addingTimeInterval(60))
        let store = makeStore(state, timer)
        store.start()
        try await settle(store)
        let callback = try XCTUnwrap(timer.latest)
        store.stop()
        XCTAssertEqual(timer.activeCount, 0)
        timer.advance(to: t0.addingTimeInterval(80))
        callback.fire()
        await Task.yield()
        XCTAssertEqual(state.count, 1)
        XCTAssertFalse(store.isRefreshing)
    }
}

@MainActor
private final class ManualTimer {
    final class Entry {
        let deadline: Date
        let fire: @MainActor () -> Void
        var cancelled = false
        init(deadline: Date, fire: @escaping @MainActor () -> Void) { self.deadline = deadline; self.fire = fire }
    }
    var now: Date
    var entries: [Entry] = []
    var latest: Entry? { entries.last }
    var activeCount: Int { entries.filter { !$0.cancelled }.count }
    var deadline: Date? { entries.filter { !$0.cancelled }.map(\.deadline).min() }
    init(now: Date) { self.now = now }
    func schedule(_ delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void {
        let entry = Entry(deadline: now.addingTimeInterval(delay), fire: fire)
        entries.append(entry)
        return { entry.cancelled = true }
    }
    func advance(to date: Date) {
        now = date
        for entry in entries.filter({ !$0.cancelled && $0.deadline <= date }) {
            entry.cancelled = true
            entry.fire()
        }
    }
}

private final class ResponseState: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var reset: Date
    private var gate: DispatchSemaphore?
    init(reset: Date) { self.reset = reset }
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    func setReset(_ value: Date) { lock.lock(); defer { lock.unlock() }; reset = value }
    func blockNext(_ value: DispatchSemaphore) { lock.lock(); defer { lock.unlock() }; gate = value }
    func next() -> (Int, Date, DispatchSemaphore?) {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        let result = (calls, reset, gate)
        gate = nil
        return result
    }
}
