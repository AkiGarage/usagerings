import AppKit
import CoreGraphics
import Foundation
import os

/// Reads the Gemini app quota from a signed-in Chrome session displaying gemini.google.com/usage.
/// It keeps its own quiet background window (never activating Chrome, never touching user tabs,
/// never modifying the page DOM, and never reading browser cookies or private APIs).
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
    /// Responsive cadence while the user is actively using Gemini (app/web active or quota recently moved).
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
    /// After 15 minutes without input, only the opt-in widget may refresh an existing worker.
    static let idleLimit: TimeInterval = 15 * 60
    /// Page loaded longer ago than this: its numbers may be old (only relevant for a non-dedicated tab).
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
    /// Halt and screen sleep block all reads. Idle widget reads use only the quiet cadence.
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

enum ChromeAutomationStatus: Equatable { case granted, notDetermined, denied, chromeNotRunning, unavailable }

/// Everything that touches Chrome. Read-only AppleScript; nothing here activates, navigates or launches.
protocol ChromeUsageBridge: Sendable {
    var chromeRunning: Bool { get }
    var chromeFrontmost: Bool { get }
    /// `ask` must only be true from an explicit user action.
    func automationStatus(ask: Bool) async -> ChromeAutomationStatus
    func activeTabURL() async -> String?
    /// innerText of an already-open https://gemini.google.com/usage tab, nil if none.
    func usageTabText(existingWorkerOnly: Bool) async -> Result<String, ChromeReadError>?
    /// Drop every queued, not yet started Chrome request (menu toggle-off).
    func invalidatePending()
    /// Close only UsageRings' own hidden Chrome window (menu toggle-off). Never any other window.
    func closeDedicatedWindow() async
    /// Recreate UsageRings' own hidden window if it is missing (button/menu). Never fronts Chrome.
    func openDedicatedWindow() async
}

/// UsageRings' own hidden Chrome window holding only the usage tab. Found by its window name,
/// so it survives Chrome restarts; recreated at most once per hour if Aki closes it.
import os
let geminiLog = Logger(subsystem: "com.akigarage.usagerings", category: "gemini")
func frontName() -> String { NSWorkspace.shared.frontmostApplication?.localizedName ?? "?" }

// 目的: Gemini アプリの残量 (gemini.google.com/usage) を、ユーザーのタブには一切触れずに読むための
// UsageRings 専用 Chrome バックグラウンドウィンドウ。非表示のまま維持し、このウィンドウのタブだけを更新・読み取りする。
// 利点: ユーザーのタブを前面化・再読み込みしない／Google ページの DOM を改変しない／閉じられても静かに自動復旧する。
enum GeminiDedicatedWindow {
    static let name = "UsageRings Gemini（バックグラウンド）"
    /// Names used by earlier builds; a window found under one is renamed to `name`.
    static let legacyNames = [
        "UsageRings: Gemini残量読み取り用・閉じないで",
        "UsageRings Gemini（自動・閉じても可）",
    ]
    static func isOurs(_ n: String?) -> Bool { guard let n else { return false }; return n == name || legacyNames.contains(n) }
    /// Last dedicated-window lookup: true found, false missing, nil not checked yet.
    private static let found = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    static var lastFound: Bool? { found.withLock { $0 } }
    static func record(found f: Bool?) { found.withLock { $0 = f } }
    static let recreateRequest = Notification.Name("UsageRingsRecreateGeminiWindow")
    /// Quiet UX: show nothing when healthy so the user never has to think about the background window;
    /// surface a status only if auto-recovery could not create the window.
    static func statusText(_ f: Bool?) -> String? { f == false ? "自動復旧待ち" : nil }
    static let reopenInterval: TimeInterval = 60
    static let lastOpenKey = "geminiDedicatedWindowOpenedAt"
    static func mayOpen(lastOpen: Date?, now: Date) -> Bool {
        guard let lastOpen else { return true }
        return now.timeIntervalSince(lastOpen) >= reopenInterval || now < lastOpen
    }

    struct FocusGuard {
        private(set) var original: pid_t?

        init(original: pid_t?) { self.original = original }

        mutating func observe(front: pid_t?, chrome: pid_t?, elapsed: TimeInterval, idle: TimeInterval) {
            guard let front, let chrome, front == original || front == chrome, idle > elapsed else {
                original = nil
                return
            }
        }

        func mayRestore(front: pid_t?, chrome: pid_t?, workerSurfaced: Bool) -> Bool {
            guard let original, let chrome else { return false }
            return workerSurfaced && original != chrome && front == chrome
        }
    }

    struct Worker: Equatable {
        let windowID: String
        let tabID: String

        func closeIfUnchanged(current: Worker?, closeTab: (Worker) -> Bool) -> Bool {
            current == self && closeTab(self)
        }

        func mayReload(current: Worker?, url: String?) -> Bool {
            current == self && url.map(GeminiUsageURL.isUsagePage) == true
        }
    }

    /// Chrome may retain multiple named windows across restarts. An on-screen window may
    /// have been repurposed by the user; never reload, hide or close it as our worker.
    /// Prefer an already-valid hidden worker over any drifted duplicate.
    static func candidateRank(url: String?, visible: Bool) -> Int? {
        guard !visible else { return nil }
        guard let url else { return 3 }
        if GeminiUsageURL.isUsagePage(url) { return 0 }
        if GeminiUsageURL.isGemini(url) || GeminiUsageURL.isRecoverableEmptyTab(url) { return 1 }
        return 2
    }

    /// Closes every hidden worker candidate, best first, so a retry never leaves a named duplicate
    /// that would stop `openDedicatedWindow` from creating the replacement. Stops when none is
    /// left, when a close fails or does not remove the window, or after `limit` windows.
    @discardableResult
    static func closeAll<ID: Equatable>(find: () -> ID?, close: (ID) -> Bool, limit: Int = 8) -> Int {
        var closed = 0, last: ID?
        while closed < limit, let id = find(), id != last, close(id) {
            closed += 1
            last = id
        }
        return closed
    }
}

enum ChromeReadError: Error, Equatable {
    case notAllowed, javascriptDisabled, timedOut, failed, tabAsleep, unexpectedPage, authenticationRequired
}

