# UsageRings

A compact, floating macOS dashboard for AI usage limits. Keep remaining quota and reset times visible without relying on a menu bar item.

[日本語](README.ja.md)

## What it shows

- Remaining usage as colored rings, with session, weekly, or monthly windows when a provider reports them.
- A detail panel with reset times, account-separated limits, rate-limit notices, and provider errors.
- Horizontal or vertical layout, independent panel/bar zoom, light/dark appearance, and adjustable opacity.
- Local Claude Code rate-limit events. Account labels are hidden by default; optional labels are masked.

The dashboard refreshes about once a minute. Individual providers can cache results or back off after rate limits. Missing data is shown as unavailable; it is not a promise of unused quota. Some interface labels are currently Japanese.

## Providers and requirements

| Provider | Data source | Required setup |
| --- | --- | --- |
| OpenAI Codex | CodexBarCLI | CodexBar installed and its Codex provider configured |
| Claude Code | CodexBarCLI (`--source cli`); local Claude Code logs supplement limit notices | Claude Code signed in and readable by CodexBarCLI |
| Google Antigravity | CodexBarCLI (`--source cli`), which reads the official `agy -p /usage` report; no prompt is sent and no quota is spent | Antigravity CLI (`agy` 1.1.11 or later) installed and signed in |
| Z.ai / GLM Coding Plan | CodexBarCLI; Z.ai reset-ticket API for optional detail | CodexBar's Z.ai provider configured |
| MiniMax / Kimi | CodexBarCLI | The corresponding provider configured in CodexBar |
| DeepSeek | CodexBarCLI | DeepSeek configured in CodexBar; balance and usage details without a quota percentage |
| OpenDesign (Go) | OpenDesign control API, authenticated with the control key from the official app's AMR login | A signed-in OpenDesign app (or `od amr login`); shows the Design Plan 5-hour and 7-day windows |
| Grok | CodexBarCLI (`--source cli`), which reads the official Grok Build CLI billing report | Grok Build CLI (`grok`) installed and signed in |

Requires **macOS 14 or later**. Building requires Xcode Command Line Tools with **Swift 5.9 or later** and internet access to resolve the pinned Sparkle dependency. The command-line tools must be selected with `xcode-select`.

**CodexBarCLI is required for every section except OpenDesign: Codex, Claude, Antigravity, Grok, GLM, MiniMax, Kimi, and DeepSeek.** OpenDesign is read directly from its control API and never from CodexBarCLI. This version looks for it at `/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI`; it does not search `PATH` or offer a CLI-path setting. The CodexBar menu bar app does not need to stay open. Without it, every section reports the missing helper.

Antigravity, Grok, and Claude usage windows are read through CodexBarCLI with `--source cli`. For Claude, UsageRings first checks each profile with the official `claude auth status` command. A signed-out profile shows a sign-in indicator and skips the usage request. Other profiles keep their own readings. Claude's five-hour and weekly usage require a regular Claude Code login. The one-year token from `claude setup-token` authorizes model requests and lacks permission to read usage. UsageRings does not install those CLIs or provide an account-sign-in screen. Missing setup is reported in the panel.

Keys UsageRings reads: the Z.ai API key from CodexBar's `~/.config/codexbar/config.json` (or `~/.codexbar/config.json`) for GLM reset tickets, and the controlKey that the official OpenDesign app's AMR login stores in `~/.amr/config.json` (profile `prod`) for the OpenDesign Design Plan windows. Both are read per fetch and only sent to their own provider. For Claude reset tickets, the app reads the existing Claude Code OAuth login from the Keychain and sends one read-only GET to the fixed Anthropic usage endpoint, with redirects and cookies disabled. Ticket reads are at least 15 minutes apart per account; HTTP 429 respects a longer Retry-After and shows a rate-limit note instead of zero tickets. UsageRings stores no keys in the Keychain, uses no browser cookies or web sessions, and never asks for or reads your account passwords.

