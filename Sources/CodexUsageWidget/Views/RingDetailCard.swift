import AppKit
import Combine
import SwiftUI

/// Severity color for one limit window: red below 20%, amber up to 50%, green above.
enum RingCardSeverity: Equatable {
    case red
    case amber
    case green

    static func of(leftPercent: Double) -> RingCardSeverity {
        let percent = min(max(leftPercent, 0), 100)
        if percent < 20 { return .red }
        if percent <= 50 { return .amber }
        return .green
    }
}

/// Row label for one limit window: "5h" -> "5時間枠", "Weekly" -> "週の枠",
/// "ali***@e*** · Opus weekly" -> "Opus 枠". The account prefix is dropped
/// because the card title already names the account.
enum RingCardLabel {
    static func label(for title: String) -> String {
        var parts = title.components(separatedBy: " · ")
        if parts.count > 1, ServiceRowModel.accountPrefix(title) != nil { parts.removeFirst() }
        // Gemini app windows ("Gemini · 5h" / "Gemini · Weekly"): the card already names Gemini, so label the window.
        if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "Gemini" {
            switch ServiceRowModel.kind(parts[1]) {
            case .five: return "5時間枠"
            case .week: return "週の枠"
            case .other: break
            }
        }
        let window = parts.joined(separator: " · ").trimmingCharacters(in: .whitespaces)
        let name = window
            .replacingOccurrences(of: #"\s*(·\s*)?(5[- ]?hours?|5h|weekly|week|7[- ]?days?|7d|daily|monthly)\s*$"#,
                                  with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        if name != window, !name.isEmpty { return "\(name) 枠" }
        switch ServiceRowModel.kind(window) {
        case .five: return "5時間枠"
        case .week: return "週の枠"
        case .other: return window.lowercased().contains("month") ? "月の枠" : "\(window.isEmpty ? "その他" : window) 枠"
        }
    }
}

/// Reset-time parsing and JST display for the card. Parsing inverts
/// `UsageDurationFormat.resetText`, which producers emit in `TimeZone.current`;
/// the zone is injectable so tests and TZ-shifted runs stay deterministic.
enum RingResetFormat {
    static let tokyo = TimeZone(identifier: "Asia/Tokyo") ?? .current
    static var tokyoCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = tokyo
        return calendar
    }

    /// "Resets 10/22 14:00 (2d3h)" -> Date. The year is not in the text, so the
    /// candidate year closest to now wins (handles the new-year wrap).
    static func date(fromResetText text: String, now: Date, sourceTimeZone: TimeZone = .current) -> Date? {
        var payload = text.hasPrefix("Resets ") ? String(text.dropFirst("Resets ".count)) : text
        if let open = payload.firstIndex(of: "(") {
            payload = String(payload[..<open]).trimmingCharacters(in: .whitespaces)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = sourceTimeZone
        formatter.dateFormat = "y/M/d HH:mm"
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = sourceTimeZone
        let year = calendar.component(.year, from: now)
        var best: Date?
        var bestDistance = TimeInterval.greatestFiniteMagnitude
        for candidate in [year - 1, year, year + 1] {
            guard let date = formatter.date(from: "\(candidate)/\(payload)") else { continue }
            let distance = abs(date.timeIntervalSince(now))
            if distance < bestDistance {
                bestDistance = distance
                best = date
            }
        }
        return best
    }

    /// "14:30 JST（あと2時間10分）"; the M/d prefix appears once the reset
    /// crosses midnight in JST, and an elapsed reset reads 期限切れ.
    static func text(reset: Date, now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.timeZone = tokyo
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = tokyo
        formatter.dateFormat = calendar.isDate(reset, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
        return "\(formatter.string(from: reset)) JST（\(remaining(reset: reset, now: now))）"
    }

    private static func remaining(reset: Date, now: Date) -> String {
        let seconds = reset.timeIntervalSince(now)
        if seconds <= 0 { return "期限切れ" }
        let totalMinutes = Int(seconds / 60)
        let days = totalMinutes / (24 * 60)
        let hours = totalMinutes % (24 * 60) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "あと\(days)日" + (hours > 0 ? "\(hours)時間" : "") }
        if hours > 0 { return "あと\(hours)時間" + (minutes > 0 ? "\(minutes)分" : "") }
        return "あと\(minutes)分"
    }
}

/// Pure card contents for one ring, including only fields the provider reported.
struct RingDetailCardModel: Equatable {
    struct Row: Equatable {
        let label: String
        let leftPercent: Double
        /// Window kind, for ordering (5h on top, then the weekly pace bars, then the rest).
        var kind: ServiceRowModel.Kind = .other
        var resetAt: Date? = nil
        func recoverText(now: Date) -> String? {
            guard kind != .other, let resetAt, resetAt > now else { return nil }
            return WeeklyPace.recoverText(reset: resetAt, now: now)
        }
        var severity: RingCardSeverity { RingCardSeverity.of(leftPercent: leftPercent) }
        var percentText: String { "残り \(Int(leftPercent.rounded()))%" }
    }

