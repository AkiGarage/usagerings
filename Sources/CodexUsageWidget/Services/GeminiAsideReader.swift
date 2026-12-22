import AppKit

enum GeminiReadError: Error {
    case authenticationRequired, failed, timedOut
    case profileDisconnected, notRunning, headlessSignInRequired, accountMismatch
}

@MainActor
protocol GeminiUsageReading {
    var isRunning: Bool { get }
    var needsSignIn: Bool { get }
    func read() async -> Result<String, GeminiReadError>
    func resetFallbackRest()
    func signIn() async -> Bool
    func shutdown()
    func shutdownForTermination()
}

extension GeminiUsageReading {
    var needsSignIn: Bool { false }
    func resetFallbackRest() {}
    func signIn() async -> Bool { false }
    func shutdown() {}
    func shutdownForTermination() { shutdown() }
}

enum GeminiUsageURL {
    static func isUsagePage(_ url: String) -> Bool {
        guard let parts = URLComponents(string: url), parts.scheme == "https",
              parts.host == "gemini.google.com", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443 else { return false }
        return parts.percentEncodedPath.range(of: #"^(/u/[0-9]+)?/usage/?$"#, options: .regularExpression) != nil
    }
}

struct GeminiAsideReader: GeminiUsageReading {
    /// A bare profile id selects a profile of Aside's default account; `uN:<profile-id>` selects a
    /// profile of another local Aside account (passed as `--account`). There is no built-in default: set
    /// `geminiAsideProfileID` to the Aside profile that is signed in to Gemini. While it is empty, nothing is read.
    nonisolated static let defaultProfile = ""

    nonisolated static func profileArguments(_ id: String) -> [String] {
        id.range(of: #"^u[0-9]+:[0-9A-Za-z-]+$"#, options: .regularExpression) != nil
            ? ["--account", id] : ["--profile", id]
    }
    private let defaults: UserDefaults
    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: ["geminiAsideProfileID": Self.defaultProfile])
    }

    nonisolated static let bundleID = "at.studio.AsideBrowser"

