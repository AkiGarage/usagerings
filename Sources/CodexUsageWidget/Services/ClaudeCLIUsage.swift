import Foundation
import Security
import os

/// One Claude login, identified only by its config directory (never its contents).
struct ClaudeCLIAccount: Codable, Equatable, Sendable {
    var label: String
    /// Absolute path, or nil for the CLI default (~/.claude, no CLAUDE_CONFIG_DIR).
    var configDir: String?

    var displayDir: String {
        guard let configDir else { return "~/.claude" }
        let home = NSHomeDirectory()
        return configDir.hasPrefix(home + "/") ? "~" + configDir.dropFirst(home.count) : configDir
    }

    /// Stable per directory so labels and hide settings survive refreshes and restarts.
    func accountID(salt: Data = AccountIdentitySalt.load()) -> AccountID {
        let dir = configDir.map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? "default"
        return AccountID(provider: .claude, source: "claude-config-dir", value: dir, salt: salt)
    }
}

/// "Claude accounts" setting. Empty storage = auto-detect: ~/.claude-a / ~/.claude-b
/// directories when they exist (existence only), otherwise ~/.claude alone.
enum ClaudeCLIAccountSettings {
    static let key = "claudeCLIAccounts"

    static func load(defaults: UserDefaults = .standard, home: String = NSHomeDirectory(),
                     isDirectory: (String) -> Bool = Self.directoryExists,
                     disabledAccounts: Set<String>? = nil) -> [ClaudeCLIAccount] {
        if let data = defaults.data(forKey: key),
           let stored = try? JSONDecoder().decode([ClaudeCLIAccount].self, from: data), !stored.isEmpty {
            return stored
        }
        return detected(home: home, isDirectory: isDirectory, disabledAccounts: disabledAccounts)
    }

    /// Reads optional `A_DISABLED=1` / `B_DISABLED=1` flags from `~/.local/share/claude-shim/accounts.conf`.
    /// Read-only; missing or unreadable files return an empty set so multi-account detection still works.
    static func disabledShimAccounts(home: String) -> Set<String> {
        let path = home + "/.local/share/claude-shim/accounts.conf"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        var disabled: Set<String> = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if line == "A_DISABLED=1" { disabled.insert("A") }
            if line == "B_DISABLED=1" { disabled.insert("B") }
        }
        return disabled
    }

    static func detected(home: String, isDirectory: (String) -> Bool,
                         disabledAccounts: Set<String>? = nil) -> [ClaudeCLIAccount] {
        let disabled = disabledAccounts ?? disabledShimAccounts(home: home)
        let found = [("A", "/.claude-a"), ("B", "/.claude-b")]
            .filter { !disabled.contains($0.0) && isDirectory(home + $0.1) }
            .map { ClaudeCLIAccount(label: $0.0, configDir: home + $0.1) }
        return found.isEmpty ? [ClaudeCLIAccount(label: "Claude", configDir: nil)] : found
    }

    static func save(_ accounts: [ClaudeCLIAccount], defaults: UserDefaults = .standard) {
        if accounts.isEmpty { defaults.removeObject(forKey: key); return }
        defaults.set(try? JSONEncoder().encode(accounts), forKey: key)
    }

    static func directoryExists(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// One "label = path" per line; blank path or "~/.claude" means the default login.
    static func parse(_ text: String, home: String = NSHomeDirectory()) -> [ClaudeCLIAccount] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let label = parts.first, !label.isEmpty else { return nil }  // reject lines without "="
            var path = parts[1]
            if path.hasPrefix("~") { path = home + path.dropFirst() }
            let isDefault = path.isEmpty || path == home + "/.claude"
            return ClaudeCLIAccount(label: label, configDir: isDefault ? nil : path)
        }
    }

    static func format(_ accounts: [ClaudeCLIAccount]) -> String {
        accounts.map { "\($0.label) = \($0.displayDir)" }.joined(separator: "\n")
    }
}

/// Claude usage per configured config dir (CLAUDE_CONFIG_DIR): the usage API first, then
/// `CodexBarCLI usage --provider claude --source cli`. Those runs take 10-30 s, so callers never wait: cached values are
/// returned at once and due accounts are refreshed one after another in the background.
final class ClaudeCLIUsage: Sendable {
    static let arguments = ["usage", "--provider", "claude", "--source", "cli", "--format", "json"]
    static let sourceTitle = "取得元"
    static let cliSource = "CodexBar CLI"
    static let cachedSource = "CodexBar CLI（前回値）"
    static let directSource = "Anthropic API"
    static let cachedDirectSource = "Anthropic API（前回値）"

    typealias Runner = @Sendable (_ arguments: [String], _ environment: [String: String]?) async throws
        -> CodexUsageService.CommandResult
    enum LoginStatus: Sendable {
        /// `unavailable` is a timed-out or unlaunchable status check: temporary, so caches stay.
        case loggedIn, loggedOut, unverified, unavailable
    }
    struct LoginCheck: Sendable {
        let status: LoginStatus
        var executable: String? = nil
    }
    typealias LoginProbe = @Sendable (_ configDir: String?) async -> LoginCheck
    /// Direct usage API reading; unavailable falls back to CodexBar, rate limited does not. Never decides logout.
    typealias Direct = @Sendable (_ configDir: String?) async -> DirectUsageResult
    /// Reset grants cached by Claude Desktop for the organization of this config dir, or nil.
    typealias DesktopResets = @Sendable (_ configDir: String?, _ now: Date) -> ClaudeDesktopResetCache.Reading?
    /// Current organization UUID recorded in this config dir's local state file, independent of Desktop cache.
    typealias OrganizationProbe = @Sendable (_ configDir: String?) -> String?
    /// Latest local session transcript modification date for this config dir, or nil (local-only, zero API calls).
    typealias ActivityProbe = @Sendable (_ configDir: String?, _ now: Date) -> Date?

