import AppKit
import XCTest
@testable import CodexUsageWidget

@MainActor
final class GeminiFallbackMonitorTests: XCTestCase {
    private var defaults: UserDefaults!
    private var primary: FakeGeminiBridge!
    private var session: FakeGeminiSession!
    private var logURL: URL!
    private var now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
    private var up = 0.0
    private var monitor: GeminiAppUsageMonitor!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "gemini-fallback-monitor-\(UUID().uuidString)")!
        primary = FakeGeminiBridge()
        primary.text = .failure(.profileDisconnected)
        session = FakeGeminiSession()
        logURL = FileManager.default.temporaryDirectory.appendingPathComponent("ur-gemini-\(UUID().uuidString).log")
        let reader = GeminiFallbackReader(primary: primary, session: session, defaults: defaults)
        reader.clock = { [unowned self] in now }
        monitor = GeminiAppUsageMonitor(bridge: reader, defaults: defaults, failureLog: FetchFailureLog(fileURL: logURL))
        monitor.clock = { [unowned self] in now }
        monitor.uptime = { [unowned self] in up += 1000; return up }
    }

    override func tearDown() async throws {
        monitor.stop()
        try? FileManager.default.removeItem(at: logURL)
    }

    private var logged: [String] {
        ((try? String(contentsOf: logURL, encoding: .utf8)) ?? "").split(separator: "\n").map {
            let fields = $0.split(separator: "\t").map(String.init)
            return "\(fields[1]): \(fields[4])"
        }
    }

    private var text: String { monitor.section.failureText ?? "" }

    func testDisconnectedAsideReadsThroughTheFallback() async {
        await monitor.setEnabled(true)
        XCTAssertEqual(monitor.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertNil(monitor.section.failureText)
        XCTAssertFalse(monitor.state.halted)
        XCTAssertEqual(logged, [])
    }

    func testObservedAtIsWhenTheFallbackPageWasRead() async {
        let started = now
        let loaded = started.addingTimeInterval(9)
        session.result = .success("Current usage\n40% used\n@@loaded \(loaded.timeIntervalSince1970)")
        primary.onRead = { [unowned self] in now = started.addingTimeInterval(12) }
        await monitor.setEnabled(true)
        XCTAssertEqual(monitor.section.windows.first?.observedAt, loaded)
    }

    func testFallbackSignInNeedKeepsValuesAndDoesNotHalt() async {
        await monitor.setEnabled(true)
        session.result = .failure(.authenticationRequired)
        now = now.addingTimeInterval(301)
        await monitor.tick()
        XCTAssertFalse(monitor.state.halted)
        XCTAssertNotEqual(monitor.section.geminiFeedState, .blocked)
        XCTAssertEqual(monitor.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertTrue(text.contains("メニュー → Gemini にサインイン…"), text)
        XCTAssertEqual(logged, ["gemini: headlessSignInRequired"])
        now = now.addingTimeInterval(301)
        await monitor.tick()
        XCTAssertEqual(primary.textReads, 3)
        XCTAssertEqual(session.reads, 2)
        await monitor.retry()
        now = now.addingTimeInterval(21)
        await monitor.retry()
        XCTAssertGreaterThanOrEqual(session.reads, 3, "a manual retry tries both")
    }

    func testAsideAuthenticationStillHalts() async {
        primary.text = .failure(.authenticationRequired)
        session.result = .failure(.authenticationRequired)
        await monitor.setEnabled(true)
        XCTAssertTrue(monitor.state.halted)
        XCTAssertEqual(logged, ["gemini: asideSignInRequired"])
    }

    func testFailuresAreLoggedWithFixedKinds() async {
        session.isAvailable = false
        session.needsSignIn = true
        let cases: [(Result<String, GeminiReadError>, String)] = [
            (.failure(.profileDisconnected), "asideDisconnected"), (.failure(.timedOut), "timedOut"),
            (.failure(.failed), "asideFailed"), (.success("Something went wrong"), "pageError"),
            (.success("Loading"), "unreadable"),
        ]
        await monitor.setEnabled(true)
        for (result, kind) in cases.dropFirst() {
            primary.text = result
            now = now.addingTimeInterval(301)
            await monitor.tick()
            XCTAssertEqual(logged.last, "gemini: \(kind)")
        }
        XCTAssertEqual(logged.first, "gemini: asideDisconnected")
        XCTAssertEqual(logged.count, cases.count)
    }

    func testAccountMismatchIsNamedAndLogged() async {
        defaults.set(["accountID": "gemini:email:other"], forKey: GeminiAppUsageMonitor.cacheKey)
        session.result = .success("Current usage\n40% used\nGoogle Account: Sample (b@example.com)")
        await monitor.setEnabled(true)
        XCTAssertTrue(text.contains("別のアカウント"), text)
        XCTAssertTrue(monitor.section.windows.isEmpty)
        XCTAssertEqual(logged, ["gemini: accountMismatch"])
    }

    func testNeverSignedInPointsAtTheMenu() async {
        session.isAvailable = false
        session.needsSignIn = true
        await monitor.setEnabled(true)
        XCTAssertTrue(text.contains("メニュー → Gemini にサインイン…"), text)
        primary.isRunning = false
        now = now.addingTimeInterval(301)
        await monitor.tick()
        await monitor.tick()
        XCTAssertTrue(text.contains("Aside が起動していません"), text)
        XCTAssertTrue(text.contains("メニュー → Gemini にサインイン…"), text)
        XCTAssertEqual(logged, ["gemini: asideDisconnected", "gemini: asideNotRunning"])
        XCTAssertEqual(session.reads, 0)
    }

    func testClosingTheSignInWindowReadsAtOnce() async {
        session.result = .failure(.authenticationRequired)
        await monitor.setEnabled(true)
        session.result = .success("Current usage\n40% used")
        await monitor.signIn()
        XCTAssertEqual(session.signIns, 1)
        XCTAssertEqual(session.reads, 2)
        XCTAssertEqual(monitor.section.windows.map(\.leftPercent), [60])
    }

    func testSignInWindowThatCannotOpenSaysSo() async {
        session.signInResult = false
        await monitor.setEnabled(true)
        await monitor.signIn()
        XCTAssertTrue(text.contains("サインイン用の Chrome を開けません"), text)
        XCTAssertEqual(logged, ["gemini: signInWindowFailed"])
    }

    func testDisablingWhileSignInWaitsForAReadPublishesNothingMore() async {
        let gate = AsyncStream<Void>.makeStream()
        primary.onRead = { for await _ in gate.stream { return } }
        let reading = Task { await monitor.setEnabled(true) }
        while primary.textReads == 0 { await Task.yield() }
        var opened = false
        session.onSignIn = { opened = true }
        let signIn = Task { await monitor.signIn() }
        while !opened { await Task.yield() }
        for _ in 0..<20 { await Task.yield() } // now waiting for the read to finish
        await monitor.setEnabled(false)
        gate.continuation.yield()
        await signIn.value
        await reading.value
        XCTAssertEqual(text, "オフ")
        XCTAssertEqual(primary.textReads, 1)
    }

    func testDisablingAndStoppingShutTheFallbackDown() async {
        await monitor.setEnabled(true)
        await monitor.setEnabled(false)
        XCTAssertEqual(session.stops, 1)
        monitor.stop()
        XCTAssertEqual(session.stops, 2)
    }
}
