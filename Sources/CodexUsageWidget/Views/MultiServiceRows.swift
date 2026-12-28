import SwiftUI

/// One row per service (G1): open-bottom gauge (outer = 5h, inner = weekly) plus labelled values.
struct ServiceRowModel: Identifiable {
    var id: String
    var name: String
    let color: Color
    var five: UsageLimit?
    var week: UsageLimit?
    /// Antigravity hides the 5h limit while the weekly one is used up; `five` is then nil.
    var fiveNotApplicable = false
    var extras: [UsageLimit] = []
    var chips: [String] = []
    /// Masked account label when the service reports one (shown only if enabled).
    var account: String?
    struct PanelTicket: Equatable {
        var title: String?
        var expiresAt: Date?
        var usableNow = true
    }

    var tickets: [String] = []
    var ticketCount: Int?
    var ticketExpiries: [Date] = []
    /// Ticket type per expiry (Z.ai / Claude, e.g. 5時間リセット / Fableリセット), same order as ticketExpiries; empty when unknown.
    var ticketTitles: [String] = []
    /// Structured per-ticket rows for the panel (supports no-expiry and not-usable-now Claude tickets).
    var ticketItems: [PanelTicket] = []
    /// Same quota lock as the tab ring (CollapsedUsageBar.quotaBlock); nil = not rate-limited.
    var block: ClaudeBlock?
    var isBlocked: Bool { block?.isActive(at: Date()) == true }

    func isLockedOut(_ limit: UsageLimit) -> Bool {
        isLockedOut(ServiceRowModel.kind(limit.title), leftPercent: limit.leftPercent)
    }
    func isLockedOut(_ pace: WeeklyPace) -> Bool {
        isLockedOut(pace.windowKind, leftPercent: 100 - pace.usedPercent)
    }
    func isLockedOut(_ kind: ServiceRowModel.Kind, leftPercent: Double) -> Bool {
        guard isBlocked, let block else { return false }
        return Self.lockGraysWindow(blockKind: block.kind, windowKind: kind, leftPercent: leftPercent)
    }
    static func lockGraysWindow(blockKind: ClaudeBlock.Kind, windowKind: Kind, leftPercent: Double) -> Bool {
        blockKind == .weekly || windowKind != .week || leftPercent < CollapsedUsageBar.exhaustedLeftPercent
    }

    /// "リセットチケット ×3 · 期限 10/23 05:56 · 10/30 04:10 · 11/07 08:36" — available tickets, sorted by expiry.
    func ticketLine(withTimes: Bool) -> String? {
        let expiries: [String] = tickets.filter { $0.contains("使用可") }.compactMap { text in
            guard let r = text.range(of: "期限 ") else { return nil }
            let value = text[r.upperBound...].components(separatedBy: " · ")[0]
            return withTimes ? value : value.components(separatedBy: " ")[0]
        }
        guard let count = ticketCount ?? (expiries.isEmpty ? nil : expiries.count) else { return nil }
        return expiries.isEmpty ? "リセットチケット ×\(count)"
            : "リセットチケット ×\(count) · 期限 " + expiries.joined(separator: " · ")
    }
    var notes: [String] = []
    var failureText: String?
    var hasUsageDetails = false
    var accountID: AccountID? = nil

    /// Outer arc: 5h, else the weekly window, else the first other window.
    var primary: UsageLimit? { five ?? week ?? extras.first }
    var emptyStateText: String? {
        primary == nil && failureText == nil && !hasUsageDetails ? "使用量データがありません" : nil
    }
    /// Inner arc only when a 5h window carries the outer one.
    var inner: UsageLimit? { five != nil ? week : nil }
    var remainingExtras: [UsageLimit] { five == nil && week == nil ? Array(extras.dropFirst()) : extras }