    nonisolated static var asideIsRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { $0.isFinishedLaunching && !$0.isTerminated }
    }

    var isRunning: Bool { Self.asideIsRunning }

    var executableURL: URL {
        if let path = defaults.string(forKey: "asideCLIPath"), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let bundled = home.appending(path: ".aside/cli/Aside CLI.app/Contents/MacOS/aside")
        return FileManager.default.isExecutableFile(atPath: bundled.path) ? bundled : home.appending(path: ".local/bin/aside")
    }

    func read() async -> Result<String, GeminiReadError> {
        guard isRunning, !Task.isCancelled, let id = defaults.string(forKey: "geminiAsideProfileID"), !id.isEmpty else {
            return .failure(.failed)
        }
        let arguments = ["repl", "--agent", "other", "--title", "UsageRings · Gemini 使用量（自動）"]
            + Self.profileArguments(id) + ["--file", "-", "--host", "local"]
        var runner = SubprocessRunner(executableURL: executableURL, timeout: 45, standardInput: Data(Self.script.utf8))
        runner.shouldLaunch = { Self.asideIsRunning }
        do {
            return Self.result(try await runner.run(arguments))
        } catch {
            return .failure(.failed)
        }
    }

    // Aside also writes human-readable navigation messages to stdout. Accept one
    // complete, tagged record only, and never log stdout, stderr or a redirect URL.
    nonisolated static func result(_ command: CodexUsageService.CommandResult) -> Result<String, GeminiReadError> {
        if command.timedOut { return .failure(.timedOut) }
        if command.terminationStatus != 0,
           String(decoding: command.stderr, as: UTF8.self).contains("is not connected to the daemon") {
            return .failure(.profileDisconnected)
        }
        guard command.terminationStatus == 0, let output = String(data: command.stdout, encoding: .utf8) else {
            return .failure(.failed)
        }
        let lines = output.split(separator: "\n").filter { $0.hasPrefix("UR_GEMINI ") }
        guard lines.count == 1 else { return .failure(.failed) }
        return usageText(fromJSON: String(lines[0].dropFirst("UR_GEMINI ".count))) ?? .failure(.failed)
    }

    private struct Page: Decodable {
        struct Bar: Decodable { let c: String; let v: Double }
        let u: String
        let t: String?
        let b: [Bar]?
        let o: Double?
        let login: Bool?
    }

    nonisolated static func usageText(fromJSON json: String) -> Result<String, GeminiReadError>? {
        guard let page = try? JSONDecoder().decode(Page.self, from: Data(json.utf8)),
              let parts = URLComponents(string: page.u), parts.scheme == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443 else { return .failure(.failed) }
        if parts.host == "accounts.google.com" { return .failure(.authenticationRequired) }
        guard GeminiUsageURL.isUsagePage(page.u) else {
            if parts.host == "gemini.google.com", page.login == true,
               parts.percentEncodedPath.range(of: #"^(/u/[0-9]+)?/(app/?)?$"#, options: .regularExpression) != nil {
                return .failure(.authenticationRequired)
            }
            return nil
        }
        guard let body = page.t else { return .failure(.failed) }
        var text = GeminiAppUsageParser.normalize(body)
            .replacingOccurrences(of: "@@bar", with: "@ @bar")
            .replacingOccurrences(of: "@@loaded", with: "@ @loaded")
        for bar in page.b ?? [] {
            let context = bar.c.components(separatedBy: .newlines).joined(separator: " ")
            text += "\n" + GeminiAppUsageParser.barMarker + context + " = " + String(bar.v)
        }
        if let origin = page.o, origin > 0, origin.isFinite {
            text += "\n" + GeminiAppUsageParser.loadedMarker + String(origin / 1000)
        }
        // A sign-in link in the header can coexist with real quota. Retain all
        // other verification markers, including CAPTCHA and unusual traffic.
        let clean = text.replacingOccurrences(of: "sign in", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "ログイン", with: "")
        if case .reading = GeminiAppUsageParser.parse(clean) { return .success(clean) }
        if page.login == true { return .failure(.authenticationRequired) }
        return .success(text)
    }

    /// Runs inside the usage page; the Aside script and the headless reader share it.
    nonisolated static let pageFunction = #"""
    () => {
      const u = location.origin + location.pathname;
      if (location.origin === "https://accounts.google.com") return {u: location.origin};
      if (location.origin !== "https://gemini.google.com") return {changed: true};
      const usage = /^\/(u\/[0-9]+\/)?usage\/?$/.test(location.pathname);
      if (!usage && !/^\/(u\/[0-9]+\/)?(app\/?)?$/.test(location.pathname)) return {changed: true};
      if (!document.body || document.readyState !== "complete" ||
          document.querySelector('[aria-busy=true],progress:not([value])')) return {};
      const login = Array.from(document.querySelectorAll('a,button,[role=button]')).some(e =>
        e.getClientRects().length && (/^(sign in|ログイン|サインイン)$/i.test((e.innerText || "").trim()) ||
          (e.origin === "https://accounts.google.com" && /^\/(ServiceLogin|signin|v3\/signin)(\/|$)/i.test(e.pathname))));
      if (!usage) return {u, login};
      let t = document.body.innerText;
      const labels = Array.from(document.querySelectorAll('[aria-label]'), e => e.getAttribute('aria-label'))
        .filter(label => /^Google (Account|アカウント)[:：]/.test(label));
      if (labels.length === 1 && !/^Google (Account|アカウント)[:：]/m.test(t))
        t += "\n" + labels[0].replace(/\s+/g, " ");
      const b = [];
      for (const e of document.querySelectorAll('[role=progressbar],progress[value]')) {
        const progress = e.tagName === "PROGRESS";
        const value = parseFloat(e.getAttribute(progress ? "value" : "aria-valuenow"));
        const min = progress ? 0 : parseFloat(e.getAttribute("aria-valuemin") || "0");
        const max = parseFloat(progress ? e.getAttribute("max") || "1" : e.getAttribute("aria-valuemax") || "100");
        if (!(min <= value && value <= max && max > min)) continue;
        let c = e.getAttribute("aria-label") || "", p = e.parentElement;
        for (let i = 0; i < 4 && p; i++, p = p.parentElement) {
          const label = (p.innerText || "").trim();
          if (label) { c += " " + label; break; }
        }
        b.push({c: c.replace(/\s+/g, " ").slice(0, 60), v: Math.round((value-min)/(max-min)*1000)/10});
      }
      return {u, t, b, o: performance.timeOrigin, login, usage: true};
    }
    """#

    nonisolated static let script = #"""
    await (async () => {
      const deadline = Date.now() + 20000;
      const timeout = sleep(20000).then(() => null);
      const opening = openTab("https://gemini.google.com/usage", {waitUntil: "domcontentloaded"});
      const tab = await Promise.race([opening, timeout]);
      if (!tab) {
        await Promise.race([opening.then(late => closeTab(late)).catch(() => {}), sleep(5000)]);
        return;
      }
      try {
        let loginSince;
        while (Date.now() < deadline) {
          const result = await Promise.race([timeout, tab.evaluate(\#(pageFunction))]);
          if (!result || result.changed) return;
          loginSince = result.login ? (loginSince ?? Date.now()) : undefined;
          const quota = (result.t?.match(/[%％]/g) || []).length >= 2 || result.b?.length >= 2;
          // Early sign-in exit only on non-usage landing pages; /usage keeps polling for quota.
          if (result.u && (result.u === "https://accounts.google.com" || quota ||
              (!result.usage && Date.now() - loginSince >= 1000) || Date.now() + 600 >= deadline)) {
            console.log("UR_GEMINI " + JSON.stringify(result));
            return;
          }
          await sleep(500);
        }
      } finally {
        await closeTab(tab);
      }
    })()
    """#
}
