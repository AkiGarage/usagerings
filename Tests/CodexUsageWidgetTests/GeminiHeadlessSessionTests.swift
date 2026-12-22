import XCTest
@testable import CodexUsageWidget

final class GeminiHeadlessSessionTests: XCTestCase {
    private func scratch() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ur-gemini-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testProfileAndArguments() {
        let profile = GeminiHeadlessSession.profile
        XCTAssertEqual(profile.path, NSHomeDirectory() + "/Library/Application Support/UsageRings/GeminiSession")
        let args = GeminiHeadlessSession.arguments(profile, signIn: false)
        XCTAssertEqual(args, ["--headless=new", "--user-data-dir=" + profile.path, "--remote-debugging-pipe",
                              "--no-first-run", "--no-default-browser-check", "--disable-extensions", "--mute-audio", "about:blank"])
        let exe = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        let cmd = ([exe] + args).joined(separator: " ")
        XCTAssertTrue(GeminiHeadlessSession.owns(cmd, executable: exe, profile: profile))
        XCTAssertFalse(GeminiHeadlessSession.owns(cmd + " --other", executable: exe, profile: profile))
        XCTAssertFalse(GeminiHeadlessSession.owns(cmd, executable: exe, profile: profile.appendingPathComponent("other")))
        let headed = GeminiHeadlessSession.arguments(profile, signIn: true)
        XCTAssertEqual(headed, ["--user-data-dir=" + profile.path, "--no-first-run",
                                "https://accounts.google.com/ServiceLogin?continue=https://gemini.google.com/usage"])
        XCTAssertFalse(headed.contains { $0.contains("debugging") || $0.contains("headless") })
    }

    func testFramingHandlesSplitAndCombinedMessages() throws {
        var frames = GeminiDevToolsPipe.Frames()
        let message = try GeminiDevToolsPipe.Frames.encode(["id": 7])
        XCTAssertEqual(message.last, 0)
        frames.buffer.append(message.dropLast())
        XCTAssertNil(try frames.next())
        frames.buffer.append(0)
        frames.buffer.append(try GeminiDevToolsPipe.Frames.encode(["id": 8]))
        XCTAssertEqual(try frames.next()?["id"] as? Int, 7)
        XCTAssertEqual(try frames.next()?["id"] as? Int, 8)
        XCTAssertNil(try frames.next())
    }

