import Darwin
import Foundation
import os

/// Runs a subprocess with both pipes drained concurrently with the exit
/// wait, and a SIGTERM-then-SIGKILL timeout.
///
/// Drains start before `waitUntilExit` because a child that fills the pipe
/// buffer blocks on write and would never exit for us to wait on.
///
/// Foundation starts each child as the leader of its own process group, so a
/// timeout or cancellation reaches the helpers the child started. Helpers that
/// made a group of their own are found by walking the child's descendants.
/// `ProcessTree` decides what may be signalled: never a pid or group that is not
/// verifiably ours at that moment. Nothing is ever looked up by name.
struct SubprocessRunner: Sendable {
    let executableURL: URL
    var timeout: TimeInterval = 20
    var killGrace: TimeInterval = 2
    /// Extra variables merged over the inherited environment (nil = inherit as is; blank value = unset).
    var environment: [String: String]? = nil

    var standardInput: Data?

    /// Checked right before the child is spawned; false means do not spawn and fail like a launch failure.
    var shouldLaunch: (@Sendable () -> Bool)?

    /// Drains block their thread until EOF and the timeout item must fire
    /// while a drain holds another thread, so the queue is concurrent.
    fileprivate static let queue = DispatchQueue(
        label: "local.codex.CodexUsageWidget.subprocess",
        attributes: .concurrent
    )

    func runSync(_ arguments: [String]) throws -> CodexUsageService.CommandResult {
        try perform(arguments, termination: TerminationState(killGrace: killGrace))
    }

    func run(_ arguments: [String]) async throws -> CodexUsageService.CommandResult {
        let termination = TerminationState(killGrace: killGrace)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.queue.async {
                    continuation.resume(with: Result {
                        try self.perform(arguments, termination: termination)
                    })
                }
            }
        } onCancel: {
            termination.escalate(markTimedOut: false)
        }
    }

    private func perform(
        _ arguments: [String],
        termination: TerminationState
    ) throws -> CodexUsageService.CommandResult {
        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            throw CodexUsageError.cliNotFound(executableURL.path)
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        if let environment {
            var merged = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
            for (key, value) in environment where value.isEmpty { merged[key] = nil }  // blank override = unset
            process.environment = merged
        }
        let input = standardInput.map { _ in Pipe() }
        if let input {
            // The child may reject its arguments or time out before reading stdin.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw CodexUsageError.commandFailed(-1, "failed to configure stdin")
            }
            process.standardInput = input
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        termination.attach(process)
        // A cancellation that already landed must not spawn a child that is killed at once.
        // It ends like a run cancelled right after launch: terminated by SIGTERM, no output.
        if termination.isRequested {
            return CodexUsageService.CommandResult(terminationStatus: SIGTERM, stdout: Data(), stderr: Data(),
                                                   timedOut: termination.timedOut)
        }
        if let shouldLaunch, !shouldLaunch() {
            throw CodexUsageError.commandFailed(-1, "failed to launch")
        }
        do {
            try process.run()
        } catch {
            throw CodexUsageError.commandFailed(-1, "failed to launch")
        }
        termination.launched()
        termination.terminateIfRequestedBeforeLaunch()

        let stdoutCell = OSAllocatedUnfairLock(initialState: Data())
        let stderrCell = OSAllocatedUnfairLock(initialState: Data())
        let drains = DispatchGroup()
        for (pipe, cell) in [(stdoutPipe, stdoutCell), (stderrPipe, stderrCell)] {
            drains.enter()
            Self.queue.async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                cell.withLock { $0 = data }
                drains.leave()
            }
        }

        if let input, let standardInput {
            drains.enter()
            Self.queue.async {
                defer { try? input.fileHandleForWriting.close(); drains.leave() }
                try? input.fileHandleForWriting.write(contentsOf: standardInput)
            }
        }

        let timeoutItem = DispatchWorkItem {
            termination.escalate(markTimedOut: true)
        }
        Self.queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

        process.waitUntilExit()
        termination.childExited()
        timeoutItem.cancel()
        // A helper that outlives the child keeps the pipes open; it must not hang the run.
        if drains.wait(timeout: .now() + killGrace) == .timedOut {
            termination.killLeftovers()
            _ = drains.wait(timeout: .now() + killGrace + 5)
        }

        return CodexUsageService.CommandResult(
            terminationStatus: process.terminationStatus,
            stdout: stdoutCell.withLock { $0 },
            stderr: stderrCell.withLock { $0 },
            timedOut: termination.timedOut
        )
    }
}

/// Escalation state shared between the timeout timer, the task-cancellation
/// handler, and the thread waiting on the child. The process reference is
/// written once, before the run goes concurrent; everything else is read and
/// written under the lock, signals included, so that what is known about the
/// child cannot change between checking it and signalling. A cancellation that
/// lands before the child exists is remembered in `requested` and flushed right
/// after launch, so it cannot leave the child running to the full timeout.
private final class TerminationState: @unchecked Sendable {
    private struct State {
        var process: Process?
        var tree: ProcessTree?
        var requested = false
        var delivered = false
        var timedOut = false
    }

    private let killGrace: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(killGrace: TimeInterval) {
        self.killGrace = killGrace
    }

    var timedOut: Bool {
        state.withLock { $0.timedOut }
    }

    var isRequested: Bool {
        state.withLock { $0.requested }
    }

    func attach(_ process: Process) {
        state.withLock { $0.process = process }
    }

    /// Called once, immediately after a successful `process.run()`.
    func launched() {
        state.withLock { Self.plant(&$0) }
    }

    /// Called as soon as `waitUntilExit()` returns: the child's pid is no longer ours.
    func childExited() {
        state.withLock { $0.tree?.childExited() }
    }

    /// First request wins and owns the `timedOut` attribution; a child already
    /// known to have exited did not time out. A request that lands before the
    /// child exists (or while `run()` is still spawning it) only marks
    /// `requested`; the launch path flushes it right after `process.run()`.
    func escalate(markTimedOut: Bool) {
        let first = state.withLock { current -> Bool in
            guard !current.requested else { return false }
            current.requested = true
            current.timedOut = current.timedOut || (markTimedOut && current.tree?.exitObserved == nil)
            return true
        }
        if first { deliver() }
    }

    /// Delivers a cancellation that arrived before the child was launched.
    func terminateIfRequestedBeforeLaunch() {
        if isRequested { deliver() }
    }

    /// The child has exited but something it started still holds its pipes.
    func killLeftovers() {
        state.withLock { _ = $0.tree?.signal(SIGKILL) }
    }

    /// SIGTERM first, SIGKILL after the grace. Claims the single delivery, so a
    /// flush after launch and an escalate that raced it cannot both signal.
    private func deliver() {
        let claimed = state.withLock { current -> Bool in
            guard !current.delivered else { return false }
            Self.plant(&current)
            guard current.tree != nil else { return false }
            current.delivered = true
            current.tree?.signal(SIGTERM)
            return true
        }
        guard claimed else { return }
        // Not cancelled when the run returns: a helper that ignores SIGTERM and holds no pipe
        // still has to die. Every target is verified again when the grace ends.
        SubprocessRunner.queue.asyncAfter(deadline: .now() + killGrace) {
            self.killLeftovers()
        }
    }

    private static func plant(_ current: inout State) {
        guard let process = current.process, process.processIdentifier > 1 else { return }
        if current.tree == nil { current.tree = ProcessTree(root: process.processIdentifier) }
        if process.isRunning { current.tree?.adopt() }
    }
}