enum GeminiUsageURL {
    static let base = "https://gemini.google.com/usage"
    /// Exact page only: the base URL, optionally with a query or fragment.
    static func isUsagePage(_ url: String) -> Bool {
        url == base || url.hasPrefix(base + "?") || url.hasPrefix(base + "#")
    }
    static func isGemini(_ url: String) -> Bool { url.hasPrefix("https://gemini.google.com/") }
    static func isRecoverableEmptyTab(_ url: String) -> Bool {
        url.isEmpty || url == "about:blank" || url == "chrome://newtab/" || url == "chrome-error://chromewebdata/"
    }
    /// Classify a redirect without logging a full URL, query, account or page content.
    static func requiresUserAuthentication(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url), let host = parts.host?.lowercased() else { return false }
        return host == "accounts.google.com" || host == "consent.google.com"
            || ((host == "www.google.com" || host == "google.com") && parts.path.hasPrefix("/sorry/"))
    }
}

/// Talks to Chrome with raw Apple events addressed to the running Chrome *process ID*, not
/// its bundle ID: if Chrome has quit, the event fails (procNotFound) instead of launching it.
/// Events are sent with "never interact" + "do not prompt for user consent", so a tick can
/// never raise the macOS Automation dialog, and with an 8 s timeout on a background queue.
struct LiveChromeBridge: ChromeUsageBridge {
    static let bundleID = "com.google.Chrome"
    private static let queue = DispatchQueue(label: "usagerings.gemini.appleevents", qos: .utility)
    static let timeoutSeconds: TimeInterval = 8
    /// kAEDoNotPromptForUserConsent (AE/AppleEvents.h, macOS 10.14+).
    static let doNotPrompt = NSAppleEventDescriptor.SendOptions(rawValue: 0x0002_0000)
    static let sendOptions: NSAppleEventDescriptor.SendOptions = [.waitForReply, .neverInteract, doNotPrompt]

    var chromeRunning: Bool { Self.pid() != nil }
    /// Frontmost app is the very Chrome process we would talk to (not just any Chrome bundle).
    var chromeFrontmost: Bool {
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == Self.bundleID else { return false }
        return front.processIdentifier == Self.pid()
    }

    /// Skips background instances of the same bundle id (e.g. an orphaned `--headless` test Chrome
    /// with its own empty profile), which otherwise received our Apple Events. A visible GUI
    /// automation Chrome is still `.regular`; reads only run while Chrome is frontmost, so the
    /// frontmost regular instance wins, then the oldest.
    static func pid() -> pid_t? { pickApp()?.processIdentifier }

    /// Selection and identity come from the same NSRunningApplication snapshot (no re-lookup by pid).
    private static func pickApp() -> NSRunningApplication? {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let chosen = ChromeInstance.pick(apps.map { ChromeInstance(pid: $0.processIdentifier, regular: $0.activationPolicy == .regular,
                                                                   terminated: $0.isTerminated, active: $0.isActive, launched: $0.launchDate) })
        return apps.first { $0.processIdentifier == chosen }
    }

    private static let epoch = OSAllocatedUnfairLock(initialState: 0)

    /// pid + launch date: a reused pid has a different launch date, so it is never mistaken for the pinned one.
    static func identity(_ pid: pid_t) -> ChromeIdentity? { NSRunningApplication(processIdentifier: pid).map(identity(of:)) }
    static func identity(of app: NSRunningApplication) -> ChromeIdentity {
        ChromeIdentity(pid: app.processIdentifier, launched: app.launchDate, bundleID: app.bundleIdentifier,
                       regular: app.activationPolicy == .regular, terminated: app.isTerminated)
    }
    private static func pinnedTarget() -> ChromeIdentity? { pickApp().map(identity(of:)) }
    /// The one Chrome process a queue slot talks to. Chosen once at the start of the slot, so
    /// every Apple event of one read (front check, tab list, execute javascript) hits the same
    /// process even if another Chrome starts or quits mid-read.
    private static let session = ChromeSession()

    /// Runs on the serial queue; returns `cancelled` if invalidated while waiting in line.
    private static func onQueue<T: Sendable>(cancelled: T, _ work: @escaping @Sendable () -> T) async -> T {
        await onQueue(cancelled: cancelled) { (_: () -> Bool) in work() }
    }

    /// Variant whose work gets an `alive()` check, so long steps can re-check invalidation mid-way.
    private static func onQueue<T: Sendable>(cancelled: T, _ work: @escaping @Sendable (() -> Bool) -> T) async -> T {
        let started = epoch.withLock { $0 }
        let alive = { epoch.withLock { $0 } == started }
        return await withCheckedContinuation { c in
            queue.async {
                guard alive() else { return c.resume(returning: cancelled) }
                c.resume(returning: session.run(pinning: pinnedTarget()) { work(alive) })
            }
        }
    }

