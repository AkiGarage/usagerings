import XCTest
@testable import CodexUsageWidget

final class SubprocessRunnerTests: XCTestCase {
    func testLargeStdoutCompletesWhileChildIsStreaming() throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/usr/bin/head"), timeout: 10)

        let result = try runner.runSync(["-c", "5242880", "/dev/zero"])

        XCTAssertEqual(result.stdout.count, 5_242_880)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertFalse(result.timedOut)
    }

    func testHangingChildTimesOutAndReturnsQuickly() throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sleep"), timeout: 1)
        let start = Date()

        let result = try runner.runSync(["30"])

        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        XCTAssertTrue(result.timedOut)
        XCTAssertNotEqual(result.terminationStatus, 0)
    }

    func testImmediateExitReturnsOutput() throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/echo"))

        let result = try runner.runSync(["synthetic-payload"])

        XCTAssertEqual(String(data: result.stdout, encoding: .utf8), "synthetic-payload\n")
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertFalse(result.timedOut)
    }

    func testConcurrentHangingRunsEachTimeOut() async throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sleep"), timeout: 1)
        let start = Date()

        let results = try await withThrowingTaskGroup(of: CodexUsageService.CommandResult.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    try await runner.run(["30"])
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
        XCTAssertEqual(results.count, 3)
        XCTAssertTrue(results.allSatisfy(\.timedOut))
    }

    func testCancelledTaskTerminatesTheChildPromptly() async throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sleep"), timeout: 20)
        let start = Date()
        let task = Task {
            try await runner.run(["30"])
        }

        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let result = try await task.value

        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        XCTAssertFalse(result.timedOut)
        XCTAssertNotEqual(result.terminationStatus, 0)
    }

    func testCancelBeforeLaunchTerminatesTheChildPromptly() async throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sleep"), timeout: 20)
        let start = Date()
        let task = Task {
            try await runner.run(["30"])
        }
        // Cancel before the queue thread launches the child: withTaskCancellationHandler
        // runs the handler immediately for an already-cancelled task, the request is
        // remembered, and the launch path must flush it right after run() instead of
        // losing it until the 20 s timeout. (If launch won the race, the mid-run cancel
        // path of testCancelledTaskTerminatesTheChildPromptly is exercised and the
        // same assertions still hold.)
        task.cancel()
        let result = try await task.value

        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        XCTAssertFalse(result.timedOut)
        XCTAssertNotEqual(result.terminationStatus, 0)
    }

    private func touchResult(shouldLaunch: (@Sendable () -> Bool)?, cancelled: Bool = false) async throws
        -> (marker: Bool, result: CodexUsageService.CommandResult?) {
        let marker = FileManager.default.temporaryDirectory.appending(path: "ur-runner-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        var runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/usr/bin/touch"), timeout: 10)
        runner.shouldLaunch = shouldLaunch
        let task = Task { () -> CodexUsageService.CommandResult? in
            if cancelled { while !Task.isCancelled { await Task.yield() } }
            return try await runner.run([marker.path])
        }
        if cancelled { task.cancel() }
        let result = try await task.value
        return (FileManager.default.fileExists(atPath: marker.path), result)
    }

    func testShouldLaunchFalseDoesNotSpawnAndFailsLikeLaunchFailure() async throws {
        let ok = try await touchResult(shouldLaunch: { true })
        XCTAssertTrue(ok.marker)
        do {
            _ = try await touchResult(shouldLaunch: { false })
            XCTFail("expected launch failure")
        } catch CodexUsageError.commandFailed(let status, _) {
            XCTAssertEqual(status, -1)
        }
        let denied = FileManager.default.temporaryDirectory.appending(path: "ur-runner-\(UUID().uuidString)")
        var runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/usr/bin/touch"))
        runner.shouldLaunch = { false }
        _ = try? await runner.run([denied.path])
        XCTAssertFalse(FileManager.default.fileExists(atPath: denied.path))
    }

    func testRunCancelledBeforeSpawnDoesNotSpawn() async throws {
        let outcome = try await touchResult(shouldLaunch: nil, cancelled: true)
        XCTAssertFalse(outcome.marker)
        XCTAssertNotEqual(outcome.result?.terminationStatus, 0)
        XCTAssertFalse(outcome.result?.timedOut ?? true)
    }
}
