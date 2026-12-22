import AppKit
import Foundation

/// A reset one provider announced (rounded up to the whole second).
struct ResetKey: Hashable { let provider: ProviderID; let at: Date }

/// Plans one refresh right after each reset a provider announced, plus a few spaced
/// retries while the provider still echoes the passed reset or fails. Pure, for tests.
enum ResetRefreshPlanner {
    struct Attempts: Equatable { var count = 0; var last: Date? }
    static let offsets: [TimeInterval] = [5, 36, 127]
    /// Minimum spacing from the previous attempt for the same reset (sleep/wake catch-up).
    static let gaps: [TimeInterval] = [0, 31, 91]

    static func fireTime(_ key: ResetKey, _ done: Attempts, now: Date) -> Date? {
        guard done.count < offsets.count else { return nil }
        var fire = key.at.addingTimeInterval(offsets[done.count])
        if let last = done.last { fire = max(fire, last.addingTimeInterval(gaps[done.count])) }
        return max(fire, now)
    }

    /// Earliest fire across every pending reset; `attempts` holds every reset still in play.
    static func next(attempts: [ResetKey: Attempts], now: Date) -> Date? {
        attempts.compactMap { fireTime($0.key, $0.value, now: now) }.min()
    }

    /// Resets due at `now`: one targeted refresh serves all of them.
    static func due(attempts: [ResetKey: Attempts], now: Date) -> Set<ResetKey> {
        Set(attempts.filter { (fireTime($0.key, $0.value, now: now) ?? .distantFuture) <= now.addingTimeInterval(1) }.keys)
    }

    static func recordFire(_ keys: Set<ResetKey>, attempts: [ResetKey: Attempts], now: Date) -> [ResetKey: Attempts] {
        var attempts = attempts
        for key in keys {
            var done = attempts[key] ?? Attempts()
            done.count += 1
            done.last = now
            attempts[key] = done
        }
        return attempts
    }

    static func resets(in section: ProviderSection) -> Set<ResetKey> {
        Set(section.windows.compactMap { $0.resetAt.map {
            ResetKey(provider: section.provider, at: Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.up)))
        } })
    }

    /// A reading that can settle a reset: fetched now, nothing failed or retained.
    static func isConclusive(_ section: ProviderSection) -> Bool {
        section.failureText == nil && section.failureReason == nil && !section.isStale && !section.windows.isEmpty
            && !section.accounts.contains { $0.failureText != nil || $0.isStale }
    }

    /// Merge a fetch into the tracked resets. A conclusive reading for a provider replaces
    /// its resets (a passed one it no longer echoes is done; one it still echoes keeps its
    /// retry count). A failed or absent reading keeps them, so retries continue after a
    /// transient failure. Untouched providers are left as they are.
    static func track(_ attempts: [ResetKey: Attempts], sections: [ProviderSection], fetched: Set<ProviderID>,
                      skipped: Set<ProviderID>, now: Date) -> [ResetKey: Attempts] {
        // A reset more than a day old that a provider still echoes is not chased (same cutoff
        // on both sides, so pruning and re-adding can never loop).
        let cutoff = now.addingTimeInterval(-86_400)
        var attempts = attempts.filter { !skipped.contains($0.key.provider) && $0.key.at > cutoff }
        for section in sections where fetched.contains(section.provider) && !skipped.contains(section.provider) {
            let seen = resets(in: section).filter { $0.at > cutoff }
            if isConclusive(section) {
                attempts = attempts.filter { $0.key.provider != section.provider || seen.contains($0.key) }
            }
            for key in seen where attempts[key] == nil { attempts[key] = Attempts() }
        }
        return attempts
    }
}

@MainActor
final class MultiUsageStore: ObservableObject {
    @Published private(set) var snapshot: MultiUsageSnapshot = .placeholder
    @Published private(set) var errorMessage: String?
    @Published private(set) var isRefreshing = false
    @Published private(set) var opacityHUDPercent: Int?
    /// Current Claude account choice and its plain-Japanese reason (nil when not applicable).
    @Published private(set) var claudeChoice: ClaudeAccountPolicy.Decision?
    var rawSnapshot: MultiUsageSnapshot?
    private var lastClaudeDecision: ClaudeAccountPolicy.Decision?
    /// Injected for tests; nil disables publishing the decision file.
    var claudeChoiceURL: URL? = nil
    var claudeProfileMasks: () -> [String: String] = { ClaudeAccountChoice.localProfileMasks() }

    static let refreshInterval: TimeInterval = 60
    /// A value kept after a transient failure is dimmed only once it is older than this.
    static let staleGrace: TimeInterval = 5 * 60
    /// Sync sends one record, so it waits until all of these have answered.
    private static let cloudFetched: Set<ProviderID> = [.codex, .claude, .grok]

