import AppKit

/// The fallback behind Aside: one headless Chrome per read on a profile only UsageRings uses.
final class GeminiHeadlessSession: GeminiFallbackSession, @unchecked Sendable {
    enum SignInState: String { case pending, confirmed }

    static let bundleID = "com.google.Chrome"
    static let usageURL = "https://gemini.google.com/usage"
    static let profile = URL.applicationSupportDirectory.appending(path: "UsageRings/GeminiSession", directoryHint: .isDirectory)

    static func arguments(_ profile: URL, signIn: Bool) -> [String] {
        let directory = "--user-data-dir=" + profile.path
        if signIn {
            return [directory, "--no-first-run", "https://accounts.google.com/ServiceLogin?continue=" + usageURL]
        }
        return ["--headless=new", directory, "--remote-debugging-pipe", "--no-first-run",
                "--no-default-browser-check", "--disable-extensions", "--mute-audio", "about:blank"]
    }

    static func owns(_ command: String, executable: String, profile: URL) -> Bool {
        command == ([executable] + arguments(profile, signIn: false)).joined(separator: " ")
    }

    static let script = "JSON.stringify((" + GeminiAsideReader.pageFunction + ")())"

    /// nil means the page is still loading: poll again.
    static func classify(_ json: String) -> Result<String, GeminiReadError>? {
        guard let page = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              page["u"] is String, let result = GeminiAsideReader.usageText(fromJSON: json) else { return nil }
        guard case .success(let text) = result else { return result }
        switch GeminiAppUsageParser.parse(text) {
        case .reading: return .success(text)
        case .pageError: return .failure(.failed)
        case .blocked: return .failure(.authenticationRequired)
        case .unknown: return nil
        }
    }

    static func hasBothWindows(_ text: String) -> Bool {
        guard case .reading(let reading) = GeminiAppUsageParser.parse(text) else { return false }
        return reading.fiveHourUsed != nil && reading.weeklyUsed != nil
    }

    /// One closed sign-in window allows a verification read; only quota confirms it.
    static func state(after result: Result<String, GeminiReadError>, from state: SignInState) -> SignInState? {
        switch result {
        case .success: .confirmed
        case .failure(.authenticationRequired): state == .confirmed ? state : nil
        case .failure: state
        }
    }

    private let directory: URL
    private let executable: @Sendable () -> String?
    private var pidFile: URL { directory.appendingPathComponent("headless.pid") }
    private var stateFile: URL { directory.appendingPathComponent("usagerings-signin") }
    private let queue = DispatchQueue(label: "UsageRings.GeminiSession", qos: .utility)
    private let lock = NSLock()
    private var generation = 0
    private var stops = 0
    private var signingIn = false
    // Only accessed on queue.
    private var signInProcess: Process?

