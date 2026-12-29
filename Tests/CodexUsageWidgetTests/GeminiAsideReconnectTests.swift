import AppKit
import XCTest
@testable import CodexUsageWidget

@MainActor
private final class ScriptedBridge: GeminiUsageReading {
    var isRunning = true
    var results: [Result<String, GeminiReadError>] = []
    var fallback: Result<String, GeminiReadError> = .failure(.profileDisconnected)
    var reads = 0
    var duringRead: () async -> Void = {}
    func read() async -> Result<String, GeminiReadError> {
        reads += 1
        await duringRead()
        return results.isEmpty ? fallback : results.removeFirst()
    }
}

/// Never opens or activates a real application.
@MainActor
private final class FakeAside: AsideReconnecting {
    var idleSeconds: TimeInterval = 600
    var front: String? = "com.example.editor"
    var frontAfterSettle: String?
    var reopens = 0
    var activated: [String] = []
    var duringSettle: () async -> Void = {}
    func frontmostBundleID() -> String? { front }
    func reopenAsideWindow() { reopens += 1 }
    func activate(bundleID: String) { activated.append(bundleID) }
    func settle() async {
        if let next = frontAfterSettle { front = next }
        await duringSettle()
    }
}

@MainActor
final class GeminiAsideReconnectTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private let bridge = ScriptedBridge()
    private let aside = FakeAside()
    private var now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(36 * 3600)
    private var up: TimeInterval = 1000
    private var logs: [String] = []
    private let page = "Current usage\n40% used\nWeekly limit\n10% used"

    override func setUp() async throws {
        suite = "GeminiAsideReconnectTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    private func monitor() -> GeminiAppUsageMonitor {
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        let m = GeminiAppUsageMonitor(bridge: bridge, defaults: defaults, reconnector: aside)
        m.clock = { self.now }
        m.uptime = { self.up }
        m.log = { self.logs.append($0) }
        return m
    }
    private func advance(_ seconds: TimeInterval) { now.addTimeInterval(seconds); up += seconds }

    func testDisconnectedIdleReconnectsAndPublishesFreshValues() async {
        bridge.results = [.failure(.profileDisconnected), .success(page)]
        let m = monitor()
        await m.tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(bridge.reads, 2)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertEqual(m.section.windows.first?.observedAt, now)
        XCTAssertNil(m.section.failureText)
        XCTAssertEqual(logs, ["asideReconnectRequested", "asideReconnected"])
    }

    func testActiveUserIsNotInterruptedUntilIdle() async {
        aside.idleSeconds = 119
        let m = monitor()
        await m.tick()
        XCTAssertEqual(aside.reopens, 0)
        XCTAssertEqual(bridge.reads, 1)
        XCTAssertTrue(m.section.failureText?.contains("Aside が切断中") == true)
        advance(301)
        aside.idleSeconds = 120
        await m.tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(bridge.reads, 3, "one re-read only")
    }

    func testAutomaticReconnectIsLimitedToOncePerHourAndResetBySuccess() async {
        let m = monitor()
        await m.tick()
        for _ in 0..<11 { advance(301); await m.tick() } // 3311 s
        XCTAssertEqual(aside.reopens, 1)
        advance(301)
        await m.tick()
        XCTAssertEqual(aside.reopens, 2)
        advance(301)
        bridge.results = [.success(page)]
        await m.tick()
        advance(301)
        await m.tick()
        XCTAssertEqual(aside.reopens, 3, "a successful read restores the allowance")
    }

    func testManualRefreshTriesWhileActiveAndInsideTheLimit() async {
        let m = monitor()
        await m.tick()
        XCTAssertEqual(aside.reopens, 1)
        aside.idleSeconds = 0
        advance(30)
        await m.tick(manual: true)
        XCTAssertEqual(aside.reopens, 2)
        XCTAssertEqual(bridge.reads, 4)
    }

    func testNoRequestWithoutRunningAsideOrWhenDisabledOrForOtherFailures() async {
        let m = monitor()
        bridge.isRunning = false
        await m.tick()
        bridge.isRunning = true
        defaults.set(false, forKey: "geminiAsideAutoReconnect")
        advance(301)
        await m.tick()
        advance(30)
        await m.tick(manual: true)
        defaults.removeObject(forKey: "geminiAsideAutoReconnect")
        for failure in [GeminiReadError.timedOut, .failed, .authenticationRequired] {
            bridge.fallback = .failure(failure)
            advance(3601)
            await m.tick()
        }
        XCTAssertEqual(aside.reopens, 0)
        XCTAssertEqual(bridge.reads, 5)
    }

    func testAsideQuittingBeforeOrDuringTheWaitIsReportedAsNotRunning() async {
        let m = monitor()
        bridge.duringRead = { self.bridge.isRunning = false }
        await m.tick()
        XCTAssertEqual(aside.reopens, 0)
        XCTAssertTrue(m.section.failureText?.contains("Aside が起動していません") == true, m.section.failureText ?? "")
        bridge.duringRead = {}
        bridge.isRunning = true
        aside.duringSettle = { self.bridge.isRunning = false }
        advance(301)
        await m.tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(bridge.reads, 2, "no re-read once Aside is gone")
        XCTAssertTrue(m.section.failureText?.contains("Aside が起動していません") == true, m.section.failureText ?? "")
    }

    func testTurningOffDuringTheWaitPublishesNothingMore() async {
        bridge.results = [.failure(.profileDisconnected), .success(page)]
        aside.frontAfterSettle = GeminiAsideReader.bundleID
        let m = monitor()
        aside.duringSettle = { await m.setEnabled(false) }
        await m.tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(bridge.reads, 1)
        XCTAssertTrue(m.section.windows.isEmpty)
        XCTAssertEqual(m.section.failureText, "オフ")
        XCTAssertEqual(aside.activated, [])
    }

    func testSystemSleepDuringTheFirstReadNeverAsksForAWindow() async {
        let m = monitor()
        bridge.duringRead = {
            m.start()
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        }
        await m.tick()
        XCTAssertEqual(aside.reopens, 0)
        XCTAssertEqual(bridge.reads, 1)
        XCTAssertEqual(logs, [])
        m.stop()
    }

    func testSystemSleepDuringTheWaitStopsTheReread() async {
        bridge.results = [.failure(.profileDisconnected), .success(page)]
        let m = monitor()
        aside.duringSettle = {
            m.start()
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        }
        await m.tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(bridge.reads, 1)
        XCTAssertTrue(m.section.windows.isEmpty)
        m.stop()
    }

    func testFocusReturnsOnlyWhenAsideCameForward() async {
        aside.frontAfterSettle = GeminiAsideReader.bundleID
        await monitor().tick()
        XCTAssertEqual(aside.activated, ["com.example.editor"])
    }

    func testFocusIsLeftAloneWhenTheUserMovedOn() async {
        aside.frontAfterSettle = "com.example.mail"
        await monitor().tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(aside.activated, [])
    }

    func testAsideAlreadyInFrontIsNotChanged() async {
        aside.front = GeminiAsideReader.bundleID
        await monitor().tick()
        XCTAssertEqual(aside.reopens, 1)
        XCTAssertEqual(aside.activated, [])
    }

    func testDaemonDisconnectIsClassified() {
        let command = CodexUsageService.CommandResult(
            terminationStatus: 1, stdout: Data(), stderr: Data("profile is not connected to the daemon".utf8))
        let result = GeminiAsideReader.result(command)
        XCTAssertEqual(result, .failure(.profileDisconnected))
    }
}
