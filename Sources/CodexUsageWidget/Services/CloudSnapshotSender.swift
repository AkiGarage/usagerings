import CloudKit
import Foundation
import Security

// These types mirror the iPhone RingsCore schema, without depending on another worktree.
struct CloudReading: Codable, Equatable {
    let provider: String
    let accountID: UUID
    let window: String
    let remainingPercent: Double?
    let resetAt: Date?
    let availability: String
}

struct CloudSnapshot: Codable {
    let schemaVersion: Int
    let sourceDeviceID: UUID
    let revision: Int64
    let observedAt: Date
    let publishedAt: Date
    let readings: [CloudReading]

    init(sourceDeviceID: UUID, revision: Int64, observedAt: Date, publishedAt: Date, readings: [CloudReading]) {
        schemaVersion = 1
        self.sourceDeviceID = sourceDeviceID
        self.revision = revision
        self.observedAt = observedAt
        self.publishedAt = publishedAt
        self.readings = readings
    }
}

struct CloudSenderState: Codable {
    var sourceDeviceID = UUID()
    var revision: Int64 = 0
    var accountIDs: [String: UUID] = [:]
    var lastReadings: [CloudReading]?
    var lastObservedAt: Date?
    var lastAttempt: Date?
    var retryAfter: Date?
    var quotaBlocked: Bool?
    var failureCount: Int?
}

protocol CloudSnapshotTransport {
    func accountAvailable() async throws -> Bool
    func save(_ snapshot: CloudSnapshot) async throws
}

protocol CloudSnapshotDatabase {
    func record(for id: CKRecord.ID) async throws -> CKRecord
    func saveIfUnchanged(_ record: CKRecord) async throws
}

struct CloudKitDatabase: CloudSnapshotDatabase {
    let database: CKDatabase
    func record(for id: CKRecord.ID) async throws -> CKRecord { try await database.record(for: id) }
    func saveIfUnchanged(_ record: CKRecord) async throws {
        let result = try await database.modifyRecords(saving: [record], deleting: [],
                                                       savePolicy: .ifServerRecordUnchanged, atomically: false)
        guard let saved = result.saveResults[record.recordID] else { throw CloudSenderError.conflict }
        _ = try saved.get()
    }
}

struct CloudKitSnapshotTransport: CloudSnapshotTransport {
    static let containerID = "iCloud.com.sirailway.usagerings"
    static let recordType = "UsageSnapshot"
    private var container: CKContainer { CKContainer(identifier: Self.containerID) }
    var database: CloudSnapshotDatabase? = nil

    static func hasCloudKitEntitlements() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
              containers.contains(Self.containerID),
              let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) as? [String],
              services.contains("CloudKit") else { return false }
        return true
    }

    func accountAvailable() async throws -> Bool {
        guard Self.hasCloudKitEntitlements() else { return false }
        return try await container.accountStatus() == .available
    }

    static func record(_ snapshot: CloudSnapshot, existing: CKRecord? = nil) throws -> CKRecord {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let normalized = try decoder.decode(CloudSnapshot.self, from: data)
        let id = CKRecord.ID(recordName: "snapshot-\(snapshot.sourceDeviceID.uuidString.lowercased())")
        let record = existing ?? CKRecord(recordType: recordType, recordID: id)
        record["sourceDeviceID"] = normalized.sourceDeviceID.uuidString.lowercased()
        record["schemaVersion"] = NSNumber(value: normalized.schemaVersion)
        record["revision"] = NSNumber(value: normalized.revision)
        record["observedAt"] = normalized.observedAt
        record["publishedAt"] = normalized.publishedAt
        record["payload"] = data
        return record
    }

    func save(_ snapshot: CloudSnapshot) async throws {
        let database = database ?? CloudKitDatabase(database: container.privateCloudDatabase)
        let id = CKRecord.ID(recordName: "snapshot-\(snapshot.sourceDeviceID.uuidString.lowercased())")
        let existing: CKRecord?
        do {
            let record = try await database.record(for: id)
            guard record.recordType == Self.recordType,
                  record["sourceDeviceID"] as? String == snapshot.sourceDeviceID.uuidString.lowercased(),
                  let revision = (record["revision"] as? NSNumber)?.int64Value,
                  revision >= 0 else { throw CloudSenderError.conflict }
            guard revision < snapshot.revision else { return }
            existing = record
        } catch let error as CKError where error.code == .unknownItem {
            existing = nil
        }
        let record = try Self.record(snapshot, existing: existing)
        try await database.saveIfUnchanged(record)
    }
}

enum CloudSenderError: Error { case conflict }