    private struct Entry {
        var section: ProviderSection?
        var fetchedAt: Date?
        var attemptedAt: Date?
        var verifiedLogin: (at: Date, check: LoginCheck)?
        /// Identity CodexBar reported for this folder (salted digest only).
        var sourceID: AccountID?
        var fromDirect = false
        /// Last verified organization UUID for this folder (in memory only, never logged).
        var organizationID: String?
        var maskedEmail: String?
        var failureReason: UsageFailureReason?
        var failureMessage: String?
        var grants: ClaudeResetGrantsOutcome?
        /// When OAuth last gave an eligible answer (`.loaded`, empty included) for this login. Kept
        /// across later 429/transport failures, so Desktop tickets older than it stay superseded.
        var oauthLoadedAt: Date?
        /// Latest eligible OAuth grants for this login; retained across transient failures (429,
        /// transport, 5xx, expired access token) so held tickets do not vanish while rate-limited.
        var lastLoadedOAuthGrants: (grants: [ClaudeResetGrant], loadedAt: Date)?
        /// Consecutive HTTP 429 responses on OAuth reset-grants probes for this account.
        var grantsRateLimitStreak = 0
        /// Grants Claude Desktop cached for this login's organization; replaced (never kept) each cycle.
        var desktopResets: ClaudeDesktopResetCache.Reading?
        /// Newest Desktop observation adopted for this folder's organization. A later read for the
        /// same organization dated before it (the newer entry was evicted, leaving an older variant)
        /// is refused, so tickets a newer response already spent cannot come back. A different
        /// organization (the folder was logged into another account) starts its own mark.
        var desktopHighWater: (organization: String, at: Date)?
        /// Consecutive HTTP 429 / rate-limit responses on usage probes for this account.
        var rateLimitStreak = 0
        /// Do not probe this account again before this timestamp after a 429 response.
        var rateLimitedUntil: Date?
    }

    private struct State {
        var entries: [String: Entry] = [:]
        var grantsRetryAt: [String: Date] = [:]
        var refreshing = false
        /// Bumped when the account settings change; results of older runs are dropped.
        var generation = 0
        var accountsSignature: [String]?
        var task: Task<Void, Never>?
        var onChange: (@Sendable () -> Void)?
    }

    private let runner: Runner
    private let loginProbe: LoginProbe?
    private let direct: Direct?
    private let refreshInterval: TimeInterval
    private let activeRefreshInterval: TimeInterval
    private let idleRefreshInterval: TimeInterval
    private let maxCacheAge: TimeInterval
    private let failureLog: FetchFailureLog?
    private let grantsClient: ClaudeResetGrantsClient?
    private let desktopResets: DesktopResets?
    private let organizationProbe: OrganizationProbe?
    private let activityProbe: ActivityProbe?
    private let state = OSAllocatedUnfairLock(initialState: State())

    static let grantsRefreshInterval: TimeInterval = 900
    static let grantsMaxBackoff: TimeInterval = 3600
    /// How long held OAuth tickets stay visible across transient 429/transport failures.
    static let oauthGrantsRetentionAge: TimeInterval = 24 * 60 * 60
    static let activityWindow: TimeInterval = 300
    static let defaultActiveInterval: TimeInterval = 75
    static let defaultIdleInterval: TimeInterval = 180
    static let rateLimitBaseBackoff: TimeInterval = 300
    static let rateLimitMaxBackoff: TimeInterval = 1800

    init(runner: @escaping Runner, refreshInterval: TimeInterval = 120, maxCacheAge: TimeInterval = 600,
         failureLog: FetchFailureLog? = nil, grantsClient: ClaudeResetGrantsClient? = nil,
         desktopResets: DesktopResets? = nil, organizationProbe: OrganizationProbe? = nil,
         loginProbe: LoginProbe? = nil, activityProbe: ActivityProbe? = nil,
         activeRefreshInterval: TimeInterval = ClaudeCLIUsage.defaultActiveInterval,
         idleRefreshInterval: TimeInterval = ClaudeCLIUsage.defaultIdleInterval,
         direct: Direct? = nil) {
        self.direct = direct
        self.runner = runner
        self.loginProbe = loginProbe
        self.desktopResets = desktopResets
        self.organizationProbe = organizationProbe
        self.activityProbe = activityProbe
        self.refreshInterval = refreshInterval
        self.activeRefreshInterval = activeRefreshInterval
        self.idleRefreshInterval = idleRefreshInterval
        self.maxCacheAge = maxCacheAge
        self.failureLog = failureLog
        self.grantsClient = grantsClient
    }

