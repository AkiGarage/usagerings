import XCTest
@testable import CodexUsageWidget

final class FakeGeminiSession: GeminiFallbackSession, @unchecked Sendable {
    var isAvailable = true
    var needsSignIn = false
    var result: Result<String, GeminiReadError> = .success("Current usage\n40% used\nWeekly limit\n10% used")
    var reads = 0
    var stops = 0
    var signIns = 0
    var signInResult = true
    var onSignIn: (() -> Void)?
    func read() async -> Result<String, GeminiReadError> { reads += 1; return result }
    func signIn() async -> Bool { signIns += 1; onSignIn?(); return signInResult }
    func stop() { stops += 1 }
}

@MainActor
final class GeminiFallbackReaderTests: XCTestCase {
    private var defaults: UserDefaults!
    private var primary: FakeGeminiBridge!
    private var session: FakeGeminiSession!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var reader: GeminiFallbackReader!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "gemini-fallback-\(UUID().uuidString)")!
        primary = FakeGeminiBridge()
        session = FakeGeminiSession()
        reader = GeminiFallbackReader(primary: primary, session: session, defaults: defaults)
        reader.clock = { [unowned self] in now }
    }

    private func page(_ email: String) -> String {
        "Current usage\n40% used\nWeekly limit\n10% used\nGoogle Account: Sample (\(email))"
    }

    func testAsideSuccessNeverLaunchesChrome() async {
        let result = await reader.read()
        XCTAssertEqual(result, primary.text)
        XCTAssertEqual(session.reads, 0)
    }

    func testAsideFailureFallsBack() async {
        for error in [GeminiReadError.profileDisconnected, .failed, .timedOut, .authenticationRequired] {
            primary.text = .failure(error)
            let result = await reader.read()
            XCTAssertEqual(result, session.result)
        }
        XCTAssertEqual(session.reads, 4)
        XCTAssertEqual(primary.textReads, 4)
    }

    func testAsideNotRunningStillReads() async {
        primary.isRunning = false
        XCTAssertTrue(reader.isRunning)
        let result = await reader.read()
        XCTAssertEqual(result, session.result)
        XCTAssertEqual(primary.textReads, 0)
        session.isAvailable = false
        XCTAssertFalse(reader.isRunning)
        let none = await reader.read()
        XCTAssertEqual(none, .failure(.notRunning))
        XCTAssertEqual(session.reads, 1)
    }

    func testUnavailableSessionKeepsTheAsideError() async {
        session.isAvailable = false
        session.needsSignIn = true
        primary.text = .failure(.profileDisconnected)
        let result = await reader.read()
        XCTAssertEqual(result, .failure(.profileDisconnected))
        XCTAssertEqual(session.reads, 0)
        XCTAssertTrue(reader.needsSignIn)
    }

    func testFallbackSignInRestsOneHourWithoutHaltingAside() async {
        primary.text = .failure(.profileDisconnected)
        session.result = .failure(.authenticationRequired)
        for offset in [0.0, 300, 3599] {
            now = Date(timeIntervalSince1970: 1_800_000_000 + offset)
            let result = await reader.read()
            XCTAssertEqual(result, .failure(.headlessSignInRequired))
        }
        XCTAssertEqual(session.reads, 1)
        XCTAssertEqual(primary.textReads, 3, "Aside keeps being tried")
        now = Date(timeIntervalSince1970: 1_800_003_600)
        _ = await reader.read()
        XCTAssertEqual(session.reads, 2)
        reader.resetFallbackRest()
        _ = await reader.read()
        XCTAssertEqual(session.reads, 3, "a manual retry tries both")
        let signedIn = await reader.signIn()
        XCTAssertTrue(signedIn)
        _ = await reader.read()
        XCTAssertEqual(session.reads, 4, "closing the sign-in window ends the rest")
    }

    func testAsideAuthenticationStaysAHaltWhenFallbackCannotRead() async {
        primary.text = .failure(.authenticationRequired)
        for failure in [GeminiReadError.authenticationRequired, .timedOut, .failed] {
            reader.resetFallbackRest()
            session.result = .failure(failure)
            let result = await reader.read()
            XCTAssertEqual(result, .failure(.authenticationRequired))
        }
        session.isAvailable = false
        let result = await reader.read()
        XCTAssertEqual(result, .failure(.authenticationRequired))
    }

    func testOtherFallbackFailuresReportTheAsideError() async {
        session.result = .failure(.timedOut)
        primary.text = .failure(.profileDisconnected)
        var result = await reader.read()
        XCTAssertEqual(result, .failure(.profileDisconnected))
        primary.isRunning = false
        result = await reader.read()
        XCTAssertEqual(result, .failure(.timedOut))
    }

    func testDifferentAccountIsRejected() async {
        let saved = GeminiAppUsageParser.accountID(in: page("a@example.com"), defaults: defaults)!
        defaults.set(["accountID": saved.rawValue], forKey: GeminiAppUsageMonitor.cacheKey)
        primary.text = .failure(.profileDisconnected)
        session.result = .success(page("b@example.com"))
        let other = await reader.read()
        XCTAssertEqual(other, .failure(.accountMismatch))
        session.result = .success(page("a@example.com"))
        let same = await reader.read()
        XCTAssertEqual(same, session.result)
    }

    func testCancelledReadNeverStartsTheFallback() async {
        primary.text = .failure(.failed)
        var task: Task<Result<String, GeminiReadError>, Never>?
        primary.onRead = { task?.cancel() }
        let reader = reader!
        task = Task { await reader.read() }
        _ = await task?.value
        XCTAssertEqual(session.reads, 0)
    }

    func testShutdownStopsTheSession() {
        reader.shutdown()
        XCTAssertEqual(session.stops, 1)
    }

    func testDisconnectedCLIIsItsOwnError() {
        let stderr = Data("Error: profile x is not connected to the daemon\n".utf8)
        XCTAssertEqual(GeminiAsideReader.result(.init(terminationStatus: 1, stdout: Data(), stderr: stderr)),
                       .failure(.profileDisconnected))
        XCTAssertEqual(GeminiAsideReader.result(.init(terminationStatus: 0, stdout: Data(), stderr: stderr)),
                       .failure(.failed))
    }
}
