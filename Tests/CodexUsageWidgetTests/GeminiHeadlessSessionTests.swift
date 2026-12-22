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

    private func fakeBrowser(page: String) throws -> String {
        let directory = scratch()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("fake-browser")
        let value = String(decoding: try JSONEncoder().encode(page), as: UTF8.self)
        let script = """
        #!/usr/bin/env python3
        import json, os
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
}
