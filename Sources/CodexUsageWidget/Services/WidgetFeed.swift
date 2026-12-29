import Foundation
import os

struct WidgetFeedRow {
    let reading: CloudReading
    let observedAt: Date?
    var slot: Int
    var legacyGemini = false
    var retainedUntil: Date?
    /// Weekly reset that ends a `not_applicable` row; nil when the source reports none.
    var notApplicableUntil: Date? = nil

    var expiry: Date? { retainedUntil ?? geminiExpiry ?? notApplicableUntil }

    func afterFailure(_ reason: UsageFailureReason?, at now: Date) -> Self {
        let notApplicable = reading.availability == "not_applicable"
        guard reason?.isTransient == true, let observedAt, observedAt <= now,
              now.timeIntervalSince(observedAt) < UsageLimit.staleMaxAge,
              reading.remainingPercent != nil || notApplicable else { return unavailable }
        // A row without an end time (no reset reported) is bounded by the age limit alone.
        let end = notApplicable ? notApplicableUntil : reading.resetAt
        if let end, end <= now { return unavailable }
        var row = self
        row.retainedUntil = min(observedAt.addingTimeInterval(UsageLimit.staleMaxAge), end ?? .distantFuture)
        return row
    }

    var geminiExpiry: Date? {
        guard reading.provider == ProviderID.gemini.rawValue, reading.remainingPercent != nil, let observedAt else { return nil }
        let staleAt = observedAt.addingTimeInterval(GeminiReadPolicy.staleAfter)
        guard let reset = reading.resetAt else { return staleAt }
        return legacyGemini ? min(reset, staleAt) : reset
    }

    // A batch refresh must never advance Gemini's independently observed timestamp.
    func validGeminiRow(at now: Date, cached: Bool) -> Self {
        guard let observedAt, observedAt <= now, let expiry = geminiExpiry, expiry > now,
              !cached || reading.resetAt != nil,
              retainedUntil.map({ $0 > now }) ?? true else { return unavailable }
        return self
    }

    var unavailable: Self {
        Self(reading: CloudReading(provider: reading.provider, accountID: reading.accountID, window: reading.window,
                                   remainingPercent: nil, resetAt: nil, availability: "unavailable"), observedAt: observedAt, slot: slot)
    }
}

@MainActor
final class WidgetFeed {
    nonisolated static let providers = CloudSenderState.syncedProviders.union([.antigravity])
    private static let pools = [
        ("Claude and GPT models", "antigravity_claude_gpt"),
        ("Gemini Models", "antigravity_gemini")
    ]
    nonisolated private static let header = "provider,window,slot,remaining_percent,reset_at,status,observed_at,tone"
    private var claudePending = false
    private var launchRows: OSAllocatedUnfairLock<(folder: String, rows: [(Date, String)])?>? = .init(initialState: nil)
    private var poolRows: [WidgetFeedRow] = []
    private var history = CloudSenderState()
    private var rows: [WidgetFeedRow] = []
    private let queue: DispatchQueue
    private var geminiExpiryTask: Task<Void, Never>?

    deinit { geminiExpiryTask?.cancel() }

    func cancelGeminiExpiry() {
        geminiExpiryTask?.cancel()
        geminiExpiryTask = nil
    }

    init(queue: DispatchQueue = DispatchQueue(label: "UsageRings.WidgetFeed", qos: .utility)) {
        self.queue = queue
    }

    func offer(_ snapshot: MultiUsageSnapshot, preferences: PanelPreferences,
               targets: Set<ProviderID> = WidgetFeed.providers, partial: Bool = false) {
        // A partial export after re-enabling must reflect failures while disabled.
        _ = update(snapshot, targets: targets, partial: partial)
        writeCurrentRows(preferences)
    }