    /// Pace bars for the weekly window and any weekly extras (e.g. Antigravity groups).
    /// 5h detail bars (first) then weekly ones, for 詳細 mode.
    func detailPaces(now: Date) -> [WeeklyPace] {
        let fives = ([five].compactMap { $0 } + extras.filter { ServiceRowModel.kind($0.title) == .five })
        return fives.map { WeeklyPace(label: fives.count == 1 ? "5時間枠" : Self.multiLabel("5h", $0.title), limit: $0, now: now, period: WeeklyPace.fiveHours) }
            + weeklyPaces(now: now)
    }
    func weeklyPaces(now: Date) -> [WeeklyPace] {
        let weekly = ([week].compactMap { $0 } + extras.filter { ServiceRowModel.kind($0.title) == .week })
        return weekly.map { WeeklyPace(label: weekly.count == 1 ? "週の枠" : Self.multiLabel("週", $0.title), limit: $0, now: now) }
    }
    /// Label for one of several windows of a kind; avoids 「5h 5h」 when the short label already names the kind.
    static func multiLabel(_ kind: String, _ title: String) -> String {
        let short = ServiceRowModel.shortLabel(title)
        if !short.hasPrefix(kind) { return kind + " " + short }
        return short == kind ? title : short
    }

    static let fiveNotApplicableText = "適用外（週の上限に到達）"

    /// The one rule for "the 5h limit does not apply" (CSV, panel and rings): one account's pool
    /// whose weekly remainder rounds to 0 and has not reset yet.
    static func usedUpAntigravityWeek(_ limits: [UsageLimit], now: Date) -> (week: UsageLimit, until: Date)? {
        guard let week = limits.filter({ $0.antigravityPeriod == .weekly })
                .min(by: { $0.clampedLeftPercent < $1.clampedLeftPercent }),
              week.clampedLeftPercent.rounded() == 0 else { return nil }
        let until = week.resetAt ?? RingResetFormat.date(fromResetText: week.resetText, now: now) ?? .distantFuture
        return until > now ? (week, until) : nil
    }

    /// Drops the 5h windows of used-up accounts from one Antigravity group.
    static func antigravityWindows(_ limits: [UsageLimit], now: Date) -> (windows: [UsageLimit], fiveNotApplicable: Bool) {
        let accounts = Dictionary(grouping: limits) { $0.accountIndex ?? 0 }
        let usedUp = Set(accounts.filter { usedUpAntigravityWeek($0.value, now: now) != nil }.keys)
        let windows = limits.filter { !(usedUp.contains($0.accountIndex ?? 0) && $0.antigravityPeriod == .session) }
        return (windows, !accounts.isEmpty && usedUp.count == accounts.count)
    }

    enum Kind { case five, week, other }
    /// Real titles include "5h", "Session", "Weekly", and Antigravity's
    /// "Five Hour Limit Remaining" / "Weekly Limit Remaining".
    static func kind(_ title: String) -> Kind {
        let last = (title.components(separatedBy: " · ").last?.trimmingCharacters(in: .whitespaces) ?? title).lowercased()
        if last == "5h" || last == "session" || last.hasSuffix(" 5h") || last.contains("five hour")
            || last.contains("5-hour") || last.contains("5 hour") { return .five }
        if last.contains("week") || last.contains("7-day") || last.contains("7 day") || last.contains("seven day") { return .week }
        return .other
    }

    /// Antigravity group name with any trailing window word removed ("Gemini weekly" -> "Gemini").
    static func groupName(_ title: String) -> String {
        let parts = title.components(separatedBy: " · ")
        if parts.count > 1 { return parts.dropLast().joined(separator: " · ") }
        let stripped = title.replacingOccurrences(of: #"\s*(5[- ]?hours?|5h|weekly|week|7[- ]?days?|7d|daily|monthly)\s*$"#,
                                                  with: "", options: [.regularExpression, .caseInsensitive])
        return stripped.isEmpty ? title : stripped
    }
    static func shortLabel(_ title: String) -> String {
        let last = title.components(separatedBy: " · ").last?.trimmingCharacters(in: .whitespaces) ?? title
        switch last {
        case "Monthly": return "月"
        case "Weekly": return "週"
        default: return last
        }
    }

