import Foundation
import XCTest
@testable import CodexUsageWidget

final class ClaudeResetGrantsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func json(_ text: String) -> Data {
        Data(text.utf8)
    }

    private static func grantsBody() -> Data {
        json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"id":"g1","label":"Session","resets_total":2,"resets_left":2,"starts_at":null,
           "ends_at":"2027-01-16T12:00:00Z","paused":false,"usable_now":true,"type":"session"},
          {"id":"g2","label":"Weekly","resets_total":1,"resets_left":1,
           "ends_at":"2027-01-20T12:00:00Z","paused":false,"usable_now":true,"type":"weekly"}
        ],"weekly_resets_at":"2027-01-20T12:00:00Z","unknown_field":{"x":1}}}
        """)
    }

    private static func credential(expiresAt: Double, token: String = "sk-ant-oat-test-token") -> Data {
        json("""
        {"claudeAiOauth":{"accessToken":"\(token)","expiresAt":\(expiresAt),"refreshToken":"refresh-value"}}
        """)
    }

    private func tokenClient(transport: @escaping @Sendable (URLRequest) async throws -> (Data, Int, String?))
        -> ClaudeResetGrantsClient {
        ClaudeResetGrantsClient(loadToken: { _ in "sk-ant-oat-test-token" }, transport: transport)
    }

    func testServiceNameUsesCredentialServiceForDefaultAndHashedDir() {
        XCTAssertEqual(ClaudeOAuthCredential.serviceName(configDir: nil), "Claude Code-credentials")
        XCTAssertEqual(ClaudeOAuthCredential.serviceName(configDir: "/tmp/claude-test-config"),
                       "Claude Code-credentials-3d315a6d")
    }

    func testAccountNameUsesUserAndFallsBackForUnsafeValues() {
        XCTAssertEqual(ClaudeOAuthCredential.accountName(environment: ["USER": "aki_1.test"]), "aki_1.test")
        XCTAssertEqual(ClaudeOAuthCredential.accountName(environment: [:]), NSUserName())
        XCTAssertEqual(ClaudeOAuthCredential.accountName(environment: ["USER": "aki test"]), "claude-code-user")
        XCTAssertEqual(ClaudeOAuthCredential.accountName(environment: ["USER": "aki@example.com"]), "claude-code-user")
        XCTAssertEqual(ClaudeOAuthCredential.accountName(environment: ["USER": "aki/../x"]), "claude-code-user")
    }

    func testTokenParsingAcceptsValidLoginWithMilliseconds() throws {
        let token = try ClaudeOAuthCredential.accessToken(
            keychainJSON: Self.credential(expiresAt: (now.addingTimeInterval(3_600).timeIntervalSince1970 * 1000)),
            now: now
        )
        XCTAssertEqual(token, "sk-ant-oat-test-token")
    }

    func testTokenParsingRejectsExpiredNearExpiredMissingAndMalformed() {
        let expired = Self.credential(expiresAt: (now.addingTimeInterval(-1).timeIntervalSince1970 * 1000))
        XCTAssertThrowsError(try ClaudeOAuthCredential.accessToken(keychainJSON: expired, now: now)) {
            XCTAssertEqual($0 as? ClaudeOAuthCredential.Failure, .expired)
        }
        let nearExpired = Self.credential(expiresAt: (now.addingTimeInterval(30).timeIntervalSince1970 * 1000))
        XCTAssertThrowsError(try ClaudeOAuthCredential.accessToken(keychainJSON: nearExpired, now: now)) {
            XCTAssertEqual($0 as? ClaudeOAuthCredential.Failure, .expired)
        }
        XCTAssertThrowsError(try ClaudeOAuthCredential.accessToken(
            keychainJSON: Self.json(#"{"claudeAiOauth":{"expiresAt":1900000000000}}"#), now: now)) {
            XCTAssertEqual($0 as? ClaudeOAuthCredential.Failure, .missing)
        }
        XCTAssertThrowsError(try ClaudeOAuthCredential.accessToken(
            keychainJSON: Self.json(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat-test-token"}}"#), now: now)) {
            XCTAssertEqual($0 as? ClaudeOAuthCredential.Failure, .missing)
        }
        XCTAssertThrowsError(try ClaudeOAuthCredential.accessToken(
            keychainJSON: Self.json(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat-test-token","expiresAt":"soon"}}"#),
            now: now)) {
            XCTAssertEqual($0 as? ClaudeOAuthCredential.Failure, .malformed)
        }
        for data in [Data(), Self.json("not json"), Self.json("[]")] {
            XCTAssertThrowsError(try ClaudeOAuthCredential.accessToken(keychainJSON: data, now: now)) {
                XCTAssertEqual($0 as? ClaudeOAuthCredential.Failure, .malformed)
            }
        }
    }

    func testTokenErrorsNeverContainTheTokenText() {
        let token = "sk-ant-oat-secret-value"
        let cases = [
            Self.credential(expiresAt: (now.addingTimeInterval(-60).timeIntervalSince1970 * 1000), token: token),
            Self.json(#"{"claudeAiOauth":{"accessToken":"\#(token)","expiresAt":null}}"#),
            Self.json(#"{"claudeAiOauth":{"accessToken":"\#(token)"}}"#),
            Self.json(#"[]"#)
        ]
        for data in cases {
            do {
                _ = try ClaudeOAuthCredential.accessToken(keychainJSON: data, now: now)
                XCTFail("expected an error")
            } catch {
                XCTAssertFalse(String(describing: error).contains(token))
                XCTAssertFalse((error as? ClaudeOAuthCredential.Failure).map { "\($0)" }?.contains(token) ?? false)
            }
        }
    }

    func testRequestUsesFixedEndpointGetAndOAuthHeaders() async throws {
        let recorder = RequestRecorder()
        let client = tokenClient { request in
            recorder.record(request)
            return (Self.grantsBody(), 200, nil)
        }
        _ = await client.fetch(configDir: nil)
        let request = try XCTUnwrap(recorder.last)
        XCTAssertEqual(request.url?.absoluteString,
                       "https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-ant-oat-test-token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "oauth-2025-04-20")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?
            .range(of: #"^claude-cli/\d+\.\d+\.\d+ \(external, cli\)$"#, options: .regularExpression) != nil)
        XCTAssertEqual(recorder.requests.count, 1)
    }

    func testOutcomeMappingForStatusesAndBodies() async {
        let recorded = RequestRecorder()
        let client = tokenClient { request in
            recorded.record(request)
            return (Self.grantsBody(), 200, nil)
        }
        let loaded = await client.fetch(configDir: "/tmp/claude-test-config")
        guard case .loaded(let grants) = loaded else { return XCTFail("expected loaded") }
        XCTAssertEqual(grants.map(\.kind), [.session, .weekly])
        XCTAssertEqual(grants.map(\.resetsLeft), [2, 1])
        XCTAssertEqual(grants[0].endsAt, ISO8601DateFormatter().date(from: "2027-01-16T12:00:00Z"))
        XCTAssertEqual(grants.map(\.paused), [false, false])
        XCTAssertEqual(grants.map(\.usableNow), [true, true])

        let noBlock = tokenClient { _ in (Self.json(#"{"weekly_resets_at":"2027-01-20T12:00:00Z"}"#), 200, nil) }
        let noBlockOutcome = await noBlock.fetch(configDir: nil)
        XCTAssertEqual(noBlockOutcome, .notOffered)

        let ineligible = tokenClient { _ in
            (Self.json(#"{"cedar_ember":{"eligible":false,"grants":[]}}"#), 200, nil)
        }
        let ineligibleOutcome = await ineligible.fetch(configDir: nil)
        XCTAssertEqual(ineligibleOutcome, .notOffered)

        for status in [401, 403] {
            let client = tokenClient { _ in (Data(), status, nil) }
            let outcome = await client.fetch(configDir: nil)
            XCTAssertEqual(outcome, .unauthorized)
        }
        let throttled = tokenClient { _ in (Data(), 429, nil) }
        let throttledOutcome = await throttled.fetch(configDir: nil)
        XCTAssertEqual(throttledOutcome, .rateLimited(900))

        let transportFailure = tokenClient { _ in throw URLError(.cannotConnectToHost) }
        let transportOutcome = await transportFailure.fetch(configDir: nil)
        XCTAssertEqual(transportOutcome, .transportFailure)

        let garbage = tokenClient { _ in (Data("garbage".utf8), 200, nil) }
        let garbageOutcome = await garbage.fetch(configDir: nil)
        XCTAssertEqual(garbageOutcome, .malformed)

        let expiredToken = ClaudeResetGrantsClient(
            loadToken: { _ in throw ClaudeOAuthCredential.Failure.expired },
            transport: { _ in (Data(), 200, nil) }
        )
        let expiredOutcome = await expiredToken.fetch(configDir: nil)
        XCTAssertEqual(expiredOutcome, .loginExpired)

        let missingToken = ClaudeResetGrantsClient(
            loadToken: { _ in throw ClaudeOAuthCredential.Failure.missing },
            transport: { _ in (Data(), 200, nil) }
        )
        let missingOutcome = await missingToken.fetch(configDir: nil)
        XCTAssertEqual(missingOutcome, .notLoggedIn)
        XCTAssertEqual(recorded.requests.count, 1)
    }

    func testMalformedGrantFieldsAreRejectedBeforeRendering() {
        let invalid = [
            #""resets_left":9223372036854775807"#,
            #""resets_left":1.9"#, #""resets_left":-1"#,
            #""resets_left":true"#, #""resets_left":"1""#,
            #""resets_left":101"#, #""resets_left":1,"paused":"false""#,
            #""resets_left":1,"usable_now":1"#,
            #""resets_left":1,"ends_at":"invalid""#,
            #""resets_left":1,"ends_at":"2027-02-30T12:00:00Z""#,
            #""resets_left":1,"ends_at":123"#,
            #""resets_left":1,"type":12"#
        ]
        for fields in invalid {
            let body = Self.json("{\"cedar_ember\":{\"eligible\":true,\"grants\":[{\(fields)}]}}")
            XCTAssertEqual(ClaudeResetGrantsClient.parse(body), .malformed, fields)
        }
        let tooMany = Array(repeating: #"{"resets_left":1}"#, count: 101).joined(separator: ",")
        XCTAssertEqual(ClaudeResetGrantsClient.parse(Self.json(
            "{\"cedar_ember\":{\"eligible\":true,\"grants\":[\(tooMany)]}}")), .malformed)
    }

    func testRemovingAndReaddingAccountKeepsGrantCooldown() async {
        let calls = GrantCallLog()
        let client = tokenClient { request in
            calls.record(request)
            return (Self.grantsBody(), 200, nil)
        }
        let runner = CLIStub()
        let usage = ClaudeCLIUsage(runner: { arguments, environment in
            await runner.run(arguments, environment)
        }, grantsClient: client)
        let account = ClaudeCLIAccount(label: "A", configDir: "/tmp/claude-test-config")
        let t0 = now
        await usage.refreshNow([account], timeZone: .current, now: { t0 })
        await usage.refreshNow([], timeZone: .current, now: { t0.addingTimeInterval(1) })
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(2) })
        XCTAssertEqual(calls.count, 1)
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(901) })
        XCTAssertEqual(calls.count, 2)
    }

    func testCooldownIsClaimedBeforeAwaitAndSurvivesDiscardedResponse() async {
        let calls = GrantCallLog()
        let entered = Gate(), release = Gate()
        let client = tokenClient { request in
            calls.record(request)
            await entered.open()
            await release.wait()
            return (Self.grantsBody(), 200, nil)
        }
        let runner = CLIStub()
        let usage = ClaudeCLIUsage(runner: { arguments, environment in
            await runner.run(arguments, environment)
        }, grantsClient: client)
        let account = ClaudeCLIAccount(label: "A", configDir: nil)
        let t0 = now
        let first = Task { await usage.refreshNow([account], timeZone: .current, now: { t0 }) }
        await entered.wait()
        await usage.refreshNow([], timeZone: .current, now: { t0.addingTimeInterval(1) })
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(2) })
        XCTAssertEqual(calls.count, 1)
        await release.open()
        await first.value
        let section = usage.section(accounts: [account], now: t0.addingTimeInterval(2), timeZone: .current)
        // The discarded response leaves the account unknown, never a count.
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(section?.section.stats ?? [], 0), "未確認|取得中|")
    }

    func testRateLimitHonorsRetryAfterWithoutCreatingAUsageOrTicketReading() async {
        let calls = GrantCallLog()
        let client = tokenClient { request in
            calls.record(request)
            return (Data(), 429, "3600")
        }
        let usage = ClaudeCLIUsage(runner: { _, _ in
            CodexUsageService.CommandResult(terminationStatus: 1, stdout: Data(), stderr: Data())
        }, grantsClient: client)
        let account = ClaudeCLIAccount(label: "A", configDir: nil)
        let t0 = now
        await usage.refreshNow([account], timeZone: .current, now: { t0 })
        let result = usage.section(accounts: [account], now: t0, timeZone: .current)
        XCTAssertEqual(result?.section.windows.isEmpty, true)
        XCTAssertEqual(result?.section.accounts.first?.failureReason, .providerError)
        XCTAssertTrue(result?.section.stats.contains { $0.title == "Reset tickets" && $0.valueText == "未確認" } == true)
        XCTAssertTrue(result?.section.stats.contains { $0.title == "Reset tickets note" && $0.valueText.contains("取得制限中") } == true)
        XCTAssertFalse(result?.section.stats.contains { $0.title == "Reset ticket" } ?? true)
        await usage.refreshNow([], timeZone: .current, now: { t0.addingTimeInterval(1) })
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(901) })
        XCTAssertEqual(calls.count, 1)
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(3601) })
        XCTAssertEqual(calls.count, 2)
        let retryDate = DateFormatter()
        retryDate.locale = Locale(identifier: "en_US_POSIX")
        retryDate.timeZone = TimeZone(secondsFromGMT: 0)
        retryDate.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        XCTAssertEqual(ClaudeResetGrantsClient.retryInterval(retryDate.string(from: t0.addingTimeInterval(7200)), now: t0), 7200)
        XCTAssertEqual(ClaudeResetGrantsClient.retryInterval("invalid", now: t0), 900)
        XCTAssertEqual(ClaudeResetGrantsClient.retryInterval("NaN", now: t0), 900)
        // usable_now only says whether a ticket can be spent this instant (e.g. not while a window is
        // still fresh); a stored, unpaused, unexpired ticket still counts toward the inventory.
        // It is still never labelled 使用可.
        let notUsableYet = ClaudeResetGrant(kind: .session, resetsLeft: 1, endsAt: nil, paused: false, usableNow: false)
        let heldStats = ClaudeResetGrantsClient.stats(for: .loaded([notUsableYet]), accountIndex: 0, now: t0, calendar: tokyoCalendar())
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(heldStats, 0), "利用可能 1件||期限なし（5時間リセット）・今は使用不可")
        XCTAssertEqual(RingDetailCardModel.claudeTicketExtras(heldStats)?.tickets.map(\.isGreyedOut), [true])
        let extreme = ClaudeResetGrant(kind: .session, resetsLeft: Int.max, endsAt: nil, paused: false, usableNow: true)
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(ClaudeResetGrantsClient.stats(for: .loaded([extreme]), accountIndex: 0, now: t0, calendar: tokyoCalendar()), 0),
                       "未確認|取得できません|")
    }

    func testLoginChangeAndLogoutDiscardOldTicketsWithoutBypassingCooldown() async {
        let calls = GrantCallLog(), runner = LoginChangeStub()
        let client = tokenClient { request in
            calls.record(request)
            return (Self.grantsBody(), 200, nil)
        }
        let usage = ClaudeCLIUsage(runner: { _, _ in await runner.run() }, grantsClient: client)
        let account = ClaudeCLIAccount(label: "A", configDir: nil)
        let t0 = now
        await usage.refreshNow([account], timeZone: .current, now: { t0 })
        XCTAssertTrue(usage.section(accounts: [account], now: t0, timeZone: .current)?.section.stats.contains { $0.title == "Reset ticket" } == true)
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(1) })
        XCTAssertFalse(usage.section(accounts: [account], now: t0.addingTimeInterval(1), timeZone: .current)?.section.stats.contains { $0.title == "Reset ticket" } ?? true)
        XCTAssertEqual(calls.count, 1)
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(901) })
        XCTAssertEqual(calls.count, 2)
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(902) })
        let loggedOut = usage.section(accounts: [account], now: t0.addingTimeInterval(902), timeZone: .current)
        XCTAssertEqual(loggedOut?.section.windows.isEmpty, true)
        XCTAssertEqual(loggedOut?.section.accounts.first?.failureReason, .logout)
        XCTAssertFalse(loggedOut?.section.stats.contains { $0.title == "Reset ticket" } ?? true)
        XCTAssertEqual(calls.count, 2)
        await usage.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(1802) })
        let stillLoggedOut = usage.section(accounts: [account], now: t0.addingTimeInterval(1802), timeZone: .current)
        XCTAssertEqual(stillLoggedOut?.section.windows.isEmpty, true)
        XCTAssertEqual(stillLoggedOut?.section.accounts.first?.failureReason, .logout)
        XCTAssertFalse(stillLoggedOut?.section.stats.contains { $0.title == "Reset ticket" } ?? true)
        XCTAssertEqual(calls.count, 2)
    }

    func testUnverifiedProfileDiscardsOldTicketsAndPreservesCooldown() async throws {
        let calls = GrantCallLog(), runner = CLIStub()
        let account = ClaudeCLIAccount(label: "A", configDir: nil)
        let login = StubClaudeLogin(configDir: account.configDir)
        let client = tokenClient { request in
            calls.record(request)
            return (Self.grantsBody(), 200, nil)
        }
        let usage = ClaudeCLIUsage(runner: { await runner.run($0, $1) }, grantsClient: client,
                                   loginProbe: { await login.check($0) })
        let t0 = now
        await usage.refreshNow([account], timeZone: .current, now: { t0 })
        let initial = try XCTUnwrap(usage.section(accounts: [account], now: t0, timeZone: .current)).section
        XCTAssertTrue(initial.stats.contains { $0.title == "Reset ticket" })

        await login.set(.unverified)
        let t1 = t0.addingTimeInterval(1)
        await usage.refreshNow([account], timeZone: .current, now: { t1 })
        let unverified = try XCTUnwrap(usage.section(accounts: [account], now: t1, timeZone: .current)).section
        XCTAssertTrue(unverified.windows.isEmpty)
        XCTAssertFalse(unverified.stats.contains { $0.title == "Reset ticket" })

        await login.set(.loggedIn)
        let t2 = t0.addingTimeInterval(2)
        await usage.refreshNow([account], timeZone: .current, now: { t2 })
        let recovered = try XCTUnwrap(usage.section(accounts: [account], now: t2, timeZone: .current)).section
        XCTAssertFalse(recovered.windows.isEmpty)
        XCTAssertFalse(recovered.stats.contains { $0.title == "Reset ticket" })
        XCTAssertEqual(calls.count, 1)

        let due = t0.addingTimeInterval(ClaudeCLIUsage.grantsRefreshInterval + 1)
        await usage.refreshNow([account], timeZone: .current, now: { due })
        let refreshed = try XCTUnwrap(usage.section(accounts: [account], now: due, timeZone: .current)).section
        XCTAssertTrue(refreshed.stats.contains { $0.title == "Reset ticket" })
        XCTAssertEqual(calls.count, 2)
    }

    func testStatsExpandUsableGrantsAndSkipPausedExpiredAndEmptyOnes() {
        let calendar = tokyoCalendar()
        let grants = [
            ClaudeResetGrant(kind: .session, resetsLeft: 2, endsAt: now.addingTimeInterval(3_600), paused: false, usableNow: true),
            ClaudeResetGrant(kind: .weekly, resetsLeft: 1, endsAt: now.addingTimeInterval(7_200), paused: false, usableNow: true),
            ClaudeResetGrant(kind: .full, resetsLeft: 3, endsAt: now.addingTimeInterval(9_000), paused: true, usableNow: false),
            ClaudeResetGrant(kind: .full, resetsLeft: 1, endsAt: now.addingTimeInterval(-60), paused: false, usableNow: false),
            ClaudeResetGrant(kind: .unknown, resetsLeft: 0, endsAt: nil, paused: false, usableNow: true),
            ClaudeResetGrant(kind: .unknown, resetsLeft: 1, endsAt: nil, paused: false, usableNow: true)
        ]
        let stats = ClaudeResetGrantsClient.stats(for: .loaded(grants), accountIndex: 2, now: now, calendar: calendar)
        // Paused, expired and empty grants drop out; 2 + 1 + 1 held, soonest expiry first, no-expiry last.
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(stats, 2),
                       "利用可能 4件||期限 18:00 JST（5時間リセット）;期限 18:00 JST（5時間リセット）;期限 19:00 JST（週リセット）;期限なし")
        XCTAssertEqual(stats.filter { $0.title == ClaudeResetGrantsClient.expiryStat }.map(\.valueText),
                       [now.addingTimeInterval(3_600), now.addingTimeInterval(3_600), now.addingTimeInterval(7_200)]
                           .map { ISO8601DateFormatter().string(from: $0) })
        XCTAssertTrue(stats.allSatisfy { $0.accountIndex == 2 })
        // An eligible answer with no grants is a known zero.
        let empty = ClaudeResetGrantsClient.stats(for: .loaded([]), accountIndex: 0, now: now, calendar: calendar)
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(empty, 0), "利用可能 0件||")
    }

    func testFableAndCompleteResetKindsUseActualGrantLabelAndScope() {
        // Both live kinds have raw type "full"; never classify from that field or from expiry.
        // Synthetic dates and grant labels (no identifiers or credentials) exercise the real payload shape.
        let body = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"label":"New model launch: one Fable reset for Pro","type":"full",
           "clears":["five_hour","seven_day_overage_included"],
           "resets_left":1,"paused":false,"usable_now":true,"ends_at":"2027-01-16T12:00:00Z"},
          {"label":"One full limit reset (January 2027)","type":"full",
           "clears":["five_hour","seven_day","seven_day_overage_included"],
           "resets_left":1,"paused":false,"usable_now":true,"ends_at":"2027-01-20T12:00:00Z"},
          {"type":"full","clears":["five_hour"],"resets_left":1,
           "paused":false,"usable_now":true,"ends_at":"2027-01-21T12:00:00Z"}
        ]}}
        """)
        guard case .loaded(let grants) = ClaudeResetGrantsClient.parse(body) else {
            return XCTFail("expected real-grant-shaped payload to load")
        }
        XCTAssertEqual(grants.map(\.kind), [.fable, .full, .unknown])
        let stats = ClaudeResetGrantsClient.stats(
            for: .loaded(grants), accountIndex: 1, now: now, calendar: tokyoCalendar()
        )
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(stats, 1),
            "利用可能 3件||期限 1/16 21:00 JST（Fableリセット）;期限 1/20 21:00 JST（完全リセット）;期限 1/21 21:00 JST"
        )
        XCTAssertTrue(stats.allSatisfy { $0.accountIndex == 1 })
    }

    func testConflictingFableLabelAndWeeklyScopeIsNotMislabelled() {
        let body = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"label":"Fable reset","type":"full","clears":["five_hour","seven_day"],
           "resets_left":1,"paused":false,"usable_now":true,"ends_at":"2027-01-16T12:00:00Z"}
        ]}}
        """)
        guard case .loaded(let grants) = ClaudeResetGrantsClient.parse(body) else { return XCTFail("expected loaded") }
        XCTAssertEqual(grants.map(\.kind), [.unknown])
    }

    /// API shape seen live: stored tickets come back with usable_now:false. They are inventory and
    /// must be counted (CodexBar docs/claude.md), but shown as held, not as 使用可.
    func testStoredTicketsWithUsableNowFalseAreCountedButNotLabelledUsable() {
        let body = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"resets_left":2,"ends_at":"2027-01-16T12:00:00Z","paused":false,"usable_now":false,"type":"session"},
          {"resets_left":1,"ends_at":"2027-01-20T12:00:00Z","paused":false,"usable_now":true,"type":"weekly"},
          {"resets_left":4,"ends_at":"2027-01-20T12:00:00Z","paused":true,"usable_now":false,"type":"full"}
        ]}}
        """)
        guard case .loaded(let grants) = ClaudeResetGrantsClient.parse(body) else { return XCTFail("not loaded") }
        let stats = ClaudeResetGrantsClient.stats(for: .loaded(grants), accountIndex: 1, now: now, calendar: tokyoCalendar())
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(stats, 1),
                       "利用可能 3件||期限 1/16 21:00 JST（5時間リセット）・今は使用不可;期限 1/16 21:00 JST（5時間リセット）・今は使用不可;期限 1/20 21:00 JST（週リセット）")
        XCTAssertEqual(RingDetailCardModel.claudeTicketExtras(stats)?.tickets.map(\.isGreyedOut), [true, true, false])
    }

    func testFailureNotesAndSilentOutcomes() {
        let calendar = tokyoCalendar()
        func stats(_ outcome: ClaudeResetGrantsOutcome) -> [ProviderStat] {
            ClaudeResetGrantsClient.stats(for: outcome, accountIndex: 1, now: now, calendar: calendar)
        }
        func shown(_ outcome: ClaudeResetGrantsOutcome?) -> String { ClaudeDesktopResetCacheTests.card(ClaudeResetGrantsClient.stats(
            for: outcome, accountIndex: 1, now: now, calendar: calendar, retryAt: now.addingTimeInterval(900)), 1) }
        // Every failure keeps the heading as 未確認 with one short reason; none is shown as 0.
        XCTAssertEqual(shown(.loginExpired), "未確認|Claude Codeを一度使うとログインが更新されます|")
        XCTAssertEqual(shown(.unauthorized), "未確認|Claude Codeで再ログインしてください|")
        XCTAssertEqual(shown(.httpFailure(429)), "未確認|取得制限中・17:15 JST 以降に再取得|")
        XCTAssertEqual(shown(.rateLimited(3600)), "未確認|取得制限中・17:15 JST 以降に再取得|")
        XCTAssertEqual(shown(.httpFailure(500)), "未確認|取得できません（HTTP 500）|")
        XCTAssertEqual(shown(.transportFailure), "未確認|取得できません|")
        XCTAssertEqual(shown(.malformed), "未確認|取得できません|")
        XCTAssertEqual(shown(.notOffered), "未確認|公式APIは券情報を返しません|")
        XCTAssertEqual(shown(.notLoggedIn), "未確認|ログインがありません|")
        XCTAssertEqual(shown(nil), "未確認|取得中|")
        XCTAssertTrue(stats(.malformed).allSatisfy { $0.accountIndex == 1 })
    }

    func testNotesRenderAsPanelNotesForTheClaudeRow() {
        let note = ClaudeResetGrantsClient.stats(for: .unauthorized, accountIndex: 0, now: now,
                                                 calendar: tokyoCalendar())
        var section = ProviderSection(provider: .claude, windows: [], stats: note, failureText: nil)
        section.stats += ClaudeResetGrantsClient.stats(for: .unauthorized, accountIndex: 1, now: now,
                                                       calendar: tokyoCalendar())
        let row = ServiceRowModel.rows(for: section).first
        XCTAssertEqual(row?.notes, ["リセットチケット: Claude Codeで再ログインしてください"])
    }

    private func tokyoCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }

    private static func cliJSON(_ five: Int, _ week: Int) -> Data {
        Data("""
        [{"provider":"claude","source":"claude","usage":{"primary":{"usedPercent":\(five),"windowMinutes":300,"resetsAt":"2026-10-30T07:50:00Z"},"secondary":{"usedPercent":\(week),"windowMinutes":10080,"resetsAt":"2026-11-02T00:00:00Z"}}}]
        """.utf8)
    }

    func testInjectedGrantsClientAddsTicketStatsToTheRightAccountAndHonorsTheInterval() async {
        let calls = GrantCallLog()
        let client = ClaudeResetGrantsClient(
            loadToken: { configDir in
                calls.record(configDir: configDir)
                return "sk-ant-oat-test-token"
            },
            transport: { request in
                calls.record(request)
                return (Self.grantsBody(), 200, nil)
            }
        )
        let runner = CLIStub()
        let usage = ClaudeCLIUsage(runner: { arguments, environment in
            await runner.run(arguments, environment)
        }, grantsClient: client)
        let a = ClaudeCLIAccount(label: "A", configDir: "/tmp/claude-test-config")
        let b = ClaudeCLIAccount(label: "B", configDir: nil)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        await usage.refreshNow([a, b], timeZone: .current, now: { t0 })

        let section = usage.section(accounts: [a, b], now: t0, timeZone: .current)!.section
        XCTAssertEqual(section.forAccount(0).stats.filter { $0.title == "Reset tickets" }.map(\.valueText),
                       ["3"])
        XCTAssertEqual(section.forAccount(0).stats.filter { $0.title == "Reset ticket" }.count, 3)
        XCTAssertEqual(section.forAccount(0).stats.first { $0.title == "Reset tickets" }?.accountIndex, 0)
        XCTAssertEqual(section.forAccount(1).stats.filter { $0.title == "Reset tickets" }.map(\.valueText),
                       ["3"])
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.seenDirs, ["/tmp/claude-test-config", nil])

        await usage.refreshNow([a, b], timeZone: .current, now: { t0.addingTimeInterval(60) })
        XCTAssertEqual(calls.count, 2, "grants must not refetch inside the 15 minute window")

        await usage.refreshNow([a, b], timeZone: .current, now: { t0.addingTimeInterval(ClaudeCLIUsage.grantsRefreshInterval + 1) })
        XCTAssertEqual(calls.count, 4)
    }

    func testWithoutGrantsClientStatsStayUnchanged() async {
        let runner = CLIStub()
        let usage = ClaudeCLIUsage(runner: { arguments, environment in
            await runner.run(arguments, environment)
        })
        let a = ClaudeCLIAccount(label: "A", configDir: "/tmp/claude-test-config")
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        await usage.refreshNow([a], timeZone: .current, now: { t0 })
        let stats = usage.section(accounts: [a], now: t0, timeZone: .current)!.section.stats
        XCTAssertFalse(stats.contains { $0.title == "Reset tickets" || $0.title == "リセットチケット" })
        XCTAssertTrue(stats.contains { $0.title == ClaudeCLIUsage.sourceTitle })
    }

    func testNullOptionalGrantFieldsAndVariableFractionalTimestampsParseCleanly() {
        let body = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"id":"spent-nulls","label":null,"type":null,"clears":null,"paused":null,"usable_now":null,"ends_at":null,"resets_left":0},
          {"label":"New model launch: one Fable reset for Max","type":"full","clears":["five_hour","seven_day_overage_included"],
           "resets_left":1,"paused":false,"usable_now":true,"ends_at":"2027-03-09T07:59:00.257642+00:00"},
          {"type":"session","resets_left":1,"ends_at":"2027-03-10T01:02:03.5Z"},
          {"type":"weekly","resets_left":1,"ends_at":"2027-03-11T01:02:03.123456789+0900"}
        ]}}
        """)
        guard case .loaded(let grants) = ClaudeResetGrantsClient.parse(body) else {
            return XCTFail("expected grants with null optional fields and fractional timestamps to parse")
        }
        XCTAssertEqual(grants.count, 4)
        XCTAssertEqual(grants[0].resetsLeft, 0)
        XCTAssertEqual(grants[0].kind, .unknown)
        XCTAssertEqual(grants[1].kind, .fable)
        XCTAssertEqual(grants[1].endsAt?.timeIntervalSince1970 ?? 0,
                       ISO8601DateFormatter().date(from: "2027-03-09T07:59:00Z")!.timeIntervalSince1970 + 0.257,
                       accuracy: 0.002)
        XCTAssertEqual(grants[2].kind, .session)
        XCTAssertEqual(grants[2].endsAt?.timeIntervalSince1970 ?? 0,
                       ISO8601DateFormatter().date(from: "2027-03-10T01:02:03Z")!.timeIntervalSince1970 + 0.5,
                       accuracy: 0.002)
        XCTAssertEqual(grants[3].kind, .weekly)
        XCTAssertEqual(grants[3].endsAt?.timeIntervalSince1970 ?? 0,
                       ISO8601DateFormatter().date(from: "2027-03-10T16:02:03Z")!.timeIntervalSince1970 + 0.123,
                       accuracy: 0.002)
    }

    func testFutureAndAliasGrantKindsClassifyWithoutOverclassifyingGenericLabels() {
        let body = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"type":"five_hour","resets_left":1,"ends_at":"2027-01-16T01:00:00Z"},
          {"type":"seven_day","resets_left":1,"ends_at":"2027-01-16T02:00:00Z"},
          {"type":"fable","resets_left":1,"ends_at":"2027-01-16T03:00:00Z"},
          {"type":"full","label":"New model launch: one Nova reset for Max","clears":["five_hour","seven_day_overage_included"],
           "resets_left":1,"ends_at":"2027-01-16T04:00:00Z"},
          {"type":"full","label":"Free limit reset","clears":["five_hour"],"resets_left":1,"ends_at":"2027-01-16T05:00:00Z"},
          {"type":null,"label":"New model launch: one Fable reset","clears":["five_hour","seven_day"],"resets_left":1,"ends_at":"2027-01-16T06:00:00Z"}
        ]}}
        """)
        guard case .loaded(let grants) = ClaudeResetGrantsClient.parse(body) else {
            return XCTFail("expected loaded")
        }
        XCTAssertEqual(grants.map(\.kind), [.session, .weekly, .fable, .custom("Novaリセット"), .unknown, .unknown])
        let stats = ClaudeResetGrantsClient.stats(for: .loaded(grants), accountIndex: 0, now: now, calendar: tokyoCalendar())
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(stats, 0),
            "利用可能 6件||期限 1/16 10:00 JST（5時間リセット）;期限 1/16 11:00 JST（週リセット）;期限 1/16 12:00 JST（Fableリセット）;期限 1/16 13:00 JST（Novaリセット）;期限 1/16 14:00 JST;期限 1/16 15:00 JST"
        )
    }

    func testCrossYearTicketExpiryIncludesYearInCardAndPanelStamp() throws {
        let dec2026 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T02:30:00Z"))
        let body = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"id":"full-reset-2611","label":"One full limit reset (November 2026)","resets_total":1,"resets_left":0,
           "ends_at":"2026-12-10T22:00:00+00:00","clears":["five_hour","seven_day","seven_day_overage_included"],
           "paused":false,"usable_now":false,"type":"full"},
          {"id":"launch-2610-fable","label":"New model launch: one Fable reset for Max, Team Premium and Enterprise Premium",
           "resets_total":1,"resets_left":1,"ends_at":"2027-03-09T07:59:00+00:00",
           "clears":["five_hour","seven_day_overage_included"],"paused":false,"usable_now":true,"type":"full"}
        ]}}
        """)
        let outcome = ClaudeResetGrantsClient.parse(body)
        let stats = ClaudeResetGrantsClient.stats(for: outcome, accountIndex: 0, now: dec2026, calendar: tokyoCalendar())
        XCTAssertEqual(ClaudeDesktopResetCacheTests.card(stats, 0),
                       "利用可能 1件||期限 2027/3/9 16:59 JST（Fableリセット）")
        let nextYearDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2027-03-09T07:59:00Z"))
        let sameYearDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-16T04:59:00Z"))
        XCTAssertEqual(TicketList.stamp(nextYearDate, now: dec2026, calendar: tokyoCalendar()), "2027/03/09 16:59")
        XCTAssertEqual(TicketList.stamp(sameYearDate, now: dec2026, calendar: tokyoCalendar()), "12/16 13:59")
    }

    func testOAuthTransientRateLimitRetainsHeldTicketsWithBackoffAndDropsOnExpiryTTLOrNewerZero() async throws {
        let dec2026 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T00:00:00Z"))
        // Expires at +4000s (01:06:40Z = 10:06:40 JST), valid at t3 (+3603s) and expired inside t3's 3600s backoff.
        let fableBody = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"label":"New model launch: one Fable reset for Max","type":"full",
           "clears":["five_hour","seven_day_overage_included"],"resets_left":1,
           "paused":false,"usable_now":true,"ends_at":"2026-12-09T01:06:40+00:00"}
        ]}}
        """)
        let sequence = SequencedResponses([
            (fableBody, 200, nil),
            (Data(), 429, nil),
            (Data(), 429, nil),
            (Data(), 429, nil),
            (Self.json(#"{"cedar_ember":{"eligible":true,"grants":[]}}"#), 200, nil)
        ])
        let client = tokenClient { _ in await sequence.next() }
        let runner = CLIStub()
        let usage = ClaudeCLIUsage(runner: { await runner.run($0, $1) }, grantsClient: client)
        let account = ClaudeCLIAccount(label: "B", configDir: "/tmp/claude-b-test")

        // 1. Initial OAuth 200 loads Fable ticket.
        await usage.refreshNow([account], timeZone: .current, now: { dec2026 })
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(usage.cachedSection(accounts: [account], now: dec2026, timeZone: .current)?.section.stats ?? [], 0),
            "利用可能 1件||期限 10:06 JST（Fableリセット）"
        )

        // 2. First 429 (+901s): ticket stays visible with dated rate-limit note; retry backs off 900s.
        let t1 = dec2026.addingTimeInterval(901)
        await usage.refreshNow([account], timeZone: .current, now: { t1 })
        let card1 = ClaudeDesktopResetCacheTests.card(usage.cachedSection(accounts: [account], now: t1, timeZone: .current)?.section.stats ?? [], 0)
        XCTAssertEqual(card1, "利用可能 1件|前回 09:00 JST 確認・取得制限中・09:30 JST 以降に再取得|期限 10:06 JST（Fableリセット）")

        // 3. Second consecutive 429 (+1802s): backoff doubles to 1800s.
        let t2 = t1.addingTimeInterval(901)
        await usage.refreshNow([account], timeZone: .current, now: { t2 })
        var count = await sequence.calls
        XCTAssertEqual(count, 3)
        // At +901s from t2 (inside 1800s backoff): no extra OAuth request fires.
        await usage.refreshNow([account], timeZone: .current, now: { t2.addingTimeInterval(901) })
        count = await sequence.calls
        XCTAssertEqual(count, 3)

        // 4. Third consecutive 429 (+1801s from t2): backoff caps at 3600s; ticket still visible.
        let t3 = t2.addingTimeInterval(1801)
        await usage.refreshNow([account], timeZone: .current, now: { t3 })
        count = await sequence.calls
        XCTAssertEqual(count, 4)
        let card3 = ClaudeDesktopResetCacheTests.card(usage.cachedSection(accounts: [account], now: t3, timeZone: .current)?.section.stats ?? [], 0)
        XCTAssertTrue(card3.hasPrefix("利用可能 1件|前回 09:00 JST 確認・取得制限中・"), card3)

        // 5. Once the ticket's own ends_at passes (still inside t3's 3600s backoff), it drops out to 未確認.
        let pastExpiry = dec2026.addingTimeInterval(4100)
        await usage.refreshNow([account], timeZone: .current, now: { pastExpiry })
        count = await sequence.calls
        XCTAssertEqual(count, 4, "still inside 3600s backoff")
        let expiredCard = ClaudeDesktopResetCacheTests.card(usage.cachedSection(accounts: [account], now: pastExpiry, timeZone: .current)?.section.stats ?? [], 0)
        XCTAssertTrue(expiredCard.hasPrefix("未確認|取得制限中"), expiredCard)

        // 6. Newer OAuth 200 returning empty grants clears the retained ticket immediately to 0件.
        let t4 = t3.addingTimeInterval(3601)
        await usage.refreshNow([account], timeZone: .current, now: { t4 })
        count = await sequence.calls
        XCTAssertEqual(count, 5)
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(usage.cachedSection(accounts: [account], now: t4, timeZone: .current)?.section.stats ?? [], 0),
            "利用可能 0件||"
        )

        // 7. Long-lived ticket still expires from OAuth stale retention after 24h TTL.
        let longBody = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"label":"New model launch: one Fable reset for Max","type":"full",
           "clears":["five_hour","seven_day_overage_included"],"resets_left":1,
           "paused":false,"usable_now":true,"ends_at":"2027-03-09T07:59:00+00:00"}
        ]}}
        """)
        let ttlSeq = SequencedResponses([(longBody, 200, nil), (Data(), 429, nil)])
        let ttlUsage = ClaudeCLIUsage(runner: { await runner.run($0, $1) },
                                      maxCacheAge: 100_000,
                                      grantsClient: tokenClient { _ in await ttlSeq.next() })
        await ttlUsage.refreshNow([account], timeZone: .current, now: { dec2026 })
        await ttlUsage.refreshNow([account], timeZone: .current, now: { dec2026.addingTimeInterval(901) })
        let beforeTTL = ClaudeDesktopResetCacheTests.card(
            ttlUsage.cachedSection(accounts: [account], now: dec2026.addingTimeInterval(ClaudeCLIUsage.oauthGrantsRetentionAge - 60), timeZone: .current)?.section.stats ?? [], 0
        )
        XCTAssertEqual(beforeTTL, "利用可能 1件|前回 12/9 09:00 JST 確認・取得制限中|期限 2027/3/9 16:59 JST（Fableリセット）")
        let afterTTL = ClaudeDesktopResetCacheTests.card(
            ttlUsage.cachedSection(accounts: [account], now: dec2026.addingTimeInterval(ClaudeCLIUsage.oauthGrantsRetentionAge + 1), timeZone: .current)?.section.stats ?? [], 0
        )
        XCTAssertTrue(afterTTL.hasPrefix("未確認|取得制限中"), afterTTL)
    }

    func testOAuthAuthFailureOrNewerDesktopZeroSupersedesRetainedOAuthTickets() async throws {
        let t0 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T00:00:00Z"))
        let fableBody = Self.json("""
        {"cedar_ember":{"eligible":true,"grants":[
          {"label":"New model launch: one Fable reset for Max","type":"full",
           "clears":["five_hour","seven_day_overage_included"],"resets_left":1,
           "paused":false,"usable_now":true,"ends_at":"2027-03-09T07:59:00+00:00"}
        ]}}
        """)

        // Case A: 401 unauthorized clears retained held tickets immediately.
        let authSeq = SequencedResponses([(fableBody, 200, nil), (Data(), 401, nil)])
        let usageAuth = ClaudeCLIUsage(runner: { await CLIStub().run($0, $1) },
                                       grantsClient: tokenClient { _ in await authSeq.next() })
        let account = ClaudeCLIAccount(label: "B", configDir: "/tmp/claude-b-auth")
        await usageAuth.refreshNow([account], timeZone: .current, now: { t0 })
        XCTAssertTrue(ClaudeDesktopResetCacheTests.card(usageAuth.section(accounts: [account], now: t0, timeZone: .current)?.section.stats ?? [], 0).hasPrefix("利用可能 1件|"))
        let t1 = t0.addingTimeInterval(901)
        await usageAuth.refreshNow([account], timeZone: .current, now: { t1 })
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(usageAuth.section(accounts: [account], now: t1, timeZone: .current)?.section.stats ?? [], 0),
            "未確認|Claude Codeで再ログインしてください|"
        )

        // Case B: A newer Desktop 0-ticket reading supersedes older OAuth held tickets even after
        // Desktop's 30-minute negative freshness expires and OAuth hits 429.
        let desktopSeq = SequencedResponses([(fableBody, 200, nil), (Data(), 429, nil)])
        let desktopState = DesktopStub()
        let usageDesktop = ClaudeCLIUsage(
            runner: { await CLIStub().run($0, $1) },
            grantsClient: tokenClient { _ in await desktopSeq.next() },
            desktopResets: { _, _ in desktopState.current }
        )
        await usageDesktop.refreshNow([account], timeZone: .current, now: { t0 })
        XCTAssertTrue(ClaudeDesktopResetCacheTests.card(usageDesktop.section(accounts: [account], now: t0, timeZone: .current)?.section.stats ?? [], 0).hasPrefix("利用可能 1件|"))

        desktopState.set(ClaudeDesktopResetCache.Reading(
            outcome: .loaded([]), observedAt: t0.addingTimeInterval(600), organization: "11111111-2222-4333-8444-555555555555"
        ))
        // At t0 + 3000s (40 min after Desktop 0-ticket observation): Desktop negative is stale, OAuth hits 429.
        // The older t0 OAuth ticket must NOT resurrect.
        let tLater = t0.addingTimeInterval(3000)
        await usageDesktop.refreshNow([account], timeZone: .current, now: { tLater })
        let afterStaleDesktop = ClaudeDesktopResetCacheTests.card(usageDesktop.section(accounts: [account], now: tLater, timeZone: .current)?.section.stats ?? [], 0)
        XCTAssertTrue(afterStaleDesktop.hasPrefix("未確認|取得制限中"), afterStaleDesktop)

        // Case C (S1 + S4): While OAuth is still .loaded (inside 900s cooldown), a newer Desktop 0-ticket
        // observation is already visible when onChange fires, and even if that Desktop cache later vanishes,
        // the older .loaded OAuth ticket must NOT resurrect.
        let org1 = "11111111-2222-4333-8444-555555555555"
        let org2 = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        let s1Seq = SequencedResponses([(fableBody, 200, nil)])
        let s1Desktop = DesktopStub()
        let usageS1 = ClaudeCLIUsage(
            runner: { await CLIStub().run($0, $1) },
            grantsClient: tokenClient { _ in await s1Seq.next() },
            desktopResets: { _, _ in s1Desktop.current }
        )
        await usageS1.refreshNow([account], timeZone: .current, now: { t0 })
        s1Desktop.set(ClaudeDesktopResetCache.Reading(outcome: .loaded([]), observedAt: t0.addingTimeInterval(120), organization: org1))
        let observedOnChange = CardCapture()
        usageS1.setOnChange {
            let stats = usageS1.cachedSection(accounts: [account], now: t0.addingTimeInterval(180), timeZone: .current)?.section.stats ?? []
            observedOnChange.record(ClaudeDesktopResetCacheTests.card(stats, 0))
        }
        await usageS1.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(180) })
        XCTAssertEqual(observedOnChange.last, "利用可能 0件|Claude Desktop・09:02 JST 確認|")
        usageS1.setOnChange(nil)
        s1Desktop.set(nil)
        await usageS1.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(240) })
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(usageS1.cachedSection(accounts: [account], now: t0.addingTimeInterval(240), timeZone: .current)?.section.stats ?? [], 0),
            "未確認|取得中|"
        )

        // Case D (S2): Organization switch observed via Desktop while CLI usage fails clears previous org's
        // OAuth tickets/timestamp without bypassing OAuth cooldown.
        let cliFails = FailToggle()
        let s2Calls = GrantCallLog()
        let s2Desktop = DesktopStub()
        s2Desktop.set(ClaudeDesktopResetCache.Reading(outcome: .loaded([]), observedAt: t0.addingTimeInterval(-60), organization: org1))
        let usageS2 = ClaudeCLIUsage(
            runner: { args, env in
                if cliFails.enabled { return .init(terminationStatus: 1, stdout: Data(), stderr: Data("err".utf8)) }
                return await CLIStub().run(args, env)
            },
            grantsClient: tokenClient { req in s2Calls.record(req); return (fableBody, 200, nil) },
            desktopResets: { _, _ in s2Desktop.current }
        )
        await usageS2.refreshNow([account], timeZone: .current, now: { t0 })
        XCTAssertEqual(s2Calls.count, 1)
        XCTAssertTrue(ClaudeDesktopResetCacheTests.card(usageS2.cachedSection(accounts: [account], now: t0, timeZone: .current)?.section.stats ?? [], 0).hasPrefix("利用可能 1件|"))
        cliFails.enabled = true
        s2Desktop.set(ClaudeDesktopResetCache.Reading(outcome: .loaded([]), observedAt: t0.addingTimeInterval(-30), organization: org2))
        await usageS2.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(120) })
        XCTAssertEqual(s2Calls.count, 1, "OAuth cooldown preserved across organization switch")
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(usageS2.cachedSection(accounts: [account], now: t0.addingTimeInterval(120), timeZone: .current)?.section.stats ?? [], 0),
            "利用可能 0件|Claude Desktop・08:59 JST 確認|"
        )

        // Case E (S3): Retained held tickets keep returning a display section even if CLI usage cache expires
        // (e.g. after Mac sleep), while keeping accountInventoryComplete false and window fallback disabled.
        let s3Seq = SequencedResponses([(fableBody, 200, nil), (Data(), 429, nil)])
        let usageS3 = ClaudeCLIUsage(
            runner: { await CLIStub().run($0, $1) },
            maxCacheAge: 600,
            grantsClient: tokenClient { _ in await s3Seq.next() }
        )
        await usageS3.refreshNow([account], timeZone: .current, now: { t0 })
        await usageS3.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(901) })
        let afterSleep = try XCTUnwrap(usageS3.cachedSection(accounts: [account], now: t0.addingTimeInterval(2000), timeZone: .current)?.section)
        XCTAssertEqual(afterSleep.accountInventoryComplete, false)
        XCTAssertFalse(afterSleep.allowsAccountWindowFallback)
        XCTAssertTrue(ClaudeDesktopResetCacheTests.card(afterSleep.stats, 0).hasPrefix("利用可能 1件|前回 09:00 JST 確認・取得制限中"))

        // Case F (S7): Organization switch to a new org with NO Desktop cache while CLI usage fails
        // still clears the previous org's OAuth tickets and preserves OAuth cooldown.
        let s7CliFails = FailToggle()
        let s7Calls = GrantCallLog()
        let s7Org = OrgStub(org1)
        let usageS7 = ClaudeCLIUsage(
            runner: { args, env in
                if s7CliFails.enabled { return .init(terminationStatus: 1, stdout: Data(), stderr: Data("err".utf8)) }
                return await CLIStub().run(args, env)
            },
            grantsClient: tokenClient { req in s7Calls.record(req); return (fableBody, 200, nil) },
            desktopResets: { _, _ in nil },
            organizationProbe: { _ in s7Org.current }
        )
        await usageS7.refreshNow([account], timeZone: .current, now: { t0 })
        XCTAssertEqual(s7Calls.count, 1)
        XCTAssertTrue(ClaudeDesktopResetCacheTests.card(usageS7.cachedSection(accounts: [account], now: t0, timeZone: .current)?.section.stats ?? [], 0).hasPrefix("利用可能 1件|"))
        s7CliFails.enabled = true
        s7Org.set(org2)
        await usageS7.refreshNow([account], timeZone: .current, now: { t0.addingTimeInterval(120) })
        XCTAssertEqual(s7Calls.count, 1, "OAuth cooldown preserved when switching to org without Desktop cache")
        XCTAssertEqual(
            ClaudeDesktopResetCacheTests.card(usageS7.cachedSection(accounts: [account], now: t0.addingTimeInterval(120), timeZone: .current)?.section.stats ?? [], 0),
            "未確認|取得中|"
        )
    }

    func testClaudePanelRowCarriesKindLabelsNoExpiryAndNotUsableNowTickets() throws {
        let dec2026 = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T02:30:00Z"))
        let grants = [
            ClaudeResetGrant(kind: .fable, resetsLeft: 1,
                             endsAt: ISO8601DateFormatter().date(from: "2027-03-09T07:59:00Z"),
                             paused: false, usableNow: true),
            ClaudeResetGrant(kind: .full, resetsLeft: 1,
                             endsAt: ISO8601DateFormatter().date(from: "2027-04-01T00:00:00Z"),
                             paused: false, usableNow: false),
            ClaudeResetGrant(kind: .session, resetsLeft: 1, endsAt: nil, paused: false, usableNow: true)
        ]
        let stats = ClaudeResetGrantsClient.stats(for: .loaded(grants), accountIndex: 0,
                                                  now: dec2026, calendar: tokyoCalendar())
        let section = ProviderSection(provider: .claude, windows: [], stats: stats, failureText: nil)
        let row = try XCTUnwrap(ServiceRowModel.rows(for: section).first)
        XCTAssertEqual(row.ticketCount, 3)
        XCTAssertEqual(row.ticketItems.count, 3)
        XCTAssertEqual(row.ticketItems.map(\.title), ["Fableリセット", "完全リセット", "5時間リセット"])
        XCTAssertEqual(row.ticketItems.map(\.usableNow), [true, false, true])
        XCTAssertNotNil(row.ticketItems[0].expiresAt)
        XCTAssertNotNil(row.ticketItems[1].expiresAt)
        XCTAssertNil(row.ticketItems[2].expiresAt)
    }
}

private final class CardCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func record(_ value: String) { lock.lock(); values.append(value); lock.unlock() }
    var last: String? { lock.lock(); defer { lock.unlock() }; return values.last }
}

private final class FailToggle: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
}

private final class OrgStub: @unchecked Sendable {
    private let lock = NSLock()
    private var org: String?
    init(_ initial: String?) { self.org = initial }
    var current: String? { lock.lock(); defer { lock.unlock() }; return org }
    func set(_ value: String?) { lock.lock(); org = value; lock.unlock() }
}

private actor SequencedResponses {
    private let responses: [(Data, Int, String?)]
    private var index = 0
    var calls: Int { index }

    init(_ responses: [(Data, Int, String?)]) { self.responses = responses }

    func next() -> (Data, Int, String?) {
        let value = responses[min(index, responses.count - 1)]
        index += 1
        return value
    }
}

private final class DesktopStub: @unchecked Sendable {
    private let lock = NSLock()
    private var reading: ClaudeDesktopResetCache.Reading?
    var current: ClaudeDesktopResetCache.Reading? {
        lock.lock(); defer { lock.unlock() }; return reading
    }
    func set(_ value: ClaudeDesktopResetCache.Reading?) {
        lock.lock(); reading = value; lock.unlock()
    }
}

final class ClaudeGrantsLiveTests: XCTestCase {
    func testLiveGrantsPrintSummaryOnly() async throws {
        guard ProcessInfo.processInfo.environment["USAGERINGS_CLAUDE_GRANTS_LIVE"] == "1" else {
            throw XCTSkip("Set USAGERINGS_CLAUDE_GRANTS_LIVE=1 on a logged-in Mac")
        }
        let client = ClaudeResetGrantsClient.live()
        for account in ClaudeCLIAccountSettings.load() {
            let outcome = await client.fetch(configDir: account.configDir)
            let name: String
            var tickets: [ClaudeResetGrant] = []
            switch outcome {
            case .loaded(let grants):
                name = "loaded"
                tickets = grants.filter { $0.resetsLeft > 0 && !$0.paused }
            case .notOffered: name = "notOffered"
            case .notLoggedIn: name = "notLoggedIn"
            case .loginExpired: name = "loginExpired"
            case .unauthorized: name = "unauthorized"
            case .rateLimited: name = "rateLimited"
            case .httpFailure(let status): name = "httpFailure(\(status))"
            case .transportFailure: name = "transportFailure"
            case .malformed: name = "malformed"
            }
            let count = tickets.reduce(0) { $0 + $1.resetsLeft }
            let kinds = Set(tickets.map { "\($0.kind)" }).sorted().joined(separator: ",")
            let earliest = tickets.compactMap(\.endsAt).min().map { ISO8601DateFormatter().string(from: $0) } ?? "none"
            print("Claude grants \(account.label): \(name); tickets \(count); kinds \(kinds); earliest \(earliest)")
        }
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []
    func record(_ request: URLRequest) {
        lock.lock()
        stored.append(request)
        lock.unlock()
    }
    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
    var last: URLRequest? { requests.last }
}

private final class GrantCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var dirs: [String?] = []
    func record(_ request: URLRequest) {
        lock.lock()
        requests.append(request)
        lock.unlock()
    }
    func record(configDir: String?) {
        lock.lock()
        dirs.append(configDir)
        lock.unlock()
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }
    var seenDirs: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return dirs
    }
}

private actor CLIStub {
    func run(_ arguments: [String], _ environment: [String: String]?) async -> CodexUsageService.CommandResult {
        CodexUsageService.CommandResult(
            terminationStatus: 0,
            stdout: Data("""
            [{"provider":"claude","source":"claude","usage":{"primary":{"usedPercent":30,"windowMinutes":300,"resetsAt":"2026-10-30T07:50:00Z"},"secondary":{"usedPercent":72,"windowMinutes":10080,"resetsAt":"2026-11-02T00:00:00Z"}}}]
            """.utf8),
            stderr: Data()
        )
    }
}

private actor LoginChangeStub {
    private var count = 0
    func run() -> CodexUsageService.CommandResult {
        defer { count += 1 }
        if count >= 3 {
            return CodexUsageService.CommandResult(terminationStatus: 1, stdout: Data(), stderr: Data("not logged in".utf8))
        }
        let email = count == 0 ? "first@example.test" : "second@example.test"
        return CodexUsageService.CommandResult(terminationStatus: 0, stdout: Data("""
        [{"provider":"claude","usage":{"identity":{"accountEmail":"\(email)"},"primary":{"usedPercent":30,"windowMinutes":300},"secondary":{"usedPercent":72,"windowMinutes":10080}}}]
        """.utf8), stderr: Data())
    }
}