    /// One provider's fetch in progress; `round` groups the fetches launched together.
    private struct Flight {
        let round: UInt
        let generation: UInt
        let claudeAccounts: [ClaudeCLIAccount]
        let startedAt: Date
        var started = false
    }

    private enum DataSource {
        case live(service: MultiUsageService, publisher: UsageSnapshotPublisher?)
        case demo(snapshot: MultiUsageSnapshot)
    }

    private let dataSource: DataSource
    private let preferences: PanelPreferences?
    private let widgetFeed = WidgetFeed()
    private var cloudSender: CloudSnapshotSender?
    private var refreshTask: Task<Void, Never>?
    private var refreshActivity: NSObjectProtocol?
    private var claudeActivityTask: Task<Void, Never>?
    private var opacityHUDTask: Task<Void, Never>?
    /// Per-instance so tests can shorten the HUD lifetime without affecting other stores.
    var opacityHUDDuration: TimeInterval = 1.2
    private var expiryTask: Task<Void, Never>?
    private var resetTask: Task<Void, Never>?
    private var resetAttempts: [ResetKey: ResetRefreshPlanner.Attempts] = [:]
    private var lastSkipped: Set<ProviderID> = []
    private var flights: [ProviderID: Flight] = [:]
    /// Why a fetch is wanted, weakest first. Only a recovery and a manual request reach past isolation.
    private enum Demand: Comparable { case periodic, recovery, forced }
    /// Recovery and forced requests for a provider whose fetch had already begun.
    private var queued: [ProviderID: Demand] = [:]
    /// Fetches still running, by round, so that stop() can end their subprocesses.
    private var fetches: [UInt: Task<Void, Never>] = [:]
    private var round: UInt = 0
    private var breaker = ProviderCircuitBreaker()
    private var cloudSections: [ProviderID: ProviderSection] = [:]
    private var networkMonitor: NetworkRecoveryMonitoring?
    private var recoveryTask: Task<Void, Never>?
    /// Injected for tests.
    var breakerClock: () -> Date = { Date() }
    /// Judges the age of retained values; observation times always come from the fetch.
    var clock: () -> Date = { Date() }
    var recoveryDelay: TimeInterval = 0.75
    /// The least time between two recovery refreshes, however often the network flaps.
    var recoveryInterval: TimeInterval = 30
    var recoveryClock: () -> Date = { Date() }
    private var lastRecovery: Date?
    private var stopGeneration: UInt = 0
    private var resetSchedulingEnabled = false
    private var wakeObservers: [NSObjectProtocol] = []
    /// Injected for tests.
    var resetClock: () -> Date = { Date() }
    /// Gemini app quota: read from a temporary Aside tab on its own activity schedule,
    /// never by the regular or reset refresh (those make no Gemini request at all).
    private(set) var geminiMonitor: GeminiAppUsageMonitor?

    init(service: MultiUsageService = MultiUsageService(), snapshotURLs: [URL]? = nil,
         preferences: PanelPreferences? = nil, cloudTransport: CloudSnapshotTransport = CloudKitSnapshotTransport(),
         networkMonitor: NetworkRecoveryMonitoring? = nil) {
        self.preferences = preferences
        self.networkMonitor = networkMonitor
        if let preferences {
            cloudSender = CloudSnapshotSender(defaults: preferences.defaults, transport: cloudTransport, enabled: preferences.cloudSyncEnabled)
        }
        if preferences != nil, NSClassFromString("XCTestCase") == nil { claudeChoiceURL = ClaudeAccountChoice.fileURL() }
        do {
            let publisher = try UsageSnapshotPublisher(urls: snapshotURLs ?? MultiAppPaths.defaultSnapshotURLs())
            dataSource = .live(service: service, publisher: publisher)
        } catch {
            dataSource = .live(service: service, publisher: nil)
            errorMessage = "Local snapshot publisher unavailable: \(error.localizedDescription)"
        }
        snapshot = visible(snapshot)
    }

    /// A closed fixture-only path: no provider service or snapshot publisher is
    /// constructed, so demo refreshes cannot access credentials or publish data.
    init(demoSnapshot: MultiUsageSnapshot) {
        preferences = nil
        self.snapshot = demoSnapshot
        dataSource = .demo(snapshot: demoSnapshot)
    }

    var snapshotPublishingIsEnabled: Bool {
        guard case let .live(_, publisher) = dataSource else { return false }
        return publisher != nil
    }