    static func color(for provider: ProviderID, account: Int) -> Color {
        switch provider {
        case .codex: CollapsedUsageBar.codexColor
        case .claude: account == 0 ? CollapsedUsageBar.claudeAColor : CollapsedUsageBar.claudeBColor
        case .antigravity: CollapsedUsageBar.antigravityColor
        case .zai: CollapsedUsageBar.glmColor
        case .grok: CollapsedUsageBar.grokColor
        case .minimax: .orange
        case .kimi: .teal
        case .deepseek: .blue
        case .opendesign: CollapsedUsageBar.openDesignColor
        case .gemini: CollapsedUsageBar.geminiColor
        }
    }

    static func rows(for snapshot: MultiUsageSnapshot, showAccounts: Bool = false,
                     splitAntigravityAccounts: Bool = false,
                     accountPreferences: AccountPreferences = AccountPreferences()) -> [Self] {
        snapshot.sections.flatMap { section in
            rows(for: section, showAccounts: showAccounts, splitAntigravityAccounts: splitAntigravityAccounts,
                 accountPreferences: accountPreferences, now: snapshot.updatedAt).map { row in
                var row = row
                // Mirror the tab ring's lock exactly (GLM: only the 5h window locks).
                let windows = [row.five, row.week].compactMap { $0 } + row.extras
                let lockable = section.provider == .zai ? windows.filter { kind($0.title) == .five } : windows
                row.block = CollapsedUsageBar.quotaBlock(lockable, now: snapshot.updatedAt)
                return row
            }
        }
    }

    /// "ali***@e*** · 5h" -> "ali***@e***" (masked labels only carry "***").
    static func accountPrefix(_ title: String) -> String? {
        let parts = title.components(separatedBy: " · ")
        guard parts.count > 1, parts[0].contains("***") || parts[0] == "Account" else { return nil }
        return parts[0]
    }

