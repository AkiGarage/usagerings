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

/// A signal that arrives late must find the same process, or send nothing.
final class ProcessTreeTests: XCTestCase {
    private func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        addTeardownBlock { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        return process
    }

    /// A shell that leaves a helper behind in its own process group and exits.
    private func orphanedHelper() throws -> (group: pid_t, helper: pid_t) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "/bin/sleep 30 >/dev/null 2>&1 & echo $!"]
        process.standardOutput = output
        try process.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let helper = try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        addTeardownBlock { kill(helper, SIGKILL) }
        return (process.processIdentifier, helper)
    }

    /// The same pid with another start time: what a reused pid looks like to a stale record.
    private func stale(_ pid: pid_t) throws -> ProcessIdentity {
        let real = try XCTUnwrap(ProcessIdentity.entry(pid)).identity
        return ProcessIdentity(pid: pid, started: .init(seconds: real.started.seconds - 1,
                                                        microseconds: real.started.microseconds), uid: real.uid)
    }

    func testNothingIsSentToAPidThatIsNoLongerTheSameProcess() throws {
        let other = try sleeper()
        let pid = other.processIdentifier
        let old = try stale(pid)

        XCTAssertFalse(old.signal(SIGKILL))
        for child in [old, nil] {
            for exit in [ProcessIdentity.Moment.now, nil] {
                var tree = ProcessTree(root: pid, child: child, exitObserved: exit)
                XCTAssertEqual(tree.signal(SIGKILL), [])
            }
        }
        usleep(100_000)
        XCTAssertTrue(other.isRunning)
    }

    func testAChildThatIsStillOursIsSignalled() throws {
        let child = try sleeper()
        var tree = ProcessTree(root: child.processIdentifier)
        tree.adopt()

        XCTAssertNotNil(tree.child)
        XCTAssertEqual(tree.signal(SIGKILL), [child.processIdentifier])
        child.waitUntilExit()
        XCTAssertEqual(tree.signal(SIGKILL), [])
    }

    func testLeftoversAreOnlyMembersStartedBeforeTheExitWasObserved() throws {
        let (group, helper) = try orphanedHelper()

        var early = ProcessTree(root: group, exitObserved: .init(seconds: 1, microseconds: 0))
        XCTAssertEqual(early.signal(SIGKILL), [])
        XCTAssertEqual(kill(helper, 0), 0)

        var tree = ProcessTree(root: group)
        tree.childExited()
        XCTAssertEqual(tree.signal(SIGKILL), [helper])
    }
}
