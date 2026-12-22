import XCTest
import os
@testable import CodexUsageWidget

final class DirectUsageClientTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_797_910_000)

    private static func claudeBody(five: String = "19", fiveReset: String = "\"2026-12-22T06:30:00+00:00\"",
                                   scoped: String = #"{"kind":"weekly_scoped","percent":3,"percent_precise":2.5,"resets_at":"2026-12-25T00:00:00.123456+00:00","scope":{"model":{"display_name":"Fable"}}}"#) -> Data {
        Data("""
        {"five_hour":{"utilization":\(five),"resets_at":\(fiveReset)},
         "seven_day":{"utilization":60,"utilization_precise":59.6,"resets_at":"2026-12-25T00:00:00+00:00"},
         "limits":[{"kind":"session","percent":19},{"kind":"weekly_all","percent":60},\(scoped)],
         "cedar_ember":{"eligible":true,"grants":[]}}
        """.utf8)
    }

    private static func zaiBody(code: Int = 200, success: Bool = true, monthlyUsage: String = "1000",
                                weekly: String = #"{"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":32,"nextResetTime":1798156800000},"#) -> Data {
        Data("""
        {"code":\(code),"success":\(success),"data":{"limits":[
          {"type":"TIME_LIMIT","unit":5,"number":1,"usage":\(monthlyUsage),"currentValue":136,"percentage":13,"nextResetTime":1798761600000},
          \(weekly)
          {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":1,"nextResetTime":1797920000000}
        ]}}
        """.utf8)
    }

    func testClaudeResponseParsesIntoCodexBarShape() throws {
        let section = try XCTUnwrap(DirectUsageParser.claude(Self.claudeBody(), observedAt: Self.now))
        XCTAssertEqual(section.windows.map(\.title), ["5h", "Weekly", "Fable only"])
        XCTAssertEqual(section.windows.map(\.leftPercent), [81, 100 - 59.6, 97.5])
        XCTAssertEqual(section.windows.map(\.observedAt), [Self.now, Self.now, Self.now])
        XCTAssertEqual(section.windows[0].resetAt, ISO8601DateFormatter().date(from: "2026-12-22T06:30:00Z"))
        XCTAssertNotNil(section.windows[2].resetAt)
        XCTAssertNil(section.failureText)
    }

    func testClaudeResponseWithBadOrMissingWindowsFails() {
        for body in [
            Self.claudeBody(five: "101"), Self.claudeBody(five: "-1"), Self.claudeBody(five: "true"),
            Self.claudeBody(five: "null"), Self.claudeBody(fiveReset: "\"soon\""),
            Self.claudeBody(scoped: #"{"kind":"weekly_scoped","percent":3}"#),
            Data(#"{"seven_day":{"utilization":1}}"#.utf8), Data(#"{"five_hour":{"utilization":1}}"#.utf8),
            Data("<html>".utf8),
        ] {
            XCTAssertNil(DirectUsageParser.claude(body, observedAt: Self.now), String(decoding: body, as: UTF8.self))
        }
        XCTAssertNotNil(DirectUsageParser.claude(Self.claudeBody(five: "0", fiveReset: "null"), observedAt: Self.now))
    }

    func testZaiResponseParsesIntoCodexBarShape() throws {
        let section = try XCTUnwrap(DirectUsageParser.zai(Self.zaiBody(), observedAt: Self.now))
        XCTAssertEqual(section.windows.map(\.title), ["5h", "Weekly", "MCP"])
        XCTAssertEqual(section.windows.map(\.leftPercent), [99, 68, 86.4])
        XCTAssertEqual(section.windows[0].resetAt, Date(timeIntervalSince1970: 1_797_920_000))
        XCTAssertEqual(section.windows.map(\.observedAt), [Self.now, Self.now, Self.now])
        XCTAssertEqual(section.accounts.map(\.id), [AccountID.singleton(.zai)])
        let fallback = try XCTUnwrap(DirectUsageParser.zai(Self.zaiBody(monthlyUsage: "0"), observedAt: Self.now))
        XCTAssertEqual(fallback.windows.last?.leftPercent, 87)
    }

    func testZaiFailureShapesFail() {
        for body in [
            Self.zaiBody(code: 500), Self.zaiBody(success: false), Self.zaiBody(weekly: ""),
            Self.zaiBody(weekly: #"{"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":120},"#),
            Self.zaiBody(monthlyUsage: "10"),
            Data("{}".utf8),
        ] {
            XCTAssertNil(DirectUsageParser.zai(body, observedAt: Self.now), String(decoding: body, as: UTF8.self))
        }
    }

    private final class Harness: Sendable {
        struct State {
            var now = DirectUsageClientTests.now
            var token = "token-one"
            var status = 200
            var retryAfter: String?
            var body = DirectUsageClientTests.claudeBody(fiveReset: "\"2030-01-01T00:00:00Z\"")
            var requests: [URLRequest] = []
        }
        let state = OSAllocatedUnfairLock(initialState: State())

        var client: DirectUsageClient {
            DirectUsageClient(
                loadClaudeToken: { [state] _ in state.withLock { $0.token } },
                loadZaiKey: { "zai-key" },
                transport: { [state] request in
                    state.withLock {
                        $0.requests.append(request)
                        return ($0.body, $0.status, $0.retryAfter)
                    }
                },
                now: { [state] in state.withLock { $0.now } })
        }
        func advance(_ seconds: TimeInterval) { state.withLock { $0.now += seconds } }
        var date: Date { state.withLock { $0.now } }
        var count: Int { state.withLock { $0.requests.count } }
    }

    func testClaudeRequestUsesTheResetTicketHeadersAndDestination() async throws {
        let harness = Harness()
        _ = await harness.client.claude(configDir: nil)
        let request = try XCTUnwrap(harness.state.withLock { $0.requests.first })
        XCTAssertEqual(request.url, ClaudeResetGrantsClient.endpoint)
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-one")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "oauth-2025-04-20")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), ClaudeResetGrantsClient.userAgent)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
    }

    func testClaudeMinimumIntervalKeepsTheOriginalObservationTime() async {
        let harness = Harness()
        let client = harness.client
        let first = await client.claude(configDir: nil)
        harness.advance(119)
        let cached = await client.claude(configDir: nil)
        XCTAssertEqual(harness.count, 1)
        XCTAssertEqual(cached?.windows.map(\.observedAt), first?.windows.map(\.observedAt))
        XCTAssertEqual(cached?.windows.first?.observedAt, Self.now)
        harness.advance(1)
        let fresh = await client.claude(configDir: nil)
        XCTAssertEqual(harness.count, 2)
        XCTAssertEqual(fresh?.windows.first?.observedAt, Self.now + 120)
    }

    func testClaudePassedResetOrNewTokenRefetchesInsideTheInterval() async {
        let harness = Harness()
        let client = harness.client
        harness.state.withLock { $0.body = Self.claudeBody(fiveReset: "\"2026-12-22T01:00:00Z\"") }
        let reset = ISO8601DateFormatter().date(from: "2026-12-22T01:00:00Z")!
        harness.state.withLock { $0.now = reset - 30 }
        _ = await client.claude(configDir: nil)
        harness.advance(60)
        _ = await client.claude(configDir: nil)
        XCTAssertEqual(harness.count, 2)

        harness.state.withLock { $0.token = "token-two"; $0.status = 500 }
        let other = await client.claude(configDir: nil)
        XCTAssertNil(other, "another token never gets the previous login's cache")
        XCTAssertEqual(harness.count, 3)
        let again = await client.claude(configDir: nil)
        XCTAssertNil(again)
        XCTAssertEqual(harness.count, 3)
    }

    func testClaudeRateLimitPausesDirectReads() async {
        for (retryAfter, pause) in [(nil, 300.0), ("600", 600), ("999999", 1800)] as [(String?, Double)] {
            let harness = Harness()
            let client = harness.client
            harness.state.withLock { $0.status = 429; $0.retryAfter = retryAfter }
            let limited = await client.claude(configDir: nil)
            XCTAssertNil(limited)
            harness.state.withLock { $0.status = 200 }
            harness.advance(pause - 1)
            let paused = await client.claude(configDir: nil)
            XCTAssertNil(paused)
            XCTAssertEqual(harness.count, 1)
            harness.advance(1)
            let resumed = await client.claude(configDir: nil)
            XCTAssertNotNil(resumed)
        }
    }

    func testZaiRequestAndFailures() async throws {
        let harness = Harness()
        harness.state.withLock { $0.body = Self.zaiBody() }
        let loaded = await harness.client.zai()
        XCTAssertNotNil(loaded)
        let request = try XCTUnwrap(harness.state.withLock { $0.requests.first })
        XCTAssertEqual(request.url?.absoluteString, "https://api.z.ai/api/monitor/usage/quota/limit")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer zai-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 10)
        for status in [302, 401, 403, 429, 500] {
            harness.state.withLock { $0.status = status }
            harness.advance(DirectUsageClient.rateLimitDefaultPause)
            let failed = await harness.client.zai()
            XCTAssertNil(failed, "\(status)")
        }
        let throwing = DirectUsageClient(loadClaudeToken: { _ in throw ClaudeOAuthCredential.Failure.expired },
                                         loadZaiKey: { throw ZaiResetTickets.InvalidResponse.invalid },
                                         transport: { _ in XCTFail("no credential, no request"); return (Data(), 200, nil) })
        let noZai = await throwing.zai()
        let noClaude = await throwing.claude(configDir: nil)
        XCTAssertNil(noZai)
        XCTAssertNil(noClaude)
    }

    func testClaudeCacheIsNotUsedForAReadingFromTheFuture() async {
        let harness = Harness()
        let client = harness.client
        _ = await client.claude(configDir: nil)
        harness.advance(-10)
        _ = await client.claude(configDir: nil)
        XCTAssertEqual(harness.count, 2, "a clock moved back must not keep the cache alive")
    }

    func testClaudeRateLimitHoldsTheFallbackForFiveMinutesAtATime() async {
        let harness = Harness()
        let client = harness.client
        harness.state.withLock { $0.status = 429; $0.retryAfter = "1800" }
        for (advance, fallback) in [(0.0, false), (299, false), (1, true), (1, false), (298, false), (1, true)] {
            harness.advance(advance)
            let result = await client.claudeResult(configDir: nil)
            guard case .rateLimited = result else {
                XCTAssertTrue(fallback, "\(harness.date.timeIntervalSince(Self.now))")
                continue
            }
            XCTAssertFalse(fallback, "\(harness.date.timeIntervalSince(Self.now))")
        }
        XCTAssertEqual(harness.count, 1)
    }

    func testClaudeRepeatedRateLimitsDoNotPostponeTheFallback() async {
        let harness = Harness()
        let client = harness.client
        harness.state.withLock { $0.status = 429; $0.retryAfter = "100" }
        var due: [TimeInterval] = []
        for _ in 0..<5 {
            if case .unavailable = await client.claudeResult(configDir: nil) {
                due.append(harness.date.timeIntervalSince(Self.now))
            }
            harness.advance(100)
        }
        XCTAssertEqual(harness.count, 5, "every pause ran out, so each step asked again and got another 429")
        XCTAssertEqual(due, [300])
    }

    func testAShortRetryAfterStillStartsNoImmediateFallback() async {
        let harness = Harness()
        let client = harness.client
        harness.state.withLock { $0.status = 429; $0.retryAfter = "0" }
        for _ in 0..<2 {
            guard case .rateLimited = await client.claudeResult(configDir: nil) else { return XCTFail("fallback at once") }
            harness.advance(30)
        }
    }

    func testAChangedCredentialLiftsThePause() async {
        let harness = Harness()
        let key = OSAllocatedUnfairLock(initialState: "zai-one")
        let client = DirectUsageClient(
            loadClaudeToken: { [state = harness.state] _ in state.withLock { $0.token } },
            loadZaiKey: { key.withLock { $0 } },
            transport: { [state = harness.state] request in
                state.withLock { $0.requests.append(request); return ($0.body, $0.status, $0.retryAfter) }
            },
            now: { [state = harness.state] in state.withLock { $0.now } })
        harness.state.withLock { $0.status = 429 }
        _ = await client.claudeResult(configDir: nil)
        _ = await client.zaiResult()
        guard case .rateLimited = await client.zaiResult() else { return XCTFail("still paused") }
        XCTAssertEqual(harness.count, 2)

        harness.state.withLock { $0.status = 200; $0.token = "token-two" }
        let claude = await client.claude(configDir: nil)
        XCTAssertNotNil(claude)
        harness.state.withLock { $0.body = Self.zaiBody() }
        key.withLock { $0 = "zai-two" }
        let zai = await client.zai()
        XCTAssertNotNil(zai)
        XCTAssertEqual(harness.count, 4)
    }

    func testZaiRateLimitRunsNeitherTheDirectReadNorCodexBar() async throws {
        let harness = Harness()
        let client = harness.client
        harness.state.withLock { $0.status = 429; $0.retryAfter = "600" }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let service = MultiUsageService(commandRunner: { arguments in
            if arguments[2] == "zai" { calls.withLock { $0 += 1 } }
            return .init(terminationStatus: 1, stdout: Data(), stderr: Data())
        }, zaiDirect: { await client.zaiResult() }, retryDelay: 0)
        let disabled = Set(ProviderID.allCases.filter { $0 != .zai })
        for _ in 0..<2 {
            let snapshot = await service.fetchAll(disabled: disabled)
            let section = try XCTUnwrap(snapshot.sections.first { $0.provider == .zai })
            XCTAssertEqual(section.failureReason, .providerError, "temporary, so the last good value is kept")
            XCTAssertTrue(section.failureText?.contains("一時制限中") == true)
            harness.advance(599)
        }
        XCTAssertEqual(calls.withLock { $0 }, 0)
        XCTAssertEqual(harness.count, 1)
        harness.state.withLock { $0.status = 200; $0.body = Self.zaiBody() }
        harness.advance(1)
        let resumed = await service.fetchAll(disabled: disabled)
        XCTAssertEqual(resumed.sections.first { $0.provider == .zai }?.windows.first?.leftPercent, 99)
        XCTAssertEqual(calls.withLock { $0 }, 0)
    }

    func testClaudeRateLimitStartsNoCodexBarForFiveMinutesAndKeepsTheLastValue() async throws {
        let account = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
        let harness = Harness()
        let client = harness.client
        let runs = OSAllocatedUnfairLock(initialState: 0)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let usage = ClaudeCLIUsage(
            runner: { _, _ in runs.withLock { $0 += 1 }; return Self.codexBarResult() },
            loginProbe: { _ in probes.withLock { $0 += 1 }; return .init(status: .loggedIn) },
            direct: { await client.claudeResult(configDir: $0) })
        let start = Self.now
        await usage.refreshNow([account], timeZone: .current, now: { start })

        harness.state.withLock { $0.status = 429; $0.retryAfter = "1800" }
        for offset in [150.0, 225, 449] {
            harness.advance(offset - harness.date.timeIntervalSince(start))
            await usage.refreshNow([account], timeZone: .current, now: { start + offset })
        }
        XCTAssertEqual(runs.withLock { $0 }, 0)
        XCTAssertEqual(probes.withLock { $0 }, 0)
        var section = try XCTUnwrap(usage.section(accounts: [account], now: start + 449, timeZone: .current)).section
        XCTAssertEqual(section.windows.map(\.title), ["5h", "Weekly", "Fable only"])
        XCTAssertEqual(section.accounts[0].failureReason, .providerError, "temporary, never a logout")

        harness.advance(1)
        await usage.refreshNow([account], timeZone: .current, now: { start + 450 })
        XCTAssertEqual(runs.withLock { $0 }, 1, "five minutes after the 429")
        section = try XCTUnwrap(usage.section(accounts: [account], now: start + 450, timeZone: .current)).section
        XCTAssertEqual(section.windows.map(\.leftPercent), [70])
        XCTAssertNil(section.accounts[0].failureReason)

        harness.advance(75)
        await usage.refreshNow([account], timeZone: .current, now: { start + 525 })
        XCTAssertEqual(runs.withLock { $0 }, 1)
        section = try XCTUnwrap(usage.section(accounts: [account], now: start + 525, timeZone: .current)).section
        XCTAssertEqual(section.windows.map(\.leftPercent), [70])
    }

    private static func codexBarResult() -> CodexUsageService.CommandResult {
        .init(terminationStatus: 0, stdout: Data(#"[{"provider":"claude","usage":{"primary":{"usedPercent":30,"windowMinutes":300,"resetsAt":"2030-01-01T00:00:00Z"}}}]"#.utf8), stderr: Data())
    }

    func testClaudeDirectSuccessStartsNoProcessAndFailureFallsBack() async throws {
        let account = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
        let harness = Harness()
        let client = harness.client
        let runs = OSAllocatedUnfairLock(initialState: 0)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        let usage = ClaudeCLIUsage(
            runner: { _, _ in runs.withLock { $0 += 1 }; return Self.codexBarResult() },
            loginProbe: { _ in probes.withLock { $0 += 1 }; return .init(status: .loggedIn) },
            direct: { await client.claudeResult(configDir: $0) })
        let start = Self.now
        await usage.refreshNow([account], timeZone: .current, now: { start })
        XCTAssertEqual(runs.withLock { $0 }, 0)
        XCTAssertEqual(probes.withLock { $0 }, 0)
        var section = try XCTUnwrap(usage.section(accounts: [account], now: start, timeZone: .current)).section
        XCTAssertEqual(section.windows.map(\.title), ["5h", "Weekly", "Fable only"])
        XCTAssertEqual(section.stats.last?.valueText, "Anthropic API · A: /h/.claude-a")

        harness.advance(75)
        await usage.refreshNow([account], timeZone: .current, now: { start + 75 })
        section = try XCTUnwrap(usage.section(accounts: [account], now: start + 75, timeZone: .current)).section
        XCTAssertEqual(section.windows.first?.observedAt, start)
        XCTAssertFalse(section.accounts[0].isStale, "a throttled read is not a failure")

        harness.state.withLock { $0.status = 401 }
        harness.advance(75)
        await usage.refreshNow([account], timeZone: .current, now: { start + 150 })
        XCTAssertEqual(runs.withLock { $0 }, 1)
        XCTAssertEqual(probes.withLock { $0 }, 1)
        section = try XCTUnwrap(usage.section(accounts: [account], now: start + 150, timeZone: .current)).section
        XCTAssertEqual(section.windows.map(\.leftPercent), [70])
        XCTAssertNil(section.accounts[0].failureReason)
        XCTAssertEqual(section.stats.last?.valueText, "CodexBar CLI · A: /h/.claude-a")
    }

    func testTimedOutStatusCheckKeepsCachedValuesAndTicketsUntilTheOrganizationChanges() async throws {
        let account = ClaudeCLIAccount(label: "A", configDir: "/h/.claude-a")
        let status = OSAllocatedUnfairLock(initialState: ClaudeCLIUsage.LoginStatus.loggedIn)
        let organization = OSAllocatedUnfairLock(initialState: "org-one")
        let usage = ClaudeCLIUsage(
            runner: { _, _ in Self.codexBarResult() },
            grantsClient: ClaudeResetGrantsClient(loadToken: { _ in "token" }, transport: { _ in
                (Data(#"{"cedar_ember":{"eligible":true,"grants":[{"resets_left":1}]}}"#.utf8), 200, nil)
            }),
            organizationProbe: { _ in organization.withLock { $0 } },
            loginProbe: { _ in .init(status: status.withLock { $0 }) })
        let start = Self.now
        await usage.refreshNow([account], timeZone: .current, now: { start })
        XCTAssertEqual(ClaudeCLIUsage.loginStatus(.init(terminationStatus: 15, stdout: Data(), stderr: Data(), timedOut: true),
                                                  expectedDir: "/h/.claude-a"), .unavailable)
        status.withLock { $0 = .unavailable }
        await usage.refreshNow([account], timeZone: .current, now: { start + 60 })
        var section = try XCTUnwrap(usage.section(accounts: [account], now: start + 60, timeZone: .current)).section
        XCTAssertEqual(section.windows.map(\.leftPercent), [70])
        XCTAssertTrue(section.stats.contains { $0.title == ClaudeResetGrantsClient.ticketStat })

        organization.withLock { $0 = "org-two" }
        await usage.refreshNow([account], timeZone: .current, now: { start + 120 })
        section = try XCTUnwrap(usage.section(accounts: [account], now: start + 120, timeZone: .current)).section
        XCTAssertTrue(section.windows.isEmpty)
    }

    func testZaiDirectSuccessRunsNoCodexBarAndFailureRunsIt() async throws {
        let calls = OSAllocatedUnfairLock<[[String]]>(initialState: [])
        let direct = DirectUsageParser.zai(Self.zaiBody(), observedAt: Self.now)
        for (answer, expected) in [(direct, 0), (nil, 1)] as [(ProviderSection?, Int)] {
            calls.withLock { $0 = [] }
            let service = MultiUsageService(commandRunner: { arguments in
                if arguments[2] == "zai" { calls.withLock { $0.append(arguments) } }
                return .init(terminationStatus: 0, stdout: Data(#"[{"provider":"zai","usage":{"primary":{"usedPercent":10,"windowMinutes":300}}}]"#.utf8), stderr: Data())
            }, zaiDirect: { answer.map(DirectUsageResult.success) ?? .unavailable }, retryDelay: 0)
            let snapshot = await service.fetchAll(disabled: Set(ProviderID.allCases.filter { $0 != .zai }))
            let section = try XCTUnwrap(snapshot.sections.first { $0.provider == .zai })
            XCTAssertEqual(calls.withLock { $0.count }, expected)
            XCTAssertEqual(section.windows.first?.leftPercent, expected == 0 ? 99 : 90)
        }
    }
}