    static func rows(for section: ProviderSection, showAccounts: Bool = false,
                     splitAntigravityAccounts: Bool = false,
                     accountPreferences: AccountPreferences = AccountPreferences(), now: Date = Date()) -> [Self] {
        let provider = section.provider
        let profileRows = section.claudeProfileNotices.map { notice in
            Self(id: notice.id, name: notice.name, color: CollapsedUsageBar.claudeBColor,
                 notes: notice.block.map { [ClaudeRateLimitParser.cardLine(block: $0, now: Date())] } ?? [],
                 failureText: notice.failureText, hasUsageDetails: true)
        }
        let splitAccounts = provider != .antigravity || splitAntigravityAccounts || section.isStale || section.accounts.contains(where: \.isStale)
        if splitAccounts, section.accountIndices.count > 1 {
            return section.accountIndices.flatMap { index in
                Self.rows(for: section.forAccount(index), showAccounts: showAccounts,
                     accountPreferences: accountPreferences, now: now).map { row in
                    var row = row
                    if provider == .antigravity {
                        let group = String(row.id.dropFirst("antigravity-".count))
                        row.id = "antigravity-\(index)-\(group)"
                        let name = group == "main" ? provider.displayName : antigravityName(group)
                        row.name = "\(name) \(ProviderSection.accountSuffix(index))"
                        if let label = accountPreferences.label(for: row.accountID) {
                            row.name += " · \(label)"
                        }
                    } else {
                        row.id = "\(provider.rawValue)-\(index)"
                        let name = provider == .claude ? "Claude" : provider.displayName
                        row.name = "\(name) \(ProviderSection.accountSuffix(index))"
                        if let label = accountPreferences.label(for: row.accountID) {
                            row.name += " · \(label)"
                        }
                    }
                    return row
                }
            } + profileRows
        }
        guard let section = accountPreferences.visibleSection(section) else { return profileRows }
        // Group key: Claude per account, Antigravity per quota group, others one row.
        func key(_ limit: UsageLimit) -> String {
            switch provider {
            case .claude: return "\(limit.accountIndex ?? 0)"
            case .antigravity:
                return antigravityGroupName(limit.title)
            default: return "main"
            }
        }
        var order: [String] = []
        var groups: [String: [UsageLimit]] = [:]
        for window in section.windows {
            let k = key(window)
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(window)
        }
        if order.isEmpty { order = ["main"] }
        var rows: [Self] = order.map { k in
            let account = provider == .claude ? (Int(k) ?? 0) : 0
            let name: String
            switch provider {
            case .claude: name = "Claude \(String(UnicodeScalar(65 + min(account, 25))!))"
            case .antigravity: name = antigravityName(k)
            case .zai: name = "GLM"
            default: name = provider.displayName
            }
            var row = Self(id: "\(provider.rawValue)-\(k)", name: name, color: color(for: provider, account: account))
            row.accountID = section.displayAccounts.count == 1 ? section.displayAccounts.first?.id : nil
            let labels = section.displayAccounts.compactMap { accountPreferences.label(for: $0.id) }
            if !labels.isEmpty { row.name += " · " + labels.joined(separator: " / ") }
            row.account = (groups[k] ?? []).lazy.compactMap { accountPrefix($0.title) }.first
            var limits = groups[k] ?? []
            if provider == .antigravity {
                (limits, row.fiveNotApplicable) = antigravityWindows(limits, now: now)
            }
            for limit in limits {
                switch kind(limit.title) {
                case .five where row.five == nil: row.five = limit
                case .week where row.week == nil: row.week = limit
                default: row.extras.append(limit)
                }
            }
            return row
        }
        // Stats -> chips (Codex tickets / credits) or small notes; skip per-ticket expiry lines.
        for stat in section.stats {
            if stat.title.isEmpty || stat.title == "5h" { continue }
            if stat.title == "Account" { rows[0].account = rows[0].account ?? stat.valueText; continue }
            if stat.title == "Reset ticket" { rows[0].tickets.append(stat.valueText); continue }
            if stat.title == "Reset tickets updated" { continue }
            if stat.title == ClaudeResetGrantsClient.noteStat { rows[0].notes.append("リセットチケット: \(stat.valueText)"); continue }
            if stat.title == "Reset ticket expiry" {
                if let date = ISO8601DateFormatter().date(from: stat.valueText) { rows[0].ticketExpiries.append(date) }
                continue
            }
            if let prefix = accountPrefix(stat.title) {
                rows[0].account = rows[0].account ?? prefix
                let rest = stat.title.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
                rows[0].notes.append("\(rest): \(stat.valueText)")
                continue
            }
            if stat.title == "Reset tickets" {
                rows[0].ticketCount = Int(stat.valueText.split(separator: " ").first ?? "")
            } else if stat.title == "Credits" {
                if stat.valueText != "Not readable" { rows[0].chips.append(stat.valueText.capitalizedFirst) }
            } else {
                rows[0].notes.append("\(stat.title): \(stat.valueText)")
            }
        }
        // Claude tickets carry kind, optional expiry, and usableNow in Reset ticket + Reset ticket expiry stats.
        if provider == .claude, !rows[0].tickets.isEmpty {
            var expiryIndex = 0
            var items: [PanelTicket] = []
            for text in rows[0].tickets {
                let parsed = ClaudeResetGrantsClient.parseTicketStat(text)
                let expiry: Date?
                if parsed.hasExpiry, expiryIndex < rows[0].ticketExpiries.count {
                    expiry = rows[0].ticketExpiries[expiryIndex]
                    expiryIndex += 1
                } else {
                    expiry = nil
                }
                items.append(PanelTicket(title: parsed.kind, expiresAt: expiry, usableNow: parsed.usableNow))
            }
            rows[0].ticketItems = items
        }
        // Z.ai tickets carry real expiries: list usable ones vertically like Codex.
        if rows[0].ticketExpiries.isEmpty, case let .loaded(tickets)? = section.zaiResetTickets {
            let now = Date()
            let usable = tickets.filter { $0.available && $0.expiresAt > now }.sorted { $0.expiresAt < $1.expiresAt }
            rows[0].ticketExpiries = usable.map(\.expiresAt)
            rows[0].ticketTitles = usable.map(\.title)
        }
        if rows[0].ticketTitles.isEmpty && rows[0].ticketItems.isEmpty { rows[0].ticketExpiries.sort() }
        rows[0].failureText = section.failureText
            ?? (provider == .claude && section.accounts.count == 1 ? section.accounts[0].failureText : nil)
        if section.isStale || (section.accounts.count == 1 && section.accounts[0].isStale) {
            for i in rows.indices {
                rows[i].failureText = staleFailureText(section.failureText ?? section.accounts.first?.failureText)
            }
        }
        rows[0].hasUsageDetails = provider == .deepseek && !section.stats.isEmpty
        if !showAccounts { for i in rows.indices { rows[i].account = nil } }
        return rows + profileRows
    }