    private func writeCurrentRows(_ preferences: PanelPreferences) {
        cancelGeminiExpiry()
        guard preferences.claudeWidgetFeedEnabled else { return }
        let rows = rows + poolRows
        let folder = preferences.claudeWidgetFeedFolder
        let generation = preferences.feedGeneration
        let token = generation.withLock { $0 }
        if let expiry = rows.compactMap(\.expiry).min() {
            geminiExpiryTask = Task { [weak self, weak preferences] in
                try? await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)), tolerance: .milliseconds(50))
                guard !Task.isCancelled, let self, let preferences, generation.withLock({ $0 == token }) else { return }
                self.expireRows(at: Date())
                self.writeCurrentRows(preferences)
            }
        }
        let cache = claudePending ? launchRows : nil
        queue.async {
            guard generation.withLock({ $0 == token }) else { return }
            // Keep disk-only rows out of account history and off the main actor.
            let saved: [(Date, String)] = cache?.withLock { state -> [(Date, String)] in
                if state?.folder != folder {
                    state = (folder, Self.readClaudeRows(folder: folder))
                }
                return state?.rows ?? []
            } ?? []
            let now = Date()
            let status = Self.write(rows, folder: folder, savedClaude: saved.filter { $0.0 > now }.map(\.1))
            DispatchQueue.main.async {
                guard generation.withLock({ $0 == token }) else { return }
                preferences.widgetFeedStatus = status
            }
        }
    }

    private func expireRows(at now: Date) {
        for index in rows.indices where (rows[index].expiry ?? .distantFuture) <= now {
            rows[index] = rows[index].unavailable
        }
        for index in poolRows.indices where (poolRows[index].expiry ?? .distantFuture) <= now {
            poolRows[index] = poolRows[index].unavailable
        }
    }

    // Never read the display cache for providers outside this fetch.
    func update(_ snapshot: MultiUsageSnapshot, targets: Set<ProviderID>, partial: Bool, now: Date = Date()) -> [WidgetFeedRow] {
        if !partial || targets.contains(.claude) {
            let claude = targets.contains(.claude) ? snapshot.sections.first { $0.provider == .claude } : nil
            claudePending = claude?.claudePending == true
            if let claude, !claude.claudePending { launchRows = nil }
        }
        let previous = rows
        let targetNames = Set(targets.map(\.rawValue))
        rows = partial ? previous.filter { !targetNames.contains($0.reading.provider) } : []
        for var section in snapshot.sections where targets.contains(section.provider)
            && CloudSenderState.syncedProviders.contains(section.provider) {
            let provider = section.provider
            let old = previous.filter { $0.reading.provider == provider.rawValue }
            let accounts = section.displayAccounts
            let slots = Dictionary(uniqueKeysWithValues: accounts.enumerated().map { ($1.index, $0 + 1) })
            // Codex and Grok also set section.failureText on partial account failures.
            let hasSuccess = section.accounts.contains { account in
                !account.feedFailed && section.windows.contains { ($0.accountIndex ?? 0) == account.index }
            }
            let failed = section.isStale || (!hasSuccess && (section.failureText != nil || section.failureReason != nil))
            if provider != .gemini && failed && section.windows.isEmpty && section.accounts.isEmpty && !old.isEmpty {
                rows += old.map { $0.afterFailure(section.failureReason, at: now) }
                continue
            }
            var current = [WidgetFeedRow]()
            // Gemini is observed independently by its monitor, never by the batch fetch.
            if !failed && provider != .gemini {
                for i in section.windows.indices where section.windows[i].observedAt == nil {
                    let index = section.windows[i].accountIndex ?? 0
                    if !accounts.contains(where: { $0.index == index && $0.feedFailed }) {
                        section.windows[i].observedAt = snapshot.updatedAt
                    }
                }
            }
            let newest = section.windows.compactMap(\.observedAt).max()
            let batch = MultiUsageSnapshot(sections: [section], codexSnapshot: nil, updatedAt: snapshot.updatedAt)
            _ = history.makeReadings(batch, now: now, includeCachedGemini: true) { reading, observed, account, limit in
                var row = WidgetFeedRow(reading: reading, observedAt: observed, slot: slots[account?.index ?? 0] ?? 1)
                if provider == .gemini {
                    row.legacyGemini = limit.geminiObservation == .legacy
                    if failed, limit.geminiObservation == .retained, let newest {
                        row.retainedUntil = min(row.geminiExpiry ?? .distantFuture, newest.addingTimeInterval(UsageLimit.staleMaxAge))
                    }
                    current.append(row.validGeminiRow(at: now, cached: failed))
                } else if account?.isStale == true, section.failureReason != .logout {
                    current.append(row.afterFailure(account?.failureReason ?? section.failureReason, at: now))
                } else {
                    current.append(failed || account?.feedFailed == true ? row.unavailable : row)
                }
            }
            if provider == .gemini {
                for row in old where !current.contains(where: { $0.reading.window == row.reading.window }) {
                    // The monitor alone can verify account continuity on a partial read.
                    current.append(section.windows.isEmpty && section.isStale
                        ? row.validGeminiRow(at: now, cached: true) : row.unavailable)
                }
            }
            for account in accounts where failed || account.feedFailed || (provider == .gemini && current.isEmpty) {
                let stableID = account.id.flatMap { $0.stableForCloud ? $0 : nil }
                let id = history.readingID(for: CloudSenderState.readingKey(provider: provider, stableID: stableID))
                let slot = slots[account.index] ?? 1
                guard !current.contains(where: { $0.slot == slot }) else { continue }
                let prior = old.filter { $0.reading.accountID == id && (stableID != nil || $0.slot == slot) }
                if prior.isEmpty {
                    let reading = CloudReading(provider: provider.rawValue, accountID: id,
                                               window: provider == .grok ? "weekly" : "session",
                                               remainingPercent: nil, resetAt: nil, availability: "unavailable")
                    current.append(WidgetFeedRow(reading: reading, observedAt: nil, slot: slot))
                } else {
                    current += prior.map {
                        let reason = section.failureReason == .logout ? .logout : account.failureReason ?? section.failureReason
                        var row = $0.afterFailure(reason, at: now)
                        row.slot = slot
                        return row
                    }
                }
            }
            if provider == .gemini && section.geminiFeedState == .blocked {
                current = current.map(\.unavailable)
            }
            rows += current
        }
        rows.sort {
            let a = $0.reading, b = $1.reading
            return (a.provider, $0.slot, a.window) < (b.provider, $1.slot, b.window)
        }
        if targets.contains(.antigravity) {
            if let section = snapshot.sections.first(where: { $0.provider == .antigravity }) {
                poolRows = antigravityRows(section, updatedAt: snapshot.updatedAt, now: now)
            } else {
                // The store fetches every enabled provider, so a target without a section is a hidden one.
                poolRows = []
            }
        } else if !partial {
            poolRows = []
        }
        expireRows(at: now)
        return rows + poolRows
    }

    // Keep the two shared pools separate from CloudKit's provider/account/window keys.
    private func antigravityRows(_ section: ProviderSection, updatedAt: Date, now: Date) -> [WidgetFeedRow] {
        let failed = section.isStale || section.failureReason != nil ||
            (section.failureText != nil && !section.accounts.contains(where: \.feedFailed))
        if failed && section.windows.isEmpty && section.accounts.isEmpty && !poolRows.isEmpty {
            return poolRows.map { $0.afterFailure(section.failureReason, at: now) }
        }
        var result: [WidgetFeedRow] = []
        for (group, provider) in Self.pools {
            for (index, account) in section.displayAccounts.enumerated() {
                let key = CloudSenderState.readingKey(provider: .antigravity, stableID: account.id)
                let id = history.readingID(for: key)
                let limits = section.windows.filter {
                    ($0.accountIndex ?? 0) == account.index && ServiceRowModel.antigravityGroupName($0.title) == group
                }
                let usedUp = failed || account.feedFailed ? nil : ServiceRowModel.usedUpAntigravityWeek(limits, now: now)
                for period in UsageLimit.AntigravityPeriod.allCases {
                    if period == .session, let usedUp {
                        let reading = CloudReading(provider: provider, accountID: id, window: "session",
                                                   remainingPercent: nil, resetAt: nil, availability: "not_applicable")
                        var row = WidgetFeedRow(reading: reading, observedAt: usedUp.week.observedAt ?? updatedAt, slot: index + 1)
                        row.notApplicableUntil = usedUp.until == .distantFuture ? nil : usedUp.until
                        result.append(row)
                        continue
                    }
                    var pool = section
                    pool.windows = limits.filter { $0.antigravityPeriod == period }
                    let limit = pool.lowestLeftWindow
                    let window = period == .session ? "session" : "weekly"
                    if failed || account.feedFailed, let old = poolRows.first(where: {
                        $0.reading.provider == provider && $0.reading.window == window && $0.reading.accountID == id
                            && (account.id != nil || $0.slot == index + 1)
                    }) {
                        let reason = section.failureReason == .logout ? .logout : account.failureReason ?? section.failureReason
                        var row = old.afterFailure(reason, at: now)
                        row.slot = index + 1
                        result.append(row)
                        continue
                    }
                    let available = !failed && !account.feedFailed && limit != nil
                    let reading = CloudReading(provider: provider, accountID: id, window: window,
                                               remainingPercent: available ? limit?.leftPercent : nil,
                                               resetAt: available ? limit?.resetAt : nil,
                                               availability: available ? "available" : "unavailable")
                    let observed = limit?.observedAt ?? (available ? updatedAt : nil)
                    result.append(WidgetFeedRow(reading: reading, observedAt: observed, slot: index + 1))
                }
            }
        }
        return result
    }

    nonisolated static func directory(_ folder: String) -> URL? {
        guard folder.hasPrefix("/") || folder.hasPrefix("~/"),
              !folder.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
    }

    nonisolated private static func readClaudeRows(folder: String) -> [(Date, String)] {
        guard let file = directory(folder)?.appendingPathComponent("usagerings-widget.csv"),
              let contents = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let lines = contents.split(whereSeparator: \.isNewline)
        guard let first = lines.first, first == header else { return [] }
        let formatter = ISO8601DateFormatter()
        var result: [(Date, String)] = []
        for line in lines.dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 8 else { return [] }
            guard fields[0] == "claude", fields[5] == "available" else { continue }
            guard ["session", "weekly", "daily", "monthly"].contains(fields[1]),
                  let slot = Int(fields[2]), slot > 0,
                  let percent = Int(fields[3]), (0...100).contains(percent),
                  let reset = formatter.date(from: String(fields[4])),
                  fields[6].isEmpty || formatter.date(from: String(fields[6])) != nil,
                  ["healthy", "warning", "critical"].contains(fields[7]) else { continue }
            result.append((reset, String(line)))
        }
        return result
    }

    nonisolated static func write(_ rows: [WidgetFeedRow], folder: String, savedClaude: [String] = []) -> String? {
        guard let url = directory(folder) else { return "絶対パスまたは ~/ で始まるパスを入力してください" }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "フォルダが見つかりません"
        }
        do {
            let file = url.appendingPathComponent("usagerings-widget.csv")
            try Data(csv(rows, savedClaude: savedClaude).utf8).write(to: file, options: .atomic)
            return nil
        } catch {
            return "フォルダに書き込めません"
        }
    }

    nonisolated static func csv(_ rows: [WidgetFeedRow], savedClaude: [String] = []) -> String {
        let formatter = ISO8601DateFormatter()
        var output = header + "\n"
        var wroteSavedClaude = false
        for row in rows {
            if row.reading.provider == "claude", !savedClaude.isEmpty {
                if !wroteSavedClaude { output += savedClaude.joined(separator: "\n") + "\n" }
                wroteSavedClaude = true
                continue
            }
            let reading = row.reading
            let observed = row.observedAt.map(formatter.string(from:)) ?? ""
            let provider = reading.provider
            let percent = reading.remainingPercent.map { String(Int($0.rounded())) } ?? ""
            let reset = reading.resetAt.map(formatter.string(from:)) ?? ""
            let tone = reading.remainingPercent.map {
                switch UsageLimit(title: "", leftPercent: $0, resetText: "").tone {
                case .healthy: "healthy"
                case .warning: "warning"
                case .critical: "critical"
                }
            } ?? ""
            output += [provider, reading.window, String(row.slot), percent, reset, reading.availability, observed, tone]
                .joined(separator: ",") + "\n"
        }
        return output
    }
}

private extension ProviderAccount {
    var feedFailed: Bool { isStale || failureText != nil || failureReason != nil }
}