    func testClassifySharesTheAsideParser() {
        XCTAssertTrue(GeminiHeadlessSession.script.contains(GeminiAsideReader.pageFunction))
        XCTAssertTrue(GeminiAsideReader.script.contains(GeminiAsideReader.pageFunction))
        for waiting in ["{}", #"{"changed":true}"#, "garbage",
                        #"{"u":"https://gemini.google.com/u/1/usage","t":"Loading","usage":true}"#,
                        #"{"u":"https://gemini.google.com/app","login":false}"#] {
            XCTAssertNil(GeminiHeadlessSession.classify(waiting), waiting)
        }
        for signedOut in [#"{"u":"https://accounts.google.com"}"#,
                          #"{"u":"https://gemini.google.com/app","login":true}"#,
                          #"{"u":"https://gemini.google.com/usage","t":"Verify it's you","usage":true}"#] {
            XCTAssertEqual(GeminiHeadlessSession.classify(signedOut), .failure(.authenticationRequired), signedOut)
        }
        XCTAssertEqual(GeminiHeadlessSession.classify(
            #"{"u":"https://gemini.google.com/usage","t":"Something went wrong","usage":true}"#), .failure(.failed))
        let valid = #"{"u":"https://gemini.google.com/usage","login":true,"o":1800000000000,"t":"Sign in\nCurrent usage\n23% used\nWeekly limit\n61% used"}"#
        guard case .success(let text) = GeminiHeadlessSession.classify(valid),
              case .reading = GeminiAppUsageParser.parse(text) else { return XCTFail("Expected quota") }
        XCTAssertEqual(GeminiAppUsageParser.pageLoadedAt(text), Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(GeminiHeadlessSession.hasBothWindows(text))
        XCTAssertFalse(GeminiHeadlessSession.hasBothWindows("Current usage\n23% used"))
    }

    private func fakeBrowser(page: String, stubborn: Bool = false) throws -> String {
        let directory = scratch()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("fake-browser")
        let value = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        let script = """
        #!/usr/bin/env python3
        import json, os, signal, time
        if \(stubborn ? "True" : "False"):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        buffer = b""
        while True:
            chunk = os.read(3, 65536)
            if not chunk:
                break
            buffer += chunk
            while b"\\0" in buffer:
                raw, buffer = buffer.split(b"\\0", 1)
                request = json.loads(raw)
                result = {"targetId": "t", "sessionId": "s"}
                if request["method"] == "Runtime.evaluate":
                    result = {"result": {"value": \(value)}}
                os.write(4, json.dumps({"id": request["id"], "result": result}).encode() + b"\\0")
        if \(stubborn ? "True" : "False"):
            time.sleep(30)
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    private let quotaPage = #"{"u":"https://gemini.google.com/usage","t":"Current usage\n23% used\nWeekly limit\n61% used"}"#

    func testNothingLaunchesUntilASignInWindowWasClosed() async throws {
        let profile = scratch()
        let browser = try fakeBrowser(page: quotaPage)
        let session = GeminiHeadlessSession(profile: profile, executable: { browser })
        XCTAssertFalse(session.isAvailable)
        XCTAssertTrue(session.needsSignIn)
        let result = await session.read()
        XCTAssertEqual(result, .failure(.failed))
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        let missing = GeminiHeadlessSession(profile: profile, executable: { nil })
        XCTAssertFalse(missing.isAvailable)
        XCTAssertFalse(missing.needsSignIn)
        let opened = await missing.signIn()
        XCTAssertFalse(opened)
    }

    func testSignInThenReadConfirmsAndLeavesNoProcess() async throws {
        let profile = scratch()
        let browser = try fakeBrowser(page: quotaPage)
        let closing = GeminiHeadlessSession(profile: profile, executable: { "/usr/bin/true" })
        let closed = await closing.signIn()
        XCTAssertTrue(closed)
        XCTAssertEqual(closing.signInState, .pending)
        let attributes = try FileManager.default.attributesOfItem(atPath: profile.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o700)
        let session = GeminiHeadlessSession(profile: profile, executable: { browser })
        let result = await session.read()
        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(session.signInState, .confirmed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("headless.pid").path))
    }

    func testFailedVerificationDropsOnlyAnUnconfirmedSignIn() {
        typealias S = GeminiHeadlessSession
        XCTAssertNil(S.state(after: .failure(.authenticationRequired), from: .pending))
        XCTAssertEqual(S.state(after: .failure(.authenticationRequired), from: .confirmed), .confirmed)
        XCTAssertEqual(S.state(after: .failure(.timedOut), from: .pending), .pending)
        XCTAssertEqual(S.state(after: .success(""), from: .pending), .confirmed)
    }

    func testCancelAndStopReapTheChild() async throws {
        let profile = scratch()
        let browser = try fakeBrowser(page: "{}")
        let closing = GeminiHeadlessSession(profile: profile, executable: { "/usr/bin/true" })
        _ = await closing.signIn()
        let session = GeminiHeadlessSession(profile: profile, executable: { browser })
        for useStop in [false, true] {
            let started = Date()
            let task = Task { await session.read() }
            try await Task.sleep(for: .milliseconds(800))
            if useStop { session.stop() } else { task.cancel() }
            let result = await task.value
            XCTAssertNotNil(result)
            XCTAssertLessThan(Date().timeIntervalSince(started), 8)
            XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("headless.pid").path))
        }
    }

    private func lock(_ profile: URL, heldBy pid: pid_t) throws {
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: profile.appendingPathComponent("SingletonLock").path,
                                                   withDestinationPath: "some-host-\(pid)")
    }

    /// A shell waiting on its stdin, with whatever arguments the test wants `ps` to show.
    private func process(arguments: [String]) throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line"] + arguments
        process.standardInput = Pipe()
        try process.run()
        addTeardownBlock { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        return process.processIdentifier
    }

    func testStaleLockOfAnUnrelatedProcessDoesNotBlock() async throws {
        let profile = scratch()
        try lock(profile, heldBy: try process(arguments: ["unrelated", "--user-data-dir=" + profile.path, "--x"]))
        let session = GeminiHeadlessSession(profile: profile, executable: { "/usr/bin/true" })
        let closed = await session.signIn()
        XCTAssertTrue(closed, "a live pid that is not Chrome on this profile is a stale lock")
    }

    func testLockHeldByChromeOnThisProfileStillBlocks() async throws {
        let profile = scratch()
        // "/bin/sh" stands in for Chrome: the lock holder runs this executable with this profile.
        try lock(profile, heldBy: try process(arguments: ["--user-data-dir=" + profile.path, "--no-first-run"]))
        let shell = GeminiHeadlessSession(profile: profile, executable: { "/bin/sh" })
        let opened = await shell.signIn()
        XCTAssertFalse(opened)
    }

    func testOnlyThisChromeOnExactlyThisProfileHoldsTheLock() {
        let profile = URL(fileURLWithPath: "/tmp/Application Support/Session")
        let exe = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        for signIn in [false, true] {
            let command = ([exe] + GeminiHeadlessSession.arguments(profile, signIn: signIn)).joined(separator: " ")
            XCTAssertTrue(GeminiHeadlessSession.usesProfile(command, executable: exe, profile: profile))
        }
        let argument = "--user-data-dir=" + profile.path
        XCTAssertTrue(GeminiHeadlessSession.usesProfile("\(exe) \(argument)", executable: exe, profile: profile))
        for other in ["\(exe) \(argument) Copy --no-first-run", "\(exe) \(argument)/nested",
                      "/usr/bin/other \(argument) --no-first-run", "\(exe) --no-first-run", ""] {
            XCTAssertFalse(GeminiHeadlessSession.usesProfile(other, executable: exe, profile: profile), other)
        }
    }

    /// A read against a browser that ignores both the closed pipes and SIGTERM, so ending it takes a while.
    private func busySession() async throws -> (session: GeminiHeadlessSession, profile: URL,
                                                read: Task<Result<String, GeminiReadError>, Never>, child: pid_t) {
        let profile = scratch()
        let browser = try fakeBrowser(page: "{}", stubborn: true)
        let closing = GeminiHeadlessSession(profile: profile, executable: { "/usr/bin/true" })
        _ = await closing.signIn()
        let session = GeminiHeadlessSession(profile: profile, executable: { browser })
        let read = Task { await session.read() }
        let pidFile = profile.appendingPathComponent("headless.pid")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        let child = try XCTUnwrap(pid_t(try String(contentsOf: pidFile, encoding: .utf8)))
        return (session, profile, read, child)
    }

    func testStopReturnsAtOnceWhileTheQueueIsBusy() async throws {
        let (session, profile, read, child) = try await busySession()
        let started = Date()
        session.stop()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2)
        _ = await read.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        XCTAssertNotEqual(kill(child, 0), 0, "the browser was killed and reaped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("headless.pid").path))
    }

    func testStopAndWaitLeavesNoBrowserBehind() async throws {
        let (session, profile, read, child) = try await busySession()
        session.stopAndWait()
        XCTAssertNotEqual(kill(child, 0), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.appendingPathComponent("headless.pid").path))
        _ = await read.value
    }

    func testSignInRightAfterAStopOpensAFreshWindow() async throws {
        let profile = scratch()
        let folder = scratch()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent("opened")
        let window = folder.appendingPathComponent("window")
        // The first window stays open until it is stopped; the next one is closed by the "user" at once.
        try "#!/bin/sh\nif [ -e '\(marker.path)' ]; then exit 0; fi\n: > '\(marker.path)'\nexec /bin/sleep 30\n"
            .write(to: window, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: window.path)
        let session = GeminiHeadlessSession(profile: profile, executable: { window.path })
        let first = Task { await session.signIn() }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        session.stop()
        let second = await session.signIn()
        XCTAssertTrue(second)
        let stopped = await first.value
        XCTAssertFalse(stopped)
        XCTAssertTrue(session.isAvailable, "no sign-in is left marked as open")
        XCTAssertEqual(session.signInState, .pending)
    }
}
