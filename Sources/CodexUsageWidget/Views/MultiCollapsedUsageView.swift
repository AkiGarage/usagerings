import AppKit
import SwiftUI

struct CollapsedUsageBar: Identifiable {
    let id: String
    let label: String
    var title: String
    let providerColor: Color
    let limit: UsageLimit?
    /// Every window the provider reports for this account; the ring's own arc is `limit`.
    /// Source of the hover card rows.
    var windows: [UsageLimit] = []
    /// Antigravity: the 5h windows were left out because the weekly limit is used up.
    var fiveNotApplicable = false
    /// Only the Codex ring carries these parsed, optional sidecar details.
    var codexExtras: CodexExtrasParser.Extras? = nil
    var zaiResetTickets: ZaiResetTickets? = nil
    var block: ClaudeBlock? = nil
    var blockedSymbolName: String = Self.blockedSymbol
    var stats: [ProviderStat] = []
    var failureText: String? = nil
    var needsLogin = false
    var provider: ProviderID? = nil
    var accountIndex: Int? = nil
    var accountID: AccountID? = nil
    var isStale = false
    var isBlocked: Bool { block?.isActive(at: Date()) == true }
    static let blockedSymbol = "lock.fill"
    static let blockedPauseSymbol = "pause.circle.fill"
    private static let previewBlock = ClaudeBlock(kind: .session, resetAt: Date().addingTimeInterval(7200), timeZoneKnown: true)

    var fillColor: Color {
        if isBlocked { return .secondary }
        // Warning/critical replace the provider fill AND outline so every provider signals low quota clearly.
        switch limit?.tone {
        case .warning: return Self.warningColor
        case .critical: return Self.criticalColor
        default: return providerColor
        }
    }

    var isWarning: Bool { !isBlocked && (limit?.tone == .warning || limit?.tone == .critical) }

    static func detailText(for bar: Self) -> String {
        if let block = bar.block, bar.isBlocked { return ClaudeRateLimitParser.cardLine(block: block, now: Date()) }
        return bar.limit?.leftText ?? bar.failureText ?? "No data"
    }

