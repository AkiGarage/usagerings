import Darwin
import Foundation
import os

/// Runs a subprocess with both pipes drained concurrently with the exit
/// wait, and a SIGTERM-then-SIGKILL timeout.
///
/// Drains start before `waitUntilExit` because a child that fills the pipe
/// buffer blocks on write and would never exit for us to wait on. The pid
/// cannot be reused during an escalation: the child is always our direct
/// child and stays unreaped until `waitUntilExit` returns, so the kernel
/// keeps it in the process table and the late SIGKILL can only reach it,
/// never an unrelated process.
struct SubprocessRunner: Sendable {
    let executableURL: URL
    var timeout: TimeInterval = 20
    var killGrace: TimeInterval = 2
    /// Extra variables merged over the inherited environment (nil = inherit as is; blank value = unset).
    var environment: [String: String]? = nil

    /// The timeout must be able to fire while a worker is waiting for output.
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
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        termination.attach(process)
        do {
            try process.run()
        } catch {
            throw CodexUsageError.commandFailed(-1, "failed to launch")
        }
        termination.terminateIfRequestedBeforeLaunch()

        let pid = process.processIdentifier
        let ownsGroup = pid > 1 && getpgid(pid) == pid && getpgrp() != pid
        let timeoutItem = DispatchWorkItem {
            termination.escalate(markTimedOut: true)
        }
        Self.queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

        defer { timeoutItem.cancel() }

        // A grandchild can inherit either writer after the direct child has exited.
        // Poll both pipes on this worker, keeping the deadline active until both EOFs.
        let readers = [stdoutPipe.fileHandleForReading, stderrPipe.fileHandleForReading]
        var fds = readers.map { pollfd(fd: $0.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var output = [Data(), Data()]
        var bytes = [UInt8](repeating: 0, count: 65536)
        var failed = false
        while fds.contains(where: { $0.fd >= 0 }), !termination.requested {
            let ready = poll(&fds, 2, 50)
            if ready < 0 {
                if errno == EINTR { continue }
                failed = true
                break
            }
            for i in fds.indices where fds[i].revents != 0 {
                let n = Darwin.read(fds[i].fd, &bytes, bytes.count)
                if n > 0 {
                    output[i].append(bytes, count: n)
                } else if n == 0 {
                    fds[i].fd = -1
                } else if errno != EINTR && errno != EAGAIN {
                    failed = true
                    break
                }
            }
            if failed { break }
        }
        if failed { termination.escalate(markTimedOut: false) }
        process.waitUntilExit()
        if fds.contains(where: { $0.fd >= 0 }) {
            // Only signal a dedicated group we observed at launch, never a reused leader.
            if ownsGroup, getpgid(pid) == -1, errno == ESRCH { killpg(pid, SIGKILL) }
            if failed { throw CodexUsageError.commandFailed(-2, "output read failed") }
            if !termination.timedOut, process.terminationStatus == 0 { throw CancellationError() }
        }
        return CodexUsageService.CommandResult(
            terminationStatus: process.terminationStatus,
            stdout: output[0],
            stderr: output[1],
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

    var requested: Bool { state.withLock { $0.requested } }

    var timedOut: Bool {
        state.withLock { $0.timedOut }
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
        guard let process, process.isRunning else { return }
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
        guard let process, process.isRunning else { return }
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

    /// SIGTERM first, SIGKILL after the grace. The child is our direct child
    /// and stays unreaped until `waitUntilExit` returns, so both signals can
    /// only reach it, never a reused pid.
    private func deliver(_ process: Process) {
        process.terminate()
        SubprocessRunner.queue.asyncAfter(deadline: .now() + killGrace) {
            guard process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }
}