    func start() {
        if case .live = dataSource, refreshActivity == nil {
            refreshActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Refresh UsageRings menu bar and widget readings")
        }
        resetSchedulingEnabled = true
        if geminiMonitor == nil, case .live = dataSource, preferences != nil, NSClassFromString("XCTestCase") == nil {
            let monitor = GeminiAppUsageMonitor()
            // Hidden in "サービス表示" = not fetched, same as every other provider.
            monitor.isVisible = { [weak preferences] in preferences?.isProviderVisible(.gemini) ?? false }
            attachGeminiMonitor(monitor)
        }
        geminiMonitor?.start()
        startClaudeLiveUpdates()
        refresh()
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.refreshInterval), tolerance: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.refreshDue()
            }
        }
        observeWakeAndClock()
        observeNetwork()
    }

    private func observeNetwork() {
        guard case .live = dataSource else { return }
        if networkMonitor == nil, NSClassFromString("XCTestCase") == nil { networkMonitor = NetworkRecoveryMonitor() }
        networkMonitor?.start { [weak self] in
            Task { @MainActor in self?.scheduleRecoveryRefresh() }
        }
    }

    /// Wake and network signals arrive in bursts: one refresh follows the last of them.
    /// A signal inside the interval after a recovery refresh waits for its end; none is dropped.
    func scheduleRecoveryRefresh() {
        guard refreshTask != nil else { return }
        recoveryTask?.cancel()
        var delay = recoveryDelay
        if let lastRecovery {
            let remaining = recoveryInterval - recoveryClock().timeIntervalSince(lastRecovery)
            delay = max(delay, min(remaining, recoveryInterval))
        }
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.recoveryTask = nil
            self.lastRecovery = self.recoveryClock()
            self.geminiMonitor?.handleWakeOrResume()
            self.launch(Set(ProviderID.allCases), .recovery)
        }
    }

    /// Connect instant UI updates when background Claude CLI probes complete, and poll local
    /// `.jsonl` activity every 15 s (zero API calls) so active Claude accounts refresh without
    /// waiting for the 60 s global refresh loop.
    private func startClaudeLiveUpdates() {
        guard case let .live(service, _) = dataSource, let claudeCLI = service.claudeUsage else { return }
        claudeCLI.setOnChange { [weak self] in
            Task { @MainActor in self?.applyClaudeUpdate() }
        }
        claudeActivityTask?.cancel()
        guard NSClassFromString("XCTestCase") == nil else { return }
        claudeActivityTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15), tolerance: .seconds(2))
                guard !Task.isCancelled, let self else { return }
                let visible = self.preferences?.isProviderVisible(.claude) ?? true
                let syncNeedsClaude = self.preferences?.cloudSyncEnabled == true && self.preferences?.cloudSyncStopping == false
                guard visible || syncNeedsClaude else { continue }
                _ = claudeCLI.section(accounts: ClaudeCLIAccountSettings.load(), now: Date(), timeZone: .current)
            }
        }
    }

    private var configuredClaudeAccounts: [ClaudeCLIAccount] {
        ClaudeCLIAccountSettings.load(defaults: preferences?.defaults ?? .standard)
    }

    private func withLatestClaude(in raw: MultiUsageSnapshot, accounts: [ClaudeCLIAccount]?,
                                  now: Date, updatedAt: Date) -> MultiUsageSnapshot? {
        guard case let .live(service, _) = dataSource, let cli = service.claudeUsage,
              let result = cli.cachedSection(accounts: accounts ?? configuredClaudeAccounts,
                                             now: now, timeZone: .current) else { return nil }
        var updated = result.section
        if let existing = raw.sections.first(where: { $0.provider == .claude }) {
            updated.claudeProfileBlocks = existing.claudeProfileBlocks
            updated.claudeRemoteFailureText = existing.claudeRemoteFailureText
            updated.claudeRemoteSlot = existing.claudeRemoteSlot
            updated.claudeProfileLabels = existing.claudeProfileLabels
        }
        let sections = MultiUsageSnapshot.ordered(raw.sections.filter { $0.provider != .claude } + [updated])
        return MultiUsageSnapshot(sections: sections, codexSnapshot: raw.codexSnapshot,
                                  updatedAt: updatedAt, hiddenProviders: raw.hiddenProviders)
    }

    /// Swap in the latest cached Claude section immediately when a background CLI probe finishes.
    func applyClaudeUpdate(accounts: [ClaudeCLIAccount]? = nil) {
        let now = Date()
        guard preferences?.disabledProviders.contains(.claude) != true, let raw = rawSnapshot,
              let merged = withLatestClaude(in: raw, accounts: accounts, now: now, updatedAt: now) else { return }
        preferences?.reconcileAccounts(in: merged)
        preferences?.reconcileProviders(in: merged)
        var displaySnapshot = Self.retainingStaleValues(in: merged, previous: raw, now: clock())
        displaySnapshot = Self.withGemini(raw.sections.first { $0.provider == .gemini }, in: displaySnapshot)
        rawSnapshot = displaySnapshot
        updateClaudeChoice(from: merged, now: now)
        self.snapshot = visible(displaySnapshot)
        // The cached section may be a retained value whose grace period still has to run out.
        expiryTask?.cancel()
        expiryTask = nil
        scheduleExpiry()
        if let preferences {
            widgetFeed.offer(merged, preferences: preferences, targets: [.claude], partial: true)
        }
    }

    /// Sleep/wake and clock changes invalidate sleeping timers: re-plan from wall time.
    private func observeWakeAndClock() {
        guard wakeObservers.isEmpty else { return }
        let woke: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                self?.scheduleResetRefresh()
                self?.scheduleRecoveryRefresh()
            }
        }
        let replan: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in
                self?.scheduleResetRefresh()
                self?.geminiMonitor?.handleWakeOrResume()
            }
        }
        wakeObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: woke),
            NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main, using: replan),
        ]
    }

    func attachGeminiMonitor(_ monitor: GeminiAppUsageMonitor) {
        geminiMonitor = monitor
        monitor.onChange = { [weak self] section in self?.applyGemini(section) }
    }

    /// Swap in the Gemini section without touching any other provider.
    func applyGemini(_ section: ProviderSection) {
        guard let raw = rawSnapshot else { return }
        let merged = Self.withGemini(section, in: raw)
        rawSnapshot = merged
        snapshot = visible(merged)
        // A halt, opt-out or new reset time must reach the CSV before the next batch.
        if let preferences {
            widgetFeed.offer(snapshot, preferences: preferences, targets: [.gemini], partial: true)
        }
    }

    static func withGemini(_ section: ProviderSection?, in snapshot: MultiUsageSnapshot) -> MultiUsageSnapshot {
        guard let section else { return snapshot }
        let sections = snapshot.sections.filter { $0.provider != .gemini } + [section]
        return MultiUsageSnapshot(sections: MultiUsageSnapshot.ordered(sections), codexSnapshot: snapshot.codexSnapshot,
                                  updatedAt: snapshot.updatedAt, hiddenProviders: snapshot.hiddenProviders)
    }

    func stop() {
        if let refreshActivity {
            ProcessInfo.processInfo.endActivity(refreshActivity)
            self.refreshActivity = nil
        }
        stopGeneration &+= 1
        queued = [:]
        cloudSections = [:]
        networkMonitor?.stop()
        recoveryTask?.cancel()
        recoveryTask = nil
        // Cancelling ends the subprocesses. Each in-flight slot stays occupied until its fetch
        // actually returns, and the new generation keeps that result out of everything.
        for fetch in fetches.values { fetch.cancel() }
        lastRecovery = nil
        geminiMonitor?.stop()
        widgetFeed.cancelGeminiExpiry()
        if case let .live(service, _) = dataSource { service.claudeUsage?.setOnChange(nil) }
        claudeActivityTask?.cancel()
        claudeActivityTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        opacityHUDTask?.cancel()
        opacityHUDTask = nil
        expiryTask?.cancel()
        expiryTask = nil
        resetSchedulingEnabled = false
        resetTask?.cancel()
        resetTask = nil
        for observer in wakeObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        wakeObservers = []
    }

    /// One targeted refresh just after the earliest announced reset (no tighter global polling).
    /// A reset that comes due while its provider is being fetched is not consumed: its attempt
    /// is recorded only when a refresh actually starts, so apply() re-plans it at once
    /// unless that in-flight result already settled it.
    func scheduleResetRefresh() {
        resetTask?.cancel()
        resetTask = nil
        guard resetSchedulingEnabled, case .live = dataSource,
              let fire = ResetRefreshPlanner.next(attempts: idleResetAttempts, now: resetClock()) else { return }
        resetTask = Task { @MainActor [weak self] in
            let delay = max(0, fire.timeIntervalSince(self?.resetClock() ?? fire))
            try? await Task.sleep(for: .seconds(delay), tolerance: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.resetTask = nil
            let now = self.resetClock()
            let due = ResetRefreshPlanner.due(attempts: self.idleResetAttempts, now: now)
            guard !due.isEmpty else { self.scheduleResetRefresh(); return }
            self.resetAttempts = ResetRefreshPlanner.recordFire(due, attempts: self.resetAttempts, now: now)
            self.launch(Set(due.map(\.provider)), .forced)
            self.scheduleResetRefresh()
        }
    }

    private var idleResetAttempts: [ResetKey: ResetRefreshPlanner.Attempts] {
        resetAttempts.filter { flights[$0.key.provider] == nil }
    }

    /// A manual or settings-driven refresh: every enabled provider, isolated ones included.
    /// `only`: an ad-hoc request for just these providers, dropped while anything is in flight
    /// (the reset planner launches its own targets and does not use it).
    func refresh(only targets: Set<ProviderID>? = nil) {
        if targets != nil, !flights.isEmpty { return }
        launch(targets ?? Set(ProviderID.allCases), .forced)
    }

    /// The periodic refresh: providers that are isolated after repeated failures wait their turn.
    func refreshDue() {
        launch(Set(ProviderID.allCases), .periodic)
    }

    /// Starts every requested provider that is not already being fetched, so a slow one never
    /// holds back the others, and no provider is ever fetched twice at once.
    private func launch(_ requested: Set<ProviderID>, _ demand: Demand) {
        switch dataSource {
        case let .demo(demoSnapshot):
            snapshot = demoSnapshot
            errorMessage = nil
        case let .live(service, _):
            var skip = preferences?.providersToSkip() ?? []
            if preferences?.cloudSyncEnabled == true, preferences?.cloudSyncStopping == false {
                // iPhone sync needs Codex, Claude and Grok even when hidden on the Mac.
                skip.subtract(Self.cloudFetched)
            }
            lastSkipped = skip
            forgetHidden(skip)
            // Profile notices and CLI windows must use the same slot order throughout this fetch.
            let claudeAccounts = skip.contains(.claude) ? [] : configuredClaudeAccounts
            let startedAt = breakerClock()
            round &+= 1
            var starting: Set<ProviderID> = []
            for provider in requested.subtracting(skip) where provider != .gemini {
                if let flight = flights[provider] {
                    // A fetch that has not begun yet, for this same request, already answers it.
                    let answers = !flight.started && flight.generation == stopGeneration
                        && (provider != .claude || flight.claudeAccounts == claudeAccounts)
                    if demand != .periodic && !answers { queued[provider] = max(demand, queued[provider] ?? demand) }
                    continue
                }
                // The Claude CLI reading is a local cache with its own retry schedule.
                let cached = provider == .claude && service.claudeUsage != nil
                guard demand == .forced || cached
                    || breaker.allows(provider, at: startedAt, recovering: demand == .recovery) else { continue }
                flights[provider] = Flight(round: round, generation: stopGeneration,
                                           claudeAccounts: claudeAccounts, startedAt: startedAt)
                starting.insert(provider)
            }
            if let preferences, starting.isDisjoint(with: WidgetFeed.providers),
               !preferences.disabledProviders.isDisjoint(with: WidgetFeed.providers) {
                widgetFeed.offer(MultiUsageSnapshot(sections: [], codexSnapshot: nil, updatedAt: Date()),
                                 preferences: preferences, targets: preferences.disabledProviders, partial: true)
            }
            guard !starting.isEmpty else { return }
            // An early result must not overwrite saved Claude rows before the first CLI result.
            if service.claudeUsage != nil, starting.contains(.claude), preferences?.disabledProviders.contains(.claude) == false,
               rawSnapshot?.sections.contains(where: { $0.provider == .claude }) != true {
                let pending = MultiUsageSnapshot(sections: [MultiUsageService.claudePendingSection], codexSnapshot: nil, updatedAt: Date())
                _ = widgetFeed.update(pending, targets: [.claude], partial: true)
            }
            isRefreshing = true
            let launched = starting
            let fetchRound = round
            fetches[fetchRound] = Task {
                for provider in launched { self.flights[provider]?.started = true }
                _ = await service.fetchAll(disabled: skip, claudeAccounts: claudeAccounts, only: launched) { part, provider in
                    self.finish(part, provider: provider)
                }
                self.fetches[fetchRound] = nil
            }
        }
    }

    /// A hidden provider keeps nothing: it starts over when it is shown again.
    private func forgetHidden(_ skip: Set<ProviderID>) {
        for provider in skip { cloudSections[provider] = nil }
        guard let raw = rawSnapshot, let preferences else { return }
        let hidden = skip.intersection(preferences.disabledProviders).subtracting([.gemini])
        guard raw.sections.contains(where: { hidden.contains($0.provider) }) else { return }
        rawSnapshot = MultiUsageSnapshot(sections: raw.sections.filter { !hidden.contains($0.provider) },
                                         codexSnapshot: raw.codexSnapshot, updatedAt: raw.updatedAt,
                                         hiddenProviders: raw.hiddenProviders)
    }

    private func finish(_ part: MultiUsageSnapshot, provider: ProviderID) {
        guard let flight = flights.removeValue(forKey: provider) else { return }
        let syncing = preferences?.cloudSyncEnabled == true && preferences?.cloudSyncStopping == false
        let hidden = preferences?.disabledProviders.contains(provider) == true
            && !(syncing && Self.cloudFetched.contains(provider))
        // A result from before stop(), or for a provider hidden meanwhile, is dropped.
        if flight.generation == stopGeneration, !hidden {
            if let section = part.sections.first(where: { $0.provider == provider }),
               let outcome = Self.outcome(of: section) {
                breaker.record(provider, outcome, at: flight.startedAt)
            }
            let roundPending = flights.contains { Self.cloudFetched.contains($0.key) && $0.value.round == flight.round }
            apply(part, targets: [provider], partial: true, cloudDataComplete: !roundPending,
                  claudeAccounts: flight.claudeAccounts)
        }
        // Only a request made after stop() is still queued, so it may restart the store.
        if let demand = queued.removeValue(forKey: provider) { launch([provider], demand) }
        isRefreshing = !flights.isEmpty
    }

    static func outcome(of section: ProviderSection) -> ProviderCircuitBreaker.Outcome? {
        if section.claudePending { return nil }
        let empty = section.windows.isEmpty && section.stats.isEmpty
        if section.failureReason == .logout
            || (empty && !section.accounts.isEmpty && section.accounts.allSatisfy { $0.failureReason == .logout }) {
            return .logout
        }
        if section.failureReason != nil { return section.needsSetup ? .unconfigured : .failure }
        if empty, section.failureText != nil || section.accounts.contains(where: { $0.failureText != nil }) { return .failure }
        return .success
    }

    func showOpacityHUD(percent: Int) {
        opacityHUDPercent = percent
        opacityHUDTask?.cancel()
        let duration = opacityHUDDuration
        opacityHUDTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            // This task inherits MainActor: checking cancellation and clearing are atomic.
            guard !Task.isCancelled else { return }
            self?.opacityHUDPercent = nil
            self?.opacityHUDTask = nil
        }
    }

    /// Takes a result for `targets`; with `partial`, every other section stays as it is.
    func apply(_ fetched: MultiUsageSnapshot, targets: Set<ProviderID>, partial: Bool = false,
               cloudDataComplete: Bool = true, claudeAccounts: [ClaudeCLIAccount]? = nil) {
        // The CLI may have finished while fetchAll was awaiting other providers.
        var batch = fetched
        if targets.contains(.claude) {
            batch = withLatestClaude(in: fetched, accounts: claudeAccounts, now: Date(), updatedAt: fetched.updatedAt) ?? fetched
        }
        var snapshot = batch
        if partial, let previous = rawSnapshot {
            // Untouched providers keep their current sections and Codex snapshot.
            let sections = previous.sections.filter { !targets.contains($0.provider) }
                + batch.sections.filter { targets.contains($0.provider) }
            snapshot = MultiUsageSnapshot(sections: MultiUsageSnapshot.ordered(sections),
                                          codexSnapshot: targets.contains(.codex) ? batch.codexSnapshot : previous.codexSnapshot,
                                          updatedAt: max(previous.updatedAt, batch.updatedAt),
                                          hiddenProviders: previous.hiddenProviders)
        }
        snapshot = Self.withGemini(geminiMonitor?.section ?? rawSnapshot?.sections.first { $0.provider == .gemini }, in: snapshot)
        preferences?.reconcileAccounts(in: snapshot)
        preferences?.reconcileProviders(in: snapshot)
        // Only fetched sections are aged against their predecessor, with their own fetch time.
        let retained = Self.retainingStaleValues(
            in: MultiUsageSnapshot(sections: snapshot.sections.filter { targets.contains($0.provider) },
                                   codexSnapshot: nil, updatedAt: batch.updatedAt),
            previous: rawSnapshot, now: clock())
        var displaySnapshot = MultiUsageSnapshot(
            sections: MultiUsageSnapshot.ordered(snapshot.sections.filter { !targets.contains($0.provider) } + retained.sections),
            codexSnapshot: snapshot.codexSnapshot, updatedAt: snapshot.updatedAt, hiddenProviders: snapshot.hiddenProviders)
        // Gemini keeps its own observation times and stale marking.
        displaySnapshot = Self.withGemini(snapshot.sections.first { $0.provider == .gemini }, in: displaySnapshot)
        rawSnapshot = displaySnapshot
        if targets.contains(.claude) { updateClaudeChoice(from: snapshot, now: Date()) }
        let next = visible(displaySnapshot)
        if next != self.snapshot { self.snapshot = next }
        if let preferences, !targets.isDisjoint(with: WidgetFeed.providers) {
            let enabled = targets.subtracting(preferences.disabledProviders)
            let feedSnapshot = MultiUsageSnapshot(sections: batch.sections.filter { enabled.contains($0.provider) },
                                                  codexSnapshot: nil, updatedAt: batch.updatedAt)
            widgetFeed.offer(feedSnapshot, preferences: preferences, targets: targets.union(preferences.disabledProviders), partial: partial)
        }
        for section in batch.sections where targets.contains(section.provider) && Self.cloudFetched.contains(section.provider) {
            cloudSections[section.provider] = section
        }
        if cloudDataComplete, preferences?.cloudSyncEnabled == true, preferences?.cloudSyncStopping == false,
           Self.cloudFetched.isSubset(of: cloudSections.keys) {
            // The sender gets the fresh observation (not retained stale values).
            let gemini = snapshot.sections.filter { $0.provider == .gemini }
            cloudSender?.offer(MultiUsageSnapshot(sections: MultiUsageSnapshot.ordered(Array(cloudSections.values) + gemini),
                                                  codexSnapshot: nil, updatedAt: batch.updatedAt))
        }
        expiryTask?.cancel()
        expiryTask = nil
        scheduleExpiry()
        writeWindowDump(snapshot.sections.filter { $0.provider != .gemini })
        if targets.contains(.codex), let codexSnapshot = batch.codexSnapshot {
            publish(codexSnapshot)
        }
        resetAttempts = ResetRefreshPlanner.track(resetAttempts, sections: snapshot.sections, fetched: targets,
                                                  skipped: lastSkipped.subtracting(targets).union([.gemini]), now: resetClock())
        scheduleResetRefresh()
    }

    /// Each fetch covers one provider, so the dump of every panel window is written here.
    private func writeWindowDump(_ sections: [ProviderSection]) {
        guard Bundle.main.bundleIdentifier != nil, NSClassFromString("XCTestCase") == nil,
              let url = PrivateTempPaths.file("codex-usage-widget-panel-windows.json"),
              let data = MultiUsageService.windowDumpData(sections) else { return }
        PrivateTempPaths.writePrivately(data, to: url)
    }

    /// Keep display data only; decisions and the published Codex snapshot use the fresh result.
    static func retainingStaleValues(in fresh: MultiUsageSnapshot, previous: MultiUsageSnapshot?, now: Date) -> MultiUsageSnapshot {
        let sections = fresh.sections.map { section -> ProviderSection in
            var result = section
            // Cache entries carry their own original observation time.
            result.windows = result.windows.compactMap { window in
                var window = window
                let accountStale = section.accounts.first { $0.index == (window.accountIndex ?? 0) }?.isStale ?? false
                if section.isStale || accountStale { return window.isRetainable(at: now) ? window : nil }
                if window.observedAt == nil { window.observedAt = fresh.updatedAt }
                return window
            }
            guard let old = previous?.sections.first(where: { $0.provider == section.provider }) else {
                return gradingRetained(result, now: now)
            }
            if section.windows.isEmpty, section.accounts.isEmpty, section.failureReason?.isTransient == true {
                result.windows = old.windows.filter { $0.isRetainable(at: now) }
                if !result.windows.isEmpty {
                    let reason = staleFailureText(section.failureText)
                    result.failureText = reason
                    result.accounts = old.displayAccounts.map {
                        var account = $0
                        account.failureText = reason
                        account.failureReason = nil
                        account.isStale = false
                        return account
                    }
                }
                return gradingRetained(result, now: now)
            }
            guard section.allowsAccountWindowFallback else { return gradingRetained(result, now: now) }
            for i in result.accounts.indices {
                let account = result.accounts[i]
                guard account.failureReason?.isTransient == true, let id = account.id,
                      let oldAccount = old.accounts.first(where: { $0.id == id }),
                      !result.windows.contains(where: { ($0.accountIndex ?? 0) == account.index }) else { continue }
                let retained = old.windows.filter { ($0.accountIndex ?? 0) == oldAccount.index && $0.isRetainable(at: now) }.map {
                    var window = $0
                    window.accountIndex = account.index
                    return window
                }
                result.windows += retained
                if !retained.isEmpty { result.accounts[i].failureText = staleFailureText(account.failureText) }
            }
            return gradingRetained(result, now: now)
        }
        return MultiUsageSnapshot(sections: sections, codexSnapshot: fresh.codexSnapshot,
                                  updatedAt: fresh.updatedAt, hiddenProviders: fresh.hiddenProviders)
    }

    /// A value kept through a transient failure, for the whole section or one account,
    /// counts as stale only once its oldest reading is past the grace period.
    private static func gradingRetained(_ section: ProviderSection, now: Date) -> ProviderSection {
        func aged(_ windows: [UsageLimit]) -> Bool {
            windows.contains { $0.observedAt.map { now.timeIntervalSince($0) > staleGrace } ?? true }
        }
        var result = section
        if section.failureReason?.isTransient == true, !section.windows.isEmpty {
            result.isStale = aged(section.windows)
        }
        for i in result.accounts.indices where result.accounts[i].failureReason?.isTransient == true {
            let own = section.windows.filter { ($0.accountIndex ?? 0) == result.accounts[i].index }
            if !own.isEmpty { result.accounts[i].isStale = aged(own) }
        }
        return result
    }

    /// A window that is not from the latest successful fetch of its section or account.
    private static func isRetained(_ window: UsageLimit, in section: ProviderSection) -> Bool {
        let account = section.accounts.first { $0.index == (window.accountIndex ?? 0) }
        if section.isStale || account?.isStale == true { return true }
        return section.provider != .gemini
            && (section.failureReason?.isTransient == true || account?.failureReason?.isTransient == true)
    }

    private func scheduleExpiry() {
        guard let rawSnapshot else { return }
        let now = clock()
        let retainedDeadlines = rawSnapshot.sections.flatMap { section in
            section.windows.flatMap { window -> [Date] in
                guard Self.isRetained(window, in: section), let observed = window.observedAt else { return [] }
                let expiry = min(observed.addingTimeInterval(UsageLimit.staleMaxAge), window.resetAt ?? .distantFuture)
                let dims = observed.addingTimeInterval(Self.staleGrace)
                return section.provider != .gemini && dims > now ? [expiry, dims] : [expiry]
            }
        }
        let blockDeadlines = rawSnapshot.sections.flatMap { $0.claudeProfileBlocks.values }
            .filter { $0.isActive(at: now) }.map(\.resetAt)
        guard let deadline = (retainedDeadlines + blockDeadlines).min() else { return }
        expiryTask = Task { @MainActor [weak self] in
            let delay = deadline.timeIntervalSince(self?.clock() ?? deadline)
            try? await Task.sleep(for: .seconds(max(0, delay + 0.01)))
            guard !Task.isCancelled, let self, let current = self.rawSnapshot else { return }
            let now = self.clock()
            let blockExpired = current.sections.flatMap { $0.claudeProfileBlocks.values }
                .contains { !$0.isActive(at: now) }
            let sections = current.sections.map { section -> ProviderSection in
                var result = section
                result.claudeProfileBlocks = section.claudeProfileBlocks.filter { $0.value.isActive(at: now) }
                result.windows.removeAll { Self.isRetained($0, in: section) && !$0.isRetainable(at: now) }
                return section.provider == .gemini ? result : Self.gradingRetained(result, now: now)
            }
            let expired = MultiUsageSnapshot(sections: sections, codexSnapshot: current.codexSnapshot,
                                              updatedAt: current.updatedAt, hiddenProviders: current.hiddenProviders)
            self.rawSnapshot = expired
            self.snapshot = self.visible(expired)
            self.scheduleExpiry()
            if blockExpired { self.refreshDue() }
        }
    }

    func cloudSyncChanged(enabled: Bool) async {
        if enabled, preferences?.cloudSyncEnabled != true || preferences?.cloudSyncStopping == true { return }
        await cloudSender?.setEnabled(enabled)
        if enabled, preferences?.cloudSyncStopping == false { refresh() }
    }

    /// Re-filter after a visibility toggle; a provider turned on is fetched immediately.
    func providerVisibilityChanged(turnedOn: Bool) {
        snapshot = visible(rawSnapshot ?? .placeholder)
        if rawSnapshot != nil {
            if preferences?.isProviderVisible(.claude) == false {
                claudeChoice = nil
                if let url = claudeChoiceURL { ClaudeAccountChoice.retract(now: Date(), url: url) }
            }
        }
        if turnedOn {
            refresh()
            geminiMonitor?.handleVisibilityChanged()
        }
    }

    func visible(_ snapshot: MultiUsageSnapshot) -> MultiUsageSnapshot {
        guard let preferences else { return snapshot }
        let hidden = Set(ProviderID.allCases.filter { !preferences.isProviderVisible($0) })
        return MultiUsageSnapshot(sections: snapshot.sections.filter { !hidden.contains($0.provider) },
                                  codexSnapshot: snapshot.codexSnapshot, updatedAt: snapshot.updatedAt,
                                  hiddenProviders: hidden)
    }

    func updateClaudeChoice(from snapshot: MultiUsageSnapshot, now: Date) {
        guard let section = snapshot.sections.first(where: { $0.provider == .claude }),
              !section.isStale, !section.accounts.contains(where: \.isStale),
              section.accountIndices.count >= 2, preferences?.isProviderVisible(.claude) ?? true else {
            claudeChoice = nil
            if let url = claudeChoiceURL { ClaudeAccountChoice.retract(now: now, url: url) }
            return
        }
        let map = ClaudeAccountChoice.profileMap(section: section, masks: claudeProfileMasks())
        let accounts = ClaudeAccountChoice.accounts(section: section, map: map, now: now)
        let mapped = accounts.allSatisfy { ClaudeAccountChoice.profileKeys.contains($0.key) }
        let decision = ClaudeAccountPolicy.decide(accounts, previous: lastClaudeDecision, now: now,
                                                  name: { mapped ? "claude-\($0)" : "Claude \($0)" })
        lastClaudeDecision = decision
        claudeChoice = decision
        guard let url = claudeChoiceURL else { return }
        if mapped, preferences?.claudeAutoSwitch ?? false, ClaudeAccountChoice.publish(decision, now: now, url: url) { return }
        ClaudeAccountChoice.retract(now: now, url: url)
    }

    /// Called when the auto-switch setting changes; turning it off retracts the hint immediately.
    func claudeAutoSwitchChanged(enabled: Bool) {
        guard let url = claudeChoiceURL else { return }
        if enabled { refresh() } else { ClaudeAccountChoice.retract(now: Date(), url: url) }
    }

    private func publish(_ snapshot: UsageSnapshot) {
        guard case let .live(_, publisher) = dataSource, let publisher else { return }
        do {
            try publisher.publish(snapshot)
            errorMessage = nil
        } catch {
            errorMessage = "Local snapshot update failed: \(error.localizedDescription)"
        }
    }
}