    /// Claude icon orange (#D97757) and a slightly deeper shade (#C4623F).
    static let claudeAColor = Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)
    static let claudeBColor = Color(red: 0xC4 / 255, green: 0x62 / 255, blue: 0x3F / 255)
    static let codexColor = Color(red: 0x19 / 255, green: 0xB6 / 255, blue: 0xE6 / 255)
    static let antigravityColor = Color(red: 0x34 / 255, green: 0xA8 / 255, blue: 0x53 / 255)
    static let geminiColor = Color(red: 0x42 / 255, green: 0x85 / 255, blue: 0xF4 / 255)
    /// OpenDesign: violet, distinct from GLM's indigo and Gemini's blue.
    static let openDesignColor = Color(red: 0xA8 / 255, green: 0x55 / 255, blue: 0xF7 / 255)
    static let criticalColor = Color(red: 0xFF / 255, green: 0x45 / 255, blue: 0x3A / 255)
    static let warningColor = Color(red: 0xFF / 255, green: 0xB0 / 255, blue: 0x20 / 255)

    /// Short display name for rings ("Claude A", "GLM", group names for Antigravity).
    var ringName: String {
        guard id.hasPrefix("claude-") || id == "zai" || id == "opendesign" else { return title }
        var parts = title.components(separatedBy: " · ")
        if parts[0].hasSuffix(" 5h") { parts[0].removeLast(3) }
        return parts.joined(separator: " · ")
    }

    /// "10/22 14:00 (2d3h)" without the "Resets " prefix.
    var resetShort: String {
        guard let text = limit?.resetText else { return "No data" }
        return text.hasPrefix("Resets ") ? String(text.dropFirst(7)) : text
    }
    /// GLM / Z.ai: indigo (#5B6CFF), distinct from Codex cyan, Antigravity green, Grok gray.
    static let glmColor = Color(red: 0x5B / 255, green: 0x6C / 255, blue: 0xFF / 255)

    static let grokColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 0.88, alpha: 1) : NSColor(white: 0.18, alpha: 1)
    })

    /// Lock any provider ring when one of its quota windows is exhausted (0% left).
    /// The ring unlocks at the latest reset among exhausted windows; a window without a
    /// machine-readable reset locks with an unknown unlock time. A reset already in the past
    /// means the 0% is old data, so it does not lock.
    static let exhaustedLeftPercent = 0.5
    static func quotaBlock(_ windows: [UsageLimit], now: Date) -> ClaudeBlock? {
        // Machine-readable reset first, then the shown reset text ("Resets 10/30 14:00"), else unknown.
        func unlock(_ w: UsageLimit) -> Date {
            w.resetAt ?? RingResetFormat.date(fromResetText: w.resetText, now: now) ?? .distantFuture
        }
        let exhausted = windows.filter { $0.leftPercent < exhaustedLeftPercent && unlock($0) > now }
        guard let window = exhausted.max(by: { unlock($0) < unlock($1) }) else { return nil }
        let kind: ClaudeBlock.Kind = ServiceRowModel.kind(window.title) == .week ? .weekly : .session
        return ClaudeBlock(kind: kind, resetAt: unlock(window), timeZoneKnown: true)
    }

    static func bars(for snapshot: MultiUsageSnapshot,
                     blockedPreview: String? = ProcessInfo.processInfo.environment["MULTIUSAGE_PREVIEW_BLOCKED"],
                     splitAntigravityAccounts: Bool = false,
                     accountPreferences: AccountPreferences = AccountPreferences(),
                     hiddenAntigravityGroups: Set<String> = []) -> [Self] {
        func windows(_ provider: ProviderID) -> [UsageLimit] {
            snapshot.sections.filter { $0.provider == provider }.flatMap(\.windows)
        }
        func lowest(_ windows: [UsageLimit]) -> UsageLimit? {
            windows.min { $0.clampedLeftPercent < $1.clampedLeftPercent }
        }
        /// Prefer the 5h window; fall back to the lowest window if no 5h is reported.
        func fiveHour(_ windows: [UsageLimit]) -> UsageLimit? {
            let five = windows.filter { window in
                window.title.components(separatedBy: " · ").contains { $0.trimmingCharacters(in: .whitespaces) == "5h" }
            }
            return lowest(five.isEmpty ? windows : five)
        }
        // Order (left to right) matches the window (top to bottom):
        // Codex, Claude 5h, Grok, GLM 5h, Antigravity.
        func accountBars(_ provider: ProviderID, label: String, color: Color, preferFiveHour: Bool = false) -> [Self] {
            let section = snapshot.sections.first { $0.provider == provider }
                ?? ProviderSection(provider: provider, windows: [], stats: [], failureText: nil)
            guard section.accountIndices.count > 1 else {
                let account = section.forAccount(section.displayAccounts.first?.index ?? 0)
                return [Self(id: provider.rawValue, label: label, title: provider.displayName,
                             providerColor: color, limit: preferFiveHour ? fiveHour(section.windows) : lowest(section.windows), windows: section.windows,
                             codexExtras: account.codexExtras, zaiResetTickets: section.zaiResetTickets,
                             stats: section.stats, failureText: section.accounts.first?.failureText ?? (section.isStale ? section.failureText : nil), provider: provider,
                             accountIndex: section.displayAccounts.first?.index ?? 0,
                             accountID: section.displayAccounts.first?.id)]
            }
            return section.accountIndices.map { index in
                let account = section.forAccount(index)
                let suffix = ProviderSection.accountSuffix(index)
                return Self(id: "\(provider.rawValue)-\(index)", label: suffix,
                            title: "\(provider.displayName) \(suffix)", providerColor: color,
                            limit: preferFiveHour ? fiveHour(account.windows) : lowest(account.windows), windows: account.windows,
                            codexExtras: account.codexExtras, zaiResetTickets: index == 0 ? section.zaiResetTickets : nil,
                            stats: account.stats, failureText: account.failureText, provider: provider,
                            accountIndex: index, accountID: section.accountID(at: index))
            }
        }
        var bars = accountBars(.codex, label: "C", color: codexColor)
        let claude = windows(.claude)
        let claudeSection = snapshot.sections.first { $0.provider == .claude }
        let claudeIndices = claudeSection?.accountIndices ?? []
        for index in claudeIndices.isEmpty ? [0, 1] : claudeIndices {
            let label = String(UnicodeScalar(65 + min(index, 25))!)
            let accountWindows = claude.filter { ($0.accountIndex ?? 0) == index }
            let preview = index == 1 && (blockedPreview == "lock" || blockedPreview == "pause")
            bars.append(Self(id: "claude-\(index)", label: label, title: "Claude \(label) 5h",
                             providerColor: index == 0 ? claudeAColor : claudeBColor,
                             limit: fiveHour(accountWindows), windows: accountWindows,
                             block: preview ? Self.previewBlock : Self.quotaBlock(accountWindows, now: snapshot.updatedAt),
                             blockedSymbolName: preview && blockedPreview == "pause" ? Self.blockedPauseSymbol : Self.blockedSymbol,
                             stats: claudeSection?.forAccount(index).stats ?? [],
                             failureText: claudeSection?.forAccount(index).failureText,
                             provider: .claude, accountIndex: index,
                             accountID: claudeIndices.isEmpty ? nil : claudeSection?.accountID(at: index)))
        }
        let lockedProfiles = Set(bars.filter { $0.provider == .claude && $0.isBlocked }.compactMap(\.accountIndex))
        for notice in claudeSection?.claudeProfileNotices ?? [] {
            // That account's quota ring already shows the lock; don't add a second, unlabeled one.
            let quotaLocked = lockedProfiles.contains(notice.profile)
            let block = notice.block.flatMap { $0.isActive(at: snapshot.updatedAt) && !quotaLocked ? $0 : nil }
            guard block != nil || notice.failureText != nil else { continue }
            bars.append(Self(id: notice.id, label: "!", title: notice.name,
                             providerColor: claudeBColor, limit: nil, block: block,
                             failureText: notice.failureText, provider: .claude))
        }
        bars += accountBars(.grok, label: "X", color: grokColor)
        var zaiBars = accountBars(.zai, label: "Z", color: glmColor, preferFiveHour: true)
        if zaiBars.count == 1 { zaiBars[0].title = "GLM 5h" }
        bars += zaiBars
        for provider in [ProviderID.minimax, .kimi, .deepseek, .opendesign] {
            guard snapshot.sections.contains(where: { $0.provider == provider }) else { continue }
            // OpenDesign's "O" would read as a second ring glyph: keep the agreed short label.
            let label = provider == .opendesign ? "OD" : String(provider.displayName.prefix(1))
            // OpenDesign's outer arc is its 5-hour window, with the 7-day one inside.
            bars += accountBars(provider, label: label, color: ServiceRowModel.color(for: provider, account: 0),
                                preferFiveHour: provider == .opendesign)
        }
        func antigravityBars(_ windows: [UsageLimit], account: Int? = nil, accountID: AccountID? = nil,
                            failureText: String? = nil) -> [Self] {
            let groups = Dictionary(grouping: windows) { ServiceRowModel.antigravityGroupName($0.title) }
            // Always render only the canonical Antigravity pools in stable order so
            // unrecognized per-model fallback titles can never spawn extra rings.
            let names = ServiceRowModel.antigravityGroupNames
                .filter { !hiddenAntigravityGroups.contains($0) }
            return names.map { name in
                let group = ServiceRowModel.antigravityWindows(groups[name] ?? [], now: snapshot.updatedAt)
                let groupWindows = group.windows
                let prefix = account.map { "antigravity-\($0)-" } ?? "antigravity-"
                let suffix = account.map { " \(ProviderSection.accountSuffix($0))" } ?? ""
                var bar = Self(id: prefix + name, label: account.map(ProviderSection.accountSuffix) ?? "G",
                            title: name + suffix, providerColor: antigravityColor,
                            limit: lowest(groupWindows), windows: groupWindows, failureText: failureText,
                            provider: .antigravity, accountIndex: account, accountID: accountID)
                bar.fiveNotApplicable = group.fiveNotApplicable
                return bar
            }
        }
        let antigravity = snapshot.sections.first(where: { $0.provider == .antigravity })
        if let section = antigravity, section.accountIndices.count > 1,
           splitAntigravityAccounts || accountPreferences.primaryAccounts[ProviderID.antigravity.rawValue] != nil ||
                section.isStale || section.accounts.contains(where: \.isStale) {
            bars += section.accountIndices.flatMap { index in
                let account = section.forAccount(index)
                return antigravityBars(account.windows, account: index, accountID: section.accountID(at: index),
                                       failureText: account.failureText)
            }
        } else {
            if let antigravity {
                if let visible = accountPreferences.visibleSection(antigravity) {
                    var grouped = antigravityBars(visible.windows,
                        accountID: visible.displayAccounts.count == 1 ? visible.displayAccounts.first?.id : nil,
                        failureText: visible.accounts.first?.failureText)
                    if visible.displayAccounts.count > 1 {
                        let labels = visible.displayAccounts.compactMap { accountPreferences.label(for: $0.id) }
                        if !labels.isEmpty {
                            for i in grouped.indices { grouped[i].title += " · " + labels.joined(separator: " / ") }
                        }
                    }
                    bars += grouped
                }
            } else { bars += antigravityBars([]) }
        }
        if snapshot.sections.contains(where: { $0.provider == .gemini }) {
            bars += accountBars(.gemini, label: "G", color: geminiColor)
        }
        return bars.filter { bar in
            if let provider = bar.provider, snapshot.hiddenProviders.contains(provider) { return false }
            guard accountPreferences.isVisible(bar.accountID) else { return false }
            guard let provider = bar.provider,
                  accountPreferences.primaryAccounts[provider.rawValue] != nil,
                  let section = snapshot.sections.first(where: { $0.provider == provider }) else { return true }
            return bar.accountIndex == nil || bar.accountIndex == accountPreferences.primaryIndex(in: section)
        }.map { bar in
            var bar = bar
            // Same lock as Claude for every other provider (Codex, GLM, Grok, DeepSeek, Antigravity, Gemini…).
            if bar.block == nil, bar.provider != .claude {
                // GLM: only the 5-hour window blocks coding; an exhausted MCP/tool quota is not a lock.
                let lockable = bar.provider == .zai ? bar.windows.filter { ServiceRowModel.kind($0.title) == .five } : bar.windows
                bar.block = Self.quotaBlock(lockable, now: snapshot.updatedAt)
            }
            if let provider = bar.provider, let section = snapshot.sections.first(where: { $0.provider == provider }) {
                let account = section.accounts.first { account in
                    if let id = bar.accountID { return account.id == id }
                    if let index = bar.accountIndex { return account.index == index }
                    return section.accounts.count == 1
                }
                bar.isStale = section.isStale || (account?.isStale ?? false)
                bar.needsLogin = provider == .claude && account?.failureReason == .logout
                if bar.isStale { bar.failureText = staleFailureText(account?.failureText ?? section.failureText) }
            }
            if let label = accountPreferences.label(for: bar.accountID) { bar.title += " · \(label)" }
            return bar
        }
    }
}

