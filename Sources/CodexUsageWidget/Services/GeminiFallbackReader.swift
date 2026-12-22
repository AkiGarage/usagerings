import Foundation

protocol GeminiFallbackSession: AnyObject, Sendable {
    var isAvailable: Bool { get }
    var needsSignIn: Bool { get }
    func read() async -> Result<String, GeminiReadError>
    func signIn() async -> Bool
    /// Asks a read or sign-in to end; returns at once, safe on the main actor.
    func stop()
    /// `stop()` and a bounded wait, for app termination only.
    func stopAndWait()
}

extension GeminiFallbackSession {
    func stopAndWait() { stop() }
}

/// Aside first, then the headless profile. Aside is tried on every read; only the fallback rests.
@MainActor
final class GeminiFallbackReader: GeminiUsageReading {
    static let restAfterSignInFailure: TimeInterval = 60 * 60

    var clock: () -> Date = { Date() }
    private let primary: GeminiUsageReading
    private let session: GeminiFallbackSession
    private let defaults: UserDefaults
    private var restingSince: Date?

    init(primary: GeminiUsageReading, session: GeminiFallbackSession, defaults: UserDefaults) {
        self.primary = primary
        self.session = session
        self.defaults = defaults
    }

    var isRunning: Bool { primary.isRunning || session.isAvailable }
    var needsSignIn: Bool { session.needsSignIn }

    func read() async -> Result<String, GeminiReadError> {
        var first = GeminiReadError.notRunning
        if primary.isRunning {
            switch await primary.read() {
            case .success(let text): return .success(text)
            case .failure(let error): first = error
            }
        }
        guard !Task.isCancelled, session.isAvailable else { return .failure(first) }
        let second: GeminiReadError
        switch await readFallback() {
        case .success(let text): return .success(text)
        case .failure(let error): second = error
        }
        if first == .authenticationRequired { return .failure(first) }
        if second == .headlessSignInRequired || second == .accountMismatch { return .failure(second) }
        return .failure(first == .notRunning ? second : first)
    }

    private func readFallback() async -> Result<String, GeminiReadError> {
        if let since = restingSince, (0..<Self.restAfterSignInFailure).contains(clock().timeIntervalSince(since)) {
            return .failure(.headlessSignInRequired)
        }
        restingSince = nil
        switch await session.read() {
        case .success(let text):
            let saved = defaults.dictionary(forKey: GeminiAppUsageMonitor.cacheKey)?["accountID"] as? String
            if let saved, let found = GeminiAppUsageParser.accountID(in: text, defaults: defaults),
               found.rawValue != saved {
                return .failure(.accountMismatch)
            }
            return .success(text)
        case .failure(.authenticationRequired):
            restingSince = clock()
            return .failure(.headlessSignInRequired)
        case .failure(let error):
            return .failure(error)
        }
    }

    func resetFallbackRest() { restingSince = nil }

    func signIn() async -> Bool {
        let closed = await session.signIn()
        if closed { restingSince = nil }
        return closed
    }

    func shutdown() { session.stop() }
    func shutdownForTermination() { session.stopAndWait() }
}
