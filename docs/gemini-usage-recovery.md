# Gemini quota display: recovery runbook

## Scope

Gemini app quota (Gemini · 5h / Gemini · Weekly) missing, stale, or stuck at an authentication/error page. It is separate from the Gemini model pool within Antigravity. This is an application recovery procedure, not an authentication workaround.

## Fast path: diagnose before rebuilding

1. Identify the active Mac and running app. `/Applications/UsageRings.app` and `~/Applications/UsageRings.app` may both exist. Check the running executable path; do not assume a build was installed.
2. Confirm Gemini reading and provider visibility are enabled. Inspect only app-specific state: `geminiAppReadingEnabled`, `geminiAppLastReadAt`, `geminiAppHalted`, `geminiAppLastReading`, `multiProviderVisibilityV1` (domain `com.akigarage.usagerings`). An old cached quota does not prove a fresh read; do not present it as current.
3. Inspect the app's recent Gemini diagnostic log: `log show --last 3h --style compact --predicate 'process == "UsageRings" AND category == "gemini"'`. A generic bridge failure is not proof of a Google logout; a dedicated-tab authentication redirect is not proof the user's normal Chrome session is logged out.
4. If the installed version contains the repaired retry action, use UsageRings' own context menu **Gemini の読み取りを再試行** once. This replaces only its verified hidden, single-tab worker and reads the normal usage page. Do not close, reload or navigate the user's visible/multi-tab windows. Never automate login, bypass verification, alter browser permissions, or extract credentials. If actual authentication/verification still blocks the freshly created worker, stop and request the specific user action only then.
5. Check that the fresh cache contains both Gemini · 5h and Gemini · Weekly, the observation timestamp advances, and the halt is cleared. Confirm the actual running app's display, not a demo or another provider's Gemini pool. Let the next normally spaced automatic read occur and verify its new observation time and successful log. Active cadence may be one minute and quiet cadence five minutes. Screen sleep stops reads. After 15 minutes without input, reads pause unless the widget CSV is enabled. In that case, the app checks only an existing verified hidden worker every five minutes. It cannot recreate a missing worker while idle.
6. In the widget CSV, check each Gemini window’s `observed_at` and `reset_at`. Cache version 2 tracks each window’s observation and reset independently, including across partial reads and restarts. A partial read keeps an omitted window only when both readings identify the same Google account. This also applies to older caches. While the Mac is awake, the feed clears each percentage at reset. Older caches expire after ten minutes at the latest. Turning off reading or a halt for authentication or permission makes the rows unavailable immediately. They remain unavailable through retries until a new successful read. A recent CSV file timestamp or an `available` row alone does not establish freshness.

## If the installed code is old or a regression remains

- Inspect `Sources/CodexUsageWidget/Services/GeminiAppUsage.swift` (dedicated-window selection, read policy, monitor, retry) and `Sources/CodexUsageWidget/App/AppDelegate.swift` (retry action).
- `GeminiDedicatedWindow.candidateRank` must prefer valid hidden workers over drifted duplicates; visible user windows must not be modified. `GeminiAppUsageMonitor.recreateWindow` must actually replace the verified hidden worker on explicit retry, not merely open one if absent. Generic bridge failure should retry at normal bounded cadence, whereas genuine authentication/verification and permission failures remain guarded. Keep safe cache expiry and stale labels.
- Regression tests reside in `Tests/CodexUsageWidgetTests/GeminiAppUsageTests.swift`; run `swift test --filter 'Gemini|ProviderVisibility|RingVisibility' --jobs 2` and `./script/lint.sh`. Run the full offline suite when appropriate; do not enable opt-in live-provider test flags. Use `./script/build_and_run.sh usagerings --package` and `./script/verify_app_bundle.sh dist/UsageRings.app` for a local signed package. Remote CI is not required for an authorized local-only recovery.
- Check existing and new signing requirements before replacing. Back up the existing app, stop only UsageRings, install the same verified bundle in the actual launch location and any existing user Applications copy, verify matching executable hashes/signatures, and launch the intended copy. Preserve other settings. Retest the real app and automatic refresh.
- OpenDesign can be hidden through the existing persistent provider visibility preference rather than deleting the provider for every user. Respect the user's configured visibility.
- Do not overwrite a known-good locally deployed fix with an older upstream checkout. Confirm branch, commit, workspace and installed executable first; retain the local repair until integrated with authorization.

## Completion evidence

A successful compile is not sufficient. Record fresh cache timestamp and two quota windows, visible Gemini status without stale/error label, next automatic successful update, process/bundle identity, relevant regression-test result, and remaining limitations.

For original incident evidence and the specific fleet/local branch history, use shared Obsidian search: `UsageRings Gemini 専用タブ 認証リダイレクト`. The code in the repository is authoritative for current behavior; the Obsidian note is the historical incident record.
