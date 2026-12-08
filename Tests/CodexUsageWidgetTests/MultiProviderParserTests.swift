import XCTest
@testable import CodexUsageWidget

final class MultiProviderParserTests: XCTestCase {
    func testAntigravityOfflineUnknownQuotaDoesNotBecomeFullRing() {
        let payload = #"[{"provider":"antigravity","source":"offline","usage":{"extraRateWindows":[{"title":"Offline","usageKnown":false,"window":{"usedPercent":0}}]}}]"#
        XCTAssertThrowsError(try parse(payload, provider: .antigravity)) { error in
            XCTAssertEqual(error as? MultiProviderParser.ParseError, .noWindows)
        }
    }

    func testAntigravityKeepsKnownQuotaAlongsideUnknownOfflineData() throws {
        let payload = #"[{"provider":"antigravity","usage":{"extraRateWindows":[{"title":"Offline","usageKnown":false,"window":{"usedPercent":0}},{"title":"Known","usageKnown":true,"window":{"usedPercent":25}},{"title":"Legacy","window":{"usedPercent":50}}]}}]"#
        let section = try parse(payload, provider: .antigravity)
        XCTAssertEqual(section.windows.map(\.title), ["Known", "Legacy"])
        XCTAssertEqual(section.windows.map(\.leftPercent), [75, 50])
    }

    func testZaiShapeParsesWindowsWithExtras() throws {
        let section = try parse(
            """
            [
              {
                "provider": "zai",
                "usage": {
                  "primary": { "usedPercent": 10, "windowMinutes": 300, "resetsAt": "2026-10-16T15:52:28Z" },
                  "secondary": { "usedPercent": null, "windowMinutes": null, "resetsAt": null },
                  "tertiary": null,
                  "extraRateWindows": [
                    { "title": "MCP", "window": { "usedPercent": 0.4, "windowMinutes": 43200, "resetsAt": "2026-11-04T05:08:05Z" } }
                  ]
                }
              }
            ]
            """,
            provider: .zai,
            now: fixedNow,
            timeZone: utc
        )

        XCTAssertEqual(section.provider, .zai)
        XCTAssertEqual(section.windows.map(\.title), ["5h", "MCP"])
        XCTAssertEqual(section.windows.map(\.leftPercent), [90, 99.6])
        XCTAssertEqual(section.windows[0].resetText, "Resets 10/17 00:52 (3h52m)")
        XCTAssertNil(section.failureText)
        XCTAssertNil(section.windows[0].detailText)
        XCTAssertNil(section.windows[0].markerPercent)
    }

    func testClaudeShapeParsesFiveHourAndWeekly() throws {
        let section = try parse(
            """
            [
              {
                "provider": "claude",
                "usage": {
                  "primary": { "usedPercent": 21, "windowMinutes": 300, "resetsAt": "2026-10-16T14:39:59Z" },
                  "secondary": { "usedPercent": 36, "windowMinutes": 10080, "resetsAt": "2026-10-21T16:59:59Z" }
                }
              }
            ]
            """,
            provider: .claude,
            now: fixedNow,
            timeZone: utc
        )

        XCTAssertEqual(section.windows.map(\.title), ["5h", "Weekly"])
        XCTAssertEqual(section.windows.map(\.leftPercent), [79, 64])
        XCTAssertEqual(section.windows[0].resetText, "Resets 10/16 23:39 (2h39m)")
        XCTAssertEqual(section.windows[1].resetText, "Resets 10/22 01:59 (5d4h)")
    }

    func testEntryErrorFailsClosed() {
        XCTAssertThrowsError(
            try parse(
                #"[{"provider":"zai","error":{"code":1,"kind":"provider","message":"synthetic-sensitive-message"}}]"#,
                provider: .zai
            )
        )
    }

    func testNoUsableWindowThrows() {
        XCTAssertThrowsError(
            try parse(
                #"[{"provider":"claude","usage":{"primary":{"usedPercent":null},"secondary":null}}]"#,
                provider: .claude
            )
        )
    }

    func testUnreportedMiddleWindowIsSkipped() throws {
        let section = try parse(
            #"[{"provider":"zai","usage":{"primary":{"usedPercent":10,"windowMinutes":300},"secondary":{"usedPercent":null},"tertiary":{"usedPercent":5,"windowMinutes":43200}}}]"#,
            provider: .zai
        )

        XCTAssertEqual(section.windows.map(\.title), ["5h", "Monthly"])
    }

    func testUnknownWindowMinutesFallsBackToQuota() throws {
        let section = try parse(
            #"[{"provider":"claude","usage":{"primary":{"usedPercent":10,"windowMinutes":1337}}}]"#,
            provider: .claude
        )

        XCTAssertEqual(section.windows.map(\.title), ["Quota"])
    }

    func testResetDescriptionUsedWhenResetsAtMissing() throws {
        let section = try parse(
            #"[{"provider":"claude","usage":{"primary":{"usedPercent":10,"windowMinutes":300,"resetDescription":"Resets later"}}}]"#,
            provider: .claude
        )

        XCTAssertEqual(section.windows[0].resetText, "Resets later")
    }