    /// "2 available · next expires Nov 3" -> "リセットチケット ×2 · 期限 Nov 3"
    static func ticketChip(_ text: String) -> String {
        let count = text.split(separator: " ").first.map(String.init) ?? text
        if let range = text.range(of: "next expires ") {
            return "リセットチケット ×\(count) · 期限 \(text[range.upperBound...])"
        }
        return "リセットチケット ×\(count)"
    }

    static func antigravityName(_ name: String) -> String {
        if name.caseInsensitiveCompare("Gemini Models") == .orderedSame { return "Gemini" }
        if name.caseInsensitiveCompare("Claude and GPT models") == .orderedSame { return "Claude/GPT" }
        if name.localizedCaseInsensitiveContains("claude") && name.localizedCaseInsensitiveContains("gpt") { return "Claude/GPT" }
        return name
    }

    static let antigravityGroupNames = ["Gemini Models", "Claude and GPT models"]

    /// Shared by panel rows and rings so aliases and per-model fallback titles
    /// resolve to the same canonical Antigravity pool.
    static func antigravityGroupName(_ title: String) -> String {
        let name = title.components(separatedBy: " · ")[0]
        if let exact = antigravityGroupNames.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return exact
        }
        let candidate = groupName(title)
        let short = antigravityName(candidate)
        if let matched = antigravityGroupNames.first(where: { antigravityName($0) == short }) {
            return matched
        }
        // CodexBar falls back to per-model quotas ("Gemini 3 Pro", "Claude Sonnet 4.5",
        // "GPT-OSS 120B", etc.) when Antigravity's quota summary endpoint is unavailable.
        let lower = candidate.lowercased()
        if lower.contains("claude") || lower.contains("gpt") || lower.contains("opus")
            || lower.contains("sonnet") || lower.contains("haiku")
            || lower.contains("openai") || lower.contains("anthropic") {
            return "Claude and GPT models"
        }
        if lower.contains("gemini") {
            return "Gemini Models"
        }
        return short
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

extension UsageLimit {
    var percentInt: Int { Int(clampedLeftPercent.rounded()) }
    var shortReset: String { resetText.hasPrefix("Resets ") ? String(resetText.dropFirst(7)) : resetText }
}

enum GaugeStyle {
    static let lowColor = Color(red: 0xFF / 255, green: 0x6B / 255, blue: 0x61 / 255)
    static func tint(_ base: Color, _ limit: UsageLimit?) -> Color {
        switch limit?.tone {
        case .warning: return CollapsedUsageBar.warningColor
        case .critical: return CollapsedUsageBar.criticalColor
        default: return base
        }
    }
}

/// ~230° arc open at the bottom (wide opening leaves room for the gap text).
struct GaugeArc: Shape {
    static let sweep: Double = 230
    var fraction: Double
    func path(in rect: CGRect) -> Path {
        let r = min(rect.width, rect.height) / 2
        var p = Path()
        p.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: r,
                 startAngle: .degrees(90 + (360 - Self.sweep) / 2),
                 endAngle: .degrees(90 + (360 - Self.sweep) / 2 + Self.sweep * max(0, min(1, fraction))), clockwise: false)
        return p
    }
}

