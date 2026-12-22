import Foundation

struct ProviderCircuitBreaker: Equatable, Sendable {
    enum Outcome: Sendable { case success, failure, logout }

    static let failureThreshold = 3
    static let failureDelays: [TimeInterval] = [120, 300, 900, 1800]
    static let logoutDelays: [TimeInterval] = [300, 900, 1800]
    static let recentSuccessDelayCap: TimeInterval = 120

    private struct State: Equatable {
        var failures = 0
        var trips = 0
        var loggedOut = false
        var retryAt: Date?
        var lastSuccess: Date?
    }

    private var states: [ProviderID: State] = [:]

    func retryDate(for provider: ProviderID) -> Date? { states[provider]?.retryAt }

    func allows(_ provider: ProviderID, at now: Date) -> Bool {
        retryDate(for: provider).map { now >= $0 } ?? true
    }

    mutating func record(_ provider: ProviderID, _ outcome: Outcome, at now: Date) {
        guard outcome != .success else {
            states[provider] = State(lastSuccess: now)
            return
        }
        var state = states[provider] ?? State()
        let loggedOut = outcome == .logout
        if loggedOut != state.loggedOut {
            state.loggedOut = loggedOut
            state.trips = 0
            state.retryAt = nil
        }
        // A logout removes the reading, so there is no displayed value left to keep fresh.
        if loggedOut { state.lastSuccess = nil }
        state.failures += 1
        let waiting = state.retryAt.map { now < $0 } ?? false
        if !waiting, loggedOut || state.failures >= Self.failureThreshold {
            let delays = loggedOut ? Self.logoutDelays : Self.failureDelays
            var delay = delays[min(state.trips, delays.count - 1)]
            if let last = state.lastSuccess, now.timeIntervalSince(last) < UsageLimit.staleMaxAge {
                delay = min(delay, Self.recentSuccessDelayCap)
            }
            state.trips += 1
            state.retryAt = now.addingTimeInterval(delay)
        }
        states[provider] = state
    }
}
