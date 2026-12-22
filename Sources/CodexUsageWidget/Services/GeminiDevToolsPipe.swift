import Foundation
import Darwin

/// One serial caller owns both ends and the response sequence. No listening socket.
final class GeminiDevToolsPipe {
    typealias Object = [String: Any]
    struct ProtocolError: Error {}
    struct Frames {
        var buffer = Data()
        static func encode(_ object: Object) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(0)
            return data
        }

        mutating func next() throws -> Object? {
            guard let end = buffer.firstIndex(of: 0) else { return nil }
            let data = buffer.prefix(upTo: end)
            buffer.removeSubrange(...end)
            guard let object = try JSONSerialization.jsonObject(with: data) as? Object else { throw GeminiReadError.failed }
            return object
        }
    }

    let pid: pid_t
    private let input = Pipe()
    private let output = Pipe()
    private var frames = Frames()
    private var sequence = 0
    private var session: String?
    private var stopped = false

    init(executable: String, arguments: [String]) throws {
        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw GeminiReadError.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attr) == 0 else { throw GeminiReadError.failed }
        defer { posix_spawnattr_destroy(&attr) }
        // Move sources above 4 so dup2 cannot overwrite the other source or preserve CLOEXEC.
        let reader = fcntl(input.fileHandleForReading.fileDescriptor, F_DUPFD_CLOEXEC, 10)
        let writer = fcntl(output.fileHandleForWriting.fileDescriptor, F_DUPFD_CLOEXEC, 10)
        defer { if reader >= 0 { close(reader) }; if writer >= 0 { close(writer) } }
        guard reader >= 0, writer >= 0,
              posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawn_file_actions_adddup2(&actions, reader, 3) == 0,
              posix_spawn_file_actions_adddup2(&actions, writer, 4) == 0,
              fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw GeminiReadError.failed }
        for fd: Int32 in 0...2 {
            guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0) == 0 else { throw GeminiReadError.failed }
        }
        for fd in [input.fileHandleForWriting.fileDescriptor, output.fileHandleForReading.fileDescriptor] {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw GeminiReadError.failed }
        }
        var argv = ([executable] + arguments).map { strdup($0) } + [nil]
        defer { for arg in argv { free(arg) } }
        var child: pid_t = 0
        guard posix_spawn(&child, executable, &actions, &attr, &argv, environ) == 0 else {
            throw GeminiReadError.failed
        }
        pid = child
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
    }

    deinit { stop() }

    func stop() {
        guard !stopped else { return }
        stopped = true
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        // Closed pipes let Chrome exit by itself; then SIGTERM, then SIGKILL. About 2 s at most.
        // An unreaped direct child cannot have its PID reused.
        if reaped(within: 1) { return }
        kill(pid, SIGTERM)
        if reaped(within: 0.5) { return }
        kill(pid, SIGKILL)
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
    }

    /// Timed by the clock: on a utility queue each sleep can run several times longer than asked.
    private func reaped(within seconds: TimeInterval) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            let result = waitpid(pid, nil, WNOHANG)
            if result == pid || (result < 0 && errno == ECHILD) { return true }
            usleep(25_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    private func wait(_ fd: Int32, _ events: Int32, until deadline: TimeInterval, alive: () -> Bool) throws {
        var item = pollfd(fd: fd, events: Int16(events), revents: 0)
        while alive(), ProcessInfo.processInfo.systemUptime < deadline {
            let result = poll(&item, 1, 100)
            if result > 0 {
                guard item.revents & item.events != 0 else { throw GeminiReadError.failed }
                return
            }
            if result < 0 && errno != EINTR { throw GeminiReadError.failed }
        }
        throw GeminiReadError.timedOut
    }

    func readUsage(until deadline: TimeInterval, alive: () -> Bool) throws -> String {
        func call(_ method: String, _ params: Object) throws -> Object {
            sequence += 1
            var request: Object = ["id": sequence, "method": method, "params": params]
            if let session { request["sessionId"] = session }
            let data = try Frames.encode(request)
            let tx = input.fileHandleForWriting.fileDescriptor
            let rx = output.fileHandleForReading.fileDescriptor
            try data.withUnsafeBytes { bytes in
                var sent = 0
                while sent < bytes.count {
                    try wait(tx, POLLOUT, until: deadline, alive: alive)
                    let n = Darwin.write(tx, bytes.baseAddress! + sent, bytes.count - sent)
                    guard n > 0 else { throw GeminiReadError.failed }
                    sent += n
                }
            }
            var bytes = [UInt8](repeating: 0, count: 65536)
            while true {
                if let response = try frames.next() {
                    guard response["id"] as? Int == sequence else { continue }
                    if response["error"] != nil { throw ProtocolError() }
                    guard let result = response["result"] as? Object else { throw GeminiReadError.failed }
                    return result
                }
                try wait(rx, POLLIN, until: deadline, alive: alive)
                let count = Darwin.read(rx, &bytes, bytes.count)
                guard count > 0, frames.buffer.count + count <= 8_388_608 else { throw GeminiReadError.failed }
                frames.buffer.append(contentsOf: bytes.prefix(count))
            }
        }

        if session == nil {
            guard let id = try call("Target.createTarget", ["url": "about:blank"])["targetId"] as? String,
                  let attached = try call("Target.attachToTarget", ["targetId": id, "flatten": true])["sessionId"] as? String
            else { throw GeminiReadError.failed }
            session = attached
        }
        // Clear the previous document before polling so a slow navigation cannot replay old quota.
        for url in ["about:blank", GeminiHeadlessSession.usageURL] {
            let navigation = try call("Page.navigate", ["url": url])
            guard navigation["errorText"] == nil else { throw GeminiReadError.failed }
        }
        var authSince: TimeInterval?
        var partial: (text: String, since: TimeInterval)?
        while alive(), ProcessInfo.processInfo.systemUptime < deadline {
            let reply: Object
            do {
                reply = try call("Runtime.evaluate", ["expression": GeminiHeadlessSession.script, "returnByValue": true])
            } catch is ProtocolError {
                // A redirect can destroy the execution context between polls.
                authSince = nil
                usleep(250_000)
                continue
            }
            let json = (reply["result"] as? Object)?["value"] as? String
            switch json.flatMap(GeminiHeadlessSession.classify) {
            case .success(let text):
                if GeminiHeadlessSession.hasBothWindows(text) { return text }
                // The weekly row can render after the 5h row: give it a moment before settling.
                let now = ProcessInfo.processInfo.systemUptime
                if partial == nil { partial = (text, now) }
                if let partial, now - partial.since >= 3 { return text }
            case .failure(.authenticationRequired):
                let now = ProcessInfo.processInfo.systemUptime
                if let since = authSince, now - since >= 2 { throw GeminiReadError.authenticationRequired }
                if authSince == nil { authSince = now }
            case .failure(let error): throw error
            case nil: authSince = nil
            }
            usleep(250_000)
        }
        if let partial, alive() { return partial.text }
        throw GeminiReadError.timedOut
    }
}
