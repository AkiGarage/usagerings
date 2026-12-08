import Foundation

protocol ClaudeRateLimitRemote: Sendable {
    func lines() async -> [String]
    /// User-facing reason the most recent remote fetch failed, or nil when it succeeded.
    func failureText() async -> String?
}

extension ClaudeRateLimitRemote {
    func failureText() async -> String? { nil }
}

/// Outcome of one remote log fetch: lines on success, a short reason on failure.
struct ClaudeRemoteFetch: Sendable, Equatable {
    var lines: [String]
    var failure: String?
}

struct ClaudeRateLimitMonitor: Sendable {
    // The plain ~/.claude dir belongs to whichever account ~/.claude.json is
    // signed in to (it was B on the Air), so never assume it is A.
    static var defaultAccounts: [Int: [URL]] {
        accounts(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    static func accounts(home: URL) -> [Int: [URL]] {
        var result: [Int: [URL]] = [0: [home.appendingPathComponent(".claude-a/projects")],
                                    1: [home.appendingPathComponent(".claude-b/projects")]]
        if let slot = defaultDirSlot(home: home) {
            result[slot, default: []].append(home.appendingPathComponent(".claude/projects"))
        }
        return result
    }

    static func accounts(home: URL, cliAccounts: [ClaudeCLIAccount]) -> (accounts: [Int: [URL]], remoteSlot: Int?) {
        func email(at url: URL) -> String? {
            guard let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let account = json["oauthAccount"] as? [String: Any],
                  let value = account["emailAddress"] as? String, !value.isEmpty else { return nil }
            return value.lowercased()
        }
        let mainEmail = email(at: home.appendingPathComponent(".claude.json"))
            ?? email(at: home.appendingPathComponent(".claude/.claude.json"))
        let bPath = home.appendingPathComponent(".claude-b").standardizedFileURL.path
        var result: [Int: [URL]] = [:]
        var remoteSlot: Int? = nil
        for (index, account) in cliAccounts.enumerated() {
            let base: URL
            if let dir = account.configDir {
                base = URL(fileURLWithPath: dir, isDirectory: true)
            } else {
                base = home.appendingPathComponent(".claude", isDirectory: true)
            }
            var roots = [base.appendingPathComponent("projects", isDirectory: true)]
            if account.configDir != nil,
               let mainEmail,
               email(at: base.appendingPathComponent(".claude.json")) == mainEmail {
                roots.append(home.appendingPathComponent(".claude/projects", isDirectory: true))
            }
            result[index] = roots
            if base.standardizedFileURL.path == bPath {
                remoteSlot = index
            }
        }
        return (result, remoteSlot)
    }

    /// Slot (0 = A, 1 = B) owning ~/.claude, by matching signed-in emails; nil when unknown.
    static func defaultDirSlot(home: URL) -> Int? {
        func email(_ path: String) -> String? {
            guard let data = try? Data(contentsOf: home.appendingPathComponent(path)),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let account = json["oauthAccount"] as? [String: Any],
                  let value = account["emailAddress"] as? String, !value.isEmpty else { return nil }
            return value.lowercased()
        }
        guard let main = email(".claude.json") ?? email(".claude/.claude.json") else { return nil }
        if main == email(".claude-a/.claude.json") { return 0 }
        if main == email(".claude-b/.claude.json") { return 1 }
        return nil
    }
    let accounts: [Int: [URL]]
    let remote: (any ClaudeRateLimitRemote)?
    let remoteSlot: Int?
    let useDynamicCLIAccounts: Bool
    private let files: ClaudeRateLimitFiles

    init(accounts: [Int: [URL]] = Self.defaultAccounts,
         remote: (any ClaudeRateLimitRemote)? = nil,
         remoteSlot: Int? = 1,
         useDynamicCLIAccounts: Bool = false,
         fileManager: FileManager = .default) {
        self.accounts = accounts
        self.remote = remote
        self.remoteSlot = remoteSlot
        self.useDynamicCLIAccounts = useDynamicCLIAccounts
        self.files = ClaudeRateLimitFiles(fileManager: fileManager)
    }

    static func live() -> Self {
        Self(remote: ClaudeRateLimitSSH.shared, useDynamicCLIAccounts: true)
    }

    func remoteFailureText() async -> String? {
        await remote?.failureText()
    }

    func blocks(now: Date, cliAccounts: [ClaudeCLIAccount]? = nil,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) async -> [Int: ClaudeBlock] {
        let resolvedAccounts: [Int: [URL]]
        let resolvedRemoteSlot: Int?
        if useDynamicCLIAccounts, let cliAccounts, !cliAccounts.isEmpty {
            let mapped = Self.accounts(home: home, cliAccounts: cliAccounts)
            resolvedAccounts = mapped.accounts
            resolvedRemoteSlot = mapped.remoteSlot
        } else {
            resolvedAccounts = accounts
            resolvedRemoteSlot = remoteSlot
        }
        let remoteLines = (remote != nil && resolvedRemoteSlot != nil) ? (await remote?.lines() ?? []) : []
        var result: [Int: ClaudeBlock] = [:]
        var slots = Set(resolvedAccounts.keys)
        if remote != nil, let resolvedRemoteSlot {
            slots.insert(resolvedRemoteSlot)
        }
        for account in slots {
            var latest: (timestamp: Date, block: ClaudeBlock)?
            var normalTimestamp: Date?
            func consume(_ line: String) {
                guard line.contains("isApiErrorMessage") || line.contains("assistant") else { return }
                switch ClaudeRateLimitParser.classify(line: line) {
                case let .rateLimit(text, timestamp):
                    guard let block = ClaudeRateLimitParser.parse(text: text, eventTimestamp: timestamp),
                          latest == nil || timestamp > latest!.timestamp else { return }
                    latest = (timestamp, block)
                case let .normalAssistant(timestamp):
                    normalTimestamp = max(normalTimestamp ?? .distantPast, timestamp)
                case .other: break
                }
            }
            for line in await files.lines(roots: resolvedAccounts[account] ?? [], now: now) { consume(line) }
            if let resolvedRemoteSlot, account == resolvedRemoteSlot { remoteLines.forEach(consume) }
            if let latest, latest.block.isActive(at: now),
               normalTimestamp == nil || normalTimestamp! <= latest.timestamp {
                result[account] = latest.block
            }
        }
        return result
    }
}

/// Owns Foundation's non-Sendable FileManager and serializes its bounded reads.
private actor ClaudeRateLimitFiles {
    private let fileManager: FileManager

    init(fileManager: FileManager) { self.fileManager = fileManager }

    func lines(roots: [URL], now: Date) -> [String] {
        newestFiles(roots: roots, now: now).flatMap(Self.tailLines)
    }

    private func newestFiles(roots: [URL], now: Date) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        var files: [(url: URL, modified: Date)] = []
        for root in roots {
            guard let entries = fileManager.enumerator(at: root, includingPropertiesForKeys: keys,
                                                       options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in entries where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      let modified = values.contentModificationDate,
                      modified >= now.addingTimeInterval(-8 * 86400) else { continue }
                files.append((url, modified))
            }
        }
        return files.sorted {
            $0.modified == $1.modified ? $0.url.path < $1.url.path : $0.modified > $1.modified
        }.prefix(5).map(\.url)
    }

    private static func tailLines(_ url: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            let offset = end > 262144 ? end - 262144 : 0
            try handle.seek(toOffset: offset)
            var data = try handle.read(upToCount: 262144) ?? Data()
            if offset > 0 {
                guard let newline = data.firstIndex(of: 10) else { return [] }
                data = Data(data.suffix(from: data.index(after: newline)))
            }
            return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        } catch { return [] }
    }
}

