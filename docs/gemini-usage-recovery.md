# Recover Gemini app quota in UsageRings

**Gemini · 5h** and **Gemini · Weekly** come from [Gemini usage](https://gemini.google.com/usage). Antigravity has its own model pool. UsageRings reads them through Aside first. When Aside cannot read, it falls back to a headless Google Chrome on a profile that only UsageRings uses. The old `geminiReadEngine` preference is ignored; your everyday Chrome profile is never used.

## Quick fix

1. Open the UsageRings menu and choose **Gemini にサインイン…**. A Chrome window opens on the dedicated profile (Google Chrome must be installed).
2. Sign in with the same Google account that you use for Gemini.
3. **Quit that Chrome completely**: press `⌘Q` in it, or use Dock → Quit. Closing the window with × or `⌘W` may not be enough (see [Sign-in finished but Gemini stays stale](#sign-in-finished-but-gemini-stays-stale)). Your everyday Chrome is a separate process and can stay open.
4. UsageRings reads once when that Chrome exits. If the rows do not change, choose **Gemini の読み取りを再試行** or wait for the next automatic read.
5. Check both rows, then check that they update again after about five minutes.

You do this once. After that, readings continue while Aside is disconnected or closed, until Google asks you to sign in again. To restore the preferred path, open Aside and use **Gemini の読み取りを再試行**.

The rest of this page is for diagnosis.

## Check the running installation

1. Confirm which UsageRings executable is running. Both `/Applications` and `~/Applications` may contain a copy. Check provider visibility and **Gemini の使用量を読む** in the menu.
2. Open Aside yourself and make sure the intended local profile can display both percentages. There is no built-in default profile, so set the profile ID (step 3) before the first read. Run `aside host profiles --host local` while Aside is running to check the profile ID and connection. A connected Aside profile does not prove that Google is signed in.
3. Set the profile with `defaults write com.akigarage.usagerings geminiAsideProfileID -string '<local-profile-id>'`. Substitute the actual ID. The reader checks `asideCLIPath` first if set, then `~/.aside/cli/Aside CLI.app/Contents/MacOS/aside`, then `~/.local/bin/aside`. If needed, set `defaults write com.akigarage.usagerings asideCLIPath -string '/absolute/path/to/aside'` to the trusted CLI executable.
4. Use **Gemini の読み取りを再試行**. A manual refresh has a 20-second minimum gap. Check both rows and the next automatic update on the actual app.

## How the fallback works

- Each read tries Aside first. The headless Chrome starts only after Aside fails or is not running.
- The headless Chrome is not started until a sign-in Chrome has exited. If that first read finds you signed out, nothing more is started until you sign in again. A sign-in that was once confirmed by real quota and later expires is retried hourly.
- When only the fallback needs a sign-in, Aside is still tried every cycle and the last values stay. A halt happens only when Aside itself asks for authentication and the fallback cannot read either. A manual retry always tries both.
- A fallback page from a different Google account than the saved reading is rejected. An account can be compared only when the page shows its account label.
- The profile is `~/Library/Application Support/UsageRings/GeminiSession` (mode 0700). UsageRings does not copy or decrypt cookies, automate sign-in or disguise headless mode. The sign-in window has no debugging connection; the headless read uses a private pipe, not a network port.
- Chrome is started for one read with `--headless=new --remote-debugging-pipe` and closed afterwards. Cancel, system sleep, quit and the 25-second deadline also close it.
- The fallback must stay on the Google Chrome executable with its own profile. Do not replace it with Aside's executable plus `--headless=new`: in a test on 2026-12-22, the shared Aside daemon stopped when that second instance exited, which disconnected every Aside profile until the daemon restarted.

## Sign-in finished but Gemini stays stale

Seen on a real Mac on 2026-12-22. After sign-in, the window was closed but the dedicated Chrome stayed in the Dock. Gemini kept its old value and an Aside disconnection message. Quitting that Chrome with `⌘Q` and choosing **Gemini の読み取りを再試行** restored the reading.

- **Why it blocks:** the sign-in ends only when the Chrome process exits. Until then `isSigningIn` stays true and `session.isAvailable` is false, so the fallback is skipped and the Aside error is the one shown. A retry does not end the sign-in: it reads only through Aside, and does nothing if Aside is not running. Choosing **Gemini にサインイン…** again is ignored.
- **After restarting UsageRings:** `isSigningIn` is reset, but if that Chrome is still running, its `SingletonLock` on the profile makes each fallback read fail. The remedy is the same: quit that Chrome.
- **Known gap:** `watchSignIn` is meant to end Chrome by itself within about a second of the last window closing. It did not do so here, and the cause is not confirmed. One candidate is that it lists windows with `.optionAll`, which includes off-screen ones, so a hidden Chrome window would count as still open. Until this is fixed, treat `⌘Q` as a required step.

## Read the failure log

Every failed Gemini read adds a fixed kind to the fetch failure log (`fetch-failures.log`), at most once an hour while unchanged: `asideDisconnected`, `asideFailed`, `asideNotRunning`, `asideSignInRequired`, `timedOut`, `headlessSignInRequired`, `accountMismatch`, `signInWindowFailed`, `blocked`, `pageError`, `unreadable`. No URL, page text or CLI output is written. A read that succeeds through the fallback is not a failure.

## Interpret the status

- **Aside が起動していません** means Aside is closed and the fallback is not set up. It skips the CLI while the browser is closed. A stale value is the previous observation.
- **Aside が切断中** means the Aside profile is not connected to its daemon. Reconnect it in Aside. Never launch Aside's executable from a script: a second instance stops the shared daemon. If you have just signed in to the fallback, first make sure the dedicated Chrome has quit.
- **Aside の読み取りに一時失敗** can also mean that the fallback failed while Aside was closed.
- **予備の Chrome でサインインが必要** or **別のアカウント**: use **Gemini にサインイン…** with the right account.
- **サインイン** or **本人確認** means Google redirected to authentication, showed a signed-out landing page or requested verification. Sign in manually in the selected Aside profile, then retry. UsageRings never automates sign-in. Authentication halts block widget export immediately and are retried after an hour.
- A closed or diverted tab, missing CLI, timeout, or CLI error is temporary. Check the profile and executable, then wait for the next cycle or retry. Leave other agents’ tabs and sessions alone.

The Aside path uses one short-lived `aside repl` process per check. Its script opens its own background tab, polls for up to 20 seconds, and closes that tab in `finally`. The parent terminates and reaps a stalled CLI after a 45-second timeout. No existing tab is attached or enumerated. The normal interval is five minutes while the Mac is awake, including display sleep. Gemini.app activity or a quota change shortens it to one minute for ten minutes. System sleep cancels the current check.

## Verify freshness

`defaults read com.akigarage.usagerings geminiAppLastReadAt` shows an attempt time. Check each row’s `observed_at` and `reset_at` in the widget CSV separately. Cache v2 keeps independent timestamps through restarts. A partial read retains an omitted window only for the same explicitly identified account, until reset. Legacy observations expire within ten minutes. Temporary failures keep eligible values. Disabling reading or an authentication halt blocks export until a fresh successful read.

Run `swift build`, `swift test --jobs 2` and `./script/lint.sh` offline. With explicit live access and the intended local Aside profile signed in, run `USAGERINGS_LIVE_GEMINI_ASIDE=1 swift test --jobs 2 --filter GeminiAsideReaderTests/testLiveAsideQuota`. This reads through the production reader without installing or launching UsageRings. Record both percentages, any focus change and remaining CLI processes. Deployment verification also requires the actual app display and a subsequent automatic refresh.