    static func installedChrome() -> String? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .flatMap { Bundle(url: $0)?.executableURL?.path }
    }

    init(profile: URL = GeminiHeadlessSession.profile,
         executable: @escaping @Sendable () -> String? = { GeminiHeadlessSession.installedChrome() }) {
        directory = profile
        self.executable = executable
    }

    var signInState: SignInState? {
        (try? String(contentsOf: stateFile, encoding: .utf8)).flatMap(SignInState.init)
    }

    private func save(_ state: SignInState?) {
        if let state {
            try? state.rawValue.write(to: stateFile, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: stateFile)
        }
    }

    private var isSigningIn: Bool { lock.withLock { signingIn } }
    var isAvailable: Bool { !isSigningIn && signInState != nil && executable() != nil }
    var needsSignIn: Bool { !isSigningIn && signInState == nil && executable() != nil }

    private func prepare() throws -> String {
        guard let path = executable() else { throw GeminiReadError.failed }
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: attributes)
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw GeminiReadError.failed
        }
        try fm.setAttributes(attributes, ofItemAtPath: directory.path)
        if let saved = try? String(contentsOf: pidFile, encoding: .utf8), let pid = pid_t(saved), pid > 1,
           let command = Self.command(pid), Self.owns(command, executable: path, profile: directory) {
            kill(pid, SIGTERM)
            for _ in 0..<40 where kill(pid, 0) == 0 { usleep(25_000) }
            if Self.command(pid) == command { kill(pid, SIGKILL) }
        }
        // Chrome may still own the profile after an app restart. Never send a URL to that instance.
        if let target = try? fm.destinationOfSymbolicLink(atPath: directory.appendingPathComponent("SingletonLock").path),
           let last = target.split(separator: "-").last, let pid = pid_t(last), pid > 1, kill(pid, 0) == 0 {
            throw GeminiReadError.failed
        }
        return path
    }

    private static func command(_ pid: pid_t) -> String? {
        let ps = Process(), output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ww", "-p", String(pid), "-o", "command="]
        ps.standardOutput = output
        do { try ps.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func read() async -> Result<String, GeminiReadError> {
        let token = lock.withLock { generation }
        let deadline = ProcessInfo.processInfo.systemUptime + 25
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    continuation.resume(returning: readOnQueue(token: token, deadline: deadline))
                }
            }
        } onCancel: {
            lock.withLock { generation += 1 }
        }
    }

    private func readOnQueue(token: Int, deadline: TimeInterval) -> Result<String, GeminiReadError> {
        func alive() -> Bool { lock.withLock { generation == token } }
        guard alive(), !isSigningIn, let state = signInState else { return .failure(.failed) }
        let result: Result<String, GeminiReadError>
        do {
            let path = try prepare()
            let browser = try GeminiDevToolsPipe(executable: path, arguments: Self.arguments(directory, signIn: false))
            defer {
                browser.stop()
                try? FileManager.default.removeItem(at: pidFile)
            }
            try String(browser.pid).write(to: pidFile, atomically: true, encoding: .utf8)
            result = .success(try browser.readUsage(until: deadline, alive: alive))
        } catch {
            result = .failure(error as? GeminiReadError ?? .failed)
        }
        if alive() { save(Self.state(after: result, from: state)) }
        return result
    }

    /// Returns once any read in flight has reaped its child and the sign-in window is gone.
    func stop() {
        lock.withLock {
            generation += 1
            stops += 1
        }
        queue.sync {
            guard let process = signInProcess, process.isRunning else { return }
            process.terminate()
            for _ in 0..<40 where process.isRunning { usleep(25_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// Opens a plain window with no debugging connection; true once the user has closed it.
    func signIn() async -> Bool {
        let token: Int? = lock.withLock {
            guard !signingIn else { return nil }
            signingIn = true
            generation += 1 // a read in flight would hold the profile
            return stops
        }
        guard let token else { return false }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                let process = Process()
                do {
                    process.executableURL = URL(fileURLWithPath: try prepare())
                    process.arguments = Self.arguments(directory, signIn: true)
                    process.standardError = FileHandle.nullDevice
                    process.standardOutput = FileHandle.nullDevice
                    try process.run()
                    signInProcess = process
                    watchSignIn(process, token: token, sawWindow: false, completion: continuation)
                } catch {
                    lock.withLock { signingIn = false }
                    continuation.resume(returning: false)
                }
            }
        }
    }

    // Closing the last window on macOS can leave Chrome running and the profile locked.
    private func watchSignIn(_ process: Process, token: Int, sawWindow: Bool,
                             completion: CheckedContinuation<Bool, Never>) {
        guard process.isRunning else {
            signInProcess = nil
            let closedByUser = lock.withLock {
                signingIn = false
                return stops == token
            }
            if closedByUser && signInState != .confirmed { save(.pending) }
            completion.resume(returning: closedByUser)
            return
        }
        var seen = sawWindow
        if let windows = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] {
            let open = windows.contains {
                $0[kCGWindowOwnerPID as String] as? pid_t == process.processIdentifier &&
                    $0[kCGWindowLayer as String] as? Int == 0
            }
            if sawWindow && !open { process.terminate() }
            seen = open
        }
        let observed = seen
        queue.asyncAfter(deadline: .now() + 0.5) { [self] in
            watchSignIn(process, token: token, sawWindow: observed, completion: completion)
        }
    }
}
