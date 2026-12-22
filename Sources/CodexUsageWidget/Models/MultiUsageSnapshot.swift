import Foundation

enum ProviderID: String, CaseIterable, Identifiable, Sendable {
    case codex
    case claude
    case grok
    case zai
    case minimax
    case kimi
    case deepseek
    /// OpenDesign Go subscription: Design Plan 5-hour and 7-day windows read
    /// from the control key the official OpenDesign app's AMR login stores.
    case opendesign
    case antigravity
    /// Gemini app (gemini.google.com) quota, read from Aki's open usage tab only.
    case gemini

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .codex:
            "Codex"
        case .zai:
            "GLM Coding Plan"
        case .grok:
            "Grok"
        case .claude:
            "Claude Code"
        case .antigravity:
            "Antigravity"
        case .minimax:
            "MiniMax"
        case .kimi:
            "Kimi"
        case .deepseek:
            "DeepSeek"
        case .opendesign:
            "OpenDesign"
        case .gemini:
            "Gemini"
        }
    }
}

/// A panel row that cannot carry a percent: credits, reset tickets, and
/// explicitly-noted gaps such as an unreported window.
struct ProviderStat: Equatable, Codable, Sendable {
    let title: String
    let valueText: String
    var accountIndex: Int? = nil
}

enum UsageFailureReason: Equatable, Sendable {
    case timeout, launchFailure, transport, logout, providerError, other

    var isTransient: Bool { self == .timeout || self == .launchFailure || self == .transport || self == .providerError }
}

func staleFailureText(_ failure: String?) -> String {
    if let failure, failure.hasPrefix("Stale · last successful reading") { return failure }
    return ["Stale · last successful reading", failure].compactMap { $0 }.joined(separator: " · ")
}

/// Keeps accounts with missing quota visible without using masked labels as identity.
struct ProviderAccount: Equatable, Sendable {
    let index: Int
    var failureText: String? = nil
    var codexExtras: CodexExtrasParser.Extras? = nil
    var id: AccountID? = nil
    var isStale = false
    var failureReason: UsageFailureReason? = nil
}

struct ClaudeProfileNotice: Equatable, Sendable, Identifiable {
    let profile: Int
    let block: ClaudeBlock?
    let failureText: String?

    var id: String { "claude-profile-\(profile)" }
    var label: String? = nil
    var name: String { "Claude logs \(label ?? ProviderSection.accountSuffix(profile))" }
}

enum GeminiFeedState: Sendable {
    case allowed, blocked
}

struct ProviderSection: Equatable, Sendable, Identifiable {
    let provider: ProviderID
    var windows: [UsageLimit]
    var stats: [ProviderStat]
    var failureText: String?
    /// Codex extras for legacy snapshots or a section projected by forAccount.
    /// Account-aware snapshots store extras on each ProviderAccount.
    var codexExtras: CodexExtrasParser.Extras? = nil
    var zaiResetTickets: ZaiResetTickets? = nil
    /// Log profile slots (A/B), with no verified link to a quota account.
    var claudeProfileBlocks: [Int: ClaudeBlock] = [:]
    var accounts: [ProviderAccount] = []
    var claudePending = false
    var claudeRemoteFailureText: String? = nil
    var claudeRemoteSlot: Int? = 1
    var claudeProfileLabels: [Int: String] = [:]
    /// Fetch evidence, independent of display messages such as "no configured accounts".
    var accountInventoryComplete: Bool? = nil
    var isStale = false
    var failureReason: UsageFailureReason? = nil
    /// The provider has no credentials or nothing to run: retrying changes nothing until the user acts.
    var needsSetup = false
    var allowsAccountWindowFallback = true
    var geminiFeedState: GeminiFeedState = .allowed

    var claudeProfileNotices: [ClaudeProfileNotice] {
        var profiles = Set(claudeProfileBlocks.keys)
        if claudeRemoteFailureText != nil, let slot = claudeRemoteSlot {
            profiles.insert(slot)
        }
        return profiles.sorted().map {
            ClaudeProfileNotice(profile: $0, block: claudeProfileBlocks[$0],
                                failureText: $0 == claudeRemoteSlot ? claudeRemoteFailureText : nil,
                                label: claudeProfileLabels[$0])
        }
    }

    var id: String { provider.id }

    var accountIndices: [Int] {
        Set(accounts.map(\.index) + windows.compactMap(\.accountIndex)
            + stats.compactMap(\.accountIndex)).sorted()
    }

    var displayAccounts: [ProviderAccount] {
        let indices = accountIndices.isEmpty ? [0] : accountIndices
        return indices.map { index in
            accounts.first { $0.index == index }
                ?? ProviderAccount(index: index, id: indices.count == 1 && (!windows.isEmpty || !stats.isEmpty)
                    ? .singleton(provider) : nil)
        }
    }

    func accountID(at index: Int) -> AccountID? {
        displayAccounts.first { $0.index == index }?.id
    }

    func forAccount(_ index: Int) -> Self {
        var section = self
        section.windows = windows.filter { ($0.accountIndex ?? 0) == index }
        section.stats = stats.filter { ($0.accountIndex ?? 0) == index }
        let account = accounts.first { $0.index == index }
        section.isStale = isStale || (account?.isStale ?? false)
        section.failureText = isStale ? failureText : (account == nil ? failureText : account?.failureText)
        if section.isStale { section.failureText = staleFailureText(section.failureText) }
        section.codexExtras = accounts.isEmpty ? (index == 0 ? codexExtras : nil) : account?.codexExtras
        if index != 0 { section.zaiResetTickets = nil }
        section.accounts = account.map { [$0] } ?? []
        section.claudeProfileBlocks = [:]
        section.claudeRemoteFailureText = nil
        return section
    }

    static func accountSuffix(_ index: Int) -> String {
        index < 26 && index >= 0 ? String(UnicodeScalar(65 + index)!) : String(index + 1)
    }

    var lowestLeftWindow: UsageLimit? {
        windows.min { $0.clampedLeftPercent < $1.clampedLeftPercent }
    }
}

struct MultiUsageSnapshot: Equatable, Sendable {
    let sections: [ProviderSection]
    let codexSnapshot: UsageSnapshot?
    let updatedAt: Date
    /// Providers the user turned off; their rings are not drawn even as placeholders.
    var hiddenProviders: Set<ProviderID> = []

    /// Display order shared by the tablet (left to right) and the window (top to bottom).
    static let displayOrder: [ProviderID] = [.codex, .claude, .grok, .zai, .minimax, .kimi, .deepseek, .opendesign, .antigravity, .gemini]

    static func ordered(_ sections: [ProviderSection]) -> [ProviderSection] {
        sections.enumerated().sorted { lhs, rhs in
            let l = displayOrder.firstIndex(of: lhs.element.provider) ?? displayOrder.count
            let r = displayOrder.firstIndex(of: rhs.element.provider) ?? displayOrder.count
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)
    }

    var globalLowestWindow: UsageLimit? {
        sections.compactMap(\.lowestLeftWindow).min {
            $0.clampedLeftPercent < $1.clampedLeftPercent
        }
    }

    static let placeholder = MultiUsageSnapshot(
        sections: ProviderID.allCases.map { provider in
            ProviderSection(
                provider: provider,
                windows: [],
                stats: [],
                failureText: "Refreshing"
            )
        },
        codexSnapshot: nil,
        updatedAt: Date()
    )
}
