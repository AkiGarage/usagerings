import AppKit
import Foundation

/// Parses a snapshot of the signed-in Gemini usage page.
enum GeminiAppUsageParser {
    struct Reading: Equatable {
        var fiveHourUsed: Double?
        var weeklyUsed: Double?
        var fiveHourReset: String?
        var weeklyReset: String?
    }

    enum Outcome: Equatable {
        case reading(Reading)
        /// Sign-in, captcha, unusual-traffic or error page: stop reading (until the halt expires).
        case blocked
        /// A transient Gemini-side error box ("something went wrong"): show 不明 for now, never stop.
        case pageError
        /// Page loaded but the numbers could not be found with certainty.
        case unknown
    }

    static let maxTextLength = 300_000

    /// Any of these anywhere on the page means "not the plain usage page": stop, show 不明, save nothing.
    static let blockMarkers = [
        "unusual traffic", "not a robot", "captcha", "verify it's you", "verify it’s you", "sign in", "couldn't sign you in",
        "ロボットではありません", "不審なトラフィック", "本人確認", "ログイン",
    ]
    /// Transient errors Google shows instead of the numbers. They say nothing about the account,
    /// so they are shown once and the next read happens normally (never a halt).
    static let pageErrorMarkers = [
        "something went wrong", "try again later", "問題が発生しました", "しばらくしてから",
    ]
    /// A section label is a short line that STARTS with one of these (case-insensitive, after
    /// full-width → half-width folding). A value may follow on the same line ("Current usage 23% used").
    static let fivePrefixes = ["current usage", "5-hour", "5 hour", "five-hour", "現在の使用", "現在の利用",
                               "5時間", "5 時間", "5時間ごと"]
    static let weekPrefixes = ["weekly", "week ", "週", "1週間", "1 週間", "毎週の", "今週の"]
    private static let sectionLines = 4
    private static let maxLabelLength = 40

    /// Full-width digits, ％ and spaces become ASCII; NBSP becomes a space.
    static func normalize(_ text: String) -> String {
        // Only the full-width ASCII block (U+FF01–FF5E) and the ideographic space; kana stay as they are.
        var scalars = String.UnicodeScalarView()
        for u in text.unicodeScalars {
            if (0xFF01...0xFF5E).contains(u.value), let a = Unicode.Scalar(u.value - 0xFEE0) { scalars.append(a) }
            else if u.value == 0x3000 { scalars.append(" ") } else { scalars.append(u) }
        }
        return String(scalars).replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
    }

    static func parse(_ raw: String) -> Outcome {
        let text = normalize(raw)
        let lower = text.lowercased()
        // The whole page is checked for verification text first, never a truncated prefix.
        // Blocks win over transient errors: a page that asks to sign in is not just an error box.
        if blockMarkers.contains(where: { lower.contains($0) }) { return .blocked }
        if pageErrorMarkers.contains(where: { lower.contains($0) }) { return .pageError }
        guard text.count <= maxTextLength else { return .unknown }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let five = sections(lines, prefixes: fivePrefixes)
        let week = sections(lines, prefixes: weekPrefixes)
        let bars = progressBars(lines)
        // Body text first; progress bars (reported separately by the page script) only when the
        // body has no value at all. Conflicting body values stay unknown, never overridden.
        func pick(_ secs: [[String]], _ prefixes: [String]) -> Double? {
            let vals = Set(secs.compactMap(usedPercent))
            let conflict = secs.contains { usedPercent($0) == nil && hasPercent($0) }
            if vals.count > 1 || conflict { return nil }
            return vals.first ?? barValue(bars, prefixes: prefixes)
        }
        let reading = Reading(fiveHourUsed: pick(five, fivePrefixes), weeklyUsed: pick(week, weekPrefixes),
                              fiveHourReset: five.lazy.compactMap(resetLine).first, weeklyReset: week.lazy.compactMap(resetLine).first)
        guard reading.fiveHourUsed != nil || reading.weeklyUsed != nil else { return .unknown }
        return .reading(reading)
    }

    // Use only a single explicit account label in the text already returned by the usage page.
    // A tab ID, a Google slot number and an arbitrary address in page text cannot identify an account.
    static func accountID(in text: String, defaults: UserDefaults) -> AccountID? {
        let labels = normalize(text).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("Google Account:") || $0.hasPrefix("Google アカウント:") }
        guard labels.count == 1, let label = labels.first, label.count <= 320,
              let range = label.range(of: #"(?<=\()[^\s()@]+@[^\s()@]+\.[^\s()@]+(?=\)$)"#, options: .regularExpression),
              label.filter({ $0 == "@" }).count == 1 else { return nil }
        return AccountID(provider: .gemini, source: "email", value: String(label[range]),
                         salt: AccountIdentitySalt.load(defaults: defaults))
    }

    static let barMarker = "@@bar "
    /// Added by the bridge only: when the tab's page was loaded (unix seconds).
    static let loadedMarker = "@@loaded "
    static func pageLoadedAt(_ text: String) -> Date? {
        guard let line = text.split(separator: "\n").last(where: { $0.hasPrefix(loadedMarker) }),
              let secs = Double(line.dropFirst(loadedMarker.count)) else { return nil }
        return Date(timeIntervalSince1970: secs)
    }
    static let leftWords = ["remaining", "left", "available", "残り", "残量", "利用可能"]

    private static func progressBars(_ lines: [String]) -> [(context: String, value: Double)] {
        lines.compactMap { line in
            guard line.hasPrefix(barMarker), let eq = line.range(of: " = ", options: .backwards),
                  eq.lowerBound >= line.index(line.startIndex, offsetBy: barMarker.count), let v = Double(line[eq.upperBound...]), (0...100).contains(v) else { return nil }
            return (String(line[line.index(line.startIndex, offsetBy: barMarker.count)..<eq.lowerBound]).lowercased(), v)
        }
    }

