import XCTest
@testable import CodexUsageWidget

final class ProviderCircuitBreakerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func delayAfterFailures(_ count: Int, _ outcome: ProviderCircuitBreaker.Outcome = .failure,
                                    breaker: inout ProviderCircuitBreaker, from start: Date) -> [TimeInterval?] {
        var now = start
        return (0..<count).map { _ in
            breaker.record(.kimi, outcome, at: now)
            guard let retry = breaker.retryDate(for: .kimi) else { return nil }
            let delay = retry.timeIntervalSince(now)
            now = retry
            return delay
        }
    }

    func testThirdConsecutiveFailureIsolatesWithGrowingDelays() {
        var breaker = ProviderCircuitBreaker()
        XCTAssertEqual(delayAfterFailures(7, breaker: &breaker, from: t0), [nil, nil, 120, 300, 900, 1800, 1800])
    }

    func testLogoutIsolatesAtOnce() {
        var breaker = ProviderCircuitBreaker()
        XCTAssertEqual(delayAfterFailures(4, .logout, breaker: &breaker, from: t0), [300, 900, 1800, 1800])
    }

    func testAllowsOnlyFromTheRetryDateAndSuccessResets() {
        var breaker = ProviderCircuitBreaker()
        for _ in 0..<3 { breaker.record(.kimi, .failure, at: t0) }
        XCTAssertFalse(breaker.allows(.kimi, at: t0.addingTimeInterval(119)))
        XCTAssertTrue(breaker.allows(.kimi, at: t0.addingTimeInterval(120)))
        XCTAssertTrue(breaker.allows(.zai, at: t0), "Another provider is not affected")
        breaker.record(.kimi, .success, at: t0.addingTimeInterval(120))
        XCTAssertTrue(breaker.allows(.kimi, at: t0.addingTimeInterval(121)))
        breaker.record(.kimi, .failure, at: t0.addingTimeInterval(121))
        XCTAssertNil(breaker.retryDate(for: .kimi))
    }

    func testRecentSuccessCapsTheDelayAtTwoMinutesForFiveHours() {
        var breaker = ProviderCircuitBreaker()
        breaker.record(.kimi, .success, at: t0)
        XCTAssertEqual(delayAfterFailures(6, breaker: &breaker, from: t0.addingTimeInterval(60)),
                       [nil, nil, 120, 120, 120, 120])
        breaker.record(.kimi, .failure, at: t0.addingTimeInterval(UsageLimit.staleMaxAge))
        XCTAssertEqual(breaker.retryDate(for: .kimi), t0.addingTimeInterval(UsageLimit.staleMaxAge + 1800))
    }

    func testLogoutAfterSuccessIsNotCapped() {
        var breaker = ProviderCircuitBreaker()
        breaker.record(.kimi, .success, at: t0)
        breaker.record(.kimi, .logout, at: t0.addingTimeInterval(60))
        XCTAssertEqual(breaker.retryDate(for: .kimi), t0.addingTimeInterval(360))
    }

    func testForcedAttemptWhileIsolatedDoesNotPushTheRetryBack() {
        var breaker = ProviderCircuitBreaker()
        for _ in 0..<3 { breaker.record(.kimi, .failure, at: t0) }
        breaker.record(.kimi, .failure, at: t0.addingTimeInterval(30))
        XCTAssertEqual(breaker.retryDate(for: .kimi), t0.addingTimeInterval(120))
    }

    func testRecoveryDetectorIgnoresTheFirstPathAndFiresOnRestoreOrRouteChange() {
        var detector = NetworkRecoveryDetector()
        func observe(_ satisfied: Bool, _ route: String) -> Bool {
            detector.observe(NetworkPathState(satisfied: satisfied, route: route))
        }
        XCTAssertFalse(observe(true, "en0"))
        XCTAssertFalse(observe(true, "en0"))
        XCTAssertFalse(observe(false, ""))
        XCTAssertTrue(observe(true, "en0"))
        XCTAssertTrue(observe(true, "en1"))
        XCTAssertFalse(observe(false, "en1"))
    }
}