struct G1Gauge: View {
    let row: ServiceRowModel
    var size: CGFloat = 60
    /// Unlock date/time under the lock, same lines as the tab ring (Aki t1656u); nil when not rate-limited.
    static func unlockLines(_ row: ServiceRowModel) -> (date: String, time: String)? {
        guard row.isBlocked, let block = row.block else { return nil }
        return ClaudeRateLimitParser.recoveryLines(resetAt: block.resetAt)
    }
    var body: some View {
        let outerW: CGFloat = 5.5, innerW: CGFloat = 3, gap: CGFloat = 2.2
        let p = row.primary
        let blocked = row.isBlocked
        let outerLocked = p.map { row.isLockedOut($0) } ?? blocked
        let grey = Color.secondary.opacity(0.45)
        ZStack {
            GaugeArc(fraction: 1).stroke(outerLocked ? grey : row.color.opacity(0.20), style: .init(lineWidth: outerW, lineCap: .round))
                .padding(outerW / 2)
            if let p {
                GaugeArc(fraction: p.clampedLeftPercent / 100)
                    .stroke(outerLocked ? grey : GaugeStyle.tint(row.color, p), style: .init(lineWidth: outerW, lineCap: .round))
                    .padding(outerW / 2)
            }
            if let w = row.inner {
                let inset = outerW + gap + innerW / 2
                GaugeArc(fraction: 1).stroke(Color.white.opacity(0.08), style: .init(lineWidth: innerW, lineCap: .round))
                    .padding(inset)
                GaugeArc(fraction: w.clampedLeftPercent / 100)
                    .stroke(row.isLockedOut(w) ? grey : GaugeStyle.tint(row.color, w).opacity(0.62), style: .init(lineWidth: innerW, lineCap: .round))
                    .padding(inset)
            }
            if blocked {
                Image(systemName: CollapsedUsageBar.blockedSymbol)
                    .font(.system(size: size * 0.28, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .offset(y: -size * 0.03)
                    .accessibilityLabel("制限中")
                if let lines = Self.unlockLines(row) {
                    VStack(spacing: -1) {
                        Text(lines.date)
                        Text(lines.time)
                    }
                    .font(.system(size: max(7, size * 0.15), weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.5)
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .offset(y: size * 0.04)
                    .accessibilityLabel("解除 \(lines.date) \(lines.time)")
                }
            } else {
                Text(p.map { "\($0.percentInt)" } ?? "–")
                    .font(.system(size: size * 0.31, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(p.map { $0.clampedLeftPercent < 20 } == true ? GaugeStyle.lowColor : Color.primary)
                    .offset(y: -size * 0.03)
            }
            if let w = row.inner, !blocked {  // the unlock time takes this slot while locked
                Text("週\(w.percentInt)")
                    .font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .offset(y: 1)
            }
        }
        .frame(width: size, height: size)
    }
}

struct ServiceRowView: View {
    /// Card tint that separates each card from the window: lighter grey in dark mode, slightly darker grey in light mode.
    static let cardFill = Color.primary.opacity(0.085)
    let row: ServiceRowModel
    @AppStorage(UsageBasis.key, store: .standard) private var basisRaw = UsageBasis.defaultValue.rawValue
    @AppStorage(UsageStyle.key, store: .standard) private var styleRaw = UsageStyle.defaultValue.rawValue
    private var basis: UsageBasis { UsageBasis(rawValue: basisRaw) ?? .defaultValue }
    private var style: UsageStyle { UsageStyle(rawValue: styleRaw) ?? .defaultValue }
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            G1Gauge(row: row)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if row.isBlocked {
                        Image(systemName: CollapsedUsageBar.blockedSymbol)
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    Text(row.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if let account = row.account {
                        Text(account).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    ForEach(row.chips, id: \.self) { chip in
                        Text(chip).font(.system(size: 10, weight: .medium)).lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.07)))
                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                            .foregroundStyle(.secondary)
                    }
                }
                if style == .detail, !row.detailPaces(now: Date()).isEmpty || !detailOthers.isEmpty {
                    // 詳細: every window gets the same full-width bar (5h first, then weekly, then others like GLM MCP).
                    VStack(alignment: .leading, spacing: 10) {
                        if row.fiveNotApplicable { notReported("5h", ServiceRowModel.fiveNotApplicableText) }
                        ForEach(Array(row.detailPaces(now: Date()).enumerated()), id: \.offset) { _, pace in
                            WeeklyPaceBar(pace: pace, blocked: row.isLockedOut(pace))
                        }
                        ForEach(Array(detailOthers.enumerated()), id: \.offset) { _, limit in
                            DetailLimitRow(label: ServiceRowModel.shortLabel(limit.title), leftPercent: limit.clampedLeftPercent,
                                           tint: row.isLockedOut(limit) ? Color.secondary.opacity(0.45) : GaugeStyle.tint(row.color, limit), caption: "リセット \(limit.shortReset)",
                                           blocked: row.isLockedOut(limit))
                        }
                    }
                    .padding(.top, 4)
                } else {
                    if let five = row.five { valueLine(label: "5h", limit: five, outer: true) }
                    else if row.fiveNotApplicable { notReported("5h", ServiceRowModel.fiveNotApplicableText) }
                    else if row.week != nil { notReported("5h") }
                    ForEach(Array(row.remainingExtras.filter { ServiceRowModel.kind($0.title) == .five }.enumerated()), id: \.offset) { _, extra in extraBar(extra) }
                    if let week = row.week { valueLine(label: "週", limit: week, outer: row.five == nil) }
                    if row.five == nil && row.week == nil, let first = row.extras.first {
                        valueLine(label: ServiceRowModel.shortLabel(first.title), limit: first, outer: true)
                    }
                    ForEach(Array(row.remainingExtras.filter { ServiceRowModel.kind($0.title) == .week }.enumerated()), id: \.offset) { _, extra in extraBar(extra) }
                }
                if style == .simple || (row.detailPaces(now: Date()).isEmpty && detailOthers.isEmpty) {
                    ForEach(Array(row.remainingExtras.filter { ServiceRowModel.kind($0.title) == .other }.enumerated()), id: \.offset) { _, extra in extraBar(extra) }
                }
                if let message = row.emptyStateText {
                    Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !row.ticketItems.isEmpty {
                    TicketList(items: row.ticketItems)
                        .padding(.top, 4)
                        .help(row.tickets.joined(separator: "\n"))
                } else if !row.ticketExpiries.isEmpty {
                    TicketList(expiries: row.ticketExpiries, titles: row.ticketTitles)
                        .padding(.top, 4)
                        .help(row.tickets.joined(separator: "\n"))
                } else if let line = row.ticketLine(withTimes: true) {
                    Text(line).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        .minimumScaleFactor(0.7).help(row.tickets.joined(separator: "\n"))
                }
                if let block = row.block, row.isBlocked {
                    Text(ClaudeRateLimitParser.cardLine(block: block, now: Date()))
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                }
                ForEach(row.notes, id: \.self) { note in
                    HStack(spacing: 6) {
                        Text(note).font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if note == "Gemini読み取り: 自動復旧待ち" || note == "Gemini読み取り: ウィンドウなし" {
                            Button("再試行") { NotificationCenter.default.post(name: GeminiDedicatedWindow.recreateRequest, object: nil) }
                                .controlSize(.mini)
                                .help("UsageRings専用のGeminiバックグラウンド読み取りを今すぐ再試行します（Chromeは前面に出ず、他のタブには触れません）")
                        }
                    }
                }
                if let failure = row.failureText {
                    Text(failure).font(.system(size: 11)).foregroundStyle(GaugeStyle.lowColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Self.cardFill)
            .shadow(color: .black.opacity(0.22), radius: 2, y: 1))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }

    /// Windows that are neither 5h nor weekly (lead window first), shown as full-width bars in 詳細.
    private var detailOthers: [UsageLimit] {
        let lead = (row.five == nil && row.week == nil) ? row.extras.first.map { [$0] } ?? [] : []
        return (lead + row.remainingExtras).filter { ServiceRowModel.kind($0.title) == .other }
    }

    /// シンプル: dot | label | bar (same flexible width on every line of every provider) | value | reset.
    private func simpleLine(label: String, limit: UsageLimit?, outer: Bool, dot: Bool, missing: String = "枠なし") -> some View {
        HStack(spacing: 8) {
            Group {
                if dot {
                    Circle().strokeBorder(row.color.opacity(outer ? 1 : 0.6), lineWidth: outer ? 3 : 1.8)
                        .frame(width: outer ? 10 : 8, height: outer ? 10 : 8)
                } else { Color.clear.frame(width: 1, height: 1) }
            }.frame(width: 12)
            Text(label).font(UsageLayout.labelFont).foregroundStyle(.secondary).lineLimit(1)
                .frame(width: 56, alignment: .leading)
            if let limit {
                let lockedOut = row.isLockedOut(limit)
                BasisBar(basis: basis, leftPercent: limit.clampedLeftPercent,
                         tint: lockedOut ? Color.secondary.opacity(0.45) : GaugeStyle.tint(row.color, limit),
                         track: Color.white.opacity(0.10), blocked: lockedOut).frame(height: UsageLayout.simpleBarHeight)
                Text(basis.valueText(leftPercent: limit.clampedLeftPercent)).font(UsageLayout.valueFont)
                    .foregroundStyle(lockedOut ? Color.secondary : limit.clampedLeftPercent < 20 ? GaugeStyle.lowColor : Color.primary)
                    .frame(width: 70, alignment: .trailing)
                Text(limit.shortReset).font(UsageLayout.captionFont).foregroundStyle(.tertiary).lineLimit(1)
                    .frame(width: 84, alignment: .leading)
            } else {
                Text(missing).font(UsageLayout.captionFont).foregroundStyle(.tertiary)
                Spacer(minLength: 0)
            }
        }
    }

    private func valueLine(label: String, limit: UsageLimit, outer: Bool) -> some View {
        simpleLine(label: label, limit: limit, outer: outer, dot: true)
    }

    private func notReported(_ label: String, _ missing: String = "枠なし") -> some View {
        simpleLine(label: label, limit: nil, outer: false, dot: false, missing: missing)
    }

    private func extraBar(_ limit: UsageLimit) -> some View {
        simpleLine(label: ServiceRowModel.shortLabel(limit.title), limit: limit, outer: false, dot: false)
    }
}

/// One calm rounded row per usable reset ticket: 「リセット 1」 … 「10/23 05:56 · あと2日」 (JST, sorted).
struct TicketList: View {
    let items: [ServiceRowModel.PanelTicket]
    /// Row label: the ticket type when known (Z.ai / Claude), else 「リセット N」.
    static func label(index: Int, titles: [String]) -> String {
        index < titles.count && !titles[index].isEmpty ? titles[index] : "リセット \(index + 1)"
    }
    var now: Date = Date()

    init(items: [ServiceRowModel.PanelTicket], now: Date = Date()) {
        self.items = items
        self.now = now
    }

    init(expiries: [Date], titles: [String] = [], now: Date = Date()) {
        self.items = expiries.enumerated().map { index, date in
            let title = index < titles.count && !titles[index].isEmpty ? titles[index] : nil
            return ServiceRowModel.PanelTicket(title: title, expiresAt: date, usableNow: true)
        }
        self.now = now
    }

    static func relative(_ date: Date, now: Date) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "期限切れ" }
        if seconds < 3600 { return "あと\(max(1, Int(seconds / 60)))分" }
        if seconds < 86_400 { return "あと\(Int(seconds / 3600))時間" }
        return "あと\(Int(seconds / 86_400))日"
    }

    static func stamp(_ date: Date, now: Date = Date(), calendar: Calendar = RingResetFormat.tokyoCalendar) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = calendar.timeZone
        f.dateFormat = calendar.component(.year, from: date) != calendar.component(.year, from: now)
            ? "yyyy/MM/dd HH:mm" : "MM/dd HH:mm"
        return f.string(from: date)
    }

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let labelText = (item.title?.isEmpty == false ? item.title! : "リセット \(index + 1)")
                HStack(spacing: 6) {
                    Text(labelText).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                    if let date = item.expiresAt {
                        Text(Self.stamp(date, now: now)).foregroundStyle(.secondary).monospacedDigit()
                        Text("·").foregroundStyle(.tertiary)
                        Text(Self.relative(date, now: now))
                            .fontWeight(item.usableNow ? .semibold : .regular)
                            .foregroundStyle(item.usableNow ? Color.primary : Color.secondary)
                            .monospacedDigit()
                    } else {
                        Text("期限なし").foregroundStyle(.secondary)
                    }
                    if !item.usableNow {
                        Text("·").foregroundStyle(.tertiary)
                        Text(ClaudeResetGrantsClient.notUsableNowStatus).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11.5))
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            }
        }
    }
}