    /// "2026-10-28 20:13:47" -> "期限 10/28 20:13（時帯未確認）". Wall clock as sent; zone unknown.
    static func zoneUnverifiedText(_ raw: String) -> String {
        let parts = raw.split(separator: " ")
        guard parts.count == 2 else { return "期限 \(raw)（時帯未確認）" }
        let d = parts[0].split(separator: "-"), t = parts[1].split(separator: ":")
        guard d.count == 3, t.count == 3, let m = Int(d[1]), let day = Int(d[2]) else { return "期限 \(raw)（時帯未確認）" }
        return "期限 \(m)/\(day) \(t[0]):\(t[1])（時帯未確認）"
    }

    struct TicketRow: Equatable, Identifiable {
        let id: Int
        let title: String?
        let status: String?
        let expiresText: String?
        let isGreyedOut: Bool

        var statusText: String? {
            switch status {
            case "available": isGreyedOut ? "期限切れ" : nil  // usable tickets need no 使用可 label (Aki t1655u)
            case "used", "redeemed", "consumed": "使用済み"
            case "expired": "期限切れ"
            case let other?: other
            case nil: nil
            }
        }
    }

    struct Extras: Equatable {
        let creditsText: String?
        let availableCount: Int?
        let tickets: [TicketRow]
        /// Right-hand value of the リセットチケット line when the count is not known (Claude: 未確認).
        var headline: String? = nil
        /// One small line under that heading: where/when the tickets were seen, or why unknown.
        var note: String? = nil
    }

    /// Claude's per-account ticket stats (ClaudeResetGrantsClient) as the same card block Codex and
    /// GLM use; nil when the account has no ticket section.
    static func claudeTicketExtras(_ stats: [ProviderStat]) -> Extras? {
        typealias Keys = ClaudeResetGrantsClient
        guard let count = stats.first(where: { $0.title == Keys.countStat })?.valueText else { return nil }
        let rows = stats.filter { $0.title == Keys.ticketStat }.enumerated().map { index, stat in
            TicketRow(id: index, title: nil, status: nil, expiresText: stat.valueText,
                      isGreyedOut: stat.valueText.hasSuffix(Keys.notUsableNowStatus))
        }
        return Extras(creditsText: nil, availableCount: Int(count), tickets: rows,
                      headline: Int(count) == nil ? count : nil,
                      note: stats.first(where: { $0.title == Keys.noteStat })?.valueText)
    }

    let title: String
    /// "14:30 JST（あと2時間10分）"; nil hides the reset line.
    let resetText: String?
    /// Which window the reset line belongs to ("5時間枠" etc.); the ring's own
    /// arc is the lowest window, which is not always the first row.
    let resetLabel: String?
    let rows: [Row]
    let extras: Extras?
    var ticketFailureText: String? = nil
    var blockText: String? = nil
    var blockKind: ClaudeBlock.Kind? = nil
    var stats: [ProviderStat] = []
    var failureText: String? = nil
    var paces: [WeeklyPace] = []
    /// Values are from an earlier successful read (前回値).
    var isStale = false
    var fiveNotApplicableText: String? = nil

    func orderedRows(_ kind: ServiceRowModel.Kind) -> [Row] { rows.filter { $0.kind == kind } }
    func isLockedOut(_ kind: ServiceRowModel.Kind, leftPercent: Double) -> Bool {
        guard blockText != nil, let blockKind else { return false }
        return ServiceRowModel.lockGraysWindow(blockKind: blockKind, windowKind: kind, leftPercent: leftPercent)
    }
    func simpleShowsRecoveryPerRow(now: Date) -> Bool { !rows.isEmpty && rows.allSatisfy { $0.recoverText(now: now) != nil } }
    /// In 詳細 mode a 5h/weekly row is shown as a plain row only if it has no detail bar.
    var detailFallbackRows: [Row] {
        let five = paces.filter(\.isFiveHour).count, week = paces.count - five
        return (five == 0 ? orderedRows(.five) : []) + (week == 0 ? orderedRows(.week) : [])
    }

