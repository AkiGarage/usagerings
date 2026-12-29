import JavaScriptCore
import XCTest
@testable import CodexUsageWidget

final class GeminiAsideReaderTests: XCTestCase {
    private func result(_ line: String, status: Int32 = 0) -> Result<String, GeminiReadError> {
        let output = "[system] navigate\nUR_GEMINI \(line)\n[system] last tab closed\n"
        return GeminiAsideReader.result(.init(terminationStatus: status, stdout: Data(output.utf8), stderr: Data()))
    }

    func testUsagePathsAndTaggedJSONInCLIOutput() throws {
        for path in ["/usage", "/usage/", "/u/0/usage", "/u/213/usage/?hl=ja#limits"] {
            let json = #"{"u":"https://gemini.google.com\#(path)","t":"Sign in\nCurrent usage\n23% used\nWeekly limit\n61% used","login":true}"#
            let page = try result(json).get()
            guard case .reading(let reading) = GeminiAppUsageParser.parse(page) else { return XCTFail() }
            XCTAssertEqual(reading.fiveHourUsed, 23)
            XCTAssertEqual(reading.weeklyUsed, 61)
        }
    }

    func testRedirectAndSignedOutLandingRequireAuthentication() {
        XCTAssertEqual(result(#"{"u":"https://accounts.google.com/ServiceLogin"}"#), .failure(.authenticationRequired))
        XCTAssertEqual(result(#"{"u":"https://gemini.google.com/app","login":true}"#), .failure(.authenticationRequired))
        XCTAssertEqual(result(#"{"u":"https://gemini.google.com/usage","login":true,"t":"Sign in"}"#), .failure(.authenticationRequired))
    }

    func testUnexpectedPageAndCLIErrorsAreTransient() {
        for url in ["https://gemini.google.com/app", "https://gemini.google.com/u/1/usage/more",
                    "https://gemini.google.com/u/x/usage", "https://gemini.google.com/usage%2F",
                    "https://gemini.google.com.evil.example/usage", "https://accounts.google.com.example/",
                    "https://example.com/usage", "http://gemini.google.com/usage"] {
            XCTAssertEqual(result(#"{"u":"\#(url)","t":"Current usage\n10% used"}"#), .failure(.failed))
        }
        XCTAssertEqual(result("invalid"), .failure(.failed))
        XCTAssertEqual(result(#"{"u":"https://accounts.google.com/"}"#, status: 1), .failure(.failed))
        XCTAssertEqual(result("{}\nUR_GEMINI {}"), .failure(.failed))
        XCTAssertEqual(GeminiAsideReader.result(.init(terminationStatus: 0, stdout: Data(), stderr: Data())), .failure(.failed))
    }

    func testProductionScriptClosesOnlyItsTabOnQuotaNavigationAndInterruption() throws {
        for mode in ["quota", "navigated", "closed"] {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript(#"""
            const mode = "\#(mode)";
            const location = {origin: "https://gemini.google.com", pathname: mode === "navigated" ? "/app/other" : "/u/1/usage/"};
            const document = {
              readyState: "complete", querySelector: () => null, querySelectorAll: () => [],
              body: {get innerText() { if (mode !== "quota") throw Error(); return "Current usage\n23% used\nWeekly limit\n61% used"; }}
            };
            const performance = {timeOrigin: 1800000000000};
            const sleep = () => new Promise(() => {});
            const owned = {evaluate: async f => { if (mode === "closed") throw Error(); return f(); }};
            const openTab = async () => owned;
            let closed = 0, output = "", failed = false;
            const closeTab = async t => { if (t === owned) closed++; };
            const console = {log: line => { output += line; }};
            (async () => { \#(GeminiAsideReader.script) })().catch(() => { failed = true; });
            """#)
            XCTAssertNil(context.exception)
            XCTAssertEqual(context.evaluateScript("closed").toInt32(), 1)
            XCTAssertEqual(context.evaluateScript("failed").toBool(), mode == "closed")
            let output = try XCTUnwrap(context.evaluateScript("output").toString())
            let read = GeminiAsideReader.result(.init(terminationStatus: 0, stdout: Data(output.utf8), stderr: Data()))
            if mode == "quota" {
                let section = GeminiAppUsageParser.section(from: GeminiAppUsageParser.parse(try read.get()), observedAt: Date())
                XCTAssertEqual(section?.windows.map(\.leftPercent), [77, 39])
            } else {
                XCTAssertEqual(read, .failure(.failed))
            }
        }
    }

    func testScriptGuardsUsagePageSignInExitAndSVGText() {
        let script = GeminiAsideReader.script
        XCTAssertTrue(script.contains(#"(e.innerText || "").trim()"#))
        XCTAssertTrue(script.contains(#"(p.innerText || "").trim()"#))
        XCTAssertFalse(script.contains("e.innerText.trim()") || script.contains("p.innerText.trim()"))
        XCTAssertTrue(script.contains("(!result.usage && Date.now() - loginSince >= 1000)"))
        XCTAssertTrue(script.contains("Date.now() + 600 >= deadline"))
        XCTAssertTrue(script.contains("sleep(5000)]);"))
        XCTAssertFalse(script.contains("opening.then(late => closeTab(late)).catch(() => {});\n"))
    }

    func testTabOwnership() {
        let script = GeminiAsideReader.script
        XCTAssertEqual(script.components(separatedBy: "openTab(").count, 2)
        XCTAssertTrue(script.contains("finally {\n    await closeTab(tab)"))
        for forbidden in ["listBrowserTabs", "attachBrowserTab", "focusTab", "bringToFront", ".goto(",
                          "createElement", "appendChild", "document.cookie"] {
            XCTAssertFalse(script.contains(forbidden))
        }
    }

    func testScriptOnStdinAndTimedOutChildIsReapedAsTransient() async throws {
        let data = Data(GeminiAsideReader.script.utf8)
        let echo = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/cat"), standardInput: data)
        let echoed = try await echo.run([])
        XCTAssertEqual(echoed.stdout, data)
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/bin/sleep"), timeout: 0.2, standardInput: data)
        let started = Date()
        let command = try await runner.run(["30"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertTrue(command.timedOut)
        XCTAssertNotEqual(command.terminationStatus, 0)
        XCTAssertEqual(GeminiAsideReader.result(command), .failure(.timedOut))
    }

    @MainActor
    func testPinnedProfileAndCLIOverrideIgnorePreviousEngine() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("chromeWindow", forKey: "geminiReadEngine")
        let reader = GeminiAsideReader(defaults: defaults)
        XCTAssertEqual(GeminiAsideReader.defaultProfile, "")
        XCTAssertEqual(defaults.string(forKey: "geminiAsideProfileID"), "")
        defaults.set("/tmp/Aside CLI", forKey: "asideCLIPath")
        XCTAssertEqual(reader.executableURL.path, "/tmp/Aside CLI")
    }

    func testProfileArgumentsSelectAccountOrProfile() {
        let account = "u3:00000000-0000-4000-8000-000000000001"
        XCTAssertEqual(GeminiAsideReader.profileArguments(account), ["--account", account])
        let bare = "00000000-0000-4000-8000-000000000002"
        XCTAssertEqual(GeminiAsideReader.profileArguments(bare), ["--profile", bare])
    }

    @MainActor
    func testEmptyProfileIDReadsNothing() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let reader = GeminiAsideReader(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "geminiAsideProfileID"), "")
        let outcome = await reader.read()
        XCTAssertEqual(outcome, .failure(.notConfigured), "independent of whether Aside runs on this machine")
    }

    @MainActor
    func testLiveAsideQuota() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["USAGERINGS_LIVE_GEMINI_ASIDE"] == "1", "Requires explicit live access")
        let reader = GeminiAsideReader(defaults: .standard)
        XCTAssertTrue(reader.isRunning)
        let start = Date()
        let outcome = await reader.read()
        print("Aside elapsed ms", Int(Date().timeIntervalSince(start) * 1000))
        let text = try outcome.get()
        guard case .reading(let r) = GeminiAppUsageParser.parse(text) else { return XCTFail("No quota") }
        let five = try XCTUnwrap(r.fiveHourUsed), week = try XCTUnwrap(r.weeklyUsed)
        print("Gemini used % 5h", five, "weekly", week)
    }
}