struct MultiCollapsedUsageView: View {
    let snapshot: MultiUsageSnapshot
    /// The saved preference; `renderedBarZoom` is what the tab actually draws with.
    var barZoom: Double = 1
    var menuBarHeight: CGFloat = NSStatusBar.system.thickness
    var orientation: PanelOrientation = .horizontal
    var splitAntigravityAccounts = false
    var accountPreferences = AccountPreferences()
    var hiddenAntigravityGroups: Set<String> = []
    /// Ring under the cursor (hover card); nil = none.
    var highlightedBarID: String? = nil
    /// Longest the vertical strip may be (screen visible height minus both
    /// margins); nil means the caller measured no screen and nothing is capped.
    var maxVerticalLength: CGFloat? = nil
    static let spacing: CGFloat = 5

    /// The zoom the tab draws with: the saved one, capped only when the vertical
    /// strip would not fit the screen. The preference itself is never written.
    var renderedBarZoom: Double {
        Self.renderedBarZoom(barZoom, barCount: Self.barCount(for: snapshot,
                                                             splitAntigravityAccounts: splitAntigravityAccounts,
                                                             accountPreferences: accountPreferences,
                                                             hiddenAntigravityGroups: hiddenAntigravityGroups),
                             menuBarHeight: menuBarHeight, orientation: orientation,
                             maxVerticalLength: maxVerticalLength)
    }