    static func visibleStats(for bar: CollapsedUsageBar) -> [ProviderStat] {
        switch bar.provider {
        case .claude:
            return []  // tickets are drawn from claudeTicketExtras, like Codex and GLM
        case .minimax, .kimi, .deepseek:
            return bar.stats.filter {
                !["Account", "5h", "Reset tickets updated", "Reset ticket expiry"].contains($0.title)
            }
        default:
            return []
        }
    }

    static func make(bar: CollapsedUsageBar, now: Date, sourceTimeZone: TimeZone = .current) -> RingDetailCardModel? {
        func windowLabel(_ window: UsageLimit) -> String {
            if bar.provider == .antigravity || bar.id.hasPrefix("antigravity-") {
                switch ServiceRowModel.kind(window.title) {
                case .five: return "5時間枠"
                case .week: return "週の枠"
                case .other: break
                }
            }
            return RingCardLabel.label(for: window.title)
        }
        let rows = bar.windows.map {
            Row(label: windowLabel($0), leftPercent: $0.clampedLeftPercent, kind: ServiceRowModel.kind($0.title),
                resetAt: $0.resetAt ?? RingResetFormat.date(fromResetText: $0.resetText, now: now, sourceTimeZone: sourceTimeZone))
        }
        let codexExtras = bar.id == "codex" || bar.id.hasPrefix("codex-") ? bar.codexExtras : nil
        // Codex: keep each ticket's 期限 line but drop the 完全リセット title and 使用可 label (Aki t1655u, t1660u).
        let tickets = sortedTicketRows(codexExtras?.tickets ?? [], now: now).map {
            TicketRow(id: $0.id, title: nil, status: $0.status, expiresText: $0.expiresText, isGreyedOut: $0.isGreyedOut)
        }.filter { $0.statusText != nil || $0.expiresText != nil }  // a title-only row would be blank now
        let hasExtras = codexExtras?.creditsText != nil || codexExtras?.availableCount != nil || !tickets.isEmpty
        var extras = hasExtras
            ? Extras(creditsText: codexExtras?.creditsText, availableCount: codexExtras?.availableCount,
                     tickets: tickets)
            : nil
        if bar.provider == .claude, let claude = claudeTicketExtras(bar.stats) { extras = claude }
        var ticketFailureText: String?
        if bar.provider == .zai || bar.id == "zai", let inventory = bar.zaiResetTickets {
            switch inventory {
            case .unavailable:
                ticketFailureText = "リセット券を取得できません"
            case .loaded(let records):
                let sorted = records.enumerated().filter { $0.element.expiresAt > now }.sorted {  // expired tickets are hidden
                    $0.element.expiresAt == $1.element.expiresAt
                        ? $0.offset < $1.offset : $0.element.expiresAt < $1.element.expiresAt
                }
                let ticketRows = sorted.map { index, ticket in
                    // One line per ticket: 「期限 12/23 00:59 JST（5時間リセット）」 (Aki t1660u).
                    TicketRow(id: index, title: nil,
                              status: ticket.expiresAt <= now ? "expired" : (ticket.available ? "available" : "使用不可"),
                              expiresText: "期限 \(UsageDurationFormat.timestamp(ticket.expiresAt, now: now, calendar: RingResetFormat.tokyoCalendar)) JST"
                                  + (ticket.title.isEmpty ? "" : "（\(ticket.title)）"),
                              isGreyedOut: !ticket.available || ticket.expiresAt <= now)
                }
                extras = Extras(creditsText: nil,
                                availableCount: records.filter { $0.available && $0.expiresAt > now }.count,
                                tickets: ticketRows)
            }
        }
        let blockText = bar.block.flatMap {
            $0.isActive(at: now) ? ClaudeRateLimitParser.cardLine(block: $0, now: now) : nil
        }
        let stats = visibleStats(for: bar)
        guard !rows.isEmpty || extras != nil || ticketFailureText != nil || blockText != nil
            || !stats.isEmpty || bar.failureText != nil else { return nil }
        let reset = bar.limit.flatMap { limit -> (label: String, text: String)? in
            guard let date = RingResetFormat.date(fromResetText: limit.resetText, now: now,
                                                  sourceTimeZone: sourceTimeZone) else { return nil }
            return (windowLabel(limit), RingResetFormat.text(reset: date, now: now))
        }
        var model = RingDetailCardModel(title: "\(bar.ringName) の詳細",
                                   resetText: reset?.text, resetLabel: reset?.label, rows: rows, extras: extras,
                                   ticketFailureText: ticketFailureText, blockText: blockText, stats: stats,
                                   failureText: bar.failureText,
                                   paces: WeeklyPace.details(bar.windows, now: now, label: windowLabel))
        model.isStale = bar.isStale
        model.fiveNotApplicableText = bar.fiveNotApplicable ? "5時間枠: \(ServiceRowModel.fiveNotApplicableText)" : nil
        model.blockKind = blockText == nil ? nil : bar.block?.kind
        return model
    }