// RingsCore RetryPolicy, with jitter and persisted sender state.
struct RetryPolicy {
    var failures: Int
    var quotaBlocked: Bool
    var nextAttempt: Date?

    mutating func failed(quotaExceeded: Bool, retryAfter: TimeInterval?, now: Date, jitter: Double = Double.random(in: 0...1)) {
        if quotaExceeded { quotaBlocked = true; return }
        failures = min(max(failures, 0) + 1, 6)
        let serverDelay = retryAfter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
        let delay = min(30 * pow(2, Double(failures - 1)), 900) + min(max(jitter, 0), 1) * 10
        nextAttempt = now.addingTimeInterval(max(delay, serverDelay))
    }
}

@MainActor
final class CloudSnapshotSender {
    static let stateKey = "cloudSnapshotSenderStateV1"
    static let interval: TimeInterval = 60
    private let defaults: UserDefaults
    private let transport: CloudSnapshotTransport
    private var state: CloudSenderState
    private var enabled: Bool
    private var pending: Task<Void, Never>?
    private var nextAttempt: Date = .distantPast

    init(defaults: UserDefaults, transport: CloudSnapshotTransport = CloudKitSnapshotTransport(), enabled: Bool) {
        self.defaults = defaults
        self.transport = transport
        self.enabled = enabled
        if let data = defaults.data(forKey: Self.stateKey),
           let saved = try? JSONDecoder().decode(CloudSenderState.self, from: data), saved.revision >= 0 {
            state = saved
        } else {
            // Missing/corrupt revision must never reuse the previous source identity.
            state = CloudSenderState()
        }
        if let lastAttempt = state.lastAttempt { nextAttempt = lastAttempt.addingTimeInterval(Self.interval) }
        if let retryAfter = state.retryAfter { nextAttempt = max(nextAttempt, retryAfter) }
    }

    func setEnabled(_ value: Bool) async {
        enabled = value
        if value {
            state.quotaBlocked = false
            _ = persist()
        } else {
            await pending?.value
        }
    }

    func waitForPending() async { await pending?.value }

    func offer(_ snapshot: MultiUsageSnapshot, now: Date = Date()) {
        guard enabled, state.quotaBlocked != true, pending == nil, now >= nextAttempt else { return }
        let (readings, observedAt) = state.makeReadings(snapshot, now: now)
        let refreshAge = state.lastObservedAt.map { observedAt < $0 || (now.timeIntervalSince($0) >= 600 && observedAt > $0) } ?? false
        guard !readings.isEmpty, readings.count <= 64, (readings != state.lastReadings || refreshAge), state.revision < Int64.max,
              snapshot.updatedAt.timeIntervalSince1970 >= 0, snapshot.updatedAt <= now else { return }
        state.revision += 1
        state.lastAttempt = now
        guard persist() else { return }
        let cloud = CloudSnapshot(sourceDeviceID: state.sourceDeviceID, revision: state.revision,
                                  observedAt: observedAt, publishedAt: now, readings: readings)
        nextAttempt = now.addingTimeInterval(Self.interval)
        pending = Task { [weak self] in
            guard let self else { return }
            defer { self.pending = nil }
            do {
                guard try await self.transport.accountAvailable(), self.enabled else { return }
                try await self.transport.save(cloud)
                self.state.lastReadings = readings
                self.state.lastObservedAt = observedAt
                self.state.failureCount = nil
                self.state.retryAfter = nil
                _ = self.persist()
            } catch let error as CKError {
                self.recordFailure(quotaExceeded: error.code == .quotaExceeded, retryAfter: error.retryAfterSeconds)
            } catch { self.recordFailure(retryAfter: nil) }
        }
    }

    private func recordFailure(quotaExceeded: Bool = false, retryAfter: TimeInterval?) {
        var policy = RetryPolicy(failures: state.failureCount ?? 0, quotaBlocked: state.quotaBlocked ?? false,
                                 nextAttempt: state.retryAfter)
        policy.failed(quotaExceeded: quotaExceeded, retryAfter: retryAfter, now: Date())
        state.failureCount = policy.failures
        state.quotaBlocked = policy.quotaBlocked
        if let attempt = policy.nextAttempt { nextAttempt = max(nextAttempt, attempt) }
        state.retryAfter = policy.nextAttempt.map { max(nextAttempt, $0) }
        _ = persist()
    }

    private func persist() -> Bool {
        guard let data = try? JSONEncoder().encode(state) else { return false }
        defaults.set(data, forKey: Self.stateKey)
        return true
    }
}