    /// One definition of "what the tab actually draws at", shared by the view
    /// and the hover card's hit testing so a fitted tab still maps clicks to
    /// the ring under the cursor.
    static func renderedBarZoom(_ requested: Double, barCount: Int, menuBarHeight: CGFloat,
                                orientation: PanelOrientation, maxVerticalLength: CGFloat?) -> Double {
        guard orientation == .vertical, let maxVerticalLength else { return requested }
        return fittedBarZoom(requested, count: barCount, menuBarHeight: menuBarHeight, maxLength: maxVerticalLength)
    }

    static func barCount(for snapshot: MultiUsageSnapshot, splitAntigravityAccounts: Bool = false,
                         accountPreferences: AccountPreferences = AccountPreferences(),
                         hiddenAntigravityGroups: Set<String> = []) -> Int {
        CollapsedUsageBar.bars(for: snapshot, splitAntigravityAccounts: splitAntigravityAccounts,
                               accountPreferences: accountPreferences,
                               hiddenAntigravityGroups: hiddenAntigravityGroups).count
    }

    struct Layout {
        let tabHeight: CGFloat
        let ringDiameter: CGFloat
        let lineWidth: CGFloat
        let horizontalPadding: CGFloat
        let fontSize: CGFloat
    }

    static func layout(barZoom: Double, menuBarThickness: CGFloat) -> Layout {
        let zoom = scale(for: barZoom)
        let usableHeight = max(0, menuBarThickness - 1)
        // Zoom above 1 grows past the menu bar; TabPositioning anchors the top edge.
        let tabHeight = zoom <= 1
            ? usableHeight * (0.55 + (zoom - 0.75) * 0.80)
            : usableHeight * 0.75 * zoom
        let diameter = max(8, tabHeight - 4)
        return Layout(tabHeight: tabHeight, ringDiameter: diameter,
                      lineWidth: max(2, diameter * 0.16),
                      horizontalPadding: tabHeight * 0.45,
                      fontSize: max(5, diameter * 0.34))
    }