    private static func sortedTicketRows(_ tickets: [CodexExtrasParser.Ticket], now: Date) -> [TicketRow] {
        tickets.enumerated().filter { _, ticket in
            ticket.title?.isEmpty == false || ticket.status != nil || ticket.expiresAt != nil
        }.sorted { lhs, rhs in
            switch (lhs.element.expiresAt, rhs.element.expiresAt) {
            case let (left?, right?):
                return left == right ? lhs.offset < rhs.offset : left < right
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return lhs.offset < rhs.offset
            }
        }.map { index, ticket in
            return TicketRow(
                id: index,
                title: ticket.title,
                status: ticket.status,
                expiresText: ticket.expiresAt.map {
                    "期限 \(UsageDurationFormat.timestamp($0, now: now, calendar: RingResetFormat.tokyoCalendar)) JST"
                },
                isGreyedOut: ticket.status != "available" || (ticket.expiresAt.map { $0 < now } ?? false)
            )
        }
    }
}

/// Where the card landed relative to the ring (screen coordinates, origin bottom-left).
struct RingCardPlacement: Equatable {
    enum Edge: Equatable {
        case above
        case below
        case left
        case right
    }

    let frame: CGRect
    let edge: Edge

    /// Horizontal tabs open below the ring and flip above near the screen
    /// bottom; vertical tabs open to the right and flip left near the right
    /// edge. The cross axis clamps into visibleFrame.
    static func frame(ringRect: CGRect, cardSize: CGSize, visibleFrame: CGRect,
                      orientation: PanelOrientation, gap: CGFloat) -> RingCardPlacement {
        func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            min(max(value, lower), max(lower, upper))
        }
        let size = CGSize(width: max(0, cardSize.width), height: max(0, cardSize.height))
        if orientation == .vertical {
            let y = clamp(ringRect.midY - size.height / 2, visibleFrame.minY, visibleFrame.maxY - size.height)
            let right = ringRect.maxX + gap
            if right + size.width <= visibleFrame.maxX {
                return RingCardPlacement(frame: CGRect(x: right, y: y, width: size.width, height: size.height), edge: .right)
            }
            let left = ringRect.minX - gap - size.width
            return RingCardPlacement(frame: CGRect(x: left, y: y, width: size.width, height: size.height), edge: .left)
        }
        let x = clamp(ringRect.midX - size.width / 2, visibleFrame.minX, visibleFrame.maxX - size.width)
        let below = ringRect.minY - gap - size.height
        if below >= visibleFrame.minY {
            return RingCardPlacement(frame: CGRect(x: x, y: below, width: size.width, height: size.height), edge: .below)
        }
        let above = ringRect.maxY + gap
        return RingCardPlacement(frame: CGRect(x: x, y: above, width: size.width, height: size.height), edge: .above)
    }
}

/// Hover bookkeeping with injected time: enter shows and cancels a pending
/// hide, exit schedules one, fire performs the pending hide, so a direct hop
/// between rings switches cards without flicker.
struct RingHoverState: Equatable {
    /// Grace before the card hides after the pointer leaves the rings.
    static let hideDelay: TimeInterval = 0.25

    private(set) var visibleIndex: Int?
    private(set) var hideDeadline: TimeInterval?
    /// Ring under the cursor that yields no card; remembered so hovering the
    /// same data-less ring doesn't rebuild on every mouse move.
    private(set) var noCardIndex: Int?

    /// true when the card must appear for a new index.
    @discardableResult
    mutating func enter(_ index: Int, now: TimeInterval) -> Bool {
        hideDeadline = nil
        guard noCardIndex != index else { return false }
        noCardIndex = nil
        guard visibleIndex != index else { return false }
        visibleIndex = index
        return true
    }

    /// true when a delayed hide must be scheduled.
    mutating func exit(now: TimeInterval) -> Bool {
        guard visibleIndex != nil, hideDeadline == nil else { return false }
        hideDeadline = now + Self.hideDelay
        return true
    }

    /// true when the scheduled hide is due. Only the controller's timer calls
    /// this, and Task.sleep runs on its own clock that can sit a hair behind
    /// Date(), so a pending deadline always hides — comparing clocks here once
    /// stranded the card on screen when the timer woke a few µs early.
    mutating func fire() -> Bool {
        guard hideDeadline != nil else { return false }
        hideDeadline = nil
        visibleIndex = nil
        noCardIndex = nil
        return true
    }