    func setOnChange(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onChange = handler }
    }

    private func notifyChange() {
        let handler = state.withLock { $0.onChange }
        handler?()
    }

    static func live(cliPath: String, timeout: TimeInterval = 60) -> ClaudeCLIUsage {
        let client = DirectUsageClient.live()
        return ClaudeCLIUsage(runner: { arguments, environment in
            guard let claudePath = environment?["CLAUDE_CLI_PATH"],
                  FileManager.default.isExecutableFile(atPath: claudePath) else {
                throw CodexUsageError.commandFailed(-1, "Verified Claude CLI unavailable")
            }
            // CodexBar's saved accounts and provider settings must not select a different login.
            guard let config = PrivateTempPaths.file("claude-codexbar-cli.json") else {
                throw CodexUsageError.commandFailed(-1, "Claude CLI config unavailable")
            }
            let data = Data(#"{"version":1,"providers":[{"id":"claude","enabled":true,"source":"cli"}]}"#.utf8)
            try data.write(to: config, options: .atomic)
            var env = profileEnvironment.merging(environment ?? [:]) { _, profile in profile }
            env["CODEXBAR_CONFIG"] = config.path
            return try await SubprocessRunner(executableURL: URL(fileURLWithPath: cliPath), timeout: timeout,
                                              environment: env)
                .run(arguments)
        }, failureLog: .live(), grantsClient: .live(), desktopResets: liveDesktopResets,
           organizationProbe: liveOrganization, loginProbe: liveLoginCheck, activityProbe: liveRecentActivity,
           direct: { await client.claudeResult(configDir: $0) })
    }

    /// Bounded local-only check: newest `.jsonl` modification timestamp in this profile's
    /// `projects/` directory (checking the 8 most recently modified project subfolders).
    /// Performs zero API calls and reads no file contents.
    static let liveRecentActivity: ActivityProbe = { configDir, now in
        let base = URL(fileURLWithPath: configDir ?? (NSHomeDirectory() + "/.claude"), isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey]
        guard let projectDirs = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: keys,
                                                            options: [.skipsHiddenFiles]) else { return nil }
        let recentDirs = projectDirs.compactMap { url -> (URL, Date)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isDirectory == true,
                  let modified = values.contentModificationDate else { return nil }
            return (url, modified)
        }.sorted { $0.1 > $1.1 }.prefix(8)
        var newest: Date?
        for (dir, _) in recentDirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                guard let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                      mtime <= now.addingTimeInterval(60) else { continue }
                if newest == nil || mtime > newest! { newest = mtime }
            }
        }
        return newest
    }

    static func isRateLimited(stdout: Data, stderr: Data) -> Bool {
        [stdout, stderr].contains { data in
            guard let text = String(data: data, encoding: .utf8) else { return false }
            return isRateLimitedMessage(text)
        }
    }

    static func isRateLimitedMessage(_ text: String) -> Bool {
        let phrases = ["rate limit", "rate_limit", "too many requests"]
        if phrases.contains(where: { text.range(of: $0, options: .caseInsensitive) != nil }) { return true }
        guard let code429 else { return false }
        return code429.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let code429 = try? NSRegularExpression(
        pattern: #"(?:http|status|code|error|response|request)[ \t=:"'()/]{0,8}429(?:[^0-9]|$)"#,
        options: [.caseInsensitive]
    )

    // Ignore inherited provider overrides in both probes. The configured profile owns the login.
    private static var profileEnvironment: [String: String] {
        let overrides = ProcessInfo.processInfo.environment.keys.filter {
            $0.hasPrefix("ANTHROPIC_") || $0.hasPrefix("CLAUDE_CODE_")
        }
        return Dictionary(uniqueKeysWithValues: overrides.map { ($0, "") })
    }

    private static func installedClaudePath() -> String? {
        // A wrapper at an installation path can choose a different account when started in a PTY.
        let signature = #"identifier "com.anthropic.claude-code" and anchor apple generic and certificate leaf[subject.OU] = "Q6L2SF6YDW""#
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(signature as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return nil }
        let nativeDirectory = NSHomeDirectory() + "/.local/share/claude/versions"
        let native = ClaudeResetGrantsClient.installedCLIVersion(directory: nativeDirectory).map { nativeDirectory + "/" + $0 }
        let candidates = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"] + [native].compactMap { $0 }
        for candidate in candidates {
            let url = URL(fileURLWithPath: candidate).resolvingSymlinksInPath()
            guard FileManager.default.isExecutableFile(atPath: url.path) else { continue }
            var code: SecStaticCode?
            if SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
               SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess {
                return url.path
            }
        }
        return nil
    }

    private static let liveLoginCheck: LoginProbe = { configDir in
        guard let path = installedClaudePath() else { return LoginCheck(status: .unverified) }
        var environment = profileEnvironment
        environment["CLAUDE_CONFIG_DIR"] = configDir ?? ""
        guard let result = try? await SubprocessRunner(executableURL: URL(fileURLWithPath: path),
                                                      timeout: 15, environment: environment).run(["auth", "status", "--json"]) else {
            return LoginCheck(status: .unavailable)
        }
        let status = loginStatus(result, expectedDir: configDir ?? NSHomeDirectory() + "/.claude")
        return LoginCheck(status: status, executable: path)
    }

    private static let loginRequired = "Claude Code の通常ログインが必要です。setup-token では使用量を読み取れません"

    static func loginStatus(_ result: CodexUsageService.CommandResult, expectedDir: String) -> LoginStatus {
        struct Status: Decodable {
            let loggedIn: Bool
            let configDirectory: String?
            let authMethod: String?
        }
        if result.timedOut { return .unavailable }
        guard let status = try? JSONDecoder().decode(Status.self, from: result.stdout) else {
            return .unverified
        }
        // Older official CLIs omit configDirectory. They still receive the explicit profile environment.
        if let reported = status.configDirectory,
           URL(fileURLWithPath: reported).standardizedFileURL != URL(fileURLWithPath: expectedDir).standardizedFileURL {
            return .unverified
        }
        if !status.loggedIn, result.terminationStatus == 1 { return .loggedOut }
        if status.loggedIn, result.terminationStatus == 0, status.authMethod == "claude.ai" { return .loggedIn }
        return .unverified
    }

    static let liveOrganization: OrganizationProbe = { configDir in
        ClaudeDesktopResetCache.organization(configDir: configDir)
    }

    static let liveDesktopResets: DesktopResets = { configDir, now in
        guard let organization = ClaudeDesktopResetCache.organization(configDir: configDir) else { return nil }
        return ClaudeDesktopResetCache().reading(organization: organization, now: now)
    }

    struct Result {
        var section: ProviderSection
        /// Every account's value is from this refresh cycle (none older than the interval).
        var fromCache: Bool
        var maskedEmails: [Int: String] = [:]
    }

    /// Prior value is shown as 前回値 once it is older than this (one interval plus a sequential probe slack).
    var staleAge: TimeInterval {
        let base = activityProbe != nil ? idleRefreshInterval : refreshInterval
        return base * 1.75
    }

    private static func key(_ account: ClaudeCLIAccount) -> String { account.configDir ?? "" }

    private func interval(for account: ClaudeCLIAccount, now: Date) -> TimeInterval {
        guard let probe = activityProbe else { return refreshInterval }
        if let lastActivity = probe(account.configDir, now),
           now.timeIntervalSince(lastActivity) <= Self.activityWindow {
            return activeRefreshInterval
        }
        return idleRefreshInterval
    }

    /// Read-only view of the currently cached accounts without triggering any background refresh.
    func cachedSection(accounts: [ClaudeCLIAccount], now: Date, timeZone: TimeZone, salt: Data? = nil) -> Result? {
        guard !accounts.isEmpty else { return nil }
        let (entries, retryAt) = state.withLock { ($0.entries, $0.grantsRetryAt) }
        return Self.build(accounts: accounts, entries: entries, now: now,
                          staleAge: staleAge, maxCacheAge: maxCacheAge, salt: salt,
                          tickets: grantsClient != nil || desktopResets != nil ? retryAt : nil)
    }

    /// Never waits. Returns nil while there is no usage, ticket result, or account failure to show.
    func section(accounts: [ClaudeCLIAccount], now: Date, timeZone: TimeZone, salt: Data? = nil) -> Result? {
        guard !accounts.isEmpty else { return nil }
        // Compute per-account adaptive cadence outside the lock (bounded local filesystem mtime check).
        let intervals = Dictionary(
            accounts.map { (Self.key($0), interval(for: $0, now: now)) },
            uniquingKeysWith: { first, _ in first }
        )
        // One lock: settings check, due list, claim and task hand-off are atomic, so an old queue
        // can never start under a new generation and the stored task is always cancellable.
        let signature = Self.signature(accounts), keys = Set(accounts.map(Self.key))
        let (entries, retryAt, old) = state.withLock { s -> ([String: Entry], [String: Date], Task<Void, Never>?) in
            let old = Self.rotate(&s, signature: signature, keys: keys)
            let due = accounts.filter { account in
                let k = Self.key(account)
                let entry = s.entries[k]
                if let until = entry?.rateLimitedUntil, now < until { return false }
                let spacing = intervals[k] ?? refreshInterval
                return now.timeIntervalSince(entry?.attemptedAt ?? .distantPast) >= spacing
            }
            if !due.isEmpty, !s.refreshing {
                s.refreshing = true
                let generation = s.generation
                s.task = Task.detached { [self] in await self.runRefresh(due, timeZone: timeZone, generation: generation, reuseLogin: true) }
            }
            return (s.entries, s.grantsRetryAt, old)
        }
        old?.cancel()
        return Self.build(accounts: accounts, entries: entries, now: now,
                          staleAge: staleAge, maxCacheAge: maxCacheAge, salt: salt,
                          tickets: grantsClient != nil || desktopResets != nil ? retryAt : nil)
    }

    /// Test hook: refresh the given accounts sequentially and wait.
    func refreshNow(_ accounts: [ClaudeCLIAccount], timeZone: TimeZone, now: @escaping @Sendable () -> Date = Date.init) async {
        resetIfAccountsChanged(accounts)
        guard let generation = startRefreshIfIdle() else { return }
        await runRefresh(accounts, timeZone: timeZone, generation: generation, now: now)
    }

    /// A settings change cancels the running queue and drops values of removed folders,
    /// so the next call starts a fresh queue for the new list.
    private static func signature(_ accounts: [ClaudeCLIAccount]) -> [String] {
        accounts.map { "\($0.label)\u{0}\(Self.key($0))" }
    }

    /// Under the lock: on a changed account list bump the generation, drop removed folders and
    /// hand back the old task to cancel.
    private static func rotate(_ s: inout State, signature: [String], keys: Set<String>) -> Task<Void, Never>? {
        defer { s.accountsSignature = signature }
        guard let previous = s.accountsSignature, previous != signature else { return nil }
        s.generation += 1
        s.refreshing = false
        s.entries = s.entries.filter { keys.contains($0.key) }
        let task = s.task
        s.task = nil
        return task
    }

    private func resetIfAccountsChanged(_ accounts: [ClaudeCLIAccount]) {
        let signature = Self.signature(accounts), keys = Set(accounts.map(Self.key))
        state.withLock { Self.rotate(&$0, signature: signature, keys: keys) }?.cancel()
    }

    private func startRefreshIfIdle() -> Int? {
        state.withLock { s in
            if s.refreshing { return nil }
            s.refreshing = true
            return s.generation
        }
    }

    private func isCurrent(_ generation: Int) -> Bool { state.withLock { $0.generation == generation } }

    /// Identity CodexBar reported (account id / email digest), never the slot fallback.
    static func reportedID(_ stdout: Data) -> AccountID? {
        guard let objects = try? JSONSerialization.jsonObject(with: stdout) as? [[String: Any]],
              let entry = objects.first(where: { ($0["provider"] as? String).map { $0 == "claude" } ?? true }) else { return nil }
        return AccountID.codexBar(entry, provider: .claude)
    }

    static func maskedEmail(_ stdout: Data) -> String? {
        guard let objects = try? JSONSerialization.jsonObject(with: stdout) as? [[String: Any]] else { return nil }
        for entry in objects where (entry["provider"] as? String).map({ $0 == "claude" }) ?? true {
            let usage = entry["usage"] as? [String: Any] ?? [:]
            let identity = usage["identity"] as? [String: Any] ?? [:]
            let account = entry["account"] as? [String: Any] ?? [:]
            for object in [identity, usage, account] {
                for key in ["accountEmail", "email"] {
                    if let value = object[key] as? String, value.contains("@") {
                        return UsageText.mask(value.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                }
            }
        }
        return nil
    }

    private func runRefresh(_ accounts: [ClaudeCLIAccount], timeZone: TimeZone, generation: Int,
                            reuseLogin: Bool = false, now: @Sendable () -> Date = Date.init) async {
        for account in accounts {  // sequential: one `claude` probe at a time
            guard !Task.isCancelled, isCurrent(generation) else { return }
            let started = now()
            var parsed: ProviderSection?
            var masked: String?
            var reported: AccountID?
            var failure: (reason: UsageFailureReason, exitCode: Int32?, message: String, rateLimited: Bool)?
            // Default login: blank value strips any inherited CLAUDE_CONFIG_DIR (see SubprocessRunner).
            var env = ["CLAUDE_CONFIG_DIR": account.configDir ?? ""]
            let verified = state.withLock { $0.entries[Self.key(account)]?.verifiedLogin }
            let directResult = await direct?(account.configDir)
            let directSection = directResult?.section
            let isDirect = directSection != nil
            var pausedUntil: Date?
            if case .rateLimited(let until)? = directResult { pausedUntil = until }
            let check: LoginCheck
            // A paused read starts no process, so it neither needs nor renews a login check.
            let reuse = isDirect || pausedUntil != nil
                || (reuseLogin && verified.map { (0..<180).contains(started.timeIntervalSince($0.at)) } == true)
            if isDirect || pausedUntil != nil {
                check = LoginCheck(status: .loggedIn)
            } else if reuse, let verified {
                check = verified.check
            } else {
                check = await loginProbe?(account.configDir) ?? LoginCheck(status: .loggedIn)
            }
            let login = check.status
            env["CLAUDE_CLI_PATH"] = check.executable
            guard !Task.isCancelled, isCurrent(generation) else { return }
            do {
                if let directSection {
                    parsed = directSection
                } else if let pausedUntil {
                    // Temporary and not the CLI's rate limit: the account stays due, so the fallback can run.
                    failure = (.providerError, nil, Self.rateLimitedText(until: pausedUntil, now: started), false)
                } else if login == .loggedOut {
                    failure = (.logout, nil, Self.loginRequired, false)
                } else if login == .unverified || login == .unavailable {
                    failure = (.transport, nil, "Claude Code のログイン状態を確認できません", false)
                } else {
                    let result = try await runner(Self.arguments, env)
                    if result.timedOut {
                        failure = (.timeout, nil, "CodexBar CLI の使用量取得がタイムアウトしました", false)
                    } else if result.terminationStatus != 0 {
                        let loggedOut = MultiUsageService.isLogout(stdout: result.stdout, stderr: result.stderr)
                        let rateLimited = !loggedOut && Self.isRateLimited(stdout: result.stdout, stderr: result.stderr)
                        failure = (loggedOut ? .logout : .providerError, result.terminationStatus,
                                   loggedOut ? Self.loginRequired
                                   : rateLimited ? "Claude の使用量取得が一時制限中（自動で間隔を空けます）"
                                   : "CodexBar CLI から使用量を取得できません",
                                   rateLimited)
                    } else if let section = try? MultiProviderParser.parse(result.stdout, provider: .claude, now: started, timeZone: timeZone),
                              section.failureText == nil, !section.windows.isEmpty {
                        parsed = section
                        masked = Self.maskedEmail(result.stdout)
                        reported = Self.reportedID(result.stdout)
                    } else {
                        let rateLimited = Self.isRateLimited(stdout: result.stdout, stderr: result.stderr)
                        failure = (.providerError, nil,
                                   rateLimited ? "Claude の使用量取得が一時制限中（自動で間隔を空けます）"
                                   : "CodexBar CLI の使用量データを読み取れません",
                                   rateLimited)
                    }
                }
            } catch {
                failure = (MultiUsageService.failureReason(for: error), nil, "CodexBar CLI を実行できません", false)
            }
            if let failure {
                failureLog?.record(provider: "claude-cli(\(account.label))", reason: failure.reason,
                                   exitCode: failure.exitCode, message: failure.message, at: started)
            }
            let parsedValue = parsed, maskedValue = masked, reportedValue = reported
            let failureValue = failure
            let profileUnavailable = login != .loggedIn || failureValue?.reason == .logout
            let organization = organizationProbe?(account.configDir)
            let current = state.withLock { s -> Bool in
                guard s.generation == generation else { return false }
                var entry = s.entries[Self.key(account)] ?? Entry()
                entry.attemptedAt = started
                if let organization, let previous = entry.organizationID, organization != previous {
                    entry.section = nil
                    entry.fetchedAt = nil
                    entry.sourceID = nil
                    entry.maskedEmail = nil
                    entry.grants = nil
                    entry.lastLoadedOAuthGrants = nil
                    entry.oauthLoadedAt = nil
                    entry.grantsRateLimitStreak = 0
                    entry.desktopResets = nil
                    entry.desktopHighWater = nil
                }
                if profileUnavailable {
                    entry.verifiedLogin = nil
                } else if !reuse {
                    entry.verifiedLogin = (started, check)
                }
                if let parsedValue {
                    // The usage API names no account, so a direct reading keeps the last reported one.
                    let sourceID = isDirect ? entry.sourceID : reportedValue
                    let firstReportAfterDirect = entry.fromDirect && entry.sourceID == nil
                    if entry.sourceID != sourceID, !firstReportAfterDirect {
                        entry.grants = nil
                        entry.lastLoadedOAuthGrants = nil
                        entry.grantsRateLimitStreak = 0
                        // Missing identity is not evidence of a new owner for older Desktop data.
                        if entry.sourceID != nil, sourceID != nil { entry.oauthLoadedAt = nil }
                    }
                    entry.section = parsedValue
                    entry.fetchedAt = parsedValue.windows.compactMap(\.observedAt).first ?? started
                    entry.fromDirect = isDirect
                    entry.sourceID = sourceID
                    if !isDirect { entry.maskedEmail = maskedValue }
                    entry.failureReason = nil
                    entry.failureMessage = nil
                    entry.rateLimitStreak = 0
                    entry.rateLimitedUntil = nil
                } else if let failureValue {
                    entry.failureReason = failureValue.reason
                    if failureValue.rateLimited {
                        entry.rateLimitStreak += 1
                        let backoff = min(Self.rateLimitMaxBackoff, Self.rateLimitBaseBackoff * Double(entry.rateLimitStreak))
                        let until = started.addingTimeInterval(backoff)
                        entry.rateLimitedUntil = until
                        entry.failureMessage = Self.rateLimitedText(until: until, now: started)
                    } else {
                        entry.failureMessage = failureValue.message
                    }
                    if profileUnavailable, login != .unavailable {
                        // A failed check cannot authorize ticket reads. Only logout invalidates usage.
                        if failureValue.reason == .logout {
                            entry.section = nil
                            entry.fetchedAt = nil
                            entry.sourceID = nil
                            entry.maskedEmail = nil
                        }
                        entry.grants = nil
                        entry.lastLoadedOAuthGrants = nil
                        entry.grantsRateLimitStreak = 0
                        entry.desktopResets = nil
                        entry.rateLimitStreak = 0
                        entry.rateLimitedUntil = nil
                        if failureValue.reason == .logout {
                            entry.oauthLoadedAt = nil
                            entry.desktopHighWater = nil
                            entry.organizationID = nil
                        }
                    }
                }
                s.entries[Self.key(account)] = entry
                return true
            }
            guard current else { return }
            if profileUnavailable {
                notifyChange()
                continue
            }
            if organizationProbe != nil || desktopResets != nil {
                // Local and bounded (state file + at most two cache files), so read every cycle.
                // Organization changes are detected even when the new org has no Desktop cache yet.
                let detectedOrg = organizationProbe?(account.configDir)
                let reading = desktopResets?(account.configDir, now())
                let stored = state.withLock { s -> Bool in
                    guard s.generation == generation else { return false }
                    var entry = s.entries[Self.key(account)] ?? Entry()
                    if let currentOrg = detectedOrg ?? reading?.organization {
                        let previousOrg = entry.organizationID ?? entry.desktopHighWater?.organization
                        if let previousOrg, previousOrg != currentOrg {
                            entry.grants = nil
                            entry.lastLoadedOAuthGrants = nil
                            entry.oauthLoadedAt = nil
                            entry.grantsRateLimitStreak = 0
                            entry.desktopResets = nil
                            entry.desktopHighWater = nil
                        }
                        entry.organizationID = currentOrg
                    }
                    if desktopResets != nil {
                        let matchedReading = reading.flatMap { r in
                            detectedOrg == nil || r.organization == detectedOrg ? r : nil
                        }
                        let floor = matchedReading.flatMap { r in
                            entry.desktopHighWater.flatMap { $0.organization == r.organization ? $0.at : nil }
                        } ?? .distantPast
                        if let matchedReading, matchedReading.observedAt >= floor {
                            entry.desktopResets = matchedReading
                            entry.desktopHighWater = (matchedReading.organization, matchedReading.observedAt)
                        } else {
                            entry.desktopResets = nil
                        }
                    }
                    s.entries[Self.key(account)] = entry
                    return true
                }
                guard stored else { return }
            }
            notifyChange()
            guard let grantsClient else { continue }
            let grantsStarted = now()
            let grantsDue = state.withLock { s -> Bool in
                guard s.generation == generation else { return false }
                let key = Self.key(account)
                guard grantsStarted >= (s.grantsRetryAt[key] ?? .distantPast) else { return false }
                s.grantsRetryAt[key] = grantsStarted.addingTimeInterval(Self.grantsRefreshInterval)
                return true
            }
            guard grantsDue else { continue }
            let grants = await grantsClient.fetch(configDir: account.configDir)
            let grantsStored = state.withLock { s -> Bool in
                let key = Self.key(account)
                let currentEntry = s.generation == generation ? (s.entries[key] ?? Entry()) : nil
                if case .rateLimited(let retryAfter) = grants {
                    let streak = (currentEntry?.grantsRateLimitStreak ?? 0) + 1
                    let backoff = min(Self.grantsMaxBackoff,
                                      Self.grantsRefreshInterval * pow(2.0, Double(max(0, streak - 1))))
                    let deadline = now().addingTimeInterval(max(retryAfter, backoff))
                    s.grantsRetryAt[key] = max(s.grantsRetryAt[key] ?? .distantPast, deadline)
                }
                guard s.generation == generation else { return false }
                var entry = currentEntry ?? Entry()
                entry.grants = grants
                switch grants {
                case .loaded(let loadedGrants):
                    entry.oauthLoadedAt = grantsStarted
                    entry.lastLoadedOAuthGrants = (loadedGrants, grantsStarted)
                    entry.grantsRateLimitStreak = 0
                case .rateLimited:
                    entry.grantsRateLimitStreak += 1
                case .httpFailure(let status) where status == 429:
                    entry.grantsRateLimitStreak += 1
                case .httpFailure(let status) where status >= 500:
                    entry.grantsRateLimitStreak = 0
                case .transportFailure, .loginExpired:
                    entry.grantsRateLimitStreak = 0
                case .unauthorized, .notLoggedIn, .notOffered, .malformed, .httpFailure:
                    entry.lastLoadedOAuthGrants = nil
                    entry.grantsRateLimitStreak = 0
                }
                s.entries[key] = entry
                return true
            }
            guard grantsStored else { return }
            notifyChange()
        }
        state.withLock { s in
            guard s.generation == generation else { return }
            s.refreshing = false
            s.task = nil
        }
    }

    private static func rateLimitedText(until: Date, now: Date) -> String {
        let time = UsageDurationFormat.timestamp(until, now: now, calendar: RingResetFormat.tokyoCalendar)
        return "Claude の使用量取得が一時制限中（\(time) JST 以降に再取得）"
    }

    private static func sourceName(direct: Bool, cached: Bool) -> String {
        if direct { return cached ? cachedDirectSource : directSource }
        return cached ? cachedSource : cliSource
    }

    private static func build(accounts: [ClaudeCLIAccount], entries: [String: Entry], now: Date,
                              staleAge: TimeInterval, maxCacheAge: TimeInterval, salt: Data?,
                              tickets retryAt: [String: Date]? = nil) -> Result? {
        var combined = ProviderSection(provider: .claude, windows: [], stats: [], failureText: nil)
        var anyValue = false
        var anyTicketData = false
        var anyRetainedTicketData = false
        var anyFailure = false
        var anyCached = false
        var maskedEmails: [Int: String] = [:]
        for (index, account) in accounts.enumerated() {
            let entry = entries[key(account)]
            let id = (salt.map { account.accountID(salt: $0) } ?? account.accountID()).merging(entry?.sourceID)
            if let retryAt {
                // Every account gets its own ticket section, 未確認 included, so A never borrows B's.
                let preferred = preferredGrants(entry, now: now)
                // Only an actual fresh eligible result (even an explicit zero) can stand alone without
                // CLI usage. A 429, notOffered, missing credentials, or stale fallback is not fresh ticket data.
                if let preferred, case .loaded = preferred.outcome {
                    if preferred.staleFailure == nil {
                        anyTicketData = true
                    } else {
                        anyRetainedTicketData = true
                    }
                }
                combined.stats += ClaudeResetGrantsClient.stats(
                    for: preferred?.outcome, accountIndex: index, now: now, calendar: RingResetFormat.tokyoCalendar,
                    desktopObservedAt: preferred?.desktopObservedAt, retryAt: retryAt[key(account)],
                    oauthObservedAt: preferred?.oauthObservedAt, staleFailure: preferred?.staleFailure
                )
            }
            let age = entry?.fetchedAt.map { now.timeIntervalSince($0) } ?? .infinity
            var candidate = entry?.section
            let retaining = entry?.failureReason?.isTransient == true
            if retaining {
                candidate?.windows.removeAll { ($0.resetAt ?? .distantPast) <= now }
            }
            guard let cached = candidate, !cached.windows.isEmpty,
                  age < maxCacheAge else {
                let message = entry?.failureMessage
                anyFailure = anyFailure || message != nil
                let text = message ?? (entry?.attemptedAt == nil ? "取得中…" : "使用量の再取得を待っています")
                combined.accounts.append(ProviderAccount(
                    index: index,
                    failureText: "\(text)（\(account.displayDir)）",
                    id: id,
                    failureReason: entry?.failureReason
                ))
                continue
            }
            anyValue = true
            let lastAttemptFailed = entry?.failureReason != nil
                && (entry?.attemptedAt).map { $0 > entry!.fetchedAt! } ?? false
            let fromCache = age >= staleAge || lastAttemptFailed
            anyCached = anyCached || fromCache
            combined.windows += cached.windows.map { var w = $0; w.accountIndex = index; if w.observedAt == nil { w.observedAt = entry?.fetchedAt }; return w }
            combined.stats += cached.stats.filter { $0.title != sourceTitle }.map { var s = $0; s.accountIndex = index; return s }
            combined.stats.append(ProviderStat(title: sourceTitle,
                                               valueText: "\(sourceName(direct: entry?.fromDirect == true, cached: fromCache)) · \(account.label): \(account.displayDir)",
                                               accountIndex: index))
            var item = ProviderAccount(index: index, id: id)
            if fromCache, let fetched = entry?.fetchedAt {
                item.isStale = true
                item.failureReason = entry?.failureReason
                item.failureText = previousValueText(fetched, now: now)
            }
            combined.accounts.append(item)
            if let masked = entry?.maskedEmail { maskedEmails[index] = masked }
        }
        guard anyValue || anyTicketData || anyRetainedTicketData || anyFailure else { return nil }
        combined.accountInventoryComplete = anyValue || anyTicketData
        if !anyValue && !anyTicketData {
            // Expired CLI readings must stay expired even with account errors to display.
            combined.allowsAccountWindowFallback = false
            // Cloud sync needs a provider failure to mark previously published windows unavailable.
            combined.failureText = accounts.count == 1
                ? combined.accounts.first?.failureText
                : "Claude の使用量を取得できません"
        }
        return Result(section: combined, fromCache: anyCached, maskedEmails: maskedEmails)
    }

    /// How long a Desktop answer of "no tickets" (null, ineligible, spent, malformed) may stand in
    /// for the current OAuth result. Desktop refreshes grants only while Settings → Usage is open,
    /// so an older negative is an old observation, not a current zero.
    static let desktopNegativeFreshness: TimeInterval = 30 * 60

    private struct PreferredGrants {
        let outcome: ClaudeResetGrantsOutcome
        let desktopObservedAt: Date?
        let oauthObservedAt: Date?
        let staleFailure: ClaudeResetGrantsOutcome?
    }

    private static func isTransientGrantsFailure(_ outcome: ClaudeResetGrantsOutcome?) -> Bool {
        switch outcome {
        case .rateLimited, .transportFailure, .loginExpired:
            true
        case .httpFailure(let status):
            status == 429 || status >= 500
        default:
            false
        }
    }

    /// Chooses the best ticket reading for one account:
    /// 1. A fresh OAuth `.loaded` answer newer than (or without) Desktop cache wins.
    /// 2. A Claude Desktop reading newer than `oauthLoadedAt` wins when it holds tickets or is a
    ///    fresh negative (`< desktopNegativeFreshness`).
    /// 3. Across transient OAuth failures (429 / 5xx / transport / expired access token), held
    ///    tickets from the last eligible OAuth reading stay visible (dated and bounded by TTL) so
    ///    rate limits never wipe out valid tickets; an empty previous OAuth answer stays `未確認`
    ///    and never revives an older Desktop entry.
    private static func preferredGrants(_ entry: Entry?, now: Date) -> PreferredGrants? {
        guard let entry else { return nil }
        let newestDesktopAt = max(entry.desktopResets?.observedAt ?? .distantPast,
                                  entry.desktopHighWater?.at ?? .distantPast)
        let oauthFallback: PreferredGrants? = {
            if isTransientGrantsFailure(entry.grants),
               let retained = entry.lastLoadedOAuthGrants,
               retained.loadedAt >= newestDesktopAt,
               let age = Optional(now.timeIntervalSince(retained.loadedAt)),
               age >= -60, age < oauthGrantsRetentionAge,
               !ClaudeResetGrantsClient.heldGrants(retained.grants, now: now).isEmpty {
                return PreferredGrants(outcome: .loaded(retained.grants), desktopObservedAt: nil,
                                       oauthObservedAt: retained.loadedAt, staleFailure: entry.grants)
            }
            if case .loaded = entry.grants,
               let loadedAt = entry.oauthLoadedAt, loadedAt < newestDesktopAt {
                return nil
            }
            return entry.grants.map {
                PreferredGrants(outcome: $0, desktopObservedAt: nil, oauthObservedAt: nil, staleFailure: nil)
            }
        }()
        guard let desktop = entry.desktopResets else { return oauthFallback }
        // Any eligible OAuth answer, empty included, is a newer statement about the same tickets.
        if let loadedAt = entry.oauthLoadedAt, loadedAt > desktop.observedAt {
            return oauthFallback
        }
        if case .loaded(let grants) = desktop.outcome,
           !ClaudeResetGrantsClient.heldGrants(grants, now: now).isEmpty {
            return PreferredGrants(outcome: desktop.outcome, desktopObservedAt: desktop.observedAt,
                                   oauthObservedAt: nil, staleFailure: nil)
        }
        guard now.timeIntervalSince(desktop.observedAt) < desktopNegativeFreshness else { return oauthFallback }
        return PreferredGrants(outcome: desktop.outcome, desktopObservedAt: desktop.observedAt,
                               oauthObservedAt: nil, staleFailure: nil)
    }

    static func previousValueText(_ fetched: Date, now: Date) -> String {
        "前回値（\(UsageDurationFormat.timestamp(fetched, now: now, calendar: RingResetFormat.tokyoCalendar)) JST 取得）"
    }


}