    static func size(for snapshot: MultiUsageSnapshot, barZoom: Double = 1,
                     menuBarHeight: CGFloat = NSStatusBar.system.thickness,
                     orientation: PanelOrientation = .horizontal,
                     splitAntigravityAccounts: Bool = false,
                     accountPreferences: AccountPreferences = AccountPreferences(),
                     hiddenAntigravityGroups: Set<String> = [],
                     maxVerticalLength: CGFloat? = nil) -> CGSize {
        let count = CollapsedUsageBar.bars(for: snapshot, splitAntigravityAccounts: splitAntigravityAccounts,
                                          accountPreferences: accountPreferences,
                                          hiddenAntigravityGroups: hiddenAntigravityGroups).count
        // Only the vertical strip can outgrow the screen; the horizontal tab
        // keeps its saved zoom (the caller clamps its origin instead).
        let zoom = orientation == .vertical
            ? fittedBarZoom(barZoom, count: count, menuBarHeight: menuBarHeight, maxLength: maxVerticalLength)
            : barZoom
        let layout = layout(barZoom: zoom, menuBarThickness: menuBarHeight)
        return orientation == .horizontal
            ? CGSize(width: ceil(horizontalLength(count: count, layout: layout)), height: layout.tabHeight)
            : CGSize(width: layout.tabHeight, height: verticalLength(count: count, barZoom: zoom,
                                                                    menuBarHeight: menuBarHeight))
    }

    static func horizontalLength(count: Int, layout: Layout) -> CGFloat {
        max(1, CGFloat(count)) * (layout.ringDiameter + spacing) - spacing + layout.horizontalPadding * 2
    }

    /// Length of the vertical (portrait) strip: one ring per bar stacked on the
    /// tab's short side.
    static func verticalLength(count: Int, barZoom: Double, menuBarHeight: CGFloat) -> CGFloat {
        let layout = layout(barZoom: barZoom, menuBarThickness: menuBarHeight)
        return ceil(horizontalLength(count: count, layout: layout))
    }

    /// Largest bar zoom whose vertical strip still fits `maxLength` (the
    /// screen's visible height minus both edge margins), never below the
    /// preference minimum. Only the RENDERED zoom changes: the saved
    /// `PanelPreferences.barZoom` stays as it is, so a taller screen restores
    /// the full size. `nil`/non-finite `maxLength` means "unknown, do not cap".
    static func fittedBarZoom(_ requested: Double, count: Int, menuBarHeight: CGFloat,
                              maxLength: CGFloat?) -> Double {
        let requestedZoom = scale(for: requested)
        guard let maxLength, maxLength.isFinite, maxLength > 0, count > 0 else { return Double(requestedZoom) }
        let minimum = CGFloat(PanelPreferences.barZoomRange.lowerBound)
        func fits(_ zoom: CGFloat) -> Bool {
            verticalLength(count: count, barZoom: Double(zoom), menuBarHeight: menuBarHeight) <= maxLength
        }
        if fits(requestedZoom) { return Double(requestedZoom) }
        // Never below the preference minimum, even when even that is too long.
        guard fits(minimum) else { return Double(minimum) }
        var low = minimum
        var high = requestedZoom
        for _ in 0..<32 {
            let mid = (low + high) / 2
            if fits(mid) { low = mid } else { high = mid }
        }
        return Double(low)
    }

    /// Ring square for an index in top-left coordinates of the collapsed view,
    /// mirroring the centered stack layout (nil when out of range).
    static func ringFrame(index: Int, size: CGSize, layout: Layout, count: Int,
                          orientation: PanelOrientation) -> CGRect? {
        guard count > 0, index >= 0, index < count, layout.ringDiameter > 0 else { return nil }
        let diameter = layout.ringDiameter
        let length = CGFloat(count) * diameter + CGFloat(count - 1) * spacing
        let alongTotal = orientation == .horizontal ? size.width : size.height
        let crossTotal = orientation == .horizontal ? size.height : size.width
        guard alongTotal >= length, crossTotal >= diameter else { return nil }
        let along = (alongTotal - length) / 2 + CGFloat(index) * (diameter + spacing)
        let cross = (crossTotal - diameter) / 2
        return orientation == .horizontal
            ? CGRect(x: along, y: cross, width: diameter, height: diameter)
            : CGRect(x: cross, y: along, width: diameter, height: diameter)
    }

