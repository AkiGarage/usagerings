# Changelog

## Unreleased

- Recover Gemini readings after all Aside windows are closed: ask the running Aside to re-open (after two minutes without input, at most hourly; a manual retry tries at once), then read again. Disable with `geminiAsideAutoReconnect`.
- Refresh the dashboard and widget CSV as each provider responds, and keep scheduled updates active while the Mac is awake.
- Preserve the original observation time in the widget CSV during temporary failures, including Claude login check timeouts. Retained readings expire at reset or after five hours, whichever comes first.
- Antigravity: while a pool's weekly limit is used up, show the 5-hour limit as not applicable in the panel and rings, and write `not_applicable` (instead of `unavailable` or a percentage) to the widget CSV.
- Widget CSV: after a temporary failure, Antigravity `not_applicable` rows and rows that have a percentage but no reset time are kept (until the weekly reset or five hours), and Claude CLI windows without a reset time are kept until the cache age limit. Hiding Antigravity now removes its rows from the CSV, as for other hidden providers.
- Gemini: an unset `geminiAsideProfileID` is shown as "未設定" with a pointer to the setup instructions (never a retry message). The minimum gap between reads (reset retries and manual refresh) and the authentication halt time now count from the end of a read, and a reset that passes during a read is not exported as current. If Aside quits during a read, the status says it is not running.

## 0.0.1 — initial public release

- Introduce UsageRings, the multi-provider macOS floating usage dashboard for Codex, Claude Code, Antigravity, GLM Coding Plan, and Grok.
- Provide compact rings, reset-time details, account-separated usage, and appearance/layout controls.
- Make remote Claude B monitoring opt-in, with a configurable SSH host in Settings.
- Default local app builds to ad-hoc signing; support `USAGERINGS_SIGN_IDENTITY` for a custom identity.
- Include public contribution guidance and a macOS build/test workflow.
- Distribute as a Developer ID–signed, Apple-notarized DMG (`UsageRings-0.0.1-developer-id.dmg`) on the GitHub Releases page.
- Require macOS 14 or later and CodexBar (CodexBarCLI), which must be installed and signed in separately.
- No in-app automatic updates in 0.0.1: the update feed is not configured, so check the Releases page for new versions.

The source target retains its historical `CodexUsageWidget` name. The packaged app uses `com.akigarage.usagerings` and can copy existing settings once from the legacy multi-provider app. Remote SSH monitoring requires the new explicit opt-in and a configured host.