    /// The ring under the cursor has no card to show: tear down but remember
    /// the ring so repeated moves over it stay cheap.
    mutating func markNoCard(_ index: Int) {
        noCardIndex = index
        visibleIndex = nil
        hideDeadline = nil
    }

    /// Immediate teardown (expanded mode, drag, panel teardown).
    mutating func reset() {
        visibleIndex = nil
        hideDeadline = nil
        noCardIndex = nil
    }
}

/// SwiftUI-visible highlight of the ring under the cursor (nil = none).
final class RingHighlightState: ObservableObject {
    @Published var barID: String?
}

/// Hover detail card: title, JST reset line, one severity bar per limit window.
struct RingDetailCardView: View {
    let model: RingDetailCardModel
    static let cardWidth: CGFloat = 280
    @AppStorage(UsageBasis.key, store: .standard) private var basisRaw = UsageBasis.defaultValue.rawValue
    @AppStorage(UsageStyle.key, store: .standard) private var styleRaw = UsageStyle.defaultValue.rawValue
    private var basis: UsageBasis { UsageBasis(rawValue: basisRaw) ?? .defaultValue }
    private var style: UsageStyle { UsageStyle(rawValue: styleRaw) ?? .defaultValue }
    private let caption = UsageLayout.captionFont

    /// "Stale · last successful reading · 前回値（10/30 14:02 JST 取得）" -> "前回値（10/30 14:02 JST 取得）".
    static func staleLine(_ failure: String?) -> String? {
        guard let failure else { return nil }
        if let r = failure.range(of: "前回値") { return String(failure[r.lowerBound...]) }
        return failure.hasPrefix("Stale · last successful reading") ? "前回値（最後に取得できた値）" : nil
    }