    private static func barValue(_ bars: [(context: String, value: Double)], prefixes: [String]) -> Double? {
        let other = prefixes == fivePrefixes ? weekPrefixes : fivePrefixes
        func has(_ c: String, _ ps: [String]) -> Bool { ps.contains { c.hasPrefix($0) || c.contains(" " + $0) || c.contains("\n" + $0) } }
        // A bar whose label speaks of "remaining/left" has an unclear direction: never used.
        let values = Set(bars.filter { b in has(b.context, prefixes) && !has(b.context, other) && !leftWords.contains { b.context.contains($0) } }.map(\.value))
        return values.count == 1 ? values.first : nil
    }

    /// Returns the label prefix if this line is a section label of that kind.
    private static func labelRest(_ line: String, _ prefixes: [String]) -> String? {
        guard !line.hasPrefix(barMarker), line.count <= maxLabelLength else { return nil }
        let l = line.lowercased()
        guard !l.contains("reset"), !l.contains("リセット"), let p = prefixes.first(where: { l.hasPrefix($0) }) else { return nil }
        // The rest of the line after the label words (e.g. "Current usage 23% used" -> "23% used").
        let rest = String(line.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
        guard let pctStart = rest.firstIndex(where: \.isNumber) else {
            // "Current usage remaining" + value on the next line: keep the direction word as a line.
            return leftWords.contains { rest.lowercased().contains($0) } ? rest : ""
        }
        // Keep the direction word between label and number ("Current usage remaining 70%").
        let lead = rest[..<pctStart].lowercased()
        let value = String(rest[pctStart...])
        if leftWords.contains(where: { lead.contains($0) }) { return "残り " + value }
        return value
    }

    private static func isLabel(_ line: String) -> Bool {
        labelRest(line, fivePrefixes) != nil || labelRest(line, weekPrefixes) != nil
    }

    /// Any other heading-like line ("Monthly limit", "Daily usage") ends a section.
    private static func isHeading(_ line: String) -> Bool {
        let l = line.lowercased()
        guard !l.contains("%") else { return false } // a value line, not a heading
        return ["limit", "usage", "quota", "上限", "使用量", "利用枠"].contains { l.contains($0) }
    }

    /// For every label line: the lines after it, up to the next label/heading line (max 4).
    private static func sections(_ lines: [String], prefixes: [String]) -> [[String]] {
        lines.indices.compactMap { start in
            guard let rest = labelRest(lines[start], prefixes) else { return nil }
            var out: [String] = rest.isEmpty ? [] : [rest]
            var i = start + 1
            while i < lines.count, out.count < sectionLines, !isLabel(lines[i]), !isHeading(lines[i]), !lines[i].hasPrefix(barMarker) {
                out.append(lines[i]); i += 1
            }
            return out
        }
    }

    /// Any percentage at all in the section: if none parses cleanly, the section is ambiguous.
    private static func hasPercent(_ lines: [String]) -> Bool {
        lines.contains { $0.range(of: #"\d\s*%"#, options: .regularExpression) != nil }
    }

    private static let num = #"(\d{1,3}(?:\.\d+)?)\s*%"#
    private static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: [.caseInsensitive]) }
    private static let usedRegexes = [
        rx("^" + num + #"$"#), // the bar's own figure, shown as used
        rx("^" + num + #"\s*(?:used|使用済み|使用|を使用|を使用済み|使用中)$"#),
        rx(#"^(?:used|usage|使用済み|使用率|使用量|使用)\s*[:：]?\s*"# + num + "$"),
    ]
    private static let leftRegexes = [
        rx("^" + num + #"\s*(?:left|remaining|available|残り|残っています)$"#),
        rx(#"^(?:残り|left|remaining)\s*[:：]?\s*"# + num + "$"),
    ]

    /// Only whole lines like "23% used" / "23%" / "70% left" / "残り 70%" / "使用率 23%" count.
    /// Anything else ("40% off", "2 requests left", "20% 40%") is ignored; two different values = unknown.
    static func usedPercent(_ lines: [String]) -> Double? {
        func value(_ regex: NSRegularExpression, _ line: String) -> Double? {
            let ns = line as NSString
            guard let m = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  let v = Double(ns.substring(with: m.range(at: 1))), (0...100).contains(v) else { return nil }
            return v
        }
        var values: [Double] = []
        // A bare "70%" under a separate "Remaining" line is a remaining value.
        let directionLines: Set<String> = ["remaining", "left", "available", "remaining usage", "usage remaining", "残り", "残量", "利用可能", "残りの使用量"]
        let leftContext = lines.contains { directionLines.contains($0.lowercased()) }
        // Any other percentage on a line ("40% off") makes the section ambiguous.
        var stray = false
        for line in lines {
            if leftContext, let v = value(usedRegexes[0], line) { values.append(100 - v) }
            else if let v = usedRegexes.lazy.compactMap({ value($0, line) }).first { values.append(v) }
            else if let v = leftRegexes.lazy.compactMap({ value($0, line) }).first { values.append(100 - v) }
            else if line.range(of: #"\d\s*%"#, options: .regularExpression) != nil { stray = true }
        }
        if stray { return nil }
        let distinct = Set(values)
        return distinct.count == 1 ? distinct.first : nil
    }

    /// Short, redacted lines for diagnosing an unreadable page: only lines with a digit, % or a
    /// usage word, never e-mail addresses, max 40 lines of 80 chars. Kept only on this Mac.
    /// Only usage words, percentages, times and dates survive; every other word becomes "…".
    static func shapeOnly(_ line: String) -> String {
        let words = (fivePrefixes + weekPrefixes + leftWords + ["usage", "limits", "limit", "used", "resets", "reset", "at", "in", "on",
            "上限", "使用済み", "使用率", "使用量", "使用", "利用状況", "リセット", "時間", "ごと", "週間", "現在", "毎週", "に", "の", "まで", "で", "され", "ます", "量", "状況", "率", "済み"])
            .sorted { $0.count > $1.count }
            .map { w in w.unicodeScalars.allSatisfy(\.isASCII) ? #"\b"# + NSRegularExpression.escapedPattern(for: w.trimmingCharacters(in: .whitespaces)) + #"\b"#
                                                               : NSRegularExpression.escapedPattern(for: w) }
            .joined(separator: "|")
        let rx = try! NSRegularExpression(pattern: #"\d{1,3}(?:\.\d+)?\s*%|\b\d{1,2}:\d{2}\b|\d{1,2}(?:月|日|時|分)|(?i:"# + words + ")")
        let ns = line as NSString
        var out = "", last = 0
        for m in rx.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            let gap = ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += gap.trimmingCharacters(in: .whitespaces).isEmpty ? gap : (gap.hasPrefix(" ") ? " … " : "…")
            out += ns.substring(with: m.range); last = m.range.location + m.range.length
        }
        if last < ns.length { out += "…" }
        return out
    }

    /// Every digit becomes "#" except percentages, hh:mm times and 月/日/時/分 dates.
    static func maskNumbers(_ line: String) -> String {
        let keep = try! NSRegularExpression(pattern: #"\d{1,3}(?:\.\d+)?\s*%|\b\d{1,2}:\d{2}\b|\d{1,2}(?:月|日|時|分)"#)
        let ns = line as NSString
        var out = "", last = 0
        for m in keep.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
                .replacingOccurrences(of: #"\p{N}"#, with: "#", options: .regularExpression)
            out += ns.substring(with: m.range); last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last).replacingOccurrences(of: #"\p{N}"#, with: "#", options: .regularExpression)
    }

    static func redactedSample(_ raw: String) -> String {
        let keep = ["%", "limit", "usage", "reset", "used", "left", "上限", "使用", "利用", "リセット", "残り", "週", "時間", "@@bar"]
        let lines = normalize(raw).components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { l in !l.isEmpty && l.count <= 80 && (l.contains(where: \.isNumber) || keep.contains { l.lowercased().contains($0) }) }
            .filter { l in keep.contains { l.lowercased().contains($0) } }
            .map { $0.replacingOccurrences(of: #"\S+@\S+"#, with: "<email>", options: .regularExpression) }
            // Only percentages, times and dates keep their digits; any other number becomes "#".
            .map(maskNumbers).map(shapeOnly)
        return lines.prefix(40).joined(separator: "\n")
    }

    private static func resetLine(_ lines: [String]) -> String? {
        lines.first { $0.lowercased().contains("reset") || $0.contains("リセット") }.map { String($0.prefix(80)) }
    }

    static func section(from outcome: Outcome, observedAt: Date) -> ProviderSection? {
        guard case let .reading(r) = outcome else { return nil }
        var windows: [UsageLimit] = []
        if let used = r.fiveHourUsed {
            var w = UsageLimit(title: "Gemini · 5h", leftPercent: 100 - used, resetText: r.fiveHourReset ?? "")
            w.observedAt = observedAt
            windows.append(w)
        }
        if let used = r.weeklyUsed {
            var w = UsageLimit(title: "Gemini · Weekly", leftPercent: 100 - used, resetText: r.weeklyReset ?? "")
            w.observedAt = observedAt
            windows.append(w)
        }
        return ProviderSection(provider: .gemini, windows: windows, stats: [], failureText: nil)
    }
}

/// When to read. Pure so it can be tested.
enum GeminiReadPolicy {
    /// Quiet background interval when Gemini is not actively being used (12 reads/hour max).
    static let interval: TimeInterval = 5 * 60
    /// Responsive cadence while the user is actively using Gemini (app active or quota recently moved).
    static let activeInterval: TimeInterval = 60
    /// How long after Gemini activity the responsive cadence remains active.
    static let activeWindow: TimeInterval = 10 * 60
    /// Delay after a window's reset time before triggering a targeted post-reset refresh.
    static let resetLeadDelay: TimeInterval = 8
    /// Minimum spacing for post-reset retries (attempt 0, attempt 1).
    static let resetRetryGaps: [TimeInterval] = [25, 35]
    /// Minimum spacing for an explicit user Refresh click.
    static let manualMinGap: TimeInterval = 20
    /// A shown value older than this (no reads because the Mac was idle or asleep) is marked stale.
    static let staleAfter: TimeInterval = 10 * 60
    /// After 15 minutes without input, only the opt-in widget may refresh in interactive mode.
    static let idleLimit: TimeInterval = 15 * 60
    /// Page loaded longer ago than this: its numbers may be old.
    static let pageOldAfter: TimeInterval = 30 * 60
    /// A halt is never permanent: after this long the page is read once more, and a page that
    /// still asks to sign in halts again for another hour.
    static let haltRetryAfter: TimeInterval = 60 * 60

    struct Signals: Equatable {
        var now: Date
        var idleSeconds: TimeInterval
        var screenAsleep: Bool
        var hour: Int
        /// True when the user recently used Gemini.app or Gemini quota changed.
        var geminiRecentlyActive = false
        /// True for an explicit Refresh click by the user.
        var manualRefresh = false
        var widgetFeedEnabled = false
    }

    struct State: Equatable {
        /// Persisted across toggles and restarts.
        var lastRead: Date?
        var halted = false
        /// When the halt began; nil for old data saved before this was recorded.
        var haltedAt: Date?
        /// Earliest announced reset time among currently known windows (in-memory / cache).
        var nextResetAt: Date?
        /// How many post-reset reads have already been attempted for `nextResetAt`.
        var resetRetryCount = 0
    }

    /// Returns the required monotonic spacing if a read should happen now, or nil if no read is due.
    static func requiredSpacing(_ state: State, _ s: Signals) -> TimeInterval? {
        guard !haltBlocking(state, now: s.now), !s.screenAsleep else { return nil }
        let cadence = s.geminiRecentlyActive ? activeInterval : interval
        let targetSpacing: TimeInterval
        if s.idleSeconds >= idleLimit {
            guard s.widgetFeedEnabled else { return nil }
            targetSpacing = interval
        } else if s.manualRefresh {
            targetSpacing = manualMinGap
        } else if isResetDue(state, now: s.now) {
            targetSpacing = resetRetryGaps[min(state.resetRetryCount, resetRetryGaps.count - 1)]
        } else {
            targetSpacing = cadence
        }
        guard let last = state.lastRead else { return 0 }
        let since = s.now.timeIntervalSince(last)
        return since >= targetSpacing ? targetSpacing : nil
    }

    static func isResetDue(_ state: State, now: Date) -> Bool {
        guard let reset = state.nextResetAt, state.resetRetryCount < resetRetryGaps.count else { return false }
        return now >= reset.addingTimeInterval(resetLeadDelay)
    }

    /// Read in the background (no focus needed) while the user is at the Mac.
    static func shouldRead(_ state: State, _ s: Signals) -> Bool {
        requiredSpacing(state, s) != nil
    }

    /// A halt whose time is unknown (old data) or whose hour has passed blocks nothing.
    static func haltBlocking(_ state: State, now: Date) -> Bool {
        guard state.halted, let at = state.haltedAt else { return false }
        return now.timeIntervalSince(at) < haltRetryAfter
    }
}

@MainActor
final class GeminiAppUsageMonitor {
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var lastReadUptime: TimeInterval?
    static let enabledKey = "geminiAppReadingEnabled"
    static let cacheKey = "geminiAppLastReading"
    private static let cacheVersion = 2
    private static let blockedSinceKey = "geminiAppFeedBlockedSince"
    static let lastReadKey = "geminiAppLastReadAt"
    static let haltedKey = "geminiAppHalted"
    static let haltedAtKey = "geminiAppHaltedAt"
    nonisolated static let geminiAppBundleID = "com.google.GeminiMacOS"

    static let retryRequest = Notification.Name("UsageRings.GeminiRetry")
    static let signInText = "Gemini を読む Aside プロファイルで Gemini にサインインしてください"
    static let signInRequest = Notification.Name("UsageRings.GeminiSignIn")
    static let signInMenuPath = "メニュー → Gemini にサインイン…"
    private var signingIn = false
    private let failureLog: FetchFailureLog?
    private var sleeping = false
    private let bridge: GeminiUsageReading
    private var readTask: Task<Result<String, GeminiReadError>, Never>?
    private let defaults: UserDefaults
    private var timer: Task<Void, Never>?
    private var inFlight = false
    /// Bumped on every menu toggle; work started under an older generation is discarded.
    private var generation = 0
    var isVisible: () -> Bool = { true }
    private(set) var state = GeminiReadPolicy.State()
    private(set) var section: ProviderSection
    var onChange: ((ProviderSection) -> Void)?
    var clock: () -> Date = { Date() }
    // Background reads are independent of user input and display sleep. System
    // sleep is handled separately via NSWorkspace and cancels any running CLI.
    var idleSeconds: () -> TimeInterval = { 0 }
    var screenAsleep: () -> Bool = { false }
    /// Last time Gemini.app became active or Gemini usage percentages changed.
    private(set) var lastGeminiActivityAt: Date?
    /// Last observed leftPercent per window title, used to detect active usage.
    private var lastObservedPercents: [String: Double] = [:]
    init(bridge: GeminiUsageReading? = nil, defaults: UserDefaults = .standard, failureLog: FetchFailureLog? = nil) {
        self.bridge = bridge ?? GeminiFallbackReader(primary: GeminiAsideReader(defaults: defaults),
                                                     session: GeminiHeadlessSession(), defaults: defaults)
        self.failureLog = failureLog ?? (bridge == nil ? .live() : nil)
        self.defaults = defaults
        let at = defaults.double(forKey: Self.lastReadKey)
        state.lastRead = at > 0 ? Date(timeIntervalSince1970: at) : nil
        state.halted = defaults.bool(forKey: Self.haltedKey)
        let haltedAt = defaults.double(forKey: Self.haltedAtKey)
        if state.halted {
            // Old data has no halt time: the last read is when the halt began (nil: retry at once).
            state.haltedAt = haltedAt > 0 ? Date(timeIntervalSince1970: haltedAt) : state.lastRead
        }
        section = ProviderSection(provider: .gemini, windows: [], stats: [], failureText: "不明")
        if (state.halted || !isEnabled), defaults.object(forKey: Self.cacheKey) != nil,
           defaults.object(forKey: Self.blockedSinceKey) == nil {
            blockFeed(at: state.haltedAt ?? clock())
        }
        observeRetry()
        section = cachedOrUnknown(startText)
        // Seed baseline percentages directly from cache so the very first usage drop after launch
        // is detected immediately (even before a custom clock is injected or across a reset boundary).
        let cached = cachedWindows()
        for window in cached { lastObservedPercents[window.title] = window.leftPercent }
        syncTrackedReset(from: cached.compactMap(\.resetAt))
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    private var active: Bool { isEnabled && isVisible() }

    var startText: String {
        if !isEnabled { return "オフ（メニューで「Gemini の使用量を読む」をオン）" }
        if let retry = haltRetryText() { return "\(Self.signInText)（\(retry)に自動で再確認）" }
        return "取得中（バックグラウンドで自動更新します）"
    }

    /// "HH:mm" of the automatic re-read while a halt is still running; nil when not halted,
    /// already due, or halted by old data that has no halt time.
    private func haltRetryText(now: Date? = nil) -> String? {
        guard state.halted, let at = state.haltedAt else { return nil }
        let retry = at.addingTimeInterval(GeminiReadPolicy.haltRetryAfter)
        guard (now ?? clock()) < retry else { return nil }
        let f = DateFormatter(); f.locale = Locale(identifier: "ja_JP"); f.dateFormat = "HH:mm"
        return f.string(from: retry)
    }

    func start() {
        observeRetry()
        sleeping = false
        observeGeminiAppActivity()
        publish(cachedOrUnknown(startText))
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(250))
            }
        }
    }

    func stop() {
        generation += 1
        readTask?.cancel()
        bridge.shutdownForTermination() // only the app quitting stops the monitor
        timer?.cancel(); timer = nil
        if let o = retryObserver { NotificationCenter.default.removeObserver(o); retryObserver = nil }
        if let o = signInObserver { NotificationCenter.default.removeObserver(o); signInObserver = nil }
        for o in appActivityObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        appActivityObservers = []
    }
    private var retryObserver: NSObjectProtocol?
    private var signInObserver: NSObjectProtocol?
    private var appActivityObservers: [NSObjectProtocol] = []

    private func observeRetry() {
        guard retryObserver == nil else { return }
        retryObserver = NotificationCenter.default.addObserver(forName: Self.retryRequest, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.retry() }
        }
        signInObserver = NotificationCenter.default.addObserver(forName: Self.signInRequest, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.signIn() }
        }
    }

    /// The only path that shows a browser window: the user asked for it from the menu.
    func signIn() async {
        guard isEnabled, !sleeping, !signingIn else { return }
        signingIn = true
        let gen = generation
        publish(cachedOrUnknown("サインイン中（専用の Chrome を閉じると読み取ります）"))
        let closed = await bridge.signIn()
        signingIn = false
        guard gen == generation else { return } // stopped, disabled or asleep meanwhile
        guard closed else {
            logFailure("signInWindowFailed", .launchFailure)
            publish(cachedOrUnknown("サインイン用の Chrome を開けませんでした（Google Chrome を確認し、専用の窓を閉じて再試行してください）"))
            return
        }
        while inFlight { try? await Task.sleep(for: .milliseconds(200)) }
        guard gen == generation else { return } // stopped, disabled or asleep while waiting
        lastReadUptime = nil
        state.lastRead = nil
        setHalted(false)
        publish(cachedOrUnknown(startText))
        await tick(manual: true)
    }

    private var signInHint: String {
        bridge.needsSignIn ? "。\(Self.signInMenuPath) で予備の読み取りを使えます" : ""
    }

    private func logFailure(_ kind: String, _ reason: UsageFailureReason) {
        failureLog?.record(provider: ProviderID.gemini.rawValue, reason: reason, exitCode: nil, message: kind, at: clock())
    }

    /// Local-only OS signal: when the user activates or leaves the official macOS Gemini app,
    /// mark Gemini as actively used (60 s cadence) and check immediately on leave without
    /// adding any background polling when Gemini is idle.
    private func observeGeminiAppActivity() {
        guard appActivityObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let onActivate = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.geminiAppBundleID else { return }
            Task { @MainActor in self?.noteGeminiActivity() }
        }
        let onDeactivate = center.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.geminiAppBundleID else { return }
            Task { @MainActor in
                self?.noteGeminiActivity()
                await self?.tick()
            }
        }
        appActivityObservers = [onActivate, onDeactivate]
        appActivityObservers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == GeminiAsideReader.bundleID else { return }
            MainActor.assumeIsolated { self?.readTask?.cancel() }
        })
        appActivityObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sleeping = true
                self?.generation += 1
                self?.readTask?.cancel()
                self?.bridge.shutdown()
            }
        })
        appActivityObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.sleeping = false
                await self?.tick()
            }
        })
    }

    func noteGeminiActivity(at date: Date? = nil) {
        lastGeminiActivityAt = date ?? clock()
    }

    func isGeminiRecentlyActive(at now: Date) -> Bool {
        guard let last = lastGeminiActivityAt else { return false }
        let dt = now.timeIntervalSince(last)
        return dt >= 0 && dt <= GeminiReadPolicy.activeWindow
    }

    /// Triggered on system wake or clock change: check immediately instead of waiting for the next timer.
    func handleWakeOrResume() {
        Task { @MainActor [weak self] in await self?.tick() }
    }

    /// Triggered when Gemini visibility is turned on: refresh immediately if enabled.
    func handleVisibilityChanged() {
        Task { @MainActor [weak self] in await self?.tick() }
    }

    /// Explicit user Refresh click: reads immediately if safety gates (halt + 20 s cooldown) allow.
    func refreshNow() {
        Task { @MainActor [weak self] in await self?.tick(manual: true) }
    }

    func retry() async {
        guard active, !inFlight, !sleeping else { return }
        // Only a read that tick() would really start may clear the halt: inside the manual gap
        // (or without Aside) keep the halted state and its text instead of a stuck "取得中…".
        var probe = state
        probe.halted = false
        let now = clock()
        if let last = probe.lastRead, now < last { probe.lastRead = now }
        guard bridge.isRunning, readSpacing(state: probe, manual: true, now: now) != nil else { return }
        setHalted(false)
        publish(cachedOrUnknown(startText))
        await tick(manual: true)
    }

    func setEnabled(_ on: Bool) async {
        defaults.set(on, forKey: Self.enabledKey)
        generation += 1
        setHalted(false)
        guard on else {
            readTask?.cancel()
            bridge.shutdown()
            blockFeed(at: clock())
            publish(cachedOrUnknown("オフ"))
            return
        }
        publish(cachedOrUnknown(startText))
        await tick()
    }

    /// The spacing tick() requires before reading now, or nil when no read is due. Shared with retry().
    private func readSpacing(state: GeminiReadPolicy.State, manual: Bool, now: Date,
                             uptime up: TimeInterval? = nil) -> TimeInterval? {
        let signals = GeminiReadPolicy.Signals(
            now: now,
            idleSeconds: idleSeconds(),
            screenAsleep: screenAsleep(),
            hour: Calendar.current.component(.hour, from: now),
            geminiRecentlyActive: isGeminiRecentlyActive(at: now),
            manualRefresh: manual,
            widgetFeedEnabled: defaults.bool(forKey: PanelPreferences.feedEnabledKey)
        )
        guard let spacing = GeminiReadPolicy.requiredSpacing(state, signals) else { return nil }
        // Monotonic guard: a wall-clock jump forward can never shorten spacing within this run.
        let up = up ?? uptime()
        if let last = lastReadUptime, up - last < spacing { return nil }
        return spacing
    }

    func tick(manual: Bool = false) async {
        guard active, !inFlight, !sleeping else { return }
        inFlight = true
        defer { inFlight = false }
        let gen = generation
        // A halted monitor is not excluded here: a retry read only starts once the halt has
        // expired (shouldRead), and it must be allowed to see its own result so a good page can
        // clear the halt. `tick` is serialised by `inFlight`, so nothing else changes the halt.
        func current() -> Bool { gen == generation && active }
        let now = clock()
        if let last = state.lastRead, now < last { // clock moved back: rebase, read again after interval
            state.lastRead = now; defaults.set(now.timeIntervalSince1970, forKey: Self.lastReadKey)
        }
        if let at = state.haltedAt, now < at { // same for the halt time: never stay halted forever
            state.haltedAt = now; defaults.set(now.timeIntervalSince1970, forKey: Self.haltedAtKey)
        }
        if let since = defaults.object(forKey: Self.blockedSinceKey) as? Date, since > now {
            blockFeed(at: now)
        }
        dropExpiredWindowsIfNeeded(now)
        markStaleIfOld(now)
        let up = uptime()
        guard readSpacing(state: state, manual: manual, now: now, uptime: up) != nil else { return }
        guard bridge.isRunning else {
            if !signingIn, section.failureText?.contains("Aside が起動していません") != true {
                logFailure("asideNotRunning", .transport)
                publish(cachedOrUnknown("Aside が起動していません" + signInHint))
            }
            return
        }
        if manual { bridge.resetFallbackRest() }
        let wasResetRetry = !manual && GeminiReadPolicy.isResetDue(state, now: now)
        if wasResetRetry { state.resetRetryCount += 1 }
        lastReadUptime = up
        let readAt = clock() // spacing counts from the actual read, not the tick start
        state.lastRead = readAt
        defaults.set(readAt.timeIntervalSince1970, forKey: Self.lastReadKey)
        let task = Task { await bridge.read() }
        readTask = task
        let result = await task.value
        readTask = nil
        guard current() else { return }
        switch result {
        case .failure(.timedOut):
            logFailure("timedOut", .timeout)
            publish(cachedOrUnknown("不明（Aside の応答がありません。次の更新で自動再試行します\(signInHint)）"))
        case .failure(.authenticationRequired):
            logFailure("asideSignInRequired", .logout)
            publish(cachedOrUnknown(haltText("一時停止（" + Self.signInText, at: now)))
        case .failure(.failed):
            logFailure("asideFailed", .other)
            publish(cachedOrUnknown("不明（Aside の読み取りに一時失敗。次の更新で自動再試行します\(signInHint)）"))
        case .failure(.profileDisconnected):
            logFailure("asideDisconnected", .transport)
            publish(cachedOrUnknown("不明（Aside が切断中です。次の更新で自動再試行します\(signInHint)）"))
        case .failure(.notRunning):
            logFailure("asideNotRunning", .transport)
            publish(cachedOrUnknown("Aside が起動していません" + signInHint))
        case .failure(.headlessSignInRequired):
            logFailure("headlessSignInRequired", .logout)
            publish(cachedOrUnknown("不明（予備の Chrome でサインインが必要です。\(Self.signInMenuPath)）"))
        case .failure(.accountMismatch):
            logFailure("accountMismatch", .logout)
            publish(cachedOrUnknown("不明（予備の Chrome が別のアカウントです。\(Self.signInMenuPath) で同じアカウントにしてください）"))
        case let .success(text):
            switch GeminiAppUsageParser.parse(text) {
            case .blocked:
                logFailure("blocked", .logout)
                publish(cachedOrUnknown(haltText("一時停止（Gemini を読む Aside プロファイルで Gemini の本人確認を完了してください", at: now)))
            case .pageError:
                logFailure("pageError", .providerError)
                // Google's own "something went wrong" box: a retry usually works, so never halt.
                publish(cachedOrUnknown("不明（Gemini 側の一時的なエラー表示。自動で再読込します）"))
            case .unknown:
                logFailure("unreadable", .providerError)
                Self.saveDiagnostic(GeminiAppUsageParser.redactedSample(text))
                publish(cachedOrUnknown("不明（使用量の数字を読み取れませんでした）"))
            case let outcome:
                let loaded = GeminiAppUsageParser.pageLoadedAt(text)
                // A previously loaded page must not acquire a newer timestamp on every export.
                // The fallback loads its page after this tick began, so bound it by the current time.
                let observed = min(loaded ?? now, clock())
                if var fresh = GeminiAppUsageParser.section(from: outcome, observedAt: observed) {
                    // A page loaded before the halt cannot prove successful reauthentication.
                    if let since = defaults.object(forKey: Self.blockedSinceKey) as? Date, observed < since {
                        publish(cachedOrUnknown("新しい使用量の取得を待っています"))
                        return
                    }
                    setHalted(false, at: now)
                    let (resolved, passedResets) = Self.resolvingResetsWithPassed(fresh, pageLoaded: loaded ?? now, now: now)
                    let account = GeminiAppUsageParser.accountID(in: text, defaults: defaults)
                    let parsedTitles = Set(fresh.windows.map(\.title))
                    fresh = resolved
                    if parsedTitles.count < 2, let account,
                       defaults.dictionary(forKey: Self.cacheKey)?["accountID"] as? String == account.rawValue {
                        for window in cachedWindows() where !parsedTitles.contains(window.title) {
                            guard let reset = window.resetAt, reset > now, let at = window.observedAt, at <= observed,
                                  window.geminiObservation != .legacy || now.timeIntervalSince(at) < GeminiReadPolicy.staleAfter else { continue }
                            fresh.windows.append(window)
                            fresh.stats.append(ProviderStat(title: window.title, valueText: "前回の取得値"))
                        }
                    }
                    recordActivityIfChanged(fresh, at: now)
                    // If the page still echoed an elapsed reset, keep tracking it so the second
                    // post-reset retry can still fire instead of jumping ahead to the weekly reset.
                    let trackedResets = passedResets.isEmpty ? fresh.windows.compactMap(\.resetAt) : passedResets
                    syncTrackedReset(from: trackedResets)
                    if !fresh.windows.isEmpty {
                        save(fresh, account: account)
                        defaults.removeObject(forKey: Self.blockedSinceKey)
                    } else {
                        defaults.removeObject(forKey: Self.cacheKey)
                    }
                    if fresh.windows.isEmpty {
                        fresh.geminiFeedState = .blocked
                        publish(fresh)
                        return
                    }
                    if let note = Self.pageAgeNote(loaded: loaded, now: now) {
                        fresh.isStale = true
                        fresh.failureText = note
                    }
                    publish(fresh)
                }
            }
        }
    }

    private func recordActivityIfChanged(_ section: ProviderSection, at now: Date) {
        var current: [String: Double] = [:]
        for w in section.windows { current[w.title] = w.leftPercent }
        if !lastObservedPercents.isEmpty, current != lastObservedPercents {
            lastGeminiActivityAt = now
        }
        if !current.isEmpty { lastObservedPercents = current }
    }

    private func syncTrackedReset(from dates: [Date]) {
        let earliest = dates.min()
        if earliest != state.nextResetAt {
            state.nextResetAt = earliest
            state.resetRetryCount = 0
        }
    }

    /// Never leave an elapsed window percentage on screen while waiting for the post-reset refresh.
    private func dropExpiredWindowsIfNeeded(_ now: Date) {
        let expired = section.windows.filter { ($0.resetAt ?? .distantFuture) <= now }
        guard !expired.isEmpty else { return }
        if !section.isStale, expired.allSatisfy({ $0.geminiObservation != .current }) {
            // Expiry of an older, carried-over window cannot invalidate the latest read.
            var remaining = section
            let titles = Set(expired.map(\.title))
            remaining.windows.removeAll { titles.contains($0.title) }
            remaining.stats.removeAll { titles.contains($0.title) }
            publish(remaining)
            return
        }
        publish(cachedOrUnknown("リセット時刻を過ぎました（最新値を自動取得中）"))
    }

    /// Turns the page's reset text into a date (relative to when the tab was loaded). The page never
    /// updates by itself, so once a shown reset time has passed the old % is meaningless: drop it.
    static func resolvingResets(_ section: ProviderSection, pageLoaded: Date, now: Date,
                                calendar: Calendar = .current) -> ProviderSection {
        resolvingResetsWithPassed(section, pageLoaded: pageLoaded, now: now, calendar: calendar).0
    }

    static func resolvingResetsWithPassed(_ section: ProviderSection, pageLoaded: Date, now: Date,
                                          calendar: Calendar = .current) -> (ProviderSection, [Date]) {
        var out = section
        var passed: [Date] = []
        out.windows = section.windows.compactMap { w in
            guard let at = resetDate(w.resetText, after: pageLoaded, calendar: calendar) else { return w }
            if at <= now { passed.append(at); return nil }
            var r = w; r.resetAt = at; return r
        }
        if !passed.isEmpty {
            out.isStale = true
            out.failureText = "不明/要更新（リセット時刻を過ぎました。自動で再取得します）"
        }
        return (out, passed)
    }

    /// "Resets at 4:10 PM", "Resets Nov 2", "16:10にリセット", "午後4:10にリセット", "11月2日にリセット" → next such moment after `base`.
    static func resetDate(_ text: String, after base: Date, calendar: Calendar = .current) -> Date? {
        func firstMatch(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<m.numberOfRanges).map { i in
                Range(m.range(at: i), in: text).map { String(text[$0]) } ?? ""
            }
        }
        var hour: Int?, minute: Int?
        if let g = firstMatch(#"(午前|午後)?\s*(\d{1,2}):(\d{2})\s*([AP]M)?"#), var h = Int(g[1]), let mi = Int(g[2]) {
            let jpMeridiem = g[0]
            let enMeridiem = g[3].uppercased()
            if enMeridiem == "PM" || jpMeridiem == "午後", h < 12 { h += 12 }
            if (enMeridiem == "AM" || jpMeridiem == "午前"), h == 12 { h = 0 }
            hour = h; minute = mi
        }
        let months = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
        var mo: Int?, d: Int?
        if let g = firstMatch(#"\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\.?\s+(\d{1,2})\b"#) {
            mo = months.firstIndex(of: g[0].lowercased()).map { $0 + 1 }; d = Int(g[1])
        } else if let g = firstMatch(#"(\d{1,2})月(\d{1,2})日"#) {
            mo = Int(g[0]); d = Int(g[1])
        }
        // Date and time together ("11月4日の7:39", "Nov 4, 7:39 AM"), date only, or time only.
        if let mo, let d {
            return calendar.nextDate(after: base.addingTimeInterval(-86_400),
                                     matching: DateComponents(month: mo, day: d, hour: hour ?? 0, minute: minute ?? 0),
                                     matchingPolicy: .nextTime)
        }
        guard let hour, let minute else { return nil }
        return calendar.nextDate(after: base, matching: DateComponents(hour: hour, minute: minute), matchingPolicy: .nextTime)
    }

    /// Shown only if a non-dedicated user tab was read and loaded long ago.
    static func pageAgeNote(loaded: Date?, now: Date) -> String? {
        guard let loaded, now.timeIntervalSince(loaded) > GeminiReadPolicy.pageOldAfter else { return nil }
        let mins = Int(now.timeIntervalSince(loaded) / 60)
        let age = mins >= 120 ? "\(mins / 60)時間前" : "\(mins)分前"
        let f = DateFormatter(); f.locale = Locale(identifier: "ja_JP"); f.dateFormat = "M/d HH:mm"
        return "タブを \(f.string(from: loaded))（\(age)）に開いたときの値で古い可能性"
    }

    /// A fresh value that has not been re-read for a while is shown as stale with its time.
    private func markStaleIfOld(_ now: Date) {
        guard !section.isStale, let observed = section.windows.first?.observedAt,
              now.timeIntervalSince(observed) > GeminiReadPolicy.staleAfter else { return }
        publish(cachedOrUnknown("しばらく更新していません（操作再開後に自動更新）"))
    }

    /// Redacted lines of the last unreadable page, local only (~/Library/Application Support/UsageRings).
    static func saveDiagnostic(_ sample: String) {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("UsageRings", isDirectory: true) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? sample.write(to: dir.appendingPathComponent("gemini-unreadable-sample.txt"), atomically: true, encoding: .utf8)
    }

    // The retry cooldown can be cleared before the next authenticated observation.
    private func blockFeed(at date: Date) {
        defaults.set(date, forKey: Self.blockedSinceKey)
    }

    private func setHalted(_ on: Bool, at date: Date? = nil) {
        state.halted = on
        defaults.set(on, forKey: Self.haltedKey)
        guard on else {
            state.haltedAt = nil
            defaults.removeObject(forKey: Self.haltedAtKey)
            return
        }
        let at = date ?? clock()
        state.haltedAt = at
        blockFeed(at: at)
        defaults.set(at.timeIntervalSince1970, forKey: Self.haltedAtKey)
    }

    /// Starts (or restarts) a halt and says when the automatic re-read happens, so a user never
    /// has to guess that the next read is coming by itself. `reason` is the text without its
    /// closing parenthesis.
    private func haltText(_ reason: String, at now: Date) -> String {
        setHalted(true, at: now)
        guard let retry = haltRetryText(now: now) else { return reason + "）" }
        return "\(reason)。\(retry) に自動で再確認／メニューから再試行できます）"
    }

    private func publish(_ s: ProviderSection) {
        section = s; onChange?(s)
    }

    private func save(_ section: ProviderSection, account: AccountID?) {
        let rows = section.windows.compactMap { window -> [String: Any]? in
            guard let observed = window.observedAt else { return nil }
            var row: [String: Any] = ["title": window.title, "left": window.leftPercent,
                                      "reset": window.resetText, "observedAt": observed.timeIntervalSince1970]
            if let at = window.resetAt { row["resetAt"] = at.timeIntervalSince1970 }
            if window.geminiObservation == .legacy { row["legacy"] = true }
            return row
        }
        guard let oldest = section.windows.compactMap(\.observedAt).min() else { return }
        var cache: [String: Any] = ["version": Self.cacheVersion, "at": oldest.timeIntervalSince1970, "windows": rows]
        if let account { cache["accountID"] = account.rawValue }
        defaults.set(cache, forKey: Self.cacheKey)
    }

    private func cachedWindows() -> [UsageLimit] {
        guard let dict = defaults.dictionary(forKey: Self.cacheKey),
              let rows = dict["windows"] as? [[String: Any]] else { return [] }
        let legacy = dict["version"] as? Int != Self.cacheVersion
        return rows.compactMap { row in
            guard let title = row["title"] as? String, let left = row["left"] as? Double,
                  let at = (legacy ? dict["at"] : row["observedAt"]) as? Double else { return nil }
            let observed = Date(timeIntervalSince1970: at)
            var w = UsageLimit(title: title, leftPercent: left, resetText: row["reset"] as? String ?? "")
            w.observedAt = observed
            w.geminiObservation = legacy || row["legacy"] as? Bool == true ? .legacy : .retained
            w.resetAt = (row["resetAt"] as? Double).map(Date.init(timeIntervalSince1970:))
                ?? Self.resetDate(w.resetText, after: observed)
            return w
        }
    }

    /// Keep the Mac's stale display independent of whether exporting a percentage is allowed.
    func cachedOrUnknown(_ reason: String) -> ProviderSection {
        let now = clock()
        let cached = cachedWindows()
        let windows = cached.filter { ($0.resetAt ?? .distantFuture) > now }
        var s = ProviderSection(provider: .gemini, windows: windows, stats: [], failureText: reason)
        if !isEnabled || state.halted || defaults.object(forKey: Self.blockedSinceKey) != nil {
            s.geminiFeedState = .blocked
        }
        if let oldest = windows.compactMap(\.observedAt).min() {
            let f = DateFormatter(); f.locale = Locale(identifier: "ja_JP"); f.dateFormat = "M/d HH:mm"
            s.failureText = "\(reason) · 最後に読んだ値 \(f.string(from: oldest))"
            s.isStale = true
        } else if !cached.isEmpty {
            s.failureText = "\(reason) · 要更新（前回読んだ値はリセット時刻を過ぎました）"
        }
        return s
    }
}
