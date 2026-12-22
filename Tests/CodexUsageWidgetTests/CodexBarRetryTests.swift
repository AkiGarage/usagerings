import XCTest
import os
@testable import CodexUsageWidget

final class CodexBarRetryTests: XCTestCase {
    private static let grokOnly = Set(ProviderID.allCases.filter { $0 != .grok })

    private func run(_ result: CodexUsageService.CommandResult, jitter: Double = 0,
                     provider: ProviderID = .grok) async -> (calls: [[String]], waits: [TimeInterval]) {
        let calls = OSAllocatedUnfairLock<[[String]]>(initialState: [])
        let waits = OSAllocatedUnfairLock<[TimeInterval]>(initialState: [])
        let service = MultiUsageService(commandRunner: { arguments in
            calls.withLock { $0.append(arguments) }
            return result
        }, sleep: { seconds in waits.withLock { $0.append(seconds) } }, jitter: { jitter })
        _ = await service.fetchAll(disabled: Set(ProviderID.allCases.filter { $0 != provider }))
        return (calls.withLock { $0 }, waits.withLock { $0 })
    }

    private static func failure(_ text: String, timedOut: Bool = false) -> CodexUsageService.CommandResult {
        .init(terminationStatus: 1, stdout: Data(), stderr: Data(text.utf8), timedOut: timedOut)
    }

    func testTransientFailuresRetryTwiceWithGrowingJitteredWaits() async {
        let plain = await run(Self.failure("temporary"))
        XCTAssertEqual(plain.calls.count, 3)
        XCTAssertEqual(plain.waits, [2, 5])
        let timedOut = await run(Self.failure("", timedOut: true), jitter: 0.2)
        XCTAssertEqual(timedOut.calls.count, 3)
        XCTAssertEqual(timedOut.waits, [2.4, 6])
        let low = await run(Self.failure("temporary"), jitter: -0.2)
        XCTAssertEqual(low.waits, [1.6, 4])
    }

    func testFailuresThatCannotChangeAreNotRetried() async {
        for text in ["Not logged in", "API key not configured.", "Missing API key", "No available fetch strategy for grok."] {
            let outcome = await run(Self.failure(text))
            XCTAssertEqual(outcome.calls.count, 1, text)
            XCTAssertEqual(outcome.waits, [], text)
        }
    }

    func testNoTokenAccountsGoesStraightToThePlainCommand() async {
        let message = #"[{"provider":"zai","error":{"message":"No token accounts configured for zai."}}]"#
        let outcome = await run(.init(terminationStatus: 1, stdout: Data(message.utf8), stderr: Data()), provider: .zai)
        XCTAssertEqual(outcome.calls.map { $0.contains("--all-accounts") }, [true, false])
        XCTAssertEqual(outcome.waits, [])
    }

    func testCancellationLeavesTheWaitImmediately() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let service = MultiUsageService(commandRunner: { _ in
            calls.withLock { $0 += 1 }
            return Self.failure("temporary")
        }, retryDelay: 30)
        let start = Date()
        let task = Task { await service.fetchAll(disabled: Self.grokOnly) }
        while calls.withLock({ $0 }) == 0 { await Task.yield() }
        task.cancel()
        _ = await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testCodexBarTimeoutIsThirtySeconds() {
        XCTAssertEqual(MultiUsageService.codexBarTimeout, 30)
    }
}

/// The kill must reach the helpers a child starts (codexbar starts claude and agy).
final class SubprocessTreeKillTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tree-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        for pid in recorded() where pid > 1 { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: folder)
    }

    private func recorded() -> [pid_t] {
        let text = (try? String(contentsOf: folder.appendingPathComponent("pid"), encoding: .utf8)) ?? ""
        return text.split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
    }

    private func assertGone(_ file: StaticString = #filePath, line: UInt = #line) {
        let pids = recorded()
        XCTAssertFalse(pids.isEmpty, "the helper never started", file: file, line: line)
        for pid in pids {
            var alive = true
            for _ in 0..<100 where alive {
                alive = kill(pid, 0) == 0
                if alive { usleep(20_000) }
            }
            XCTAssertFalse(alive, "helper \(pid) survived", file: file, line: line)
        }
    }

    private func shell(_ script: String, timeout: TimeInterval) async throws -> CodexUsageService.CommandResult {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sh"), timeout: timeout, killGrace: 0.3,
                                      environment: ["PIDS": folder.appendingPathComponent("pid").path])
        return try await runner.run(["-c", script])
    }

    private func assertTimeoutKills(_ script: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let start = Date()
        let result = try await shell(script, timeout: 1)
        XCTAssertTrue(result.timedOut, file: file, line: line)
        XCTAssertLessThan(Date().timeIntervalSince(start), 6, file: file, line: line)
        assertGone(file, line: line)
    }

    func testTimeoutKillsGrandchildren() async throws {
        try await assertTimeoutKills("/bin/sleep 20 & echo $! > $PIDS; wait")
    }

    func testTimeoutKillsGrandchildThatIgnoresSIGTERM() async throws {
        try await assertTimeoutKills("/bin/sh -c 'trap \"\" TERM; echo $$ > $PIDS; exec /bin/sleep 20' & wait")
    }

    func testTimeoutKillsGrandchildInItsOwnProcessGroup() async throws {
        try await assertTimeoutKills("/usr/bin/perl -e 'setpgrp(0,0); exec \"/bin/sleep\", 20' & echo $! > $PIDS; wait")
    }

    // The child dies of SIGTERM at once, so only the delayed, member-by-member SIGKILL can reach these.
    func testHelperIgnoringSIGTERMIsKilledAfterTheChildHasGone() async throws {
        try await assertTimeoutKills(
            "/bin/sh -c 'trap \"\" TERM; echo $$ > $PIDS; exec /bin/sleep 20' >/dev/null 2>&1 & wait")
    }

    func testEscapedHelperIgnoringSIGTERMIsKilledAfterTheChildHasGone() async throws {
        try await assertTimeoutKills("/usr/bin/perl -e 'setpgrp(0,0); $SIG{TERM}=\"IGNORE\"; exec \"/bin/sleep\", 20' "
            + ">/dev/null 2>&1 & echo $! > $PIDS; wait")
    }

    func testHelperThatOutlivesTheChildAndHoldsItsPipesIsKilledAndTheResultKept() async throws {
        let start = Date()
        let result = try await shell("echo done; /bin/sleep 20 & echo $! > $PIDS", timeout: 10)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "done\n")
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        assertGone()
    }

    func testCancellationKillsGrandchildren() async throws {
        let task = Task { try await shell("/bin/sleep 20 & echo $! > $PIDS; wait", timeout: 30) }
        while recorded().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let start = Date()
        task.cancel()
        _ = try await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        assertGone()
    }
}