extension CloudSenderState {
    // Genuine Gemini readings sync alongside Codex, Claude and Grok; Antigravity is never a Gemini alias.
    static let syncedProviders: Set<ProviderID> = [.codex, .claude, .grok, .gemini]

    static func readingKey(provider: ProviderID, stableID: AccountID?) -> String {
        stableID.map { "\(provider.rawValue)/\($0.rawValue)" } ?? provider.rawValue
    }

    mutating func readingID(for key: String) -> UUID {
        let id = accountIDs[key] ?? UUID()
        accountIDs[key] = id
        return id
    }

    mutating func makeReadings(_ snapshot: MultiUsageSnapshot, now: Date,
                               includeCachedGemini: Bool = false,
                               onReading: (CloudReading, Date, ProviderAccount?, UsageLimit) -> Void = { _, _, _, _ in }) -> ([CloudReading], Date) {
        var result: [CloudReading] = []
        var oldest: Date?
        var fallbackOldest: Date?
        for section in snapshot.sections where Self.syncedProviders.contains(section.provider) {
            // Only the CSV consumer can retain cached values with per-window timestamps.
            let cachedGemini = includeCachedGemini && section.provider == .gemini
            let geminiAgedOut = !cachedGemini && section.provider == .gemini &&
                !section.windows.isEmpty &&
                section.windows.allSatisfy { limit in
                    guard limit.geminiObservation == .current, let observed = limit.observedAt else { return true }
                    return now.timeIntervalSince(observed) >= GeminiReadPolicy.staleAfter
                }
            if !cachedGemini, section.failureText != nil || section.isStale || geminiAgedOut,
               let previous = lastReadings,
               let observed = lastObservedAt, observed <= now {
                let failed = previous.filter { $0.provider == section.provider.rawValue }
                if !failed.isEmpty {
                    fallbackOldest = fallbackOldest.map { min($0, observed) } ?? observed
                    result += failed.map { CloudReading(provider: $0.provider, accountID: $0.accountID,
                        window: $0.window, remainingPercent: nil, resetAt: nil, availability: "unavailable") }
                    continue
                }
            }
            if !cachedGemini, section.isStale || geminiAgedOut { continue }
            let accounts = section.displayAccounts
            let multi = accounts.count > 1
            var seen = Set<String>()
            for limit in section.windows {
                let account = accounts.first { $0.index == (limit.accountIndex ?? 0) }
                let stableID = account?.id.flatMap { $0.stableForCloud ? $0 : nil }
                // Ambiguous multi-account readings are represented by one anonymous unavailable reading.
                let unavailable = multi && stableID == nil
                let key = Self.readingKey(provider: section.provider, stableID: stableID)
                let title = (limit.title.components(separatedBy: " · ").last ?? limit.title).lowercased()
                let window: String
                switch title {
                case "5h", "session": window = "session"
                case "daily": window = "daily"
                case "weekly", "grok weekly": window = "weekly"
                case "monthly", "grok monthly": window = "monthly"
                default: continue
                }
                let readingKey = "\(key)/\(window)"
                guard !seen.contains(readingKey), limit.leftPercent.isFinite,
                      (0...100).contains(limit.leftPercent) else { continue }
                guard let observed = limit.observedAt else { continue }
                guard observed.timeIntervalSince1970.isFinite, observed.timeIntervalSince1970 >= 0,
                      observed <= now else { continue }
                if !cachedGemini, section.provider == .gemini,
                   limit.geminiObservation != .current || now.timeIntervalSince(observed) >= GeminiReadPolicy.staleAfter { continue }
                oldest = oldest.map { min($0, observed) } ?? observed
                seen.insert(readingKey)
                let id = readingID(for: key)
                let reset = limit.resetAt.flatMap { date in
                    date.timeIntervalSince1970.isFinite && date.timeIntervalSince1970 >= 0 &&
                        date <= Date(timeIntervalSince1970: floor(now.timeIntervalSince1970)).addingTimeInterval(90 * 24 * 60 * 60) ? date : nil
                }
                let reading = CloudReading(provider: section.provider.rawValue, accountID: id, window: window,
                                           remainingPercent: unavailable ? nil : limit.leftPercent,
                                           resetAt: unavailable ? nil : reset, availability: unavailable ? "unavailable" : "available")
                result.append(reading)
                onReading(reading, observed, account, limit)
            }
        }
        return (result.sorted { "\($0.provider)/\($0.accountID)/\($0.window)" < "\($1.provider)/\($1.accountID)/\($1.window)" }, oldest ?? fallbackOldest ?? snapshot.updatedAt)
    }
}
