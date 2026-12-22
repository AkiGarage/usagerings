import CoreFoundation
import CryptoKit
import Foundation
import os

enum DirectUsageParser {
    static func claude(_ data: Data, observedAt: Date) -> ProviderSection? {
        guard let object = json(data),
              let session = claudeWindow(object["five_hour"], title: "5h", observedAt: observedAt),
              let weekly = claudeWindow(object["seven_day"], title: "Weekly", observedAt: observedAt) else { return nil }
        var windows = [session, weekly]
        for case let item as [String: Any] in object["limits"] as? [Any] ?? [] where item["kind"] as? String == "weekly_scoped" {
            let model = (item["scope"] as? [String: Any])?["model"] as? [String: Any]
            guard let name = model?["display_name"] as? String, !name.isEmpty,
                  let used = percent(item["percent_precise"] ?? item["percent"]),
                  let reset = isoReset(item["resets_at"]) else { return nil }
            windows.append(window("\(name) only", used: used, resetsAt: reset.date, observedAt: observedAt))
        }
        return ProviderSection(provider: .claude, windows: windows, stats: [], failureText: nil)
    }

    static func zai(_ data: Data, observedAt: Date) -> ProviderSection? {
        guard let object = json(data), number(object["code"]) == 200, boolean(object["success"]) == true,
              let limits = (object["data"] as? [String: Any])?["limits"] as? [[String: Any]] else { return nil }
        let kinds: [(type: String, unit: Double, count: Double, title: String, required: Bool)] = [
            ("TOKENS_LIMIT", 3, 5, "5h", true),
            ("TOKENS_LIMIT", 6, 1, "Weekly", true),
            ("TIME_LIMIT", 5, 1, "MCP", false),
        ]
        var windows: [UsageLimit] = []
        for kind in kinds {
            let matches = limits.filter {
                $0["type"] as? String == kind.type && number($0["unit"]) == kind.unit && number($0["number"]) == kind.count
            }
            guard let item = matches.first else {
                if kind.required { return nil }
                continue
            }
            let capacity = number(item["usage"]) ?? 0
            let used: Double?
            if kind.type == "TIME_LIMIT", capacity > 0, let current = number(item["currentValue"]) {
                used = (0...capacity).contains(current) ? current / capacity * 100 : nil
            } else {
                used = percent(item["percentage"])
            }
            var resetsAt: Date?
            if let raw = item["nextResetTime"], !(raw is NSNull) {
                guard let milliseconds = number(raw), milliseconds > 86_400_000 else { return nil }
                resetsAt = Date(timeIntervalSince1970: milliseconds / 1000)
            }
            guard matches.count == 1, let used else { return nil }
            windows.append(window(kind.title, used: used, resetsAt: resetsAt, observedAt: observedAt))
        }
        var section = ProviderSection(provider: .zai, windows: windows, stats: [], failureText: nil)
        section.accounts = [ProviderAccount(index: 0, id: .singleton(.zai))]
        return section
    }

    private static func claudeWindow(_ raw: Any?, title: String, observedAt: Date) -> UsageLimit? {
        guard let object = raw as? [String: Any],
              let used = percent(object["utilization_precise"] ?? object["utilization"]),
              let reset = isoReset(object["resets_at"]) else { return nil }
        return window(title, used: used, resetsAt: reset.date, observedAt: observedAt)
    }

    private static func window(_ title: String, used: Double, resetsAt: Date?, observedAt: Date) -> UsageLimit {
        var limit = UsageLimit(
            title: title, leftPercent: 100 - used,
            resetText: resetsAt.map { UsageDurationFormat.resetText(for: $0, now: observedAt) } ?? "Reset pending")
        limit.resetAt = resetsAt
        limit.observedAt = observedAt
        return limit
    }

    private static func isoReset(_ raw: Any?) -> (date: Date?, Void)? {
        guard let raw, !(raw is NSNull) else { return (nil, ()) }
        guard let text = raw as? String, let date = ClaudeResetGrantsClient.timestamp(text) else { return nil }
        return (date, ())
    }

