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
/// timeout or cancellation signals the group and reaches the helpers the child
/// started. Helpers that made a group of their own are found by walking the
/// child's descendants. Nothing is ever looked up by name.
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
        // A helper that outlives the child keeps the pipes open; it must not hang the run.
        if drains.wait(timeout: .now() + killGrace) == .timedOut {
            termination.killLeftovers()
            _ = drains.wait(timeout: .now() + killGrace + 5)
        }
        timeoutItem.cancel()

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
/// written once, before the run goes concurrent; `requested`, `delivered` and
/// `timedOut` are the only mutable fields. A cancellation that lands before
/// the child exists is remembered in `requested` and flushed right after
/// launch, so it cannot leave the child running to the full timeout.
private final class TerminationState: @unchecked Sendable {
    private struct State {
        var process: Process?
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

    /// First request wins and owns the `timedOut` attribution. A request that
    /// lands before the child exists (or while `run()` is still spawning it)
    /// only marks `requested` and skips the signal; the launch path flushes
    /// such a request right after `process.run()` returns.
    func escalate(markTimedOut: Bool) {
        let process: Process? = state.withLock { current -> Process? in
            guard !current.requested else { return nil }
            current.requested = true
            current.timedOut = current.timedOut || markTimedOut
            return current.process
        }
        guard let process, process.processIdentifier > 0 else { return }
        claimDeliveryAndDeliver(process)
    }

    /// Delivers a cancellation that arrived before the child was launched.
    /// Called once, immediately after a successful `process.run()`.
    func terminateIfRequestedBeforeLaunch() {
        let process: Process? = state.withLock { current -> Process? in
            guard current.requested, !current.delivered else { return nil }
            current.delivered = true
            return current.process
        }
        guard let process, process.processIdentifier > 0 else { return }
        deliver(process)
    }

    /// Claims the single SIGTERM delivery so a flush after launch and an
    /// escalate that raced it cannot both signal. Exactly one caller wins.
    private func claimDeliveryAndDeliver(_ process: Process) {
        let first = state.withLock { current -> Bool in
            guard !current.delivered else { return false }
            current.delivered = true
            return true
        }
        guard first else { return }
        deliver(process)
    }

    /// The child has exited but something in its group still holds its pipes.
    /// While a member lives the group id cannot be reused.
    func killLeftovers() {
        guard let pid = state.withLock({ $0.process?.processIdentifier }), pid > 1 else { return }
        kill(-pid, SIGKILL)
    }

    /// SIGTERM first, SIGKILL after the grace, to the whole tree. The escaped
    /// helpers are listed before the first signal, while the tree is intact.
    private func deliver(_ process: Process) {
        let pid = process.processIdentifier
        guard pid > 1 else { return }
        let descendants = process.isRunning ? Self.descendants(of: pid) : []
        Self.signal(process, descendants, SIGTERM)
        SubprocessRunner.queue.asyncAfter(deadline: .now() + killGrace) {
            Self.signal(process, descendants, SIGKILL)
        }
    }

    private struct Descendant: Sendable {
        let pid: pid_t
        let group: pid_t
    }

    private static func signal(_ process: Process, _ descendants: [Descendant], _ number: Int32) {
        let pid = process.processIdentifier
        kill(-pid, number)
        if process.isRunning { kill(pid, number) }
        for descendant in descendants where getpgid(descendant.pid) == descendant.group {
            kill(descendant.pid, number)
        }
    }

    private static func descendants(of root: pid_t) -> [Descendant] {
        var found: [Descendant] = []
        var seen: Set<pid_t> = [root]
        var pending = [root]
        while let parent = pending.popLast() {
            var children = [pid_t](repeating: 0, count: 256)
            let count = proc_listchildpids(parent, &children, Int32(children.count * MemoryLayout<pid_t>.stride))
            for child in children.prefix(max(0, Int(count))) where child > 1 && seen.insert(child).inserted {
                found.append(Descendant(pid: child, group: getpgid(child)))
                pending.append(child)
            }
        }
        return found
    }
}
