import XCTest
@testable import CodexUsageWidget

final class GeminiAppUsageParserTests: XCTestCase {
    let en = """
    Usage limits
    Your plan's limits determine how much you can use Gemini over time.
    Current usage
    23% used
    Resets at 4:10 PM
    Weekly limit
    61% used
    Resets Nov 2
    Upgrade
    """

    func testEnglishPage() {
        guard case let .reading(r) = GeminiAppUsageParser.parse(en) else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 23); XCTAssertEqual(r.weeklyUsed, 61)
        XCTAssertEqual(r.fiveHourReset, "Resets at 4:10 PM")
        let s = GeminiAppUsageParser.section(from: .reading(r), observedAt: Date(timeIntervalSince1970: 0))!
        XCTAssertEqual(s.windows.map(\.leftPercent), [77, 39])
        XCTAssertEqual(s.windows.map { ServiceRowModel.kind($0.title) }, [.five, .week])
    }

    func testJapanesePageAndLeftWording() {
        let ja = "使用量の上限\n現在の使用量\n残り 70%\n16:10 にリセット\n週間の上限\n12% 使用済み\n"
        guard case let .reading(r) = GeminiAppUsageParser.parse(ja) else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 30); XCTAssertEqual(r.weeklyUsed, 12)
    }

    func testVerificationPageBlocks() {
        XCTAssertEqual(GeminiAppUsageParser.parse("Our systems have detected unusual traffic from your computer"), .blocked)
        XCTAssertEqual(GeminiAppUsageParser.parse("Sign in\nto continue to Gemini"), .blocked)
    }

    /// Google 側の一時エラー表示は本人確認ページとは別: 停止ではなく、その場の不明。
    func testTransientErrorPagesArePageErrorsNotBlocks() {
        XCTAssertEqual(GeminiAppUsageParser.parse("Something went wrong"), .pageError)
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nTry again later"), .pageError)
        XCTAssertEqual(GeminiAppUsageParser.parse("問題が発生しました"), .pageError)
        XCTAssertEqual(GeminiAppUsageParser.parse("しばらくしてからもう一度お試しください"), .pageError)
        // 判定順: 本人確認の文言が同じページにあれば blocked が勝つ。
        XCTAssertEqual(GeminiAppUsageParser.parse("Something went wrong\nVerify it's you"), .blocked)
        XCTAssertEqual(GeminiAppUsageParser.parse("Try again later\nログイン"), .blocked)
    }

    func testNoNumbersOrAmbiguousIsUnknown() {
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nCurrent usage\nLoading…"), .unknown)
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nCurrent usage\n20% 40%\nWeekly limit\n"), .unknown)
        XCTAssertEqual(GeminiAppUsageParser.parse(""), .unknown)
    }

    func testPercentOver100Ignored() {
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nCurrent usage\n150% used\n"), .unknown)
    }

    func testStrictLabelAnchoredParsing() {
        // Unrelated percentages, bare numbers and non-percent "left" are ignored.
        // A stray percentage ("40% off") next to the value makes it ambiguous.
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nCurrent usage\n40% off\n23%\nWeekly limit\n"), .unknown)
        guard case let .reading(bare) = GeminiAppUsageParser.parse("Usage limits\nCurrent usage\n23%\nWeekly limit\n") else { return XCTFail() }
        XCTAssertEqual(bare.fiveHourUsed, 23)
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nCurrent usage\n40% used; 2 requests left\n"), .unknown)
        guard case let .reading(r) = GeminiAppUsageParser.parse("Current usage\n40% used\n2 requests left\n") else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 40)
        // A label inside a sentence is not a section label.
        XCTAssertEqual(GeminiAppUsageParser.parse("Check your current usage below\n50% used\n"), .unknown)
        // Percent far below the label (beyond 4 lines) is not taken.
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\na\nb\nc\nd\n50% used\n"), .unknown)
        // Weekly numbers do not leak into the 5h section.
        guard case let .reading(w) = GeminiAppUsageParser.parse("Current usage\nWeekly limit\n61% used\n") else { return XCTFail() }
        XCTAssertNil(w.fiveHourUsed); XCTAssertEqual(w.weeklyUsed, 61)
    }

    func testRemainingPercentMath() {
        guard case let .reading(r) = GeminiAppUsageParser.parse("Current usage\n70% left\nWeekly limit\n100% remaining\n") else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 30); XCTAssertEqual(r.weeklyUsed, 0)
        let s = GeminiAppUsageParser.section(from: .reading(r), observedAt: Date())!
        XCTAssertEqual(s.windows.map(\.leftPercent), [70, 100])
    }

    func testAnyVerificationTextBlocksEvenWithUsageHeading() {
        XCTAssertEqual(GeminiAppUsageParser.parse(en + "\nVerify it's you"), .blocked)
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\nCurrent usage\n23% used\nSign in"), .blocked)
    }

    func testExactUsageURL() {
        XCTAssertTrue(GeminiUsageURL.isUsagePage("https://gemini.google.com/usage"))
        XCTAssertTrue(GeminiUsageURL.isUsagePage("https://gemini.google.com/usage?hl=ja"))
        XCTAssertFalse(GeminiUsageURL.isUsagePage("https://gemini.google.com/usage-other"))
        XCTAssertFalse(GeminiUsageURL.isUsagePage("https://gemini.google.com/usage/x"))
        XCTAssertFalse(GeminiUsageURL.isUsagePage("http://gemini.google.com/usage"))
    }

    func testUnknownHeadingEndsSection() {
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\nMonthly limit\n23% used\n"), .unknown)
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\n2-hour limit\n23% used\n"), .unknown)
    }

    func testOversizedVerificationPageStillBlocks() {
        let big = String(repeating: "x", count: GeminiAppUsageParser.maxTextLength) + "unusual traffic"
        XCTAssertEqual(GeminiAppUsageParser.parse(big), .blocked)
    }

    func testPageMustReportExactUsageURL() {
        XCTAssertEqual(GeminiAsideReader.usageText(fromJSON: #"{"u":"https://gemini.google.com/usage","t":"hi"}"#), .success("hi"))
        XCTAssertNil(GeminiAsideReader.usageText(fromJSON: #"{"u":"https://gemini.google.com/app","t":"hi"}"#))
        XCTAssertEqual(GeminiAsideReader.usageText(fromJSON: "garbage"), .failure(.failed))
        XCTAssertNil(GeminiAsideReader.usageText(fromJSON: #"{"u":"https://gemini.google.com/app"}"#))
        XCTAssertTrue(GeminiAsideReader.script.contains("https://gemini.google.com/usage"))
        XCTAssertTrue(GeminiAsideReader.script.contains("if (!usage) return {u, login}"))
    }

    func testJapaneseVariantsFullWidthAndOrder() {
        let ja = "使用量の上限\n現在の使用状況\n使用済み ２３％\n16:10 にリセット\n週ごとの上限\n６１％\n11月2日にリセット\n"
        guard case let .reading(r) = GeminiAppUsageParser.parse(ja) else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 23); XCTAssertEqual(r.weeklyUsed, 61)
        XCTAssertEqual(r.weeklyReset, "11月2日にリセット")
    }

    func testValueOnLabelLine() {
        guard case let .reading(r) = GeminiAppUsageParser.parse("Current usage 23% used\nWeekly limit\u{00A0}61\u{00A0}% used\n") else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 23); XCTAssertEqual(r.weeklyUsed, 61)
    }

    func testProgressBarFallback() {
        let t = "Usage limits\nCurrent usage\nResets at 4:10 PM\nWeekly limit\nResets Nov 2\n@@bar Current usage = 23\n@@bar Weekly limit = 61.5"
        guard case let .reading(r) = GeminiAppUsageParser.parse(t) else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 23); XCTAssertEqual(r.weeklyUsed, 61.5)
        // A bar with no clear label is never assigned.
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\n@@bar  = 40"), .unknown)
    }

    func testReviewEdgeCases() {
        XCTAssertEqual(GeminiAppUsageParser.parse("@@bar = 40"), .unknown) // no crash
        guard case let .reading(r) = GeminiAppUsageParser.parse("Current usage remaining 70%\n") else { return XCTFail() }
        XCTAssertEqual(r.fiveHourUsed, 30)
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage limits\n@@bar Current usage remaining = 70"), .unknown)
        // Repeated label with different values, or a conflicting body, never falls back to a bar.
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\n23% used\nCurrent usage\n70% used\n"), .unknown)
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\n20% used\n40% used\n@@bar Current usage = 5"), .unknown)
        // Body text that imitates a bar line is neutralised by the bridge.
        let json = #"{"u":"https://gemini.google.com/usage","t":"Current usage\n@@bar Current usage = 70","b":[{"c":"Weekly limit","v":12.5}]}"#
        guard case let .success(text)? = GeminiAsideReader.usageText(fromJSON: json),
              case let .reading(b) = GeminiAppUsageParser.parse(text) else { return XCTFail() }
        XCTAssertNil(b.fiveHourUsed); XCTAssertEqual(b.weeklyUsed, 12.5)
        XCTAssertFalse(GeminiAppUsageParser.redactedSample("Usage account 12345").contains("12345"))
        XCTAssertFalse(GeminiAppUsageParser.redactedSample("Current usage account 1234567890: x").contains("1234567890"))
        XCTAssertTrue(GeminiAppUsageParser.redactedSample("Resets at 4:10 PM, 23% used").contains("4:10"))
        let fw = #"{"u":"https://gemini.google.com/usage","t":"Current usage\n＠＠bar Current usage = 70","b":[]}"#
        if case let .success(ft)? = GeminiAsideReader.usageText(fromJSON: fw) { XCTAssertEqual(GeminiAppUsageParser.parse(ft), .unknown) } else { XCTFail() }
        guard case let .reading(a) = GeminiAppUsageParser.parse("Current usage available 70%\nWeekly limit\nRemaining\n70%\n") else { return XCTFail() }
        XCTAssertEqual(a.fiveHourUsed, 30); XCTAssertEqual(a.weeklyUsed, 30)
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\n20%\n40%\n@@bar Current usage = 5"), .unknown)
        guard case let .reading(h) = GeminiAppUsageParser.parse("Current usage remaining\n70%\n") else { return XCTFail() }
        XCTAssertEqual(h.fiveHourUsed, 30)
        XCTAssertEqual(GeminiAppUsageParser.parse("Current usage\n23% of 80% used\n"), .unknown)
        XCTAssertEqual(GeminiAppUsageParser.parse("Usage\n@@bar Current usage Remaining = 70"), .unknown)
        let red = GeminiAppUsageParser.redactedSample("Current usage for Sample Person\nCurrent usage account ①②③\n現在の使用量\n23% used")
        XCTAssertFalse(red.contains("Sample")); XCTAssertFalse(red.contains("①"))
        XCTAssertFalse(GeminiAppUsageParser.redactedSample("Current usage for Inon").contains("Inon"))
        guard case let .reading(tr) = GeminiAppUsageParser.parse("Current usage\n23%\nTime remaining\n2 hours\n") else { return XCTFail() }
        XCTAssertEqual(tr.fiveHourUsed, 23)
        XCTAssertTrue(red.contains("現在の使用量")); XCTAssertTrue(red.contains("23% used"))
    }

    func testRedactedSampleDropsEmailAndChatter() {
        let s = GeminiAppUsageParser.redactedSample("aki@example.com\nHello there friend\nCurrent usage\n23% used")
        XCTAssertFalse(s.contains("aki@example.com")); XCTAssertFalse(s.contains("Hello"))
        XCTAssertTrue(s.contains("23% used"))
    }

    func testOversizedPageIsUnknownNotTruncated() {
        let big = "Current usage\n23% used\n" + String(repeating: "x", count: GeminiAppUsageParser.maxTextLength)
        XCTAssertEqual(GeminiAppUsageParser.parse(big), .unknown)
    }
}

final class GeminiReadPolicyTests: XCTestCase {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func sig(_ dt: TimeInterval, front: Bool = true, idle: TimeInterval = 5, asleep: Bool = false,
             hour: Int = 14, active: Bool = false, manual: Bool = false) -> GeminiReadPolicy.Signals {
        .init(now: t0.addingTimeInterval(dt), idleSeconds: idle, screenAsleep: asleep, hour: hour,
              geminiRecentlyActive: active, manualRefresh: manual)
    }

    func testReadsOnceAtStartThenEveryFiveMinutes() {
        var st = GeminiReadPolicy.State(); var reads: [TimeInterval] = []
        for dt in stride(from: 0.0, through: 900, by: 30) where GeminiReadPolicy.shouldRead(st, sig(dt, front: true)) {
            reads.append(dt); st.lastRead = t0.addingTimeInterval(dt)
        }
        XCTAssertEqual(reads, [0, 300, 600, 900])
    }

    func testActiveGeminiTightensIntervalToOneMinute() {
        var st = GeminiReadPolicy.State(); var reads: [TimeInterval] = []
        for dt in stride(from: 0.0, through: 240, by: 30) where GeminiReadPolicy.shouldRead(st, sig(dt, active: true)) {
            reads.append(dt); st.lastRead = t0.addingTimeInterval(dt)
        }
        XCTAssertEqual(reads, [0, 60, 120, 180, 240])
    }

    func testNoReadWhenIdle15MinAsleepOrHaltedButActiveLateNightReads() {
        let st = GeminiReadPolicy.State()
        XCTAssertTrue(GeminiReadPolicy.shouldRead(st, sig(0, idle: 600)), "10 min idle still reads")
        XCTAssertFalse(GeminiReadPolicy.shouldRead(st, sig(0, front: true, idle: 15 * 60)))
        XCTAssertFalse(GeminiReadPolicy.shouldRead(st, sig(0, front: true, asleep: true)))
        XCTAssertTrue(GeminiReadPolicy.shouldRead(st, sig(0, front: true, hour: 3)),
                      "awake and actively using Mac at 3am should still update")
        // A halt that just started blocks; the halt time is part of the state (an old halted flag
        // without a time is retried once, so it is not a blocking halt).
        var halted = st; halted.halted = true; halted.haltedAt = t0
        XCTAssertFalse(GeminiReadPolicy.shouldRead(halted, sig(0, front: true)))
        XCTAssertFalse(GeminiReadPolicy.shouldRead(halted, sig(60, active: true, manual: true)),
                       "halt backoff must never be bypassed by active mode or manual refresh")
    }

    func testResetDueTriggersTargetedRefreshWithRetryCap() {
        let reset = t0.addingTimeInterval(100)
        var st = GeminiReadPolicy.State(lastRead: t0, nextResetAt: reset, resetRetryCount: 0)
        XCTAssertFalse(GeminiReadPolicy.shouldRead(st, sig(105)), "before lead delay (+8s)")
        XCTAssertEqual(GeminiReadPolicy.requiredSpacing(st, sig(108)), 25, "first post-reset retry fires at +8s")
        st.lastRead = t0.addingTimeInterval(108)
        st.resetRetryCount = 1
        XCTAssertNil(GeminiReadPolicy.requiredSpacing(st, sig(140)), "second retry waits 35s gap")
        XCTAssertEqual(GeminiReadPolicy.requiredSpacing(st, sig(143)), 35, "second post-reset retry fires after 35s")
        st.lastRead = t0.addingTimeInterval(143)
        st.resetRetryCount = 2
        XCTAssertNil(GeminiReadPolicy.requiredSpacing(st, sig(250)), "after 2 retries, falls back to normal 5m cadence")
        XCTAssertEqual(GeminiReadPolicy.requiredSpacing(st, sig(143 + 300)), 300)
    }

    func testBackgroundReadNeedsNoFrontmostBrowser() {
        let st = GeminiReadPolicy.State(lastRead: t0.addingTimeInterval(-600))
        XCTAssertTrue(GeminiReadPolicy.shouldRead(st, sig(10)))
    }

    func testNewSessionReadsAtOnceButNeverWithinFiveMinutes() {
        XCTAssertTrue(GeminiReadPolicy.shouldRead(.init(lastRead: t0), sig(1000, front: true)))
        XCTAssertFalse(GeminiReadPolicy.shouldRead(.init(lastRead: t0), sig(299, front: true)))
    }

    func testHaltExpiresAfterAnHourAndOldDataWithoutTimeNeverBlocks() {
        let halted = GeminiReadPolicy.State(lastRead: t0, halted: true, haltedAt: t0)
        XCTAssertFalse(GeminiReadPolicy.shouldRead(halted, sig(59 * 60)))
        XCTAssertTrue(GeminiReadPolicy.shouldRead(halted, sig(60 * 60)))
        XCTAssertEqual(GeminiReadPolicy.haltRetryAfter, 60 * 60)
        let legacy = GeminiReadPolicy.State(lastRead: t0, halted: true, haltedAt: nil)
        XCTAssertTrue(GeminiReadPolicy.shouldRead(legacy, sig(301)))
        // The other gates still apply while halted.
        XCTAssertFalse(GeminiReadPolicy.shouldRead(halted, sig(60 * 60, asleep: true)))
        XCTAssertFalse(GeminiReadPolicy.shouldRead(halted, sig(60 * 60, idle: 15 * 60)))
    }
}
@MainActor
final class FakeGeminiBridge: GeminiUsageReading {
    var isRunning = true
    var text: Result<String, GeminiReadError> = .success("Usage limits\nCurrent usage\n40% used\nWeekly limit\n10% used")
    var textReads = 0
    var onRead: (() async -> Void)?
    func read() async -> Result<String, GeminiReadError> {
        textReads += 1
        await onRead?()
        return text
    }
}

@MainActor
final class GeminiAppUsageMonitorTests: XCTestCase {
    var defaults: UserDefaults!
    override func setUp() {
        defaults = UserDefaults(suiteName: "gemini-test-\(UUID().uuidString)")!
    }

    func make(_ b: FakeGeminiBridge, now: Date) -> GeminiAppUsageMonitor {
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        return m
    }
    var noon: Date { Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())! }

    func testStoredValueWhoseResetPassedIsUnknownAtLaunch() {
        let past = Date().addingTimeInterval(-60).timeIntervalSince1970
        defaults.set(["at": past - 3600, "windows": [["title": "Gemini · 5h", "left": 0.0, "reset": "Resets at 4:10 PM", "resetAt": past]]],
                     forKey: GeminiAppUsageMonitor.cacheKey)
        let m = GeminiAppUsageMonitor(bridge: FakeGeminiBridge(), defaults: defaults)
        XCTAssertTrue(m.section.windows.isEmpty, "no old % (and no lock) once the stored reset has passed")
        XCTAssertTrue(m.section.failureText?.contains("要更新") == true)
    }

    func testStoredValueWithFutureResetIsKeptAsStale() {
        let future = Date().addingTimeInterval(3600).timeIntervalSince1970
        defaults.set(["at": Date().timeIntervalSince1970 - 60, "windows": [["title": "Gemini · 5h", "left": 0.0, "reset": "x", "resetAt": future]]],
                     forKey: GeminiAppUsageMonitor.cacheKey)
        let m = GeminiAppUsageMonitor(bridge: FakeGeminiBridge(), defaults: defaults)
        XCTAssertEqual(m.section.windows.first?.resetAt?.timeIntervalSince1970 ?? 0, future, accuracy: 1)
        XCTAssertTrue(m.section.isStale)
    }

    func testDisabledByDefaultTouchesNothing() async {
        let b = FakeGeminiBridge(); let m = make(b, now: noon)
        await m.tick()
        XCTAssertEqual(b.textReads, 0)
    }

    func testAsideNotRunningSkipsReadUntilAvailable() async {
        let b = FakeGeminiBridge()
        b.isRunning = false
        let m = make(b, now: noon)
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 0)
        XCTAssertNil(m.state.lastRead)
        XCTAssertTrue(m.section.failureText?.contains("Aside が起動していません") == true)
        b.isRunning = true
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        b.isRunning = false
        m.clock = { self.noon.addingTimeInterval(301) }
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertFalse(m.state.halted)
    }

    func testSingleFlightAndToggleOffDiscardPendingResult() async {
        let b = FakeGeminiBridge()
        let m = make(b, now: noon)
        b.onRead = {
            b.onRead = nil
            m.clock = { self.noon.addingTimeInterval(301) }
            await m.tick()
            await m.retry()
            await m.setEnabled(false)
            XCTAssertTrue(Task.isCancelled)
        }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertTrue(m.section.windows.isEmpty)
        XCTAssertEqual(m.section.geminiFeedState, .blocked)
        XCTAssertNil(self.defaults.object(forKey: GeminiAppUsageMonitor.cacheKey))
    }

    func testIdleMacDoesNotRead() async {
        let b = FakeGeminiBridge(); let m = make(b, now: noon); m.idleSeconds = { 16 * 60 }
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        await m.tick(); XCTAssertEqual(b.textReads, 0)
    }

    func testIdleWidgetRetriesAfterTimeoutAtQuietCadenceOnlyWhileAwake() async {
        let b = FakeGeminiBridge()
        let m = make(b, now: noon)
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        defaults.set(true, forKey: PanelPreferences.feedEnabledKey)
        var now = noon
        m.clock = { now }
        m.idleSeconds = { 8 * 3600 }
        m.noteGeminiActivity(at: now)
        b.text = .failure(.timedOut)
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        XCTAssertFalse(m.state.halted)
        now = now.addingTimeInterval(GeminiReadPolicy.interval - 1)
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        now = now.addingTimeInterval(1)
        m.screenAsleep = { true }
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        m.screenAsleep = { false }
        b.text = .success("Usage limits\nCurrent usage\n40% used\nWeekly limit\n10% used")
        await m.tick()
        XCTAssertEqual(m.section.windows.map(\.observedAt), [now, now])
        now = now.addingTimeInterval(GeminiReadPolicy.interval)
        await m.tick()
        XCTAssertEqual(b.textReads, 3)
        defaults.set(false, forKey: PanelPreferences.feedEnabledKey)
        now = now.addingTimeInterval(GeminiReadPolicy.interval)
        await m.tick()
        XCTAssertEqual(b.textReads, 3)
    }

    private func export(_ section: ProviderSection, to feed: WidgetFeed, at now: Date) -> [WidgetFeedRow] {
        let snapshot = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: now)
        return feed.update(snapshot, targets: [.gemini], partial: true, now: now)
    }

    func testGeminiFeedBlocksCurrentAndOmittedRowsOnAuthAsideUnavailableAndOff() async {
        let b = FakeGeminiBridge()
        var now = noon
        let m = make(b, now: now)
        m.clock = { now }
        let feed = WidgetFeed()
        b.text = .success("Usage limits\nCurrent usage\n40% used\n16:00にリセット\nWeekly limit\n10% used\n18:00にリセット")
        await m.setEnabled(true)
        let initial = export(m.section, to: feed, at: now)
        XCTAssertEqual(initial.map(\.reading.remainingPercent), [60, 90])
        now.addTimeInterval(GeminiReadPolicy.staleAfter + 1)
        m.screenAsleep = { true }
        await m.tick()
        XCTAssertEqual(export(m.section, to: feed, at: now).map(\.reading.remainingPercent), [60, 90])
        XCTAssertEqual(b.textReads, 1)
        m.screenAsleep = { false }
        b.text = .failure(.authenticationRequired)
        await m.tick()
        XCTAssertTrue(m.state.halted)
        var halted = m.section
        halted.windows.removeLast()
        let blocked = export(halted, to: feed, at: now)
        XCTAssertEqual(blocked.map(\.reading.availability), ["unavailable", "unavailable"])
        XCTAssertTrue(blocked.allSatisfy { $0.reading.remainingPercent == nil && $0.reading.resetAt == nil })
        XCTAssertFalse(m.section.windows.isEmpty)
        await m.setEnabled(false)
        XCTAssertEqual(export(m.section, to: WidgetFeed(), at: now).map(\.reading.availability), ["unavailable", "unavailable"])
        b.isRunning = false
        await m.setEnabled(true)
        XCTAssertEqual(export(m.section, to: WidgetFeed(), at: now).map(\.reading.availability), ["unavailable", "unavailable"])
    }

    func testGeminiPartialReadSurvivesRestartWithIndependentTimes() async throws {
        let b = FakeGeminiBridge()
        let first = Calendar.current.startOfDay(for: Date()).addingTimeInterval(36 * 3600)
        var now = first
        let m = make(b, now: now)
        m.clock = { now }
        b.text = .success("Google Account: Demo (one@example.invalid)\nCurrent usage\n40% used\n16:00にリセット\nWeekly limit\n10% used\n13:01にリセット")
        await m.setEnabled(true)
        let weeklyReset = try XCTUnwrap(m.section.windows.last?.resetAt)
        now.addTimeInterval(3600)
        b.text = .success("Google Account: Demo (one@example.invalid)\nCurrent usage\n55% used\n16:00にリセット")
        await m.tick()
        var cloud = CloudSenderState()
        let snapshot = MultiUsageSnapshot(sections: [m.section], codexSnapshot: nil, updatedAt: now)
        let (readings, observed) = cloud.makeReadings(snapshot, now: now)
        XCTAssertEqual(readings.map(\.window), ["session"])
        XCTAssertEqual(readings.first?.remainingPercent, 45)
        XCTAssertEqual(observed, now)
        let cache = try XCTUnwrap(defaults.dictionary(forKey: GeminiAppUsageMonitor.cacheKey))
        XCTAssertFalse(cache.description.contains("example.invalid"))
        let restarted = make(FakeGeminiBridge(), now: now)
        let rows = export(restarted.section, to: WidgetFeed(), at: now)
        XCTAssertEqual(rows.map(\.reading.remainingPercent), [45, 90])
        XCTAssertEqual(rows.map(\.observedAt), [now, first])
        XCTAssertEqual(rows.last?.reading.resetAt, weeklyReset)

        now = weeklyReset
        m.screenAsleep = { true } // no new read to mask the retained window expiring
        await m.tick()
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [45])
        let afterReset = MultiUsageSnapshot(sections: [m.section], codexSnapshot: nil, updatedAt: now)
        XCTAssertEqual(cloud.makeReadings(afterReset, now: now).0.map(\.remainingPercent), [45])
    }

    func testGeminiAccountBoundaryDropsUnconfirmedWeeklyFromMemoryAndDisk() async {
        let b = FakeGeminiBridge()
        var now = noon
        let m = make(b, now: now)
        m.clock = { now }
        let feed = WidgetFeed()
        for next in ["Google Account: Demo (two@example.invalid)", "", "Google Account: Demo (one@example.invalid)\nGoogle Account: Demo (two@example.invalid)"] {
            b.text = .success("Google Account: Demo (one@example.invalid)\nCurrent usage\n40% used\n16:00にリセット\nWeekly limit\n10% used\n18:00にリセット")
            await m.setEnabled(true)
            XCTAssertEqual(export(m.section, to: feed, at: now).map(\.reading.remainingPercent), [60, 90])
            now.addTimeInterval(301)
            b.text = .success(next + "\nCurrent usage\n55% used\n16:00にリセット")
            await m.tick()
            XCTAssertEqual(export(m.section, to: feed, at: now).compactMap(\.reading.remainingPercent), [45])
            XCTAssertEqual(m.cachedOrUnknown("test").windows.map(\.leftPercent), [45])
            now.addTimeInterval(301)
        }
    }

    func testRetryInsideManualGapKeepsHaltedStateAndPublishesNothing() async {
        let b = FakeGeminiBridge()
        var now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(36 * 3600)
        let m = make(b, now: now)
        m.clock = { now }
        await m.setEnabled(true)
        now.addTimeInterval(301)
        b.text = .failure(.authenticationRequired)
        await m.tick()
        XCTAssertTrue(m.state.halted)
        let reads = b.textReads
        let haltedAt = m.state.haltedAt
        let text = m.section.failureText
        now.addTimeInterval(GeminiReadPolicy.manualMinGap - 1)
        await m.retry()
        XCTAssertEqual(b.textReads, reads)
        XCTAssertTrue(m.state.halted)
        XCTAssertEqual(m.state.haltedAt, haltedAt)
        XCTAssertEqual(m.section.failureText, text)
        b.isRunning = false
        now.addTimeInterval(GeminiReadPolicy.manualMinGap)
        await m.retry()
        XCTAssertEqual(b.textReads, reads, "no Aside: keep the halt")
        XCTAssertTrue(m.state.halted)
        b.isRunning = true
        b.text = .success("Current usage\n40% used\nWeekly limit\n10% used")
        await m.retry()
        XCTAssertEqual(b.textReads, reads + 1)
        XCTAssertFalse(m.state.halted)
    }

    func testGeminiRetryWaitsForSuccessDespiteCooldownRestartAndTimeout() async {
        let b = FakeGeminiBridge()
        var now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(36 * 3600)
        let m = make(b, now: now)
        m.clock = { now }
        b.text = .success("Current usage\n40% used\n16:00にリセット")
        await m.setEnabled(true)
        now.addTimeInterval(301)
        b.text = .failure(.authenticationRequired)
        await m.tick()
        // A retry inside the manual gap is ignored (see the gap test); wait it out so it really reads.
        now.addTimeInterval(GeminiReadPolicy.manualMinGap)
        b.text = .failure(.timedOut)
        await m.retry()
        XCTAssertEqual(b.textReads, 3)
        XCTAssertEqual(m.section.geminiFeedState, .blocked)
        let restarted = make(b, now: now)
        restarted.clock = { now }
        XCTAssertEqual(restarted.section.geminiFeedState, .blocked)
        now.addTimeInterval(301)
        b.text = .failure(.timedOut)
        await restarted.tick()
        XCTAssertEqual(restarted.section.geminiFeedState, .blocked)
        now.addTimeInterval(301)
        b.text = .success("Current usage\n80% used\n16:00にリセット\n@@loaded \(Int(now.timeIntervalSince1970) - 1000)")
        await restarted.tick()
        XCTAssertEqual(restarted.section.geminiFeedState, .blocked)
        now.addTimeInterval(301)
        b.text = .success("Current usage\n50% used\n16:00にリセット")
        await restarted.tick()
        XCTAssertEqual(restarted.section.geminiFeedState, .allowed)
        await restarted.setEnabled(false)
        await restarted.setEnabled(true)
        XCTAssertEqual(restarted.section.geminiFeedState, .blocked)
        XCTAssertEqual(export(restarted.section, to: WidgetFeed(), at: now).first?.reading.availability, "unavailable")
    }

    func testGeminiScopedLegacyWeeklyMigratesOnlyUntilOriginalDeadline() async throws {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(36 * 3600)
        let observed = now.addingTimeInterval(-120)
        let account = AccountID(provider: .gemini, source: "email", value: "one@example.invalid",
                                salt: AccountIdentitySalt.load(defaults: defaults))
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        for key in [account.rawValue, ""] {
            defaults.removeObject(forKey: GeminiAppUsageMonitor.lastReadKey)
            defaults.set(["at": observed.timeIntervalSince1970, "accountID": key, "windows": [
                ["title": "Gemini · Weekly", "left": 90.0, "resetAt": now.addingTimeInterval(3600).timeIntervalSince1970]
            ]], forKey: GeminiAppUsageMonitor.cacheKey)
            let b = FakeGeminiBridge()
            b.text = .success("Google Account: Demo (one@example.invalid)\nCurrent usage\n40% used\n16:00にリセット")
            let m = make(b, now: now)
            let feed = WidgetFeed()
            XCTAssertEqual(export(m.section, to: feed, at: now).first?.reading.remainingPercent, 90)
            await m.setEnabled(true)
            let expected: [Double] = key.isEmpty ? [60] : [60, 90]
            XCTAssertEqual(export(m.section, to: feed, at: now).compactMap(\.reading.remainingPercent), expected)
            let restarted = make(FakeGeminiBridge(), now: now)
            let rows = export(restarted.section, to: WidgetFeed(), at: now)
            XCTAssertEqual(rows.compactMap(\.reading.remainingPercent), expected)
            if !key.isEmpty {
                XCTAssertEqual(rows.last?.observedAt, observed)
                let expired = observed.addingTimeInterval(GeminiReadPolicy.staleAfter)
                XCTAssertEqual(export(restarted.section, to: WidgetFeed(), at: expired).map(\.reading.remainingPercent), [60, nil])
            }
        }
    }

    func testGeminiLegacyFeedExpiresAfterTenMinutesEvenOnPartialExport() async {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let observed = now.addingTimeInterval(-60)
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        defaults.set(["at": observed.timeIntervalSince1970, "windows": [
            ["title": "Gemini · Weekly", "left": 90.0, "resetAt": now.addingTimeInterval(3600).timeIntervalSince1970]
        ]], forKey: GeminiAppUsageMonitor.cacheKey)
        let m = make(FakeGeminiBridge(), now: now)
        let feed = WidgetFeed()
        XCTAssertEqual(export(m.section, to: feed, at: now).first?.reading.remainingPercent, 90)
        let expired = observed.addingTimeInterval(GeminiReadPolicy.staleAfter)
        let other = MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: expired)
        let partial = feed.update(other, targets: [.codex], partial: true, now: expired)
        XCTAssertEqual(partial.first?.reading.availability, "unavailable")
        XCTAssertEqual(export(m.section, to: WidgetFeed(), at: expired).first?.reading.availability, "unavailable")
    }

    func testOldPageIsMarkedWithItsAge() async {
        let b = FakeGeminiBridge(); let now = noon
        let loaded = Int(now.timeIntervalSince1970) - 3 * 3600
        b.text = .success("Usage limits\nCurrent usage\n40% used\n@@loaded \(loaded)")
        let m = make(b, now: now)
        await m.setEnabled(true)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60])
        XCTAssertTrue(m.section.isStale)
        XCTAssertEqual(m.section.windows.first?.observedAt, Date(timeIntervalSince1970: Double(loaded)))
        XCTAssertEqual(m.cachedOrUnknown("cached").windows.first?.observedAt, m.section.windows.first?.observedAt)
        XCTAssertTrue(m.section.failureText?.contains("3時間前") ?? false, m.section.failureText ?? "")
    }

    func testRecentPageIsFresh() async {
        let b = FakeGeminiBridge(); let now = noon
        b.text = .success("Usage limits\nCurrent usage\n40% used\n@@loaded \(Int(now.timeIntervalSince1970) - 60)")
        let m = make(b, now: now)
        await m.setEnabled(true)
        XCTAssertFalse(m.section.isStale)
    }

    func testPageTextCannotSpoofLoadedMarker() {
        let json = #"{"u":"https://gemini.google.com/usage","t":"@@loaded 1\nCurrent usage\n4% used","b":[]}"#
        guard case let .success(text)? = GeminiAsideReader.usageText(fromJSON: json) else { return XCTFail() }
        XCTAssertNil(GeminiAppUsageParser.pageLoadedAt(text))
        let json2 = #"{"u":"https://gemini.google.com/usage","t":"x","b":[],"o":1800000000000}"#
        guard case let .success(t2)? = GeminiAsideReader.usageText(fromJSON: json2) else { return XCTFail() }
        XCTAssertEqual(GeminiAppUsageParser.pageLoadedAt(t2), Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testVerificationPageHaltsAndKeepsLastValueAsStale() async {
        let b = FakeGeminiBridge(); var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertFalse(m.section.isStale)
        b.text = .success("Our systems have detected unusual traffic")
        now = now.addingTimeInterval(301); await m.tick()
        XCTAssertTrue(m.state.halted)
        XCTAssertTrue(m.section.isStale)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertTrue(m.section.failureText?.contains("停止") ?? false)
        now = now.addingTimeInterval(301); await m.tick()
        XCTAssertEqual(b.textReads, 2, "halted: no more reads")
    }

    func testLastReadPersistsAcrossToggleAndRestart() async {
        let b = FakeGeminiBridge(); let now = noon
        let m = make(b, now: now)
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        await m.setEnabled(false); await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1, "toggling does not allow an early read")
        let restarted = make(b, now: now.addingTimeInterval(60))
        await restarted.tick()
        XCTAssertEqual(b.textReads, 1, "restart keeps the 5-minute spacing when inactive")
        XCTAssertEqual(restarted.state.lastRead, now)
    }

    func testHaltSurvivesRestartUntilMenuToggle() async {
        let b = FakeGeminiBridge(); b.text = .success("unusual traffic")
        var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        b.text = .success("Current usage\n40% used")
        // 30 minutes: still inside the 60-minute halt window.
        now = now.addingTimeInterval(1800)
        let restarted = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var uprestarted = 0.0; restarted.uptime = { uprestarted += 1000; return uprestarted }; restarted.clock = { now }; restarted.idleSeconds = { 1 }; restarted.screenAsleep = { false }
        await restarted.tick()
        XCTAssertEqual(b.textReads, 1)
        await restarted.setEnabled(true)
        XCTAssertEqual(b.textReads, 2)
    }

    /// 実機で起きた状態: halted=true が永続し、最終読取が4日前、停止時刻は保存されていない。
    /// 旧データは停止時刻を lastRead とみなすので、期限切れとして1回読み直し、成功したら解除する。
    func testExpiredLegacyHaltIsRetriedOnNextTick() async {
        let b = FakeGeminiBridge()
        b.text = .success("Current usage\n40% used")
        let now = noon
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        defaults.set(true, forKey: GeminiAppUsageMonitor.haltedKey)
        defaults.set(now.addingTimeInterval(-4 * 24 * 3600).timeIntervalSince1970, forKey: GeminiAppUsageMonitor.lastReadKey)
        let m = make(b, now: now)
        XCTAssertTrue(m.state.halted, "the stored halt is loaded")
        await m.tick()
        XCTAssertEqual(b.textReads, 1, "a halt older than 60 minutes must be retried")
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60])
        XCTAssertFalse(m.state.halted, "a successful retry clears the halt")
        XCTAssertFalse(defaults.bool(forKey: GeminiAppUsageMonitor.haltedKey))
    }

    /// halted=true で停止時刻が無く、最終読取も無い（さらに古い）データ: 次で必ず1回読む。
    func testLegacyHaltWithoutAnyTimeIsRetriedOnce() async {
        let b = FakeGeminiBridge()
        defaults.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        defaults.set(true, forKey: GeminiAppUsageMonitor.haltedKey)
        let m = make(b, now: noon)
        XCTAssertNil(m.state.haltedAt)
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        XCTAssertFalse(m.state.halted)
    }

    func testHaltIsRetriedOnlyAfterSixtyMinutes() async {
        let b = FakeGeminiBridge(); b.text = .success("unusual traffic")
        var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertTrue(m.state.halted)
        XCTAssertEqual(m.state.haltedAt, now, "the halt time is saved")
        XCTAssertEqual(defaults.double(forKey: GeminiAppUsageMonitor.haltedAtKey), now.timeIntervalSince1970, accuracy: 0.001)
        // 停止中は「いつ自動で再確認するか」を出す（60分後、ja_JP の HH:mm）。
        let f = DateFormatter(); f.locale = Locale(identifier: "ja_JP"); f.dateFormat = "HH:mm"
        let retry = f.string(from: now.addingTimeInterval(GeminiReadPolicy.haltRetryAfter))
        XCTAssertTrue(m.section.failureText?.contains("\(retry) に自動で再確認") ?? false, m.section.failureText ?? "")
        XCTAssertTrue(m.startText.contains("\(retry)に自動で再確認"), m.startText)
        b.text = .success("Current usage\n40% used")
        now = now.addingTimeInterval(59 * 60); await m.tick()
        XCTAssertEqual(b.textReads, 1, "59 minutes: still halted")
        XCTAssertTrue(m.state.halted)
        now = now.addingTimeInterval(60); await m.tick()
        XCTAssertEqual(b.textReads, 2, "60 minutes: one automatic retry")
        XCTAssertFalse(m.state.halted)
        XCTAssertNil(defaults.object(forKey: GeminiAppUsageMonitor.haltedAtKey))
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60])
    }

    /// 確認ページが続く限り、期限後の再試行は1回だけで、また1時間止まる。
    func testBlockedPageRetriesOncePerHourThenHaltsAgain() async {
        let b = FakeGeminiBridge(); b.text = .success("Verify it's you")
        var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertTrue(m.state.halted)
        now = now.addingTimeInterval(3600); await m.tick()
        XCTAssertEqual(b.textReads, 2, "the expired halt allows exactly one retry")
        XCTAssertTrue(m.state.halted, "still blocked: halt again")
        XCTAssertEqual(m.state.haltedAt, now, "the halt time moves to the retry")
        now = now.addingTimeInterval(59 * 60); await m.tick()
        XCTAssertEqual(b.textReads, 2, "no second retry inside the new hour")
        now = now.addingTimeInterval(60); await m.tick()
        XCTAssertEqual(b.textReads, 3)
    }

    /// Google の一時エラー表示は停止しない。次の通常周期でそのまま読み直す。
    func testTransientPageErrorDoesNotHaltAndReadsAgainInFiveMinutes() async {
        let b = FakeGeminiBridge(); b.text = .success("Something went wrong.\nTry again later.")
        var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertFalse(m.state.halted, "a transient error must not stop reads")
        XCTAssertFalse(defaults.bool(forKey: GeminiAppUsageMonitor.haltedKey))
        XCTAssertTrue(m.section.failureText?.contains("自動で再読込") ?? false, m.section.failureText ?? "")
        now = now.addingTimeInterval(300); await m.tick()
        XCTAssertEqual(b.textReads, 2, "the next ordinary read happens after 5 minutes")
    }

    func testGenericBridgeFailureRecoversAtNormalCadenceWithoutHalt() async {
        let b = FakeGeminiBridge(); b.text = .failure(.failed)
        var now = noon
        let m = make(b, now: now)
        m.clock = { now }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertFalse(m.state.halted)
        XCTAssertFalse(defaults.bool(forKey: GeminiAppUsageMonitor.haltedKey))
        XCTAssertTrue(m.section.failureText?.contains("自動再試行") == true)
        b.text = .success("Current usage\n40% used\nWeekly limit\n10% used")
        now = now.addingTimeInterval(299); await m.tick()
        XCTAssertEqual(b.textReads, 1)
        now = now.addingTimeInterval(1); await m.tick()
        XCTAssertEqual(b.textReads, 2)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertFalse(m.section.isStale)
    }

    func testUnsetProfileIsReportedAsNotConfiguredNeverHaltsAndRecovers() async {
        let b = FakeGeminiBridge(); b.text = .failure(.notConfigured)
        var now = noon
        let m = make(b, now: now)
        m.clock = { now }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        let text = m.section.failureText ?? ""
        XCTAssertTrue(text.contains("未設定") && text.contains("Aside プロファイル") && text.contains("README"), text)
        XCTAssertFalse(text.contains("一時失敗") || text.contains("自動再試行"), text)
        XCTAssertFalse(m.state.halted)
        XCTAssertFalse(defaults.bool(forKey: GeminiAppUsageMonitor.haltedKey))
        b.text = .success("Usage limits\nCurrent usage\n40% used\nWeekly limit\n10% used")
        now = now.addingTimeInterval(300); await m.tick()
        XCTAssertEqual(b.textReads, 2)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertNil(m.section.failureText)
    }

    func testAsideQuittingDuringAReadIsReportedAsNotRunning() async {
        let b = FakeGeminiBridge(); b.text = .failure(.failed)
        b.onRead = { b.isRunning = false }
        let m = make(b, now: noon)
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertTrue(m.section.failureText?.contains("Aside が起動していません") == true, m.section.failureText ?? "")
        XCTAssertFalse(m.section.failureText?.contains("一時失敗") == true)
    }

    private func clockedMonitor(_ b: FakeGeminiBridge, start: Date, up: Double = 1000) -> (GeminiAppUsageMonitor, Clock) {
        let c = Clock(now: start, up: up)
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        m.clock = { c.now }; m.uptime = { c.up }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        return (m, c)
    }

    final class Clock { var now: Date; var up: Double
        init(now: Date, up: Double) { self.now = now; self.up = up }
        func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s); up += s }
    }

    func testResetRetrySpacingCountsFromTheEndOfATimedOutRead() async {
        let b = FakeGeminiBridge()
        let day = Calendar.current.date(bySettingHour: 15, minute: 58, second: 0, of: noon)!
        let (m, c) = clockedMonitor(b, start: day)
        b.text = .success("Usage limits\nCurrent usage\n80% used\n16:00にリセット\nWeekly limit\n10% used\n翌週の7:39にリセットされます\n@@loaded \(Int(day.timeIntervalSince1970))")
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        c.advance(130) // 16:00:10, past reset + 8s
        b.text = .failure(.timedOut)
        b.onRead = { c.advance(45) }
        await m.tick()
        XCTAssertEqual(b.textReads, 2)
        b.onRead = nil
        c.advance(1); await m.tick()
        XCTAssertEqual(b.textReads, 2, "1s after the end of the timed-out read")
        c.advance(33); await m.tick()
        XCTAssertEqual(b.textReads, 2, "34s after the end: second retry waits for 35s")
        c.advance(1); await m.tick()
        XCTAssertEqual(b.textReads, 3, "35s after the end")
    }

    func testManualRefreshGapCountsFromTheEndOfALongRead() async {
        let b = FakeGeminiBridge()
        let (m, c) = clockedMonitor(b, start: noon)
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        c.advance(600)
        b.onRead = { c.advance(25) }
        await m.tick(manual: true)
        XCTAssertEqual(b.textReads, 2)
        b.onRead = nil
        c.advance(19); await m.tick(manual: true)
        XCTAssertEqual(b.textReads, 2, "19s after the end of a 25s read")
        c.advance(1); await m.tick(manual: true)
        XCTAssertEqual(b.textReads, 3, "20s after the end")
    }

    func testResetThatPassesDuringTheReadIsNotExportedAsCurrent() async {
        let b = FakeGeminiBridge()
        let start = Calendar.current.date(bySettingHour: 15, minute: 59, second: 50, of: noon)!
        let (m, c) = clockedMonitor(b, start: start)
        b.text = .success("Usage limits\nCurrent usage\n80% used\n16:00にリセット\nWeekly limit\n10% used\n翌週の7:39にリセットされます\n@@loaded \(Int(start.timeIntervalSince1970))")
        b.onRead = { c.advance(45) }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertFalse(m.section.windows.contains { $0.title == "Gemini · 5h" }, "the 5h reset elapsed while the page was read")
        let cached = defaults.dictionary(forKey: GeminiAppUsageMonitor.cacheKey)?["windows"] as? [[String: Any]] ?? []
        XCTAssertFalse(cached.contains { ($0["title"] as? String) == "Gemini · 5h" })
        XCTAssertEqual(m.state.lastRead, c.now, "spacing counts from the end of the read")
    }

    func testAuthenticationHaltStartsAtTheEndOfTheRead() async {
        let b = FakeGeminiBridge(); b.text = .failure(.authenticationRequired)
        let (m, c) = clockedMonitor(b, start: noon)
        b.onRead = { c.advance(45) }
        await m.setEnabled(true)
        XCTAssertTrue(m.state.halted)
        XCTAssertEqual(m.state.haltedAt, noon.addingTimeInterval(45))
        XCTAssertEqual(defaults.double(forKey: GeminiAppUsageMonitor.haltedAtKey), noon.addingTimeInterval(45).timeIntervalSince1970, accuracy: 0.001)
    }

    func testHiddenProviderNeverReads() async {
        let b = FakeGeminiBridge(); let m = make(b, now: noon)
        m.isVisible = { false }
        await m.setEnabled(true); await m.tick()
        XCTAssertEqual(b.textReads, 0)
    }

    func testClockMovedBackRebasesInsteadOfReading() async {
        let b = FakeGeminiBridge(); var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        now = now.addingTimeInterval(-7200); await m.tick()
        XCTAssertEqual(b.textReads, 1)
        now = now.addingTimeInterval(301); await m.tick()
        XCTAssertEqual(b.textReads, 2)
    }

    func testVerificationTextSavesNothing() async {
        let b = FakeGeminiBridge(); b.text = .success("Usage limits\nCurrent usage\n23% used\nVerify it's you")
        let m = make(b, now: noon)
        await m.setEnabled(true)
        XCTAssertTrue(m.state.halted)
        XCTAssertTrue(m.section.windows.isEmpty)
        XCTAssertNil(defaults.dictionary(forKey: GeminiAppUsageMonitor.cacheKey))
    }

    func testOldValueBecomesStaleWhenNotInUse() async {
        let b = FakeGeminiBridge(); var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        var upm = 0.0; m.uptime = { upm += 1000; return upm }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertFalse(m.section.isStale)
        m.idleSeconds = { 3600 }
        now = now.addingTimeInterval(GeminiReadPolicy.staleAfter + 1); await m.tick()
        XCTAssertTrue(m.section.isStale)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [60, 90])
        XCTAssertEqual(b.textReads, 1)
    }

    func testWallClockJumpForwardDoesNotShortenSpacing() async {
        let b = FakeGeminiBridge(); var now = noon
        let m = GeminiAppUsageMonitor(bridge: b, defaults: defaults)
        m.uptime = { 500 }; m.clock = { now }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        now = now.addingTimeInterval(GeminiReadPolicy.interval + 60); await m.tick()
        XCTAssertEqual(b.textReads, 1) // only 0 s of real time passed
    }

    func testStoreMergeKeepsOtherProviders() async {
        let base = MultiUsageSnapshot(sections: [ProviderSection(provider: .codex, windows: [], stats: [], failureText: nil)],
                                      codexSnapshot: nil, updatedAt: Date())
        let g = ProviderSection(provider: .gemini, windows: [], stats: [], failureText: "不明")
        let merged = MultiUsageStore.withGemini(g, in: MultiUsageStore.withGemini(g, in: base))
        XCTAssertEqual(merged.sections.map(\.provider), [.codex, .gemini])
    }

    // Structure of the real ja page (2026-10-29); numbers, times and chat titles replaced.
    func testRealJapaneseUsagePage20261029() {
        let raw = """
        Gemini
        チャットを新規作成
        Pro
        使用量上限
        PRO

        Gemini を使用できる時間は、プランの上限によって決まります。高度なモデルや機能を使用すると、さらに使用量が多くなる可能性があります。詳細

        更新: 7 分前

        現在の使用量
        info
        3% 使用中
        2:15にリセット
        1 週間の上限
        1月9日の6:05にリセットされます
        27% 使用中
        AI Ultra なら使用量が 5 倍に
        月額 ￥14,500
        アップグレード
        """
        guard case let .reading(r) = GeminiAppUsageParser.parse(raw) else { return XCTFail("unreadable") }
        XCTAssertEqual(r.fiveHourUsed, 3)
        XCTAssertEqual(r.weeklyUsed, 27)
    }

}