    private static func json(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func percent(_ value: Any?) -> Double? {
        number(value).flatMap { (0...100).contains($0) ? $0 : nil }
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

/// A rate limit is kept apart from "unavailable": falling back at once would hit the same limit again.
enum DirectUsageResult: Sendable {
    case success(ProviderSection)
    /// The other route is the right one.
    case unavailable
    case rateLimited(until: Date)

    var section: ProviderSection? {
        if case .success(let section) = self { section } else { nil }
    }
}

final class DirectUsageClient: Sendable {
    static let timeout: TimeInterval = 10
    static let claudeMinimumInterval: TimeInterval = 120
    static let rateLimitDefaultPause: TimeInterval = 300
    static let rateLimitMaximumPause: TimeInterval = 1800
    /// While Claude is rate limited the CLI, which may use another allowance, is let through this often.
    static let claudeFallbackInterval: TimeInterval = 300
    static let zaiEndpoint = URL(string: "https://api.z.ai/api/monitor/usage/quota/limit")!

    private struct ClaudeEntry {
        var tokenDigest: SHA256.Digest
        var requestedAt: Date
        var section: ProviderSection?
    }

    /// A pause belongs to one credential; only its digest is kept.
    private struct Limit {
        var tokenDigest: SHA256.Digest
        var until: Date
        /// Claude only: the first 429 of this run of limits, or the last fallback since.
        var fallbackAt: Date
    }

    private struct State {
        var claude: [String: ClaudeEntry] = [:]
        var claudeLimits: [String: Limit] = [:]
        var zaiLimit: Limit?
    }

    private let loadClaudeToken: ClaudeResetGrantsClient.LoadToken
    private let loadZaiKey: @Sendable () throws -> String
    private let transport: ClaudeResetGrantsClient.Transport
    private let now: @Sendable () -> Date
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(loadClaudeToken: @escaping ClaudeResetGrantsClient.LoadToken,
         loadZaiKey: @escaping @Sendable () throws -> String,
         transport: @escaping ClaudeResetGrantsClient.Transport,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.loadClaudeToken = loadClaudeToken
        self.loadZaiKey = loadZaiKey
        self.transport = transport
        self.now = now
    }

    static func live() -> DirectUsageClient {
        DirectUsageClient(loadClaudeToken: { try await ClaudeOAuthCredential.live(configDir: $0) },
                          loadZaiKey: ZaiResetTicketClient.configuredAPIKey,
                          transport: ClaudeResetGrantsClient.liveTransport)
    }

    func claude(configDir: String?) async -> ProviderSection? {
        await claudeResult(configDir: configDir).section
    }

    func claudeResult(configDir: String?) async -> DirectUsageResult {
        let key = configDir ?? ""
        guard let token = try? await loadClaudeToken(configDir), Self.isUsable(token) else {
            state.withLock { $0.claude[key] = nil }
            return .unavailable
        }
        let digest = SHA256.hash(data: Data(token.utf8))
        let started = now()
        let answered = state.withLock { s -> DirectUsageResult? in
            if let limit = s.claudeLimits[key], limit.tokenDigest == digest, started < limit.until {
                return Self.claudeLimited(&s, key: key, now: started)
            }
            guard let entry = s.claude[key], entry.tokenDigest == digest,
                  (0..<Self.claudeMinimumInterval).contains(started.timeIntervalSince(entry.requestedAt)) else { return nil }
            guard let section = entry.section else { return .unavailable }
            let passed = section.windows.contains { $0.resetAt.map { $0 <= started } == true }
            return passed ? nil : .success(section)
        }
        if let answered { return answered }

        let request = ClaudeResetGrantsClient.request(token: token, timeout: Self.timeout)
        let response = try? await transport(request)
        let received = now()
        let section = response.flatMap { $0.1 == 200 ? DirectUsageParser.claude($0.0, observedAt: received) : nil }
        return state.withLock { s in
            if let response, response.1 == 429 {
                // Another 429 soon after the last pause continues the run, so the fallback stays due.
                let running = s.claudeLimits[key].flatMap {
                    $0.tokenDigest == digest && received < $0.until + Self.claudeFallbackInterval ? $0 : nil
                }
                s.claude[key] = nil
                s.claudeLimits[key] = Limit(tokenDigest: digest,
                                            until: received.addingTimeInterval(Self.pause(response.2, now: received)),
                                            fallbackAt: running?.fallbackAt ?? received)
                return Self.claudeLimited(&s, key: key, now: received)
            }
            s.claudeLimits[key] = nil
            s.claude[key] = ClaudeEntry(tokenDigest: digest, requestedAt: started, section: section)
            return section.map(DirectUsageResult.success) ?? .unavailable
        }
    }

    private static func claudeLimited(_ s: inout State, key: String, now: Date) -> DirectUsageResult {
        guard var limit = s.claudeLimits[key] else { return .unavailable }
        guard now.timeIntervalSince(limit.fallbackAt) >= claudeFallbackInterval else { return .rateLimited(until: limit.until) }
        limit.fallbackAt = now
        s.claudeLimits[key] = limit
        return .unavailable
    }

    func zai() async -> ProviderSection? {
        await zaiResult().section
    }

    func zaiResult() async -> DirectUsageResult {
        guard let key = (try? loadZaiKey())?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isUsable(key) else { return .unavailable }
        let digest = SHA256.hash(data: Data(key.utf8))
        let started = now()
        let pausedUntil = state.withLock { s in
            s.zaiLimit.flatMap { $0.tokenDigest == digest && started < $0.until ? $0.until : nil }
        }
        if let pausedUntil { return .rateLimited(until: pausedUntil) }
        var request = URLRequest(url: Self.zaiEndpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.timeout
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        guard let response = try? await transport(request) else { return .unavailable }
        let received = now()
        if response.1 == 429 {
            let until = received.addingTimeInterval(Self.pause(response.2, now: received))
            state.withLock { $0.zaiLimit = Limit(tokenDigest: digest, until: until, fallbackAt: received) }
            return .rateLimited(until: until)
        }
        guard response.1 == 200,
              let section = DirectUsageParser.zai(response.0, observedAt: received) else { return .unavailable }
        return .success(section)
    }

    private static func isUsable(_ secret: String) -> Bool {
        !secret.isEmpty && !secret.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func pause(_ retryAfter: String?, now: Date) -> TimeInterval {
        var seconds: TimeInterval?
        if let retryAfter {
            if let value = Double(retryAfter), value.isFinite {
                seconds = value
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                seconds = formatter.date(from: retryAfter)?.timeIntervalSince(now)
            }
        }
        return min(max(seconds ?? rateLimitDefaultPause, 0), rateLimitMaximumPause)
    }
}