    var body: some View {
        let staleLine = model.isStale ? Self.staleLine(model.failureText) ?? "前回値（最後に取得できた値）" : nil
        let otherFailure = staleLine == nil ? model.failureText : nil
        VStack(alignment: .leading, spacing: UsageLayout.sectionSpacing) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.title).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                    Spacer(minLength: 6)
                    if model.isStale {
                        Text("前回値").font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(CollapsedUsageBar.warningColor.opacity(0.22)))
                            .foregroundStyle(CollapsedUsageBar.warningColor).fixedSize()
                    }
                    UsageModeChip()
                }
                if let staleLine { Text(staleLine).font(caption).foregroundStyle(CollapsedUsageBar.warningColor).lineLimit(1) }
                if let blockText = model.blockText {
                    HStack(spacing: 4) {
                        Image(systemName: CollapsedUsageBar.blockedSymbol)
                        Text(blockText).lineLimit(1).minimumScaleFactor(0.8)
                    }.font(caption).foregroundStyle(.secondary)
                }
                // 詳細 shows recovery/period under each bar, so the plain reset line is only for シンプル.
                if (style == .simple && !model.simpleShowsRecoveryPerRow(now: Date())) || (style == .detail && model.paces.isEmpty),
                   let resetText = model.resetText {
                    Text("リセット" + (model.resetLabel.map { "（\($0)）" } ?? "") + " \(resetText)")
                        .font(caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                }
            }
            // 5時間枠 above 週の枠. シンプル: one aligned line per window. 詳細: full-width bars for every window.
            if style == .detail {
                ForEach(Array(model.paces.enumerated()), id: \.offset) { index, pace in
                    WeeklyPaceBar(pace: pace, compact: true, showLegend: index == model.paces.count - 1,
                                  blocked: model.isLockedOut(pace.windowKind, leftPercent: 100 - pace.usedPercent))
                }
                ForEach(Array((model.detailFallbackRows + model.orderedRows(.other)).enumerated()), id: \.offset) { _, row in
                    DetailLimitRow(label: row.label, leftPercent: row.leftPercent, tint: color(for: row),
                                   blocked: model.isLockedOut(row.kind, leftPercent: row.leftPercent))
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array((model.orderedRows(.five) + model.orderedRows(.week) + model.orderedRows(.other)).enumerated()),
                            id: \.offset) { _, row in simpleRow(row) }
                }
            }
            let notes = [model.fiveNotApplicableText, model.ticketFailureText, otherFailure].compactMap { $0 } + model.stats.map { "\($0.title): \($0.valueText)" }
            if !notes.isEmpty || model.extras != nil {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                        Text(note).font(caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let extras = model.extras {
                        if !notes.isEmpty { Divider().opacity(0.35).padding(.vertical, 2) }
                        if let creditsText = extras.creditsText { extraLine(label: "クレジット", value: creditsText) }
                        if let availableCount = extras.availableCount {
                            extraLine(label: "リセットチケット", value: "利用可能 \(availableCount)件")
                        } else if let headline = extras.headline {
                            extraLine(label: "リセットチケット", value: headline)
                        }
                        if let note = extras.note {
                            Text(note).font(UsageLayout.legendFont).foregroundStyle(.secondary).lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        ForEach(extras.tickets) { ticket in
                            VStack(alignment: .leading, spacing: 1) {
                                if let title = ticket.title, !title.isEmpty {
                                    Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                }
                                let details = [ticket.statusText, ticket.expiresText].compactMap { $0 }.filter { !$0.isEmpty }
                                if !details.isEmpty {
                                    Text(details.joined(separator: " · ")).font(caption)
                                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .foregroundStyle(ticket.isGreyedOut ? Color.secondary : Color.primary)
                        }
                    }
                }
            }
            Text("切替：パネル上部の［表示］［基準］／タブを右クリック").font(UsageLayout.legendFont).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(width: Self.cardWidth, alignment: .topLeading)
        .background(AdaptiveGlass(
            shape: RoundedRectangle(cornerRadius: 12, style: .continuous),
            intensity: .hud
        ))
        .accessibilityElement(children: .combine)
    }

    private func extraLine(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).lineLimit(1).minimumScaleFactor(0.8)
        }
        .font(caption)
    }

    /// Label column | flexible bar (same width on every row) | value column.
    @ViewBuilder private func simpleRow(_ row: RingDetailCardModel.Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            simpleBarLine(row)
            if let recover = row.recoverText(now: Date()) {
                Text(recover).font(caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
    }

    @ViewBuilder private func simpleBarLine(_ row: RingDetailCardModel.Row) -> some View {
        HStack(spacing: 8) {
            Text(row.label).font(UsageLayout.labelFont).foregroundStyle(.secondary).lineLimit(1)
                .frame(width: 76, alignment: .leading)
            BasisBar(basis: basis, leftPercent: row.leftPercent, tint: color(for: row), blocked: model.isLockedOut(row.kind, leftPercent: row.leftPercent))
                .frame(height: UsageLayout.simpleBarHeight)
            Text(basis.valueText(leftPercent: row.leftPercent)).font(UsageLayout.valueFont)
                .frame(width: 72, alignment: .trailing)
        }
    }

    private func color(for row: RingDetailCardModel.Row) -> Color {
        if model.isLockedOut(row.kind, leftPercent: row.leftPercent) { return Color.secondary.opacity(0.45) }
        switch row.severity {
        case .red: return CollapsedUsageBar.criticalColor
        case .amber: return CollapsedUsageBar.warningColor
        case .green: return CollapsedUsageBar.antigravityColor
        }
    }
}

/// Presents the hover card in its own pass-through panel so it can extend past
/// the small tab panel. Input stays with the tab; the card never takes events.
@MainActor
final class RingDetailCardController {
    /// Space between the ring and the card.
    static let placementGap: CGFloat = 6

    private struct Context {
        let bars: [CollapsedUsageBar]
        let layout: MultiCollapsedUsageView.Layout
        let orientation: PanelOrientation
        let size: CGSize
    }

    let highlight = RingHighlightState()
    /// The model currently on screen; nil while the card is hidden.
    private(set) var currentModel: RingDetailCardModel?
    /// Card panel content for tests; its identity survives a skipped rebuild.
    var cardContentViewForTesting: NSView? { cardPanel.contentView }
    private var state = RingHoverState()
    private var hideTask: Task<Void, Never>?
    private var cancellables: [AnyCancellable] = []
    private var observers: [NSObjectProtocol] = []
    private weak var store: MultiUsageStore?
    private weak var preferences: PanelPreferences?
    private weak var presentation: EdgeTabPresentationState?
    /// Last hover sample, kept so a snapshot refresh can re-resolve the ring
    /// under the (stationary) pointer.
    private var lastPoint: NSPoint?
    private weak var lastHostingView: NSView?
    private let cardPanel: NSPanel

    init() {
        cardPanel = Self.makeCardPanel()
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Bind the data sources; re-attaching just refreshes the observers.
    func attach(store: MultiUsageStore, preferences: PanelPreferences, presentation: EdgeTabPresentationState) {
        self.store = store
        self.preferences = preferences
        self.presentation = presentation
        cancellables.removeAll()
        presentation.$mode
            .sink { [weak self] mode in
                MainActor.assumeIsolated {
                    if mode != .collapsed { self?.hide(immediately: true) }
                }
            }
            .store(in: &cancellables)
        store.$opacityHUDPercent
            .sink { [weak self] percent in
                MainActor.assumeIsolated {
                    if percent != nil { self?.hide(immediately: true) }
                }
            }
            .store(in: &cancellables)
        // Fresh data while the pointer rests on a ring: rebuild so the numbers
        // stay live and the card keeps pointing at the right account (rings can
        // appear, reorder, or lose their data between snapshots).
        store.$snapshot
            .sink { [weak self] snapshot in
                MainActor.assumeIsolated { self?.refreshForDataChange(snapshot: snapshot) }
            }
            .store(in: &cancellables)
        // Ring geometry moves under the pointer: the computed placement is stale.
        // dropFirst: the current value arrives on subscribe and would hide a
        // card that is not even on screen yet.
        preferences.$orientation
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide(immediately: true) }
            }
            .store(in: &cancellables)
        preferences.$barZoom
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide(immediately: true) }
            }
            .store(in: &cancellables)
        preferences.$hiddenAntigravityGroups
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide(immediately: true) }
            }
            .store(in: &cancellables)
        preferences.$splitAntigravityAccounts
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide(immediately: true) }
            }
            .store(in: &cancellables)
        // 表示/基準 switched: the card's size was measured for the old layout.
        UserDefaults.standard.publisher(for: \.usageDisplayModeToken)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide(immediately: true) }
            }
            .store(in: &cancellables)
        preferences.$accountPreferences
            .removeDuplicates { $0.hasSameDisplayChoices(as: $1) }
            .dropFirst()
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.hide(immediately: true) }
            }
            .store(in: &cancellables)
    }

    /// The card must not outlive the tab panel leaving the screen.
    func watchTabPanel(_ panel: NSPanel) {
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(
                forName: name, object: panel, queue: .main
            ) { [weak self, weak panel] _ in
                MainActor.assumeIsolated {
                    if panel?.isVisible != true { self?.hide(immediately: true) }
                }
            })
        }
    }

    /// Point is in hosting-view coordinates (nil = pointer left the view).
    func mouseMoved(to point: NSPoint?, in hostingView: NSView) {
        lastPoint = point
        lastHostingView = hostingView
        guard let (context, index) = resolveRing(at: point, in: hostingView) else {
            scheduleHide()
            return
        }
        if state.enter(index, now: Date().timeIntervalSinceReferenceDate) {
            showCard(bar: context.bars[index], context: context, index: index, hostingView: hostingView)
        }
    }

    /// Demo-only (README screenshots): behave as if the pointer rests on `ring`.
    func showDemoCard(ring: Int, in hostingView: NSView) {
        guard let context = context(hostingView: hostingView),
              let frame = MultiCollapsedUsageView.ringFrame(index: ring, size: context.size, layout: context.layout,
                                                           count: context.bars.count,
                                                           orientation: context.orientation) else { return }
        let y = hostingView.isFlipped ? frame.midY : hostingView.bounds.height - frame.midY
        mouseMoved(to: NSPoint(x: frame.midX, y: y), in: hostingView)
    }

    /// Ring under a view-coordinate point with fresh bars (nil when the tab is
    /// not in its ring-showing state or the point misses every ring). Pass
    /// `snapshot` when reacting to `$snapshot`, which emits in willSet — the
    /// property itself still holds the previous value there.
    private func resolveRing(at point: NSPoint?, in hostingView: NSView,
                             snapshot: MultiUsageSnapshot? = nil) -> (Context, Int)? {
        guard let point, let context = context(hostingView: hostingView, snapshot: snapshot) else { return nil }
        // NSView points are bottom-left origin unless the view is flipped; ring hit-testing uses top-left.
        let y = hostingView.isFlipped ? point.y : hostingView.bounds.height - point.y
        guard let index = MultiCollapsedUsageView.ringIndex(at: CGPoint(x: point.x, y: y),
                                                            size: context.size,
                                                            layout: context.layout,
                                                            count: context.bars.count,
                                                            orientation: context.orientation) else { return nil }
        return (context, index)
    }

    /// Snapshot changed under the pointer: rebuild the card from the fresh bars
    /// at the pointer's ring, or hide when that ring no longer resolves. A ring
    /// that just gained data starts showing its card here too.
    private func refreshForDataChange(snapshot: MultiUsageSnapshot) {
        guard state.visibleIndex != nil || state.noCardIndex != nil else { return }
        guard let hostingView = lastHostingView,
              let (context, index) = resolveRing(at: lastPoint, in: hostingView, snapshot: snapshot) else {
            hide(immediately: true)
            return
        }
        state.reset()
        state.enter(index, now: Date().timeIntervalSinceReferenceDate)
        showCard(bar: context.bars[index], context: context, index: index, hostingView: hostingView)
    }

    /// Immediate teardown or delayed hide, depending on `immediately`.
    func hide(immediately: Bool) {
        guard immediately else {
            scheduleHide()
            return
        }
        hideTask?.cancel()
        hideTask = nil
        state.reset()
        currentModel = nil
        highlight.barID = nil
        cardPanel.orderOut(nil)
    }

    /// Leave the rings: hide after the grace delay (a direct hop to the next ring cancels it).
    private func scheduleHide() {
        guard state.exit(now: Date().timeIntervalSinceReferenceDate) else { return }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(RingHoverState.hideDelay))
            guard !Task.isCancelled else { return }
            self?.fireHide()
        }
    }

    private func fireHide() {
        guard state.fire() else { return }
        currentModel = nil
        highlight.barID = nil
        cardPanel.orderOut(nil)
    }

    private func context(hostingView: NSView, snapshot: MultiUsageSnapshot? = nil) -> Context? {
        guard let store, let presentation, let preferences,
              presentation.mode == .collapsed,
              store.opacityHUDPercent == nil,
              hostingView.bounds.width > 0 else { return nil }
        let bars = CollapsedUsageBar.bars(for: snapshot ?? store.snapshot,
                                         splitAntigravityAccounts: preferences.splitAntigravityAccounts,
                                         accountPreferences: preferences.accountPreferences,
                                         hiddenAntigravityGroups: preferences.hiddenAntigravityGroups)
        guard !bars.isEmpty else { return nil }
        // Hit testing must use the zoom the tab actually drew at: a vertical
        // tab shrinks to fit a short screen while the preference stays large.
        let renderedZoom = MultiCollapsedUsageView.renderedBarZoom(
            preferences.barZoom, barCount: bars.count,
            menuBarHeight: presentation.menuBarHeight, orientation: preferences.orientation,
            maxVerticalLength: presentation.maxCollapsedLength)
        return Context(bars: bars,
                       layout: MultiCollapsedUsageView.layout(barZoom: renderedZoom,
                                                              menuBarThickness: presentation.menuBarHeight),
                       orientation: preferences.orientation,
                       size: hostingView.bounds.size)
    }

    private func showCard(bar: CollapsedUsageBar, context: Context, index: Int, hostingView: NSView) {
        guard let model = RingDetailCardModel.make(bar: bar, now: Date()) else {
            // No data for this ring: remember it so hover churn here stays cheap.
            state.markNoCard(index)
            hideTask?.cancel()
            hideTask = nil
            currentModel = nil
            highlight.barID = nil
            cardPanel.orderOut(nil)
            return
        }
        if model == currentModel, highlight.barID == bar.id, state.visibleIndex == index, cardPanel.isVisible {
            // Same card already on screen: skip the rebuild (no panel flicker on refresh).
            return
        }
        let host = NSHostingView(rootView: RingDetailCardView(model: model))
        // Unlike the tab host, the card measures itself: with sizingOptions []
        // fittingSize is .zero and the card could never be placed or shown.
        cardPanel.appearance = preferences?.appearance.nsAppearance
        cardPanel.contentView = host
        let cardSize = host.fittingSize
        guard cardSize.width > 0, cardSize.height > 0,
              let ringFrame = MultiCollapsedUsageView.ringFrame(index: index, size: context.size,
                                                                 layout: context.layout, count: context.bars.count,
                                                                 orientation: context.orientation),
              let window = hostingView.window else {
            hide(immediately: true)
            return
        }
        let viewRect = hostingView.isFlipped
            ? ringFrame
            : CGRect(x: ringFrame.minX, y: hostingView.bounds.height - ringFrame.maxY,
                     width: ringFrame.width, height: ringFrame.height)
        let screenRingRect = window.convertToScreen(hostingView.convert(viewRect, to: nil))
        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? screenRingRect
        let placement = RingCardPlacement.frame(ringRect: screenRingRect, cardSize: cardSize,
                                                visibleFrame: visibleFrame, orientation: context.orientation,
                                                gap: Self.placementGap)
        cardPanel.setFrame(placement.frame, display: false)
        cardPanel.orderFrontRegardless()
        highlight.barID = bar.id
        currentModel = model
    }

    private static func makeCardPanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.level = TabPositioning.windowLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        return panel
    }
}

extension UserDefaults {
    /// KVO-observable combination of 表示形式 and 表示基準 (key paths must match the stored keys).
    @objc dynamic var usageDisplayModeToken: String {
        "\(string(forKey: UsageStyle.key) ?? "")|\(string(forKey: UsageBasis.key) ?? "")"
    }
    @objc class func keyPathsForValuesAffectingUsageDisplayModeToken() -> Set<String> {
        [UsageStyle.key, UsageBasis.key]
    }
}