actor ClaudeRateLimitSSH: ClaudeRateLimitRemote {
    static let shared = ClaudeRateLimitSSH()
    private let settings: @Sendable () -> ClaudeSSHSettings?
    private let fetch: @Sendable (ClaudeSSHSettings) async -> ClaudeRemoteFetch
    private var cachedLines: [String] = []
    private var lastFailure: String?
    private var cachedSettings: ClaudeSSHSettings?
    private var lastAttempt: Date?
    private var pending: (id: UUID, settings: ClaudeSSHSettings, task: Task<ClaudeRemoteFetch, Never>)?

    init(settings: @escaping @Sendable () -> ClaudeSSHSettings? = {
        guard NSClassFromString("XCTestCase") == nil else { return nil }
        return ClaudeSSHSettings.load()
    }, fetchResult: @escaping @Sendable (ClaudeSSHSettings) async -> ClaudeRemoteFetch = {
        await ClaudeRateLimitSSH.fetchLines($0)
    }) {
        self.settings = settings
        self.fetch = fetchResult
    }

    init(settings: @escaping @Sendable () -> ClaudeSSHSettings?,
         fetch: @escaping @Sendable (ClaudeSSHSettings) async -> [String]) {
        self.init(settings: settings, fetchResult: { ClaudeRemoteFetch(lines: await fetch($0), failure: nil) })
    }

    func failureText() async -> String? { lastFailure }

    private static func fetchLines(_ settings: ClaudeSSHSettings) async -> ClaudeRemoteFetch {
        let runner = SubprocessRunner(executableURL: URL(fileURLWithPath: "/usr/bin/ssh"), timeout: 10)
        let result: CodexUsageService.CommandResult
        do {
            result = try await runner.run(settings.arguments)
        } catch {
            return ClaudeRemoteFetch(lines: [], failure: "SSH could not start")
        }
        if result.timedOut { return ClaudeRemoteFetch(lines: [], failure: "SSH timed out") }
        guard result.terminationStatus == 0 else {
            return ClaudeRemoteFetch(lines: [], failure: Self.describeFailure(status: result.terminationStatus,
                                                                              stderr: result.stderr))
        }
        return ClaudeRemoteFetch(
            lines: String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init),
            failure: nil
        )
    }

    /// Short, host-free reason so the panel never echoes hostnames or paths from stderr.
    static func describeFailure(status: Int32, stderr: Data) -> String {
        let text = String(decoding: stderr.prefix(4096), as: UTF8.self).lowercased()
        if text.contains("permission denied") { return "SSH authentication failed" }
        if text.contains("could not resolve") { return "SSH host not found" }
        if text.contains("connection refused") || text.contains("timed out") || text.contains("no route") {
            return "SSH host unreachable"
        }
        if text.contains("host key verification failed") { return "SSH host key verification failed" }
        return "SSH failed (exit \(status))"
    }

    // Fixed, read-only command. Only B's project transcripts are eligible. The
    // final filter emits quota text or a normal timestamp/model, never reply text.
    static let command = #"""
    bash -c 'find "$HOME/.claude-b/projects" -type f -name "*.jsonl" -mmin -11520 -printf "%T@ %p\0" 2>/dev/null | sort -z -nr | head -z -n 5 | while IFS= read -r -d "" entry; do
    file="${entry#* }"
    tail -c 262144 -- "$file" | grep -E "\"isApiErrorMessage\"[[:space:]]*:[[:space:]]*true" | tail -3
    tail -c 262144 -- "$file" | grep -E "\"type\"[[:space:]]*:[[:space:]]*\"assistant\"" | python3 -c "import sys,json
    rows=[]
    for line in sys.stdin:
     try:
      d=json.loads(line); m=d.get(\"message\",{})
      if d.get(\"type\")==\"assistant\" and not d.get(\"isApiErrorMessage\",False) and not d.get(\"error\") and m.get(\"model\") not in (None,\"\",\"<synthetic>\"):
       rows.append({\"type\":\"assistant\",\"timestamp\":d.get(\"timestamp\",\"\"),\"message\":{\"model\":m[\"model\"]}})
     except (ValueError,TypeError,AttributeError): pass
    if rows: print(json.dumps(max(rows,key=lambda d:d[\"timestamp\"])))"
    done' | python3 -c 'import sys,json
    for line in sys.stdin:
     try:
      d=json.loads(line); m=d.get("message",{})
      if d.get("type")!="assistant": continue
      out={"type":"assistant","timestamp":d.get("timestamp","")}
      if d.get("isApiErrorMessage") is True and d.get("error")=="rate_limit":
       text=m.get("content",[{}])[0].get("text","")
       if not text.startswith(("You\u0027ve hit your session limit", "You\u0027ve hit your weekly limit", "You’ve hit your session limit", "You’ve hit your weekly limit")): continue
       out.update({"isApiErrorMessage":True,"error":"rate_limit","message":{"content":[{"text":text}]}})
      elif not d.get("isApiErrorMessage",False) and not d.get("error") and m.get("model") not in (None,"","<synthetic>"):
       out["message"]={"model":m["model"]}
      else: continue
      print(json.dumps(out))
     except (ValueError,TypeError,AttributeError,IndexError): pass'
    """#

    func lines() async -> [String] {
        guard let current = settings() else {
            pending?.task.cancel()
            pending = nil
            cachedLines = []
            cachedSettings = nil
            lastAttempt = nil
            lastFailure = nil
            return []
        }
        if let pending, pending.settings == current {
            let lines = await pending.task.value.lines
            return settings() == current ? lines : []
        }
        if cachedSettings != current {
            pending?.task.cancel()
            pending = nil
            cachedLines = []
            lastAttempt = nil
            lastFailure = nil
            cachedSettings = current
        }
        let now = Date()
        if let lastAttempt, now.timeIntervalSince(lastAttempt) < 300 { return cachedLines }
        lastAttempt = now
        let id = UUID()
        let task = Task { await fetch(current) }
        pending = (id, current, task)
        let outcome = await task.value
        guard pending?.id == id else { return [] }
        pending = nil
        guard settings() == current else {
            cachedLines = []
            cachedSettings = nil
            lastAttempt = nil
            lastFailure = nil
            return []
        }
        cachedLines = outcome.lines
        lastFailure = outcome.failure
        return cachedLines
    }
}