    func testAntigravityEpochZeroResetsAtIsSanitizedAndStaysRetainable() throws {
        let json = """
        [{
            "provider": "antigravity",
            "usage": {
                "primary": {"usedPercent": 3, "windowMinutes": 10080, "resetsAt": "2026-10-19T12:00:00Z"},
                "extraRateWindows": [
                    {"title": "Gemini 5-hour", "window": {"usedPercent": 10, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "Gemini weekly", "window": {"usedPercent": 3, "windowMinutes": 10080, "resetsAt": "2026-10-19T12:00:00Z"}},
                    {"title": "Claude/GPT 5-hour", "window": {"usedPercent": 0, "windowMinutes": 300, "resetsAt": "1970-01-01T00:00:00Z", "resetDescription": "Resets 1/1 09:00"}},
                    {"title": "Claude/GPT weekly", "window": {"usedPercent": 0, "windowMinutes": 10080, "resetsAt": "1970-01-01T09:00:00Z"}}
                ]
            }
        }]
        """
        let section = try parse(json, provider: .antigravity, now: fixedNow, timeZone: utc)
        XCTAssertEqual(section.windows.count, 4)

        let gemini5h = try XCTUnwrap(section.windows.first { $0.title == "Gemini 5-hour" })
        XCTAssertNotNil(gemini5h.resetAt)

        for title in ["Claude/GPT 5-hour", "Claude/GPT weekly"] {
            var unused = try XCTUnwrap(section.windows.first { $0.title == title })
            XCTAssertNil(unused.resetAt, title)
            XCTAssertEqual(unused.resetText, "Reset pending", title)
            XCTAssertFalse(unused.resetText.contains("1/1"), title)
            XCTAssertNil(RingResetFormat.date(fromResetText: unused.resetText, now: fixedNow, sourceTimeZone: utc), title)
            unused.observedAt = fixedNow
            XCTAssertTrue(unused.isRetainable(at: fixedNow.addingTimeInterval(60)), title)
        }

        let pastSection = try parse(
            #"[{"provider":"claude","usage":{"primary":{"usedPercent":10,"windowMinutes":300,"resetsAt":"2026-10-15T12:00:00Z"}}}]"#,
            provider: .claude,
            now: fixedNow,
            timeZone: utc
        )
        XCTAssertNotNil(pastSection.windows[0].resetAt)

        let rows = ServiceRowModel.rows(for: section)
        XCTAssertEqual(rows.map(\.name), ["Gemini", "Claude/GPT"])
        let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: fixedNow)
        let bars = CollapsedUsageBar.bars(for: snapshot).filter { $0.provider == .antigravity }
        XCTAssertEqual(bars.map(\.id), ["antigravity-Gemini Models", "antigravity-Claude and GPT models"])
        XCTAssertTrue(bars.allSatisfy { $0.limit != nil })
    }

    func testAntigravityPerModelFallbackCollapsesIntoCanonicalPoolsWithoutExtraRings() throws {
        // Reproduces CodexBar's "Antigravity quota summary unavailable; falling back to model quotas"
        // where 14+ individual model windows are returned instead of the 2 summary pools.
        let json = """
        [{
            "provider": "antigravity",
            "usage": {
                "extraRateWindows": [
                    {"title": "Gemini 3 Pro (High)", "window": {"usedPercent": 58, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "Gemini 3 Pro (Low)", "window": {"usedPercent": 58, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "Gemini 3 Flash", "window": {"usedPercent": 20, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "Claude Sonnet 4.5", "window": {"usedPercent": 58, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "Claude Opus 4.6 (Thinking)", "window": {"usedPercent": 58, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "GPT-OSS 120B (Medium)", "window": {"usedPercent": 58, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}},
                    {"title": "Unknown Model X", "window": {"usedPercent": 58, "windowMinutes": 300, "resetsAt": "2026-10-16T16:00:00Z"}}
                ]
            }
        }]
        """
        let section = try parse(json, provider: .antigravity, now: fixedNow, timeZone: utc)
        let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: fixedNow)
        let bars = CollapsedUsageBar.bars(for: snapshot).filter { $0.provider == .antigravity }

        XCTAssertEqual(bars.map(\.id), ["antigravity-Gemini Models", "antigravity-Claude and GPT models"])
        let gemini = try XCTUnwrap(bars.first { $0.id == "antigravity-Gemini Models" })
        let claudeGPT = try XCTUnwrap(bars.first { $0.id == "antigravity-Claude and GPT models" })
        XCTAssertEqual(gemini.limit?.percentInt, 42)
        XCTAssertEqual(claudeGPT.limit?.percentInt, 42)
    }

    private func parse(
        _ json: String,
        provider: ProviderID,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) throws -> ProviderSection {
        try MultiProviderParser.parse(Data(json.utf8), provider: provider, now: now, timeZone: timeZone)
    }

    private var fixedNow: Date {
        ISO8601DateFormatter().date(from: "2026-10-16T12:00:00Z")!
    }

    private var utc: TimeZone {
        TimeZone(identifier: "UTC")!
    }
}