Optional GLM reset-ticket details use the default CodexBar configuration's global-region Z.ai API key. Custom config/API-host overrides and multiple token accounts are not supported by that detail reader.

Antigravity keeps accounts together within each model group by default. To split them, enable **Antigravityをアカウント別に表示** in the panel's **gear (Settings)** or the tab's **表示** menu. The panel, rings, and hover details update immediately; a single account keeps its existing display.

In **Settings → アカウント**, give each account a custom label, clear it, or hide/show the account. Custom labels appear in panel rows, ring tooltips, and detail cards independently of the masked account-name toggle. **Primary** limits that provider's collapsed rings to one account; the other visible accounts remain in the panel. The default is **すべて表示** (show all). A hidden or temporarily missing primary falls back to the first visible account, and hidden accounts remain editable in Settings. Labels save on Return or when leaving the field, then show the trimmed value (up to 80 characters). Preferences use provider-scoped SHA256 identifiers with a random per-install salt stored in local UserDefaults, never raw account IDs, emails, or credentials. Older identifiers migrate when the account is seen; matching identity aliases preserve choices when a source starts reporting an ID. After 90 days unseen, choices and Primary selections are archived outside the active preferences on a successful provider fetch; failed fetches never expire that provider’s choices. Legacy entries whose provider is unknown require a complete successful inventory before expiry. If a source supplies multiple accounts without stable identifiers, their settings are unavailable until the source reports an identifier.

Claude log profiles do not report a quota-account ID. Their **Claude logs A/B** limit notices remain separate from account rings, labels, visibility, and Primary selection, so response ordering cannot attach a log warning to the wrong account.

## Gemini app quota

