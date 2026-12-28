import XCTest
@testable import CodexUsageWidget

final class SubprocessRunnerTests: XCTestCase {
    func testInheritedOutputDescriptorsCannotOutliveTimeout() throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sh"), timeout: 0.5)
        let start = Date()
        // A finite fallback also bounds this test on the broken implementation.
        let result = try runner.runSync(["-c", "printf partial; /bin/sleep 4 & echo $! >&2"])
        let elapsed = Date().timeIntervalSince(start)
        let pid = try XCTUnwrap(Int32(String(decoding: result.stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertLessThan(elapsed, 2)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.stdout, Data("partial".utf8))
        for _ in 0..<50 where kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(kill(pid, 0), -1, "The sleeping writer must be gone")
    }

    func testTwoMiBStandardErrorAndSuccessfulExit() throws {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sh"), timeout: 5)
        let result = try runner.runSync(["-c", "/usr/bin/head -c 2097152 /dev/zero >&2; printf ok"])
        XCTAssertEqual(result.stderr.count, 2_097_152)
        XCTAssertEqual(result.stdout, Data("ok".utf8))
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertFalse(result.timedOut)

        // The same payload must survive a deadline when only the other pipe stays open.
        let bounded = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sh"), timeout: 1)
        let inherited = try bounded.runSync(["-c", "/usr/bin/head -c 2097152 /dev/zero >&2; printf ok; /bin/sleep 3 2>/dev/null &"])
        XCTAssertTrue(inherited.timedOut)
        XCTAssertEqual(inherited.stderr, result.stderr)
        XCTAssertEqual(inherited.stdout, result.stdout)
    }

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
}
