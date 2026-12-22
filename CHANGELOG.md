# Changelog

## Unreleased

- Keep reading the Gemini app quota with a headless Google Chrome on a dedicated profile when Aside is closed or disconnected. Choose **Gemini にサインイン…** once to enable it. Gemini read failures are now recorded in the fetch failure log.
- Refresh the dashboard and widget CSV as each provider responds, and keep scheduled updates active while the Mac is awake.
- Preserve the original observation time in the widget CSV during temporary failures, including Claude login check timeouts. Retained readings expire at reset or after five hours, whichever comes first.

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