Sign in to [Gemini](https://gemini.google.com/usage) yourself in the selected Aside browser profile, leave Aside running, and enable **Gemini の使用量を読む** in UsageRings. **Gemini · 5h** and **Gemini · Weekly** are separate from Antigravity. This optional feature reads through the Aside CLI first, with a dedicated Google Chrome profile as a fallback. There is no built-in Aside profile: set `geminiAsideProfileID` to the ID of the Aside profile that is signed in to Gemini, as described in the [recovery guide](docs/gemini-usage-recovery.md). Without it, only the Chrome fallback can read Gemini.

While your Mac is awake, UsageRings opens one temporary background tab through Aside and closes it after reading. It checks every five minutes, or every minute after Gemini app activity or a quota change. If Aside is closed or disconnected, UsageRings reads with a headless Google Chrome instead, once you have chosen **Gemini にサインイン…** in the menu, signed in yourself and closed that window. It never uses your everyday Chrome profile. Use **Gemini の読み取りを再試行** after signing in or to retry a failed check.

## Install from a release

1. Install CodexBar and sign in to the providers you want to see first (see [Providers and requirements](#providers-and-requirements)). UsageRings reads usage through CodexBarCLI.
2. Download the latest `UsageRings-<version>-developer-id.dmg` from the [Releases page](https://github.com/AkiGarage/usagerings/releases). If no release is listed yet, build from source below.
3. Open the DMG and drag UsageRings to your Applications folder, then open it.

Requires macOS 14 or later. Release DMGs are signed with a Developer ID and notarized by Apple. This version has no automatic updates; check the Releases page for new versions.

## Build and install

From the downloaded or cloned source directory:

```sh
swift build
swift test
./script/build_and_run.sh usagerings package
./script/build_and_run.sh usagerings package-verify
```

The package command creates `dist/UsageRings.app` without launching or installing it. Drag that app to your Applications folder, then open it. The source target remains named `CodexUsageWidget` for compatibility; launching the raw `swift run` executable is not the multi-provider app installation path.

Include the explicit `package` mode when building. Omitting the mode selects the legacy `run` behavior, which stops any running UsageRings app, replaces `~/Applications/UsageRings.app`, and launches it.

Local packages use ad-hoc signing by default. To use your own signing identity:

```sh
USAGERINGS_SIGN_IDENTITY='Your signing identity' ./script/build_and_run.sh usagerings package
```

This build command does not notarize or publish an app. Ad-hoc rebuilds can cause macOS to ask again for Keychain access.

## Optional remote Claude limits

Open the detail panel and click the **gear (Settings)**. Enable **Read remote Claude B limits over SSH**, then enter a hostname, SSH alias, or `user@hostname`. The default is **off**, with no host configured. The settings are stored locally under `claudeRateLimitSSHEnabled` and `claudeRateLimitSSHHost` in UserDefaults.

This optional reader supports a Linux host with Bash, GNU command-line tools, Python 3, and Claude B logs under `~/.claude-b/projects`. Set up SSH authentication and trust the host key yourself first. UsageRings uses noninteractive SSH, requires an already trusted host key, and polls at most once every five minutes. Host options, URLs, and port suffixes are not accepted; use an SSH alias for custom connection settings. Changes apply on the next refresh.

## Privacy

The optional Claude widget feed writes remaining percentages, reset times, availability and observation times by provider, window and account slot to `usagerings-widget.csv` in a local folder you choose, without account or device identifiers or network access by UsageRings for this feature.

Antigravity uses `antigravity_gemini` for the shared Gemini pool and `antigravity_claude_gpt` for the shared Claude/GPT pool. Each reports `session` (5 hours) and `weekly` per account. Missing quotas are marked `unavailable`.

UsageRings stores settings and display snapshots locally by default. The optional iPhone sync setting is off by default; when enabled, supported usage percentages, reset times and random device/account identifiers are sent to the user's private iCloud database. It does not send credentials, account names, logs or balances. CloudKit requires matching signing, entitlements and container configuration, which are not yet included in this build. It has no UsageRings-hosted account, analytics service, or HTTP/LAN server.

Fetching current usage still requires network access: CodexBarCLI communicates with its providers, the local authenticated proxy brokers provider requests, GLM reset-ticket details contact Z.ai directly, and OpenDesign usage readings go to `amr-api.open-design.ai` with the stored control key. Enabling remote Claude monitoring adds SSH traffic to the host you configure.

Local Claude monitoring reads bounded recent log tails from `~/.claude/projects`, `~/.claude-a/projects`, and `~/.claude-b/projects`. Remote monitoring returns filtered quota-event text, timestamps, and model identifiers. Local Codex display snapshots are written to `~/Library/Application Support/CodexUsageWidget-Multi/` and a per-user `UsageRings` folder inside the macOS per-user temporary directory (`$TMPDIR`, mode 0700; files 0600), which also holds a provider/window diagnostic JSON file. This version writes nothing to the shared `/private/tmp`; files left there by older builds are not removed automatically. If remote Claude monitoring over SSH fails, the separate "Claude logs B" notice shows a short reason without host details. Treat these files as personal usage information and sanitize logs or screenshots before sharing them.

## A lighter app bundle

The maintainer's reference app-bundle comparison is **CodexBar: 163 MB** versus **UsageRings: 7.3 MB**. These are on-disk bundle sizes from a particular build, not RAM measurements or a guarantee for every build. The UsageRings figure excludes the still-required CodexBarCLI installation and the provider CLIs (agy, grok, claude) it reads through. UsageRings focuses on the floating display and does not replace CodexBar's broader account-management features.

## Screenshots

All screenshots use built-in demo data (dark appearance, bar zoom 200%).

| Collapsed bar | Hover detail |
| --- | --- |
| ![Collapsed ring bar](docs/images/collapsed-bar.png) | ![Hover detail card](docs/images/hover-detail.png) |

![Detail panel](docs/images/panel.png)

Reset tickets are listed one per line with their expiry and time left:

![Reset tickets](docs/images/reset-tickets.png)

## Contributing and license

See [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), and the [Code of Conduct](CODE_OF_CONDUCT.md). Licensed under the [MIT License](LICENSE), copyright AkiGarage. Third-party dependencies retain their own licenses.
