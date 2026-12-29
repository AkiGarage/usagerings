# Recover Gemini app quota in UsageRings

**Gemini · 5h** and **Gemini · Weekly** come from [Gemini usage](https://gemini.google.com/usage). Antigravity has its own model pool. The only reader is Aside. The old `geminiReadEngine` preference is ignored and no previous browser session is migrated or cleaned up.

## Check the running installation

1. Confirm which UsageRings executable is running. Both `/Applications` and `~/Applications` may contain a copy. Check provider visibility and **Gemini の使用量を読む** in the menu.
2. Open Aside yourself and make sure the intended local profile can display both percentages. There is no built-in default profile, so set the profile ID (step 3) before the first read. Run `aside host profiles --host local` while Aside is running to check the profile ID and connection. A connected Aside profile does not prove that Google is signed in.
3. Set the profile with `defaults write com.akigarage.usagerings geminiAsideProfileID -string '<local-profile-id>'`. Substitute the actual ID. The reader checks `asideCLIPath` first if set, then `~/.aside/cli/Aside CLI.app/Contents/MacOS/aside`, then `~/.local/bin/aside`. If needed, set `defaults write com.akigarage.usagerings asideCLIPath -string '/absolute/path/to/aside'` to the trusted CLI executable.
4. Use **Gemini の読み取りを再試行**. A manual refresh has a 20-second minimum gap. Check both rows and the next automatic update on the actual app.

## Interpret the status

- **Aside が起動していません** means the reader is waiting for the local Aside GUI. It skips the CLI while the browser is closed. A stale value is the previous observation.
- **サインイン** or **本人確認** means Google redirected to authentication, showed a signed-out landing page or requested verification. Sign in manually in the selected Aside profile, then retry. UsageRings never automates sign-in. Authentication halts block widget export immediately and are retried after an hour.
- **未設定** means `geminiAsideProfileID` is empty (step 3 above); nothing is read until it is set. This is not a transient failure and is not retried by itself beyond the normal cadence.
- A closed or diverted tab, missing CLI, timeout, or CLI error is temporary. Check the profile and executable, then wait for the next cycle or retry. Leave other agents’ tabs and sessions alone.

The reader uses one short-lived `aside repl` process per check. Its script opens its own background tab, polls for up to 20 seconds, and closes that tab in `finally`. The parent terminates and reaps a stalled CLI after a 45-second timeout. No existing tab is attached or enumerated. The normal interval is five minutes while the Mac is awake, including display sleep. Gemini.app activity or a quota change shortens it to one minute for ten minutes. System sleep cancels the current check.

## Aside is disconnected

Closing every Aside window leaves the app running but disconnects all of its profiles from the daemon (**Aside が切断中**). UsageRings then asks the running app to re-open, without activating it, waits three seconds and reads once more. Aside can still come to the front; UsageRings then returns to the previous app, and does nothing if you have already moved elsewhere.

- Automatic attempts need two minutes without keyboard or mouse input and happen at most once an hour; a successful read restores the allowance. **Gemini の読み取りを再試行** or a manual refresh tries once regardless.
- Nothing is opened while Aside is not running, for sign-in or timeout failures, or after sleep, turning reading off or quitting. Never start the Aside executable or a second instance: that stops the shared daemon.
- Turn it off with `defaults write com.akigarage.usagerings geminiAsideAutoReconnect -bool false`.
- The unified log records only `asideReconnectRequested` and `asideReconnected` (category `gemini`).

To recover by hand, run `open -g -b at.studio.AsideBrowser`.

## Verify freshness

`defaults read com.akigarage.usagerings geminiAppLastReadAt` shows an attempt time. Check each row’s `observed_at` and `reset_at` in the widget CSV separately. Cache v2 keeps independent timestamps through restarts. A partial read retains an omitted window only for the same explicitly identified account, until reset. Legacy observations expire within ten minutes. Temporary failures keep eligible values. Disabling reading or an authentication halt blocks export until a fresh successful read.

Run `swift build`, `swift test --jobs 2` and `./script/lint.sh` offline. With explicit live access and the intended local Aside profile signed in, run `USAGERINGS_LIVE_GEMINI_ASIDE=1 swift test --jobs 2 --filter GeminiAsideReaderTests/testLiveAsideQuota`. This reads through the production reader without installing or launching UsageRings. Record both percentages, any focus change and remaining CLI processes. Deployment verification also requires the actual app display and a subsequent automatic refresh.