    private static func canRead(existingWorkerOnly: Bool) -> Bool {
        let anyInput = CGEventType(rawValue: ~0)!
        return CGDisplayIsAsleep(CGMainDisplayID()) == 0
            && (existingWorkerOnly || CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) < GeminiReadPolicy.idleLimit)
    }

    func invalidatePending() { Self.epoch.withLock { $0 += 1 } }

    private typealias Worker = GeminiDedicatedWindow.Worker

    // Resolve once by ID. Never follow the window's active tab between Apple events.
    private static func namedSingleTabWorker(_ id: String) -> Worker? {
        guard let w = windowByID(id),
              case let .success(n) = send("core", "getd", direct: property("GNam", of: w)),
              GeminiDedicatedWindow.isOurs(n.stringValue),
              case let .success(tabs) = send("core", "getd", direct: property("ID  ", of: spec("CrTb", form: "indx", every, in: w))),
              tabs.numberOfItems == 1, let tabID = tabs.atIndex(1)?.stringValue, !tabID.isEmpty else { return nil }
        return Worker(windowID: id, tabID: tabID)
    }

    private static func verifiedWorker(_ id: String) -> Worker? {
        guard let worker = namedSingleTabWorker(id), let w = windowByID(id),
              case let .success(visibility) = send("core", "getd", direct: property("pvis", of: w)),
              [code("bool"), code("true"), code("fals")].contains(visibility.descriptorType),
              !visibility.booleanValue else { return nil }
        return worker
    }

    private static func workerTab(_ worker: Worker) -> NSAppleEventDescriptor? {
        guard let w = windowByID(worker.windowID) else { return nil }
        return spec("CrTb", form: "ID  ", NSAppleEventDescriptor(string: worker.tabID), in: w)
    }

    private static func findDedicated() -> Worker? {
        guard case let .success(names) = send("core", "getd", direct: property("GNam", of: window(nil))),
              case let .success(ids) = send("core", "getd", direct: property("ID  ", of: window(nil))),
              names.numberOfItems == ids.numberOfItems, names.numberOfItems > 0 else { return nil }
        var best: (worker: Worker, rank: Int)?
        for i in 1...names.numberOfItems where GeminiDedicatedWindow.isOurs(names.atIndex(i)?.stringValue) {
            guard let id = ids.atIndex(i)?.stringValue, let worker = verifiedWorker(id),
                  let tab = workerTab(worker) else { continue }
            let url: String?
            if case let .success(value) = send("core", "getd", direct: property("URL ", of: tab)) { url = value.stringValue }
            else { url = nil }
            guard let rank = GeminiDedicatedWindow.candidateRank(url: url, visible: false) else { continue }
            if let previous = best, previous.rank <= rank { continue }
            best = (worker, rank)
        }
        return best?.worker
    }

    private static func windowByID(_ id: String) -> NSAppleEventDescriptor? {
        spec("cwin", form: "ID  ", NSAppleEventDescriptor(string: id), in: nil)
    }
    private static func set(_ p: String, of c: NSAppleEventDescriptor?, _ v: NSAppleEventDescriptor) {
        _ = send("core", "setd", direct: property(p, of: c), params: ["data": v])
    }

    // One focus decision for the whole operation. Any input or switch to another
    // application permanently disarms restoration, even if Chrome appears again.
    private final class BackgroundFocus {
        let previous = NSWorkspace.shared.frontmostApplication
        let started = ProcessInfo.processInfo.systemUptime
        private lazy var guardState = GeminiDedicatedWindow.FocusGuard(original: previous?.processIdentifier)

        func observe(workerSurfaced: Bool = false) {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let chrome = session.target?.pid
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
            guardState.observe(front: front, chrome: chrome, elapsed: ProcessInfo.processInfo.systemUptime - started, idle: idle)
            if previous?.bundleIdentifier != bundleID, guardState.mayRestore(front: front, chrome: chrome, workerSurfaced: workerSurfaced) {
                previous?.activate()
            }
        }
    }

    private static func keepBackground(_ w: NSAppleEventDescriptor, focus: BackgroundFocus, worker: Worker? = nil) {
        focus.observe()
        guard case let .success(v) = send("core", "getd", direct: property("pvis", of: w)), v.booleanValue else { return }
        if let worker, namedSingleTabWorker(worker.windowID) != worker { return }
        set("pvis", of: w, NSAppleEventDescriptor(boolean: false))
        focus.observe(workerSurfaced: true)
    }

    /// Creates the hidden window once and returns its window and tab IDs on success.
    /// Never activate Chrome. Restore focus only if the worker surfaced without user input.
    @discardableResult
    private static func openDedicated(alive: () -> Bool = { true },
                                      focus: BackgroundFocus = BackgroundFocus()) -> Worker? {
        focus.observe()
        let made = send("core", "crel", direct: .null(), params: ["kocl": NSAppleEventDescriptor(typeCode: code("cwin"))])
        geminiLog.notice("dedicated open: front before=\(focus.previous?.localizedName ?? "?", privacy: .public) after-make=\(frontName(), privacy: .public)")
        guard case let .success(w) = made, w.descriptorType != code("null") else { return nil }
        keepBackground(w, focus: focus)
        set("GNam", of: w, NSAppleEventDescriptor(string: GeminiDedicatedWindow.name))
        // Never close an unverifiable window. Another tab may already have joined it.
        guard case let .success(idDesc) = send("core", "getd", direct: property("ID  ", of: w)),
              let id = idDesc.stringValue, !id.isEmpty,
              let worker = verifiedWorker(id), let tab = workerTab(worker), alive() else { return nil }
        set("URL ", of: tab, NSAppleEventDescriptor(string: GeminiUsageURL.base))
        keepBackground(w, focus: focus, worker: worker)
        // Chrome re-shows a hidden window when navigation commits; re-hide immediately on every step.
        for _ in 0..<60 {
            guard alive() else { keepBackground(w, focus: focus, worker: worker); return nil }
            Thread.sleep(forTimeInterval: 0.25)
            keepBackground(w, focus: focus, worker: worker)
            if case let .success(l) = send("core", "getd", direct: property("ldng", of: tab)), !l.booleanValue { break }
        }
        keepBackground(w, focus: focus, worker: worker)
        return worker
    }

    /// Wait for the SPA usage numbers to render (up to 12 s) instead of a fixed 3 s sleep,
    /// returning as soon as a decisive outcome (.reading, .blocked, or .pageError) appears.
    /// Pure helper for unit tests; performs no network requests and no DOM writes.
    static func pollUntilDecisive(
        maxAttempts: Int = 24,
        isAlive: () -> Bool = { true },
        beforeAttempt: () -> Void = {},
        sleep: () -> Void = { Thread.sleep(forTimeInterval: 0.5) },
        readOnce: () -> Result<String, ChromeReadError>?
    ) -> Result<String, ChromeReadError>? {
        var lastResult: Result<String, ChromeReadError>?
        for attempt in 0..<max(1, maxAttempts) {
            guard isAlive() else { return nil }
            beforeAttempt()
            let current = readOnce()
            lastResult = current
            switch current {
            case let .success(text):
                if GeminiAppUsageParser.parse(text) != .unknown { return current }
            case .failure(.notAllowed), .failure(.javascriptDisabled), .failure(.timedOut), .failure(.failed), .failure(.unexpectedPage), .failure(.authenticationRequired):
                return current
            case .failure(.tabAsleep), nil:
                break
            }
            if attempt + 1 < maxAttempts {
                guard isAlive() else { return nil }
                sleep()
            }
        }
        return lastResult
    }

    private static func readTabOnce(_ tab: NSAppleEventDescriptor?) -> Result<String, ChromeReadError>? {
        switch send("CrSu", "ExJa", direct: tab, params: ["JvSc": NSAppleEventDescriptor(string: pageScript)]) {
        case let .success(d):
            guard let json = d.stringValue, !json.isEmpty else { return .failure(.tabAsleep) }
            let parsed = usageText(fromJSON: json)
            if parsed == nil {
                geminiLog.notice("dedicated page changed during read; stopping this read")
                return .failure(.unexpectedPage)
            }
            return parsed
        case .failure(.code(-1743)), .failure(.code(-1744)): return .failure(.notAllowed)
        case .failure(.code(12)): return .failure(.javascriptDisabled)
        case .failure(.code(-1712)): return .failure(.timedOut)
        case .failure: return nil
        }
    }

    func openDedicatedWindow() async {
        await Self.onQueue(cancelled: ()) { (alive: () -> Bool) in
            guard Self.status(ask: false) == .granted else { return }
            if Self.findDedicated() == nil {
                UserDefaults.standard.set(Date(), forKey: GeminiDedicatedWindow.lastOpenKey)
                _ = Self.openDedicated(alive: alive)
            }
            GeminiDedicatedWindow.record(found: Self.findDedicated() != nil)
        }
    }

    func closeDedicatedWindow() async {
        await Self.onQueue(cancelled: ()) {
            guard Self.status(ask: false) == .granted else { return }
            // All named hidden workers (healthy and drifted duplicates), not just the best-ranked one.
            let n = GeminiDedicatedWindow.closeAll(find: Self.findDedicated, close: { worker in
                // Close the pinned tab only. Even a last-moment addition survives.
                worker.closeIfUnchanged(current: Self.verifiedWorker(worker.windowID)) { pinned in
                    guard let tab = Self.workerTab(pinned), case .success = Self.send("core", "clos", direct: tab) else { return false }
                    return true
                }
            })
            guard n > 0 else { return }
            GeminiDedicatedWindow.record(found: nil) // closed on purpose (toggle off): no status line
        }
    }

    /// Reload (or freshly open) + read our own quiet background window's tab.
    /// Only non-idle reads may fall back to scanning open usage tabs.
    private static func readDedicated(alive: () -> Bool, existingWorkerOnly: Bool) -> Result<String, ChromeReadError>? {
        let before = frontName()
        let r = readDedicatedInner(alive: alive, existingWorkerOnly: existingWorkerOnly)
        let outcome: String = switch r { case nil: "none"; case .success: "ok"; case let .failure(e): "\(e)" }
        geminiLog.notice("dedicated read: \(outcome, privacy: .public) front before=\(before, privacy: .public) after=\(frontName(), privacy: .public)")
        return r
    }

    private static func readDedicatedInner(alive: () -> Bool, existingWorkerOnly: Bool) -> Result<String, ChromeReadError>? {
        let focus = BackgroundFocus()
        let worker: Worker
        let freshlyOpened: Bool
        if let existing = findDedicated() {
            worker = existing
            freshlyOpened = false
        } else {
            guard !existingWorkerOnly else {
                GeminiDedicatedWindow.record(found: false)
                return nil
            }
            geminiLog.notice("dedicated window not found; attempting quiet auto-recovery")
            let last = UserDefaults.standard.object(forKey: GeminiDedicatedWindow.lastOpenKey) as? Date
            guard GeminiDedicatedWindow.mayOpen(lastOpen: last, now: Date()) else {
                GeminiDedicatedWindow.record(found: false)
                return nil
            }
            UserDefaults.standard.set(Date(), forKey: GeminiDedicatedWindow.lastOpenKey)
            guard let created = openDedicated(alive: alive, focus: focus) else {
                GeminiDedicatedWindow.record(found: false)
                return nil
            }
            worker = created
            freshlyOpened = true
        }
        GeminiDedicatedWindow.record(found: true)
        guard let w = windowByID(worker.windowID), let tab = workerTab(worker) else { return .failure(.failed) }
        func maintainBackground() { keepBackground(w, focus: focus, worker: worker) }
        var navigating = freshlyOpened
        defer { if navigating { maintainBackground() } }
        // Old builds' name: rename to the current one (ours only, checked by findDedicated/openDedicated).
        if !existingWorkerOnly,
           case let .success(n) = send("core", "getd", direct: property("GNam", of: w)),
           GeminiDedicatedWindow.isOurs(n.stringValue), n.stringValue != GeminiDedicatedWindow.name {
            set("GNam", of: w, NSAppleEventDescriptor(string: GeminiDedicatedWindow.name))
        }
        // Reload only when the tab is confirmed to be exactly the usage page.
        let urlResult = send("core", "getd", direct: property("URL ", of: tab))
        switch urlResult {
        case .failure(.code(-1743)), .failure(.code(-1744)): return .failure(.notAllowed)
        case .failure(.code(-1712)): return .failure(.timedOut)
        case let .failure(.code(code)):
            geminiLog.notice("dedicated URL read failed: Apple Event code \(code, privacy: .public)")
            return .failure(.failed)
        case let .success(u):
            guard let url = u.stringValue else {
                geminiLog.notice("dedicated URL not available yet")
                return .failure(.tabAsleep)
            }
            guard GeminiUsageURL.isUsagePage(url) else {
                // Only an ordinary Gemini page or a blank/error tab in our OWN verified window may be restored.
                // Never navigate a sign-in/verification page away or touch a user's other windows.
                if GeminiUsageURL.isGemini(url) || GeminiUsageURL.isRecoverableEmptyTab(url) {
                    guard !existingWorkerOnly, verifiedWorker(worker.windowID) == worker,
                          case let .success(check) = send("core", "getd", direct: property("URL ", of: tab)),
                          check.stringValue == url, alive() else { return .failure(.tabAsleep) }
                    focus.observe()
                    navigating = true
                    geminiLog.notice("dedicated tab drifted to Gemini or blank/error page; restoring")
                    set("URL ", of: tab, NSAppleEventDescriptor(string: GeminiUsageURL.base))
                    return .failure(.tabAsleep)
                }
                if GeminiUsageURL.requiresUserAuthentication(url) {
                    geminiLog.notice("dedicated tab requires Google sign-in or verification")
                    return .failure(.authenticationRequired)
                }
                geminiLog.notice("dedicated tab redirected outside Gemini; waiting for user")
                return .failure(.unexpectedPage)
            }
        }
        if !freshlyOpened {
            // Only this tab of our own window is ever reloaded.
            guard alive() else { return nil }
            let current = verifiedWorker(worker.windowID)
            guard current == worker,
                  case let .success(url) = send("core", "getd", direct: property("URL ", of: tab)),
                  let expected = url.stringValue, worker.mayReload(current: current, url: expected),
                  let script = reloadScript(expected: expected), alive() else { return .failure(.failed) }
            focus.observe()
            navigating = true
            switch send("CrSu", "ExJa", direct: tab, params: ["JvSc": NSAppleEventDescriptor(string: script)]) {
            case let .success(result):
                guard result.stringValue == "reloading" else { return .failure(.tabAsleep) }
            case .failure(.code(12)): return .failure(.javascriptDisabled)
            case .failure(.code(-1743)), .failure(.code(-1744)): return .failure(.notAllowed)
            case .failure(.code(-1712)): return .failure(.timedOut)
            case .failure: return .failure(.failed)
            }
            for _ in 0..<80 {
                guard alive() else { return nil }
                Thread.sleep(forTimeInterval: 0.25)
                maintainBackground()
                if case let .success(l) = send("core", "getd", direct: property("ldng", of: tab)), !l.booleanValue { break }
            }
        }
        // Read-only DOM poll until the SPA finishes rendering usage figures (never writes to DOM).
        return pollUntilDecisive(
            maxAttempts: 48,
            isAlive: alive,
            beforeAttempt: maintainBackground,
            sleep: { Thread.sleep(forTimeInterval: 0.25) },
            readOnce: { readTabOnce(tab) }
        )
    }

    private static func status(ask: Bool) -> ChromeAutomationStatus {
        guard session.target != nil else { return .chromeNotRunning }
        var target = AEAddressDesc()
        let made = bundleID.withCString { AECreateDesc(typeApplicationBundleID, $0, bundleID.utf8.count, &target) }
        guard made == noErr else { return .unavailable }
        defer { AEDisposeDesc(&target) }
        switch AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, ask) {
        case noErr: return .granted
        case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
        case OSStatus(errAEEventNotPermitted): return .denied
        default: return .unavailable
        }
    }

    func automationStatus(ask: Bool) async -> ChromeAutomationStatus {
        await Self.onQueue(cancelled: .unavailable) { Self.status(ask: ask) }
    }

    static func code(_ s: String) -> FourCharCode { s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }

    private static func spec(_ want: String, form: String, _ data: NSAppleEventDescriptor,
                             in container: NSAppleEventDescriptor?) -> NSAppleEventDescriptor? {
        let r = NSAppleEventDescriptor.record()
        r.setDescriptor(NSAppleEventDescriptor(typeCode: code(want)), forKeyword: code("want"))
        r.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: code("form"))
        r.setDescriptor(data, forKeyword: code("seld"))
        r.setDescriptor(container ?? NSAppleEventDescriptor.null(), forKeyword: code("from"))
        return r.coerce(toDescriptorType: code("obj "))
    }
    private static func property(_ p: String, of c: NSAppleEventDescriptor?) -> NSAppleEventDescriptor? {
        spec("prop", form: "prop", NSAppleEventDescriptor(typeCode: code(p)), in: c)
    }
    private static var every: NSAppleEventDescriptor {
        var all = code("all ")
        return NSAppleEventDescriptor(descriptorType: code("abso"), bytes: &all, length: 4)!
    }
    private static func window(_ i: Int32?) -> NSAppleEventDescriptor? {
        spec("cwin", form: "indx", i.map { NSAppleEventDescriptor(int32: $0) } ?? every, in: nil)
    }

    enum SendFailure: Error { case code(Int) }

    /// Synchronous; call only on `queue`.
    private static func send(_ cls: String, _ id: String, direct: NSAppleEventDescriptor?,
                             params: [String: NSAppleEventDescriptor] = [:]) -> Result<NSAppleEventDescriptor, SendFailure> {
        // Never re-pick mid-read: if the pinned process is gone the event fails (procNotFound).
        guard let pinned = session.target, pinned.stillSame(as: identity(pinned.pid)) else { return .failure(.code(-600)) }
        let pid = pinned.pid
        guard let direct else { return .failure(.code(-1)) }
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: code(cls), eventID: code(id), targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if direct.descriptorType != code("null") { event.setParam(direct, forKeyword: keyDirectObject) }
        for (k, v) in params { event.setParam(v, forKeyword: code(k)) }
        do {
            let reply = try event.sendEvent(options: sendOptions, timeout: timeoutSeconds)
            // Re-check after the round trip too: if the pid now names another process, drop the reply.
            guard pinned.stillSame(as: identity(pinned.pid)) else { return .failure(.code(-600)) }
            if let err = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, err != 0 { return .failure(.code(Int(err))) }
            return .success(reply.paramDescriptor(forKeyword: keyDirectObject) ?? .null())
        } catch {
            return .failure(.code((error as NSError).code))
        }
    }

    private static func strings(_ d: NSAppleEventDescriptor) -> [[String]] {
        guard d.numberOfItems > 0 else { return [] }
        return (1...d.numberOfItems).map { i in
            guard let w = d.atIndex(i), w.numberOfItems > 0 else { return [] }
            return (1...w.numberOfItems).map { w.atIndex($0)?.stringValue ?? "" }
        }
    }

    // The event targets the pinned ID. Compare and reload in one JavaScript turn
    // so an intervening navigation cannot redirect a separate Chrome reload event.
    static func reloadScript(expected: String) -> String? {
        guard GeminiUsageURL.isUsagePage(expected), let data = try? JSONEncoder().encode(expected),
              let literal = String(data: data, encoding: .utf8) else { return nil }
        return "(function(){if(location.href!==\(literal))return 'changed';location.reload();return 'reloading';})()"
    }

    /// The page checks its own URL; any other page returns only its URL, never its text.
    static let pageScript = """
    (function(){var b='\(GeminiUsageURL.base)',u=location.href;\
    var ok=u===b||u.indexOf(b+'?')===0||u.indexOf(b+'#')===0;\
    if(!ok)return JSON.stringify({u:u});var t=(document.body&&document.body.innerText)||'',bars=[];\
    document.querySelectorAll('[role=progressbar],progress[value]').forEach(function(e){\
    var pr=e.tagName==='PROGRESS',v=parseFloat(pr?e.getAttribute('value'):e.getAttribute('aria-valuenow'));\
    var mn=pr?0:parseFloat(e.getAttribute('aria-valuemin')||'0'),mx=parseFloat(pr?(e.getAttribute('max')||'1'):(e.getAttribute('aria-valuemax')||'100'));\
    if(!isFinite(v)||!isFinite(mn)||!isFinite(mx)||mx<=mn||v<mn||v>mx)return;var c=e.getAttribute('aria-label')||'',p=e.parentElement,n=0;\
    for(var i=0;i<4&&p&&!n;i++,p=p.parentElement){var x=(p.innerText||'').trim();if(x){c=c+' '+x.slice(0,80);n=1;}}\
    bars.push({c:c.replace(/\\s+/g,' ').slice(0,60),v:Math.round((v-mn)/(mx-mn)*1000)/10});});\
    var o=(window.performance&&performance.timeOrigin)||0;return JSON.stringify({u:u,t:t,b:bars,o:o});})()
    """

    /// Text only when the page itself says it is exactly the usage page.
    static func usageText(fromJSON json: String?) -> Result<String, ChromeReadError>? {
        guard let data = json?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = obj["u"] as? String else { return .failure(.failed) }
        guard GeminiUsageURL.isUsagePage(url) else { return nil }
        guard let body = obj["t"] as? String else { return .failure(.failed) }
        // Page text can never pose as a progress bar: the marker is only added for real bars.
        var text = GeminiAppUsageParser.normalize(body).replacingOccurrences(of: GeminiAppUsageParser.barMarker.trimmingCharacters(in: .whitespaces), with: "@ @bar")
            .replacingOccurrences(of: GeminiAppUsageParser.loadedMarker.trimmingCharacters(in: .whitespaces), with: "@ @loaded")
        for bar in obj["b"] as? [[String: Any]] ?? [] {
            guard let c = bar["c"] as? String, let v = (bar["v"] as? NSNumber)?.doubleValue else { continue }
            text += "\n" + GeminiAppUsageParser.barMarker + c.replacingOccurrences(of: "\n", with: " ") + " = " + String(v)
        }
        if let o = (obj["o"] as? NSNumber)?.doubleValue, o.isFinite, o > 0 {
            text += "\n" + GeminiAppUsageParser.loadedMarker + String(Int(o / 1000))
        }
        return .success(text)
    }

    func activeTabURL() async -> String? {
        await Self.onQueue(cancelled: nil) {
            guard Self.status(ask: false) == .granted,
                  case let .success(d) = Self.send("core", "getd", direct: Self.property("URL ", of: Self.property("acTa", of: Self.window(1))))
            else { return nil }
            return d.stringValue
        }
    }

    func usageTabText(existingWorkerOnly: Bool) async -> Result<String, ChromeReadError>? {
        await Self.onQueue(cancelled: nil) { (alive: () -> Bool) -> Result<String, ChromeReadError>? in
            guard Self.status(ask: false) == .granted else { return .failure(.notAllowed) }
            // Recheck sleep on the queue. Idle widget reads never open a window or scan user tabs.
            guard Self.canRead(existingWorkerOnly: existingWorkerOnly) else { return nil }
            let own = Self.readDedicated(alive: alive, existingWorkerOnly: existingWorkerOnly)
            guard own == nil, !existingWorkerOnly, alive() else { return own }
            let tabs = Self.spec("CrTb", form: "indx", Self.every, in: Self.window(nil))
            guard case let .success(urlDesc) = Self.send("core", "getd", direct: Self.property("URL ", of: tabs)),
                  case let .success(idDesc) = Self.send("core", "getd", direct: Self.property("ID  ", of: tabs)) else { return .failure(.failed) }
            let urls = Self.strings(urlDesc), ids = Self.strings(idDesc)
            guard urls.count == ids.count else { return .failure(.failed) }
            for (w, row) in urls.enumerated() {
                guard row.count == ids[w].count,
                      let t = row.firstIndex(where: GeminiUsageURL.isUsagePage) else { continue }
                // Address the tab by its unique ID so a reordered window cannot redirect the read.
                let tab = Self.spec("CrTb", form: "ID  ", NSAppleEventDescriptor(string: ids[w][t]), in: Self.window(Int32(w + 1)))
                // The page reports its own URL in the same call, so a tab that moved or navigated is never read.
                let js = NSAppleEventDescriptor(string:
                    Self.pageScript)
                // Listing tabs can take seconds: re-check toggle and front tab right before executing.
                guard alive(), Self.canRead(existingWorkerOnly: false) else { return nil }
                // A loading tab (or one Chrome is restoring) is skipped, never scripted mid-load.
                // Chrome's scripting has no "discarded" property; a discarded tab has no live page,
                // so its reply comes back empty and is shown as 不明 below, without retrying.
                if case let .success(l) = Self.send("core", "getd", direct: Self.property("ldng", of: tab)), l.booleanValue {
                    return .failure(.tabAsleep)
                }
                switch Self.send("CrSu", "ExJa", direct: tab, params: ["JvSc": js]) {
                case let .success(d):
                    guard let json = d.stringValue, !json.isEmpty else { return .failure(.tabAsleep) }
                    return Self.usageText(fromJSON: json)
                case .failure(.code(-1743)), .failure(.code(-1744)): return .failure(.notAllowed)
                case .failure(.code(-1712)): return .failure(.timedOut)
                case .failure(.code(-600)): return nil
                case .failure(.code(12)): return .failure(.javascriptDisabled)
                case .failure: return .failure(.failed)
                }
            }
            return nil
        }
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

    private let bridge: ChromeUsageBridge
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
    var idleSeconds: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }
    var screenAsleep: () -> Bool = { CGDisplayIsAsleep(CGMainDisplayID()) != 0 }
    /// Last time Gemini.app became active, Chrome showed gemini.google.com, or Gemini usage percentages changed.
    private(set) var lastGeminiActivityAt: Date?
    /// Last observed leftPercent per window title, used to detect active usage.
    private var lastObservedPercents: [String: Double] = [:]
    /// Throttle lightweight active-tab URL checks while Chrome is frontmost.
    private var lastChromeURLCheckUptime: TimeInterval?
    /// Number of times Chrome was actually asked for page text (tests).
    private(set) var readCount = 0

    init(bridge: ChromeUsageBridge = LiveChromeBridge(), defaults: UserDefaults = .standard) {
        self.bridge = bridge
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
        observeRecreate()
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
        if let retry = haltRetryText() { return "不明（確認ページかエラーのため一時停止。\(retry)に自動で再確認／メニューのオフ→オンですぐ再開）" }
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
        observeRecreate()
        observeGeminiAppActivity()
        publish(cachedOrUnknown(startText))
        timer?.cancel()
        timer = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
            }
        }
    }

    func stop() {
        timer?.cancel(); timer = nil
        if let o = recreateObserver { NotificationCenter.default.removeObserver(o); recreateObserver = nil }
        for o in appActivityObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        appActivityObservers = []
    }
    private var recreateObserver: NSObjectProtocol?
    private var appActivityObservers: [NSObjectProtocol] = []

    private func observeRecreate() {
        guard recreateObserver == nil else { return }
        recreateObserver = NotificationCenter.default.addObserver(forName: GeminiDedicatedWindow.recreateRequest, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.recreateWindow() }
        }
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

    /// Explicit user Refresh click: reads immediately if safety gates (halt + 30 s cooldown) allow.
    func refreshNow() {
        Task { @MainActor [weak self] in await self?.tick(manual: true) }
    }

    /// Button / menu: recreate the hidden window now, then fetch fresh numbers immediately.
    func recreateWindow() async {
        guard active, !inFlight else { return }
        inFlight = true
        generation += 1
        let gen = generation
        bridge.invalidatePending()
        // An explicit retry may replace our hidden worker, not any visible/user tab.
        // Revisit the normal usage page; authentication is never automated.
        await bridge.closeDedicatedWindow()
        if active, gen == generation { await bridge.openDedicatedWindow() }
        inFlight = false
        guard active, gen == generation else { return }
        setHalted(false)
        publish(cachedOrUnknown(startText))
        await tick(manual: true)
    }

    /// Explicit user action from the menu. The only path that may show the macOS dialog, once.
    /// The last-read time is kept, so toggling never causes an extra read.
    func setEnabled(_ on: Bool) async {
        defaults.set(on, forKey: Self.enabledKey)
        generation += 1
        let gen = generation
        setHalted(false)
        guard on else {
            blockFeed(at: clock())
            bridge.invalidatePending(); publish(cachedOrUnknown("オフ"))
            if !isEnabled { await bridge.closeDedicatedWindow() }
            return
        }
        let current = await bridge.automationStatus(ask: false)
        guard gen == generation, isEnabled else { return } // toggled again meanwhile: never ask
        let status = current == .notDetermined ? await bridge.automationStatus(ask: true) : current
        guard gen == generation, isEnabled else { return }
        if status != .granted {
            if status == .denied || status == .notDetermined { setHalted(true) }
            publish(cachedOrUnknown(Self.text(for: status)))
            return
        }
        publish(cachedOrUnknown(startText))
        await tick()
    }

    /// Shown both when the permission is known to be missing and when a read reports .notAllowed.
    static let deniedText = "不明（Chrome の操作が許可されていません：システム設定 > プライバシー > オートメーション"

    static func text(for status: ChromeAutomationStatus) -> String {
        switch status {
        case .granted: "不明"
        case .notDetermined: "不明（Chrome の操作許可が未設定。メニューから一度だけ許可）"
        case .denied: deniedText + "）"
        case .chromeNotRunning: "不明（Chrome 起動中に自動取得します）"
        case .unavailable: "不明（Chrome の状態を確認できません）"
        }
    }

    func tick(manual: Bool = false) async {
        guard active, !inFlight else { return }
        inFlight = true
        defer { inFlight = false }
        let gen = generation
        // A halted monitor is not excluded here: a retry read only starts once the halt has
        // expired (shouldRead), and it must be allowed to see its own result so a good page can
        // clear the halt. `tick` is serialised by `inFlight`, so nothing else changes the halt.
        func current() -> Bool { gen == generation && active }
        func automationGranted() async -> Bool {
            let status = await bridge.automationStatus(ask: false)
            guard current() else { return false }
            if status == .denied || status == .notDetermined {
                setHalted(true)
                publish(cachedOrUnknown(Self.text(for: status)))
            }
            return status == .granted
        }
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
        guard bridge.chromeRunning else { return }
        let hour = Calendar.current.component(.hour, from: now)
        let asleep = screenAsleep(), idle = idleSeconds()
        var grantedChecked = false
        // Detect active web Gemini usage without touching background Chrome or reading page DOM:
        // only check the front tab URL when Chrome is frontmost, automation is already granted,
        // at most once per 10s, and only when we are not already inside the active window.
        if !asleep, idle < GeminiReadPolicy.idleLimit, !GeminiReadPolicy.haltBlocking(state, now: now),
           bridge.chromeFrontmost, !isGeminiRecentlyActive(at: now) {
            let checkUp = uptime()
            if lastChromeURLCheckUptime.map({ checkUp - $0 >= 10 }) ?? true {
                lastChromeURLCheckUptime = checkUp
                if await automationGranted() {
                    grantedChecked = true
                    guard current() else { return }
                    if let url = await bridge.activeTabURL(), GeminiUsageURL.isGemini(url) {
                        noteGeminiActivity(at: now)
                    }
                    guard current() else { return }
                } else {
                    return
                }
            }
        }
        let signals = GeminiReadPolicy.Signals(
            now: now,
            idleSeconds: idle,
            screenAsleep: asleep,
            hour: hour,
            geminiRecentlyActive: isGeminiRecentlyActive(at: now),
            manualRefresh: manual,
            widgetFeedEnabled: defaults.bool(forKey: PanelPreferences.feedEnabledKey)
        )
        // Cheap local checks first; Chrome is asked nothing unless a read is due.
        guard let spacing = GeminiReadPolicy.requiredSpacing(state, signals) else { return }
        if !grantedChecked {
            guard await automationGranted() else { return }
        }
        // Monotonic guard: a wall-clock jump forward can never shorten spacing within this run.
        let up = uptime()
        if let last = lastReadUptime, up - last < spacing { return }
        let existingWorkerOnly = idle >= GeminiReadPolicy.idleLimit
        let wasResetRetry = !existingWorkerOnly && !manual && GeminiReadPolicy.isResetDue(state, now: now)
        if wasResetRetry { state.resetRetryCount += 1 }
        lastReadUptime = up
        let readAt = clock() // spacing counts from the actual read, not the tick start
        state.lastRead = readAt
        defaults.set(readAt.timeIntervalSince1970, forKey: Self.lastReadKey)
        readCount += 1
        let result = await bridge.usageTabText(existingWorkerOnly: existingWorkerOnly)
        lastReadUptime = uptime()
        let doneAt = clock() // stamp again after the read so spacing never shrinks below policy spacing
        if doneAt > readAt { state.lastRead = doneAt; defaults.set(doneAt.timeIntervalSince1970, forKey: Self.lastReadKey) }
        guard current() else { return } // toggled or hidden during the read: discard
        switch result {
        case nil:
            publish(cachedOrUnknown("不明（Chrome のバックグラウンド読み取りを準備中）"))
        case .failure(.javascriptDisabled):
            publish(cachedOrUnknown(haltText("不明（Chrome の「Apple Events からの JavaScript を許可」がオフ", at: now)))
        case .failure(.timedOut):
            publish(cachedOrUnknown("不明（Chrome の応答がありません）"))
        case .failure(.tabAsleep):
            publish(cachedOrUnknown("不明（読み込み中です。しばらくすると自動更新されます）"))
        case .failure(.notAllowed):
            // Not a read failure: the automation permission is missing, so say exactly that.
            publish(cachedOrUnknown(haltText(Self.deniedText, at: now)))
        case .failure(.authenticationRequired):
            publish(cachedOrUnknown(haltText("不明（Googleのログインまたは本人確認が必要です。ChromeでGeminiを確認してください", at: now)))
        case .failure(.unexpectedPage):
            publish(cachedOrUnknown(haltText("不明（専用タブがGemini以外に移動しました。専用ウィンドウを再作成してください", at: now)))
        case .failure(.failed):
            // A generic Apple Event/bridge failure does not prove a verification page or missing consent.
            // Retry at the normal bounded cadence instead of repeatedly imposing a one-hour halt.
            publish(cachedOrUnknown("不明（Chrome の読み取りに一時失敗。次の更新で自動再試行します）"))
        case let .success(text):
            switch GeminiAppUsageParser.parse(text) {
            case .blocked:
                publish(cachedOrUnknown(haltText("不明（確認ページかエラー表示のため停止", at: now)))
            case .pageError:
                // Google's own "something went wrong" box: a retry usually works, so never halt.
                publish(cachedOrUnknown("不明（Gemini 側の一時的なエラー表示。自動で再読込します）"))
            case .unknown:
                Self.saveDiagnostic(GeminiAppUsageParser.redactedSample(text))
                publish(cachedOrUnknown("不明（使用量の数字を読み取れませんでした）"))
            case let outcome:
                let loaded = GeminiAppUsageParser.pageLoadedAt(text)
                // A previously loaded page must not acquire a newer timestamp on every export.
                let observed = min(loaded ?? now, now)
                if var fresh = GeminiAppUsageParser.section(from: outcome, observedAt: observed) {
                    // A fallback tab loaded before the halt cannot prove successful reauthentication.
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
    /// closing parenthesis, e.g. "不明（Chrome の応答がありません".
    private func haltText(_ reason: String, at now: Date) -> String {
        setHalted(true, at: now)
        guard let retry = haltRetryText(now: now) else { return reason + "）" }
        return "\(reason)。\(retry) に自動で再確認／メニューのオフ→オンですぐ再開）"
    }

    private func publish(_ s: ProviderSection) {
        var s = s
        s.stats.removeAll { $0.title == "Gemini読み取り" }
        if isEnabled, let t = GeminiDedicatedWindow.statusText(GeminiDedicatedWindow.lastFound) {
            s.stats.append(ProviderStat(title: "Gemini読み取り", valueText: t))
        }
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

/// One running process with Chrome's bundle id. Pure, so the choice can be tested.
struct ChromeInstance: Equatable {
    var pid: pid_t
    var regular: Bool
    var terminated: Bool
    var active: Bool
    var launched: Date?

    static func pick(_ all: [ChromeInstance]) -> pid_t? {
        let real = all.filter { $0.regular && !$0.terminated }
        if let front = real.first(where: \.active) { return front.pid }
        return real.min { ($0.launched ?? .distantFuture) < ($1.launched ?? .distantFuture) }?.pid
    }
}

/// Holds the Chrome pid pinned for one serial-queue slot. `target` is nil outside a slot,
/// so no Apple event can be sent to a freshly re-picked process.
struct ChromeIdentity: Equatable, Sendable {
    var pid: pid_t
    var launched: Date?
    var bundleID: String?
    var regular: Bool
    var terminated: Bool
    /// The process we pinned is still the same live, regular Chrome (fail closed otherwise).
    func stillSame(as now: ChromeIdentity?) -> Bool {
        guard let now, launched != nil, now.pid == pid, now.launched == launched,
              now.bundleID == LiveChromeBridge.bundleID, now.regular, !now.terminated else { return false }
        return true
    }
}

final class ChromeSession: @unchecked Sendable {
    private let lock = NSLock()
    private var pinned: ChromeIdentity?
    var target: ChromeIdentity? { lock.lock(); defer { lock.unlock() }; return pinned }
    func run<T>(pinning pid: ChromeIdentity?, _ work: () -> T) -> T {
        lock.lock(); pinned = pid; lock.unlock()
        defer { lock.lock(); pinned = nil; lock.unlock() }
        return work()
    }
}