@MainActor final class GeminiResetResolutionTests: XCTestCase {
    private let cal = Calendar.current
    private func d(_ y: Int, _ mo: Int, _ day: Int, _ h: Int, _ mi: Int) -> Date {
        cal.date(from: DateComponents(year: y, month: mo, day: day, hour: h, minute: mi))!
    }

    func testResetTextParsesRelativeToPageLoad() {
        let loaded = d(2026, 10, 29, 15, 0)
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("Resets at 4:10 PM", after: loaded), d(2026, 10, 29, 16, 10))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("Resets at 2:10 PM", after: loaded), d(2026, 10, 30, 14, 10))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("16:10にリセット", after: loaded), d(2026, 10, 29, 16, 10))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("Resets Nov 2", after: loaded), d(2026, 11, 2, 0, 0))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("11月2日にリセット", after: loaded), d(2026, 11, 2, 0, 0))
        XCTAssertNil(GeminiAppUsageMonitor.resetDate("", after: loaded))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("11月4日の7:39にリセットされます", after: loaded), d(2026, 11, 4, 7, 39))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("0:39にリセット", after: loaded), d(2026, 10, 30, 0, 39))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("午後4:10にリセット", after: loaded), d(2026, 10, 29, 16, 10))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("午前0:39にリセット", after: loaded), d(2026, 10, 30, 0, 39))
        XCTAssertEqual(GeminiAppUsageMonitor.resetDate("午前12:15にリセット", after: loaded), d(2026, 10, 30, 0, 15))
    }

    func testPassedResetDropsOldPercentAndAsksForReload() {
        let loaded = d(2026, 10, 29, 15, 0)
        let s = ProviderSection(provider: .gemini, windows: [
            UsageLimit(title: "Gemini · 5h", leftPercent: 0, resetText: "Resets at 4:10 PM"),
            UsageLimit(title: "Gemini · Weekly", leftPercent: 40, resetText: "Resets Nov 2")
        ], stats: [], failureText: nil)
        let later = GeminiAppUsageMonitor.resolvingResets(s, pageLoaded: loaded, now: d(2026, 10, 29, 17, 0))
        XCTAssertEqual(later.windows.map(\.title), ["Gemini · Weekly"])
        XCTAssertTrue(later.isStale)
        XCTAssertTrue(later.failureText?.contains("要更新") == true)
        let before = GeminiAppUsageMonitor.resolvingResets(s, pageLoaded: loaded, now: d(2026, 10, 29, 15, 30))
        XCTAssertEqual(before.windows.count, 2)
        XCTAssertEqual(before.windows.first?.resetAt, d(2026, 10, 29, 16, 10))
        XCTAssertFalse(before.isStale)
    }

    func testMonitorRefreshesAutomaticallyAfterResetAndRetriesOnceIfStillStale() async {
        let suite = UserDefaults(suiteName: "gemini-reset-auto-\(UUID().uuidString)")!
        let b = FakeGeminiBridge()
        var now = d(2026, 10, 29, 15, 58)
        var up = 1000.0
        b.text = .success("Usage limits\nCurrent usage\n80% used\n16:00にリセット\nWeekly limit\n10% used\n11月4日の7:39にリセットされます\n@@loaded \(Int(now.timeIntervalSince1970))")
        let m = GeminiAppUsageMonitor(bridge: b, defaults: suite)
        m.clock = { now }; m.uptime = { up }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [20, 90])

        // Exactly at 16:00:05 (before +8s lead): elapsed 5h % is dropped immediately so no stale % stays.
        now = d(2026, 10, 29, 16, 0).addingTimeInterval(5); up += 125
        await m.tick()
        XCTAssertEqual(b.textReads, 1, "still inside the 8s post-reset lead delay")
        XCTAssertEqual(m.section.windows.map(\.title), ["Gemini · Weekly"], "elapsed 5h window must be dropped")

        // At 16:00:08: first post-reset refresh runs; page still echoes old 16:00 reset.
        now = d(2026, 10, 29, 16, 0).addingTimeInterval(8); up += 3
        await m.tick()
        XCTAssertEqual(b.textReads, 2, "automatic post-reset refresh fires at +8s")
        XCTAssertEqual(m.state.resetRetryCount, 1, "still tracking the elapsed reset for second retry")

        // At 16:00:43 (+35s): second retry sees the freshly reset 5h window!
        now = d(2026, 10, 29, 16, 0).addingTimeInterval(43); up += 35
        b.text = .success("Usage limits\nCurrent usage\n0% used\n21:00にリセット\nWeekly limit\n10% used\n11月4日の7:39にリセットされます\n@@loaded \(Int(now.timeIntervalSince1970))")
        await m.tick()
        XCTAssertEqual(b.textReads, 3, "second post-reset retry fires at +35s")
        XCTAssertEqual(m.section.windows.map(\.leftPercent), [100, 90])
        XCTAssertFalse(m.section.isStale)
        XCTAssertEqual(m.state.resetRetryCount, 0, "new future reset clears retry count")
    }

    func testMonitorAdaptsIntervalOnUsageChangeAndSupportsManualRefresh() async {
        let suite = UserDefaults(suiteName: "gemini-active-\(UUID().uuidString)")!
        let b = FakeGeminiBridge()
        var now = d(2026, 10, 29, 12, 0)
        var up = 1000.0
        let m = GeminiAppUsageMonitor(bridge: b, defaults: suite)
        m.clock = { now }; m.uptime = { up }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.setEnabled(true)
        XCTAssertEqual(b.textReads, 1)

        // Manual refresh within 20s is throttled; at 25s it runs immediately.
        now = now.addingTimeInterval(15); up += 15
        await m.tick(manual: true)
        XCTAssertEqual(b.textReads, 1)

        b.text = .success("Usage limits\nCurrent usage\n45% used\nWeekly limit\n10% used")
        now = now.addingTimeInterval(10); up += 10
        await m.tick(manual: true)
        XCTAssertEqual(b.textReads, 2, "manual refresh allowed after 20s")
        XCTAssertNotNil(m.lastGeminiActivityAt, "usage change marks Gemini as recently active")

        // Because usage changed, next regular tick fires at 1 minute (60s) instead of 5 minutes.
        now = now.addingTimeInterval(60); up += 60
        await m.tick()
        XCTAssertEqual(b.textReads, 3, "active cadence reads every 1 minute")

        // After 10+ minutes with no changes, cadence relaxes back to 5 minutes.
        now = now.addingTimeInterval(11 * 60); up += 11 * 60
        await m.tick()
        XCTAssertEqual(b.textReads, 4)
        now = now.addingTimeInterval(60); up += 60
        await m.tick()
        XCTAssertEqual(b.textReads, 4, "inactive cadence is back to 5 minutes")
    }

    func testLaunchSeedsBaselineFromCacheSoFirstDropTriggersActiveMode() async {
        let suite = UserDefaults(suiteName: "gemini-seed-\(UUID().uuidString)")!
        let baseNow = d(2026, 10, 29, 12, 0)
        let future = baseNow.addingTimeInterval(3600).timeIntervalSince1970
        suite.set(true, forKey: GeminiAppUsageMonitor.enabledKey)
        suite.set(baseNow.addingTimeInterval(-360).timeIntervalSince1970, forKey: GeminiAppUsageMonitor.lastReadKey)
        suite.set(["at": baseNow.addingTimeInterval(-360).timeIntervalSince1970,
                   "windows": [["title": "Gemini · 5h", "left": 91.0, "reset": "13:00にリセット", "resetAt": future]]],
                  forKey: GeminiAppUsageMonitor.cacheKey)
        let b = FakeGeminiBridge()
        b.text = .success("Usage limits\nCurrent usage\n11% used\n13:00にリセット\n@@loaded \(Int(baseNow.timeIntervalSince1970))")
        var now = baseNow; var up = 1000.0
        let m = GeminiAppUsageMonitor(bridge: b, defaults: suite)
        m.clock = { now }; m.uptime = { up }; m.idleSeconds = { 1 }; m.screenAsleep = { false }
        await m.tick()
        XCTAssertEqual(b.textReads, 1)
        XCTAssertEqual(m.lastGeminiActivityAt, baseNow, "91% -> 89% drop on very first read after launch activates 1m cadence")
        now = baseNow.addingTimeInterval(60); up += 60
        await m.tick()
        XCTAssertEqual(b.textReads, 2)
    }
}
