import Foundation

struct AntigravityRefreshPolicy {
    enum Trigger {
        case periodic
        case manual
        case reset
    }

    static let minimumInterval: TimeInterval = 10 * 60
    static let hardFloor: TimeInterval = 60
    static let maximumInterval: TimeInterval = 60 * 60

    private(set) var lastAttempt: Date?
    private var awaitingResult = false
    private(set) var consecutiveFailures = 0

    var interval: TimeInterval {
        min(Self.maximumInterval, Self.minimumInterval * pow(2, Double(min(max(consecutiveFailures - 1, 0), 3))))
    }

    func nextFetchDate(trigger: Trigger) -> Date? {
        // stop() discards an in-flight result. On restart only the request floor applies.
        lastAttempt?.addingTimeInterval(trigger == .periodic && !awaitingResult ? interval : Self.hardFloor)
    }

    func shouldFetch(now: Date, trigger: Trigger) -> Bool {
        nextFetchDate(trigger: trigger).map { now >= $0 } ?? true
    }

    mutating func recordAttempt(at now: Date) {
        lastAttempt = now
        awaitingResult = true
    }

    /// The shown value was dropped (e.g. hidden, then shown again): the next periodic
    /// fetch waits only for the request floor instead of the full interval.
    mutating func valueWasDropped() {
        awaitingResult = true
    }

    mutating func recordResult(success: Bool) {
        awaitingResult = false
        if success {
            consecutiveFailures = 0
        } else {
            consecutiveFailures = min(consecutiveFailures + 1, 4)
        }
    }
}