    /// Index of the ring under a top-left-origin point (nil in gaps and margins).
    static func ringIndex(at point: CGPoint, size: CGSize, layout: Layout, count: Int,
                          orientation: PanelOrientation) -> Int? {
        guard count > 0 else { return nil }
        for index in 0..<count {
            if let frame = ringFrame(index: index, size: size, layout: layout, count: count,
                                     orientation: orientation), frame.contains(point) {
                return index
            }
        }
        return nil
    }

    var body: some View {
        let barZoom = renderedBarZoom
        let layout = Self.layout(barZoom: barZoom, menuBarThickness: menuBarHeight)
        let size = Self.size(for: snapshot, barZoom: barZoom, menuBarHeight: menuBarHeight,
                             orientation: orientation, splitAntigravityAccounts: splitAntigravityAccounts,
                             accountPreferences: accountPreferences,
                             hiddenAntigravityGroups: hiddenAntigravityGroups)
        let bars = CollapsedUsageBar.bars(for: snapshot, splitAntigravityAccounts: splitAntigravityAccounts,
                                          accountPreferences: accountPreferences,
                                          hiddenAntigravityGroups: hiddenAntigravityGroups)
        let stack = orientation == .horizontal
            ? AnyLayout(HStackLayout(spacing: Self.spacing))
            : AnyLayout(VStackLayout(spacing: Self.spacing))
        stack {
            if bars.isEmpty {
                Image(systemName: "eye.slash")
                    .font(.system(size: max(7, layout.ringDiameter * 0.55), weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: layout.ringDiameter, height: layout.ringDiameter)
                    .accessibilityLabel("すべてのリングが非表示")
            } else {
                let rows = ServiceRowModel.rows(for: snapshot,
                    splitAntigravityAccounts: splitAntigravityAccounts || accountPreferences.primaryAccounts["antigravity"] != nil,
                    accountPreferences: accountPreferences)
                ForEach(bars) { bar in
                    let arcs = Self.g1(for: bar, rows: rows)
                    // Small sizes drop only the inner arc; the weekly % stays in the gap (see TabG1Gauge).
                    TabG1Gauge(bar: bar, outer: arcs.outer, weekly: arcs.inner,
                               diameter: layout.ringDiameter)
                    .frame(width: layout.ringDiameter, height: layout.ringDiameter)
                    .opacity(bar.isStale ? 0.55 : 1)
                    .overlay {
                        if highlightedBarID == bar.id {
                            // Hover highlight stays inside the ring frame (no layout shift).
                            Circle()
                                .strokeBorder((bar.isBlocked ? Color.secondary : bar.providerColor).opacity(bar.isBlocked ? 0.45 : 0.9),
                                              lineWidth: max(1, layout.lineWidth * 0.28))
                                .shadow(color: bar.isBlocked ? .clear : bar.providerColor.opacity(0.5), radius: 1.5)
                        }
                    }
                    .help(Self.accessibilitySummary(for: bar, rows: rows))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Self.accessibilitySummary(for: bar, rows: rows))
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// Inner arc source: the weekly window of the same service, only when the outer arc is 5h.
    static func weekly(for bar: CollapsedUsageBar, rows: [ServiceRowModel]) -> ServiceRowModel? {
        if let exact = rows.first(where: { $0.id.caseInsensitiveCompare(bar.id) == .orderedSame }) { return exact }
        let key: String
        if bar.id.hasPrefix("claude-") || bar.id.hasPrefix("codex-") || bar.id.hasPrefix("grok-") { key = bar.id }
        else if bar.id.hasPrefix("antigravity-") { key = "antigravity-" + String(bar.id.dropFirst(12)) }
        else { key = bar.id + "-main" }
        if bar.id.hasPrefix("antigravity-") {
            let short = ServiceRowModel.antigravityName(String(bar.id.dropFirst(12)))
            return rows.first { $0.id.hasPrefix("antigravity-") && $0.name == short }
        }
        return rows.first(where: { $0.id.caseInsensitiveCompare(key) == .orderedSame })
    }

    /// G1 arcs: outer = 5h when reported (else the bar's own window), inner = weekly beside a 5h.
    static func g1(for bar: CollapsedUsageBar, rows: [ServiceRowModel]) -> (outer: UsageLimit?, inner: UsageLimit?) {
        guard let row = weekly(for: bar, rows: rows), let five = row.five else { return (bar.limit, nil) }
        return (five, row.week)
    }

    static func accessibilitySummary(for bar: CollapsedUsageBar, rows: [ServiceRowModel]) -> String {
        if bar.isBlocked {
            let five = bar.fiveNotApplicable ? "; 5h: \(ServiceRowModel.fiveNotApplicableText)" : ""
            return "\(bar.ringName): \(bar.isStale ? "\(bar.failureText ?? "Stale"); " : "")\(CollapsedUsageBar.detailText(for: bar))\(five)"
        }
        let arcs = g1(for: bar, rows: rows)
        let windows = [arcs.outer, arcs.inner].compactMap { $0 }
        guard !windows.isEmpty else {
            if let failure = bar.failureText { return "\(bar.ringName): \(failure)" }
            let details = RingDetailCardModel.visibleStats(for: bar)
                .map { "\($0.title): \($0.valueText)" }.joined(separator: "; ")
            return "\(bar.ringName): \(details.isEmpty ? "No data" : details)"
        }
        let values = windows.map { limit in
            let label: String
            switch ServiceRowModel.kind(limit.title) {
            case .five: label = "5h"
            case .week: label = "Weekly"
            case .other: label = ServiceRowModel.shortLabel(limit.title)
            }
            return "\(label): \(limit.leftText), \(limit.resetText)"
        }
        return "\(bar.ringName): " + (bar.isStale ? "\(bar.failureText ?? "Stale"); " : "") + values.joined(separator: "; ")
    }

    private static func scale(for value: Double) -> CGFloat {
        guard value.isFinite else { return 1 }
        return CGFloat(min(max(value, PanelPreferences.barZoomRange.lowerBound),
                           PanelPreferences.barZoomRange.upperBound))
    }
}

/// Aurora ring: provider-tinted track + rounded arc with a subtle light→base gradient.
/// No glow; <20% shows a small red dot. No images, no blur.
struct UsageRing<Label: View>: View {
    /// Brighter red for digits on dark glass (#FF6B61) so low quota stays legible.
    static var criticalTextDark: Color { Color(red: 1.0, green: 0x6B / 255, blue: 0x61 / 255) }
    let bar: CollapsedUsageBar
    let lineWidth: CGFloat
    @ViewBuilder var label: () -> Label
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let fraction = (bar.limit?.clampedLeftPercent ?? 0) / 100
        let dark = colorScheme == .dark
        let base = bar.fillColor
        let isGrok = bar.id == "grok" || bar.id.hasPrefix("grok-")
        let track = isGrok ? Color.primary.opacity(dark ? 0.16 : 0.12) : bar.providerColor.opacity(dark ? 0.22 : 0.18)
        let gradient = AngularGradient(colors: [base.lighter(dark ? 0.30 : 0.22), base],
                                       center: .center, startAngle: .degrees(0),
                                       endAngle: .degrees(360 * max(0.01, fraction)))
        ZStack {
            if dark { Circle().fill(Color.white.opacity(0.04)).padding(lineWidth / 2) }
            Circle().stroke(track, lineWidth: lineWidth)
            if bar.limit != nil, fraction > 0 {
                Circle()
                    .trim(from: 0, to: max(0.01, fraction))
                    .stroke(gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    // no glow (G1)
            }
            label()
                .foregroundStyle(bar.limit?.tone == .critical ? AnyShapeStyle(dark ? Self.criticalTextDark : bar.fillColor)
                                 : bar.limit == nil ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(Color.primary))
        }
        .shadow(color: dark ? .black.opacity(0.6) : .clear, radius: 1, y: 1)
        .padding(lineWidth / 2)
        .overlay(alignment: .topTrailing) {
            if let limit = bar.limit, limit.clampedLeftPercent < 20 {
                Circle().fill(CollapsedUsageBar.criticalColor)
                    .overlay(Circle().stroke(dark ? Color.black : Color.white, lineWidth: max(0.8, lineWidth * 0.3)))
                    .frame(width: max(4, lineWidth * 1.4), height: max(4, lineWidth * 1.4))
            }
        }
    }
}

extension Color {
    /// macOS 14-safe blend (Color.mix is macOS 15+). Resolves per appearance.
    func lighter(_ amount: CGFloat) -> Color {
        let base = NSColor(self)
        return Color(nsColor: NSColor(name: nil) { appearance in
            var out = base
            appearance.performAsCurrentDrawingAppearance {
                out = base.usingColorSpace(.sRGB)?.blended(withFraction: amount, of: .white) ?? base
            }
            return out
        })
    }
}

/// G1 at tab size: open-bottom gauge, outer thick = 5h (or the only window), inner thin = weekly,
/// weekly % in the gap only when the gauge is big enough to read it. No glow, no haze.
struct TabG1Gauge: View {
    let bar: CollapsedUsageBar
    let outer: UsageLimit?
    let weekly: UsageLimit?
    let diameter: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let blocked = bar.isBlocked
        let outerW = max(1.5, diameter * 0.095)
        let innerW = max(1.4, diameter * 0.08)
        let gap = max(0.7, diameter * 0.045)
        let showInner = weekly != nil && diameter >= 18
        let isGrok = bar.id == "grok" || bar.id.hasPrefix("grok-")
        let track = blocked ? Color.secondary.opacity(0.45) : isGrok ? Color.primary.opacity(dark ? 0.16 : 0.12) : bar.providerColor.opacity(dark ? 0.24 : 0.20)
        let showGapText = weekly != nil && diameter >= 12
        let primaryText = outer.map { "\($0.percentInt)" } ?? "?"
        let textWidth = max(1, diameter - 2 * (showInner ? outerW + gap + innerW : outerW))
        let preferredFontSize = max(6, diameter * (showInner ? 0.36 : showGapText ? 0.38 : 0.42))
        let measuredWidth = (primaryText as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: preferredFontSize, weight: .bold)
        ]).width
        let fontSize = preferredFontSize * min(1, textWidth / (measuredWidth + 0.5))
        ZStack {
            GaugeArc(fraction: 1).stroke(track, style: .init(lineWidth: outerW, lineCap: .round)).padding(outerW / 2)
            if let limit = outer {
                GaugeArc(fraction: limit.clampedLeftPercent / 100)
                    .stroke(blocked ? Color.secondary.opacity(0.45) : GaugeStyle.tint(bar.providerColor, limit), style: .init(lineWidth: outerW, lineCap: .round)).padding(outerW / 2)
            }
            if showInner, let weekly {
                let inset = outerW + gap + innerW / 2
                GaugeArc(fraction: 1).stroke(blocked ? Color.secondary.opacity(0.2) : Color.primary.opacity(0.10), style: .init(lineWidth: innerW, lineCap: .round))
                    .padding(inset)
                GaugeArc(fraction: weekly.clampedLeftPercent / 100)
                    .stroke(blocked ? Color.secondary.opacity(0.45) : GaugeStyle.tint(bar.providerColor, weekly).opacity(dark ? 0.80 : 0.85),
                            style: .init(lineWidth: innerW, lineCap: .round)).padding(inset)
            }
            if blocked {
                Image(systemName: bar.blockedSymbolName)
                    .font(.system(size: diameter * 0.26, weight: .semibold))
                    .foregroundStyle(.secondary).opacity(0.65)
                    .offset(y: -diameter * 0.2)
            } else if bar.needsLogin {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: diameter * 0.45, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            } else {
                Text(primaryText)
                    .font(.system(size: fontSize, weight: .bold))
                    .monospacedDigit().lineLimit(1).fixedSize()
                    .frame(width: textWidth)
                    .foregroundStyle(outer?.tone == .critical ? AnyShapeStyle(dark ? UsageRing<EmptyView>.criticalTextDark : CollapsedUsageBar.criticalColor)
                                     : outer == nil ? AnyShapeStyle(Color.secondary) : AnyShapeStyle(Color.primary))
                    .offset(y: -diameter * (showInner ? 0.06 : showGapText ? 0.14 : 0.02))
            }
            if blocked, let block = bar.block {
                let lines = ClaudeRateLimitParser.recoveryLines(resetAt: block.resetAt)
                VStack(spacing: -diameter * 0.05) {
                    Text(lines.date)
                    Text(lines.time)
                }
                .font(.system(size: max(5, diameter * 0.22), weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.5)
                .foregroundStyle(.secondary)
                .frame(maxHeight: .infinity, alignment: .bottom)
                .offset(y: -diameter * 0.03)
            } else if showGapText, let weekly {
                Text("\(weekly.percentInt)")
                    .font(.system(size: max(5.5, diameter * 0.27), weight: .bold)).monospacedDigit()
                    .lineLimit(1).fixedSize()
                    .foregroundStyle(weekly.tone == .critical ? AnyShapeStyle(dark ? UsageRing<EmptyView>.criticalTextDark : CollapsedUsageBar.criticalColor) : AnyShapeStyle(Color.secondary))
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .offset(y: diameter * (showInner ? 0.03 : 0.12))
            }
        }
        .frame(width: diameter, height: diameter)
    }
}
