# DialogGuard: Denying Unattended macOS Dialogs After a Timeout — Feasibility Findings and Design Notes

Chinese: [dialog-guard.md](dialog-guard.md)

> Status: phase 1 (TCC permission dialogs) and phase 2 (Gatekeeper: run confirmation + Internet-download confirmation) are implemented and tested end-to-end on real hardware
> Version: 1.0.0 (author lihuu, MIT)
> Code: `init.lua` (Spoon entry) + `lib/dialogguard/` (9 modules) + `tests/` (pure-Lua unit tests)
> Entry point: `hs.loadSpoon("DialogGuard")` + `spoon.DialogGuard:start({...})` in your `~/.hammerspoon/init.lua`
> Test environment: MacBook Pro (Apple Silicon) / macOS 27.2 (26B118) / Hammerspoon 1.1.1 / system language en-US
> Test date: 2026-10-22 (throwaway probe apps were used for the experiments and are not committed)

---

## 1. Conclusion

**Hammerspoon can reliably take over three classes of macOS system dialogs on an unattended Mac: TCC file-access confirmations, Gatekeeper run confirmations ("damaged" / "not verified"), and Gatekeeper Internet-download confirmations ("Are you sure you want to open it?").**
After waiting **15 seconds** with no human response, it clicks the safest deny/cancel button in the dialog, then re-captures the window to **confirm the dialog is really gone** before reporting success.

It solves "a background task is stuck forever behind a dialog nobody clicks" — not "bypassing the OS security model".

| Goals | Non-goals |
|-------|-----------|
| Stop a dialog from blocking an unattended task indefinitely | Not bypassing TCC / Gatekeeper, not elevating privileges, not disabling SIP, not touching the TCC database |
| Click only deny/cancel buttons | **Never** clicks "Allow", "Open", "Open Anyway", or "Move to Trash" |
| Re-check before clicking, verify after clicking | Does not guarantee the requester fails correctly or retries |
| Structured logs for post-mortems | Does not handle ordinary app dialogs, file pickers, password prompts, or notification banners |

Capability overview (details in §2):

| Dialog | Handled | Action |
|--------|---------|--------|
| TCC file access (Documents / Desktop / Downloads) | ✅ verified | Clicks `Don’t Allow` (deny) |
| Gatekeeper "is damaged" variant | ✅ verified | Clicks `Cancel` |
| Gatekeeper "not verified / Not Opened" variant | ✅ verified (this variant's button is `Done`) | Clicks `Done` (no Cancel) |
| Gatekeeper Internet-download confirmation ("Are you sure you want to open it?") | ✅ verified | Clicks `Cancel` (**never `Open`**) |
| Other TCC prompts (microphone / camera / screen recording / local network / Bluetooth, etc.) | ⚠️ handled as `tcc` when the text matches; not individually verified | Clicks a deny-type button |
| Automation (AppleEvents) TCC | ❓ not verified (the test app was silently denied; no dialog appeared) | — |
| Ordinary app dialogs / notifications / file pickers / password prompts | ❌ not handled | Skipped (debug `skip`) |

---

## 2. Phase 1: feasibility findings (the important part)

### 2.1 Capability matrix

| Dialog type | Discovery | AX readable | Button location | Click and result |
|-------------|-----------|-------------|-----------------|------------------|
| **TCC file access**<br>(Documents / Desktop / Downloads all verified) | ✅ `hs.window.filter`'s `windowCreated` fires (appName = `UserNotificationCenter`) | ✅ `role=AXWindow`, `subrole=AXSystemDialog`, `desc="alert"`; body text lives in `AXStaticText`'s `AXValue` | ✅ `Don’t Allow` (U+2019 curly apostrophe, identifier `action-button-2`), `Allow` (`action-button-1`), `Help` | ✅ Window disappeared within ~1.5s of `AXPress`; the requester's `opendir` returned NULL with `errno=1` (EPERM) and execution continued → **the denial really took effect** |
| **Gatekeeper "is damaged"**<br>(ad-hoc signed + quarantine) | ⚠️ **`hs.window.filter` cannot see it**; it is present in `hs.window.allWindows()` / `app:allWindows()`; an AX observer on `CoreServicesUIAgent` receives `AXWindowCreated` / `AXFocusedWindowChanged` | ✅ Same shape: `subrole=AXSystemDialog`, `desc="alert"`, body contains `… is damaged and can’t be opened. You should move it to the Trash.` | ✅ `Move to Trash` (`action-button--992`), `Cancel` (`action-button--998`), `Help` | ✅ Window disappeared after `AXPress` on `Cancel`; the blocked process never started |
| **Gatekeeper "not verified / Not Opened"**<br>(unsigned x86_64 + quarantine) | ✅ Same host, `CoreServicesUIAgent`; observed via `allWindows` / AX (the observer event for this variant was not recorded separately) | ✅ Body: `“GKX86” Not Opened` + `Apple could not verify … is free of malware …` | ✅ `Move to Trash`, `Done` (`action-button--997`), `Help`; **no `Cancel`** | ✅ The safe exit is `Done`; `AXPress` on `Done` produced `result_success` within 2s, window gone, blocked process never started, `Move to Trash` untouched |
| **Gatekeeper Internet-download confirmation**<br>(notarized third-party app + ditto to a new path + quarantine) | ⚠️ Same host, `CoreServicesUIAgent`; uses the AX observer / `allWindows()` path (filter visibility was not separately verified) | ✅ `subrole=AXSystemDialog`, `desc="alert"`; body: `… is an app downloaded from the Internet. Are you sure you want to open it?` and `Apple checked it for malicious software and none was detected.` | ✅ `Cancel` (`action-button--998`), `Open` (`action-button--997`), `Help` | ✅ Window disappeared after `AXPress` on `Cancel`; the test app never started (`Open` untouched); with a timeout=5 test instance: `detected` → `action` → `result_success` 1s later (`attempts=1`) |

Two direct conclusions:

1. **Relying on `hs.window.filter` alone misses Gatekeeper.** TCC dialogs are caught by the filter, but Gatekeeper dialogs are not in `hs.window.visibleWindows()`, and `filter:getWindows()` does not include them either, so no `windowCreated` event is emitted; an AX observer is required.
2. **The return value of `performAction("AXPress")` cannot be used as proof of success.** In the successful runs the return value was often an element that immediately went invalid (`*element invalid*`), so "did it really close?" is always answered by re-capturing the window after the click.

### 2.2 Not verified / not verifiable (do not treat as supported)

| Item | Actual situation |
|------|------------------|
| **Automation (AppleEvents) TCC dialog** | An ad-hoc test app sent an AppleEvent to Finder; the system **showed no dialog** and returned `-1743` (`Not authorized to send Apple events to Finder.`). Whether this type shows a visible dialog or can be driven through AX is not verified |
| **Chinese UI wording** | Not tested (the test machine's primary language is en-US). The code contains both English and Chinese phrases; needs review on a Chinese system |
| **Lock screen / login window / fast user switching** | Not tested (to avoid locking a machine in use). Hammerspoon only runs inside a logged-in graphical session; while the screen is locked, AX queries and dialog display are both unreliable |
| **Clicking "Allow" / "Open"** | Never clicked by design, and no verification is needed |
| **Other macOS versions** | Verified only on macOS 27.2. System wording and button names change across releases; the phrase lists need maintenance |

### 2.3 Negative samples (dialogs that must not be touched)

The following windows were all classified as `app_dialog` / `not_dialog` during testing — **no timer, no click** (debug `skip`):

- 4 `AXDialog`s from MenuBarAgent (menu-bar widgets)
- ChatGPT's `AXDialog`, Cua Driver's `AXDialog`
- Notification Center's `AXSystemDialog` (Bedtime Reminder notification content)
- All ordinary windows (`AXStandardWindow`)

This shows that the conservative rule "owner + text condition + button allowlist" produced no false positives on common interfering windows.

---

## 3. Architecture and workflow

### 3.1 Flow

```text
window-created events / AX notifications / 5s low-frequency sweep
        │
        ▼
   watcher (discovery) ──► ax.snapshot (flattened to a plain Lua table; non-dialogs dropped)
        │
        ▼
   classify (kind + evidence)
        │
        ├── not_dialog / app_dialog ──────────────► skip (no timer; logged once per key)
        │
        ▼ tcc_file_access / tcc / gatekeeper
   policy.decide (deny / cancel / none)
        │
        ├── none (no safe button / ambiguous buttons) ─► skip
        │
        ▼
   manager creates a timer (timeout=15s; deduplicated per key)
        │
        ├── user handles it first ────────────────► closed_pending (cancel timer, no click)
        │
        ▼ on timeout
   ax.capture re-captures the snapshot
        ├── window gone ─────────────────────────► closed_before_timeout
        ├── fingerprint changed ─────────────────► aborted_changed
        ├── classify/decide now differs ─────────► aborted_policy_changed
        │
        ▼ all three checks pass
   AXPress (original title + unique + enabled)
        ├── failure ─────────────────────────────► press_failed
        ▼
   verify: re-capture after 1.0s, up to 2 attempts
        ├── window gone ─────────────────────────► result_success
        └── still there ─────────────────────────► result_unknown
```

### 3.2 Module responsibilities

| Module | Responsibility |
|--------|----------------|
| `init.lua` (Spoon entry) | Declares name / version / author / homepage / license; adds `lib/` to `package.path`; wraps `start` / `stop` / `status` / `isRunning` |
| `lib/dialogguard/init.lua` | Assembles config / log / manager / watcher / probe, start/stop, exposes `_G.dialogguard` |
| `lib/dialogguard/config.lua` | Defaults + shallow merge (`nil` does not override); pure data, never touches `hs.*` |
| `lib/dialogguard/ax.lua` | AX adapter: window → `snapshot`, click by **exact title**, compute fingerprints; reads only `AXStaticText`, skips text-field values |
| `lib/dialogguard/watcher.lua` | Three-layer discovery + close events, hands windows to the manager |
| `lib/dialogguard/classify.lua` | `snapshot` → `kind` + `evidence` (pure function, unit-testable) |
| `lib/dialogguard/policy.lua` | `kind` + button list → `action` / `buttonTitle` (pure function, allowlist) |
| `lib/dialogguard/manager.lua` | State machine: timer, re-check at timeout, click, verify, dedup (pure logic, dependency injection) |
| `lib/dialogguard/log.lua` | One-line structured logs + 200-entry in-memory ring buffer + optional file append |
| `lib/dialogguard/probe.lua` | Read-only Console diagnostics (never clicks anything) |
| `tests/` | Pure-Lua unit tests (fake clock + stubbed dependencies, no Hammerspoon) |

`start()` is idempotent (repeated calls return the same instance); `stop()` shuts down the watcher and all timers.

---

## 4. Three-layer discovery (why the filter is not enough)

| Layer | Mechanism | Covers | Notes |
|-------|-----------|--------|-------|
| 1 | `hs.window.filter` (`windowCreated` / `windowDestroyed`) | Ordinary app dialogs, TCC dialogs | The filter observers use `visible = true`, so only "visible windows" produce events |
| 2 | `hs.axuielement.observer` (`AXWindowCreated` / `AXFocusedWindowChanged` on system agents) | **Gatekeeper dialogs** | This is the key to catching Gatekeeper; observers are attached when an agent launches (via `hs.application.watcher`) and detached on termination |
| 3 | `hs.timer` low-frequency sweep (default 5s) | Fallback | Catches events the observers missed, dialogs that already existed before Hammerspoon started/reloaded, and handles "window gone → `close(key)`" |

Real-hardware evidence for "why the filter alone is not enough":

- TCC dialog: the filter's `windowCreated` fires (appName = `UserNotificationCenter`); `hs.application.watcher` also sees that agent start.
- Gatekeeper dialog: present in `hs.window.allWindows()` / `app:allWindows()`, but **not** in `hs.window.visibleWindows()`, and not in `filter:getWindows()` → no filter event, so a filter-only design would miss it entirely.

Watched host processes (matched by both process name and bundle id, because some system agents expose no readable bundle id):

| Process | Bundle id | Findings so far |
|---------|-----------|-----------------|
| `UserNotificationCenter` | `com.apple.usernotificationcenter` | Hosts TCC permission dialogs; verified |
| `CoreServicesUIAgent` | `com.apple.coreservices.uiagent` | Hosts Gatekeeper dialogs; verified |
| `tccd` | `com.apple.tccd` | On the watch list; no window observed in this phase |
| `SecurityAgent` | `com.apple.securityagent` / `com.apple.securityagent.notification` | On the watch list; no window observed in this phase |

---

## 5. Classification and safety rules

### 5.1 Classification (classify)

Classification looks only at the window `subrole`, the owner (appName / bundleID), and text phrases — **not button labels**. Text is normalized first: lowercased, typographic quotes (`’‘“”` etc.) mapped to ASCII quotes, whitespace collapsed. That way the real button title `Don’t Allow` (U+2019) and ASCII `Don't Allow` both normalize to `don't allow`.

| kind | Condition | Follow-up |
|------|-----------|-----------|
| `not_dialog` | `subrole` is not `AXDialog` / `AXSystemDialog` / `AXSheet` (including nil, `AXStandardWindow`) | Skip |
| `gatekeeper` | Is a dialog, **and the owner is `CoreServicesUIAgent`, and the text matches a Gatekeeper phrase** (both required) | Cancel / Done |
| `tcc` | Is a dialog, **and the owner is a TCC-related process or the text matches a permission phrase** (either is enough) | Deny |
| `tcc_file_access` | `tcc` as above, plus the text contains a folder keyword (`files in your` / `folder` / 桌面 / 文稿 / 下载) | Deny |
| `app_dialog` | Is a dialog, but no target phrase matched | Skip (not handled by default) |

Phrases used by classification (substring match after normalization; English and Chinese both present):

- Gatekeeper: `cannot be opened because the developer cannot be verified`, `is damaged and can't be opened`, `apple cannot check it for malicious software`, `are you sure you want to open it`, `are you sure you want to run it`, `could not verify`, `cannot be verified`, `is free of malware`, `not opened`, `unidentified developer`, `确定要打开它吗`, `确定要运行它吗`, `无法打开`, `身份不明的开发者`, `已损坏`, `无法验证`, `无法检查`, `未打开`.
- TCC: `would like to access data from other apps`, `would like to access`, `wants to access`, `would like to control`, `would like to record` (screen recording), `would like to find and connect` (local network), `would like to use bluetooth` (Bluetooth), `想要访问`, `想访问`, `想要控制`, `想要使用`, `想要录制`, `想要查找并连接`, `想要使用蓝牙`.

The `are you sure you want to open it` / `are you sure you want to run it` phrases (Chinese: `确定要打开它吗` / `确定要运行它吗`) cover the "downloaded from the Internet — are you sure you want to open/run it?" **consent dialogs**: apps, applications, disk images, and documents share the same question, so one phrase covers multiple object types. Classification still requires the owner to be `CoreServicesUIAgent`; the action is always `Cancel`, and **`Open` is never clicked**.

The screen-recording / local-network / Bluetooth phrases only affect whether something is recognized as `tcc`; the action is still deny/cancel. Apart from file access, these TCC types are **not individually verified on real hardware**.

`evidence` records the matched owner / phrase (e.g. `owner=CoreServicesUIAgent,gatekeeperPhrase=not opened`); `probe:dump()` shows it directly, answering "why was it classified this way?".

### 5.2 Button policy (policy)

The downside of picking the wrong button is asymmetric, so the policy is an **allowlist plus a hard-coded denylist**:

| kind | First choice | Second choice | Never selected |
|------|--------------|---------------|----------------|
| `gatekeeper` | `Cancel` / `取消` | `Done` / `完成` (the newer "not verified" dialog has no Cancel; Done is the safe exit) | `Move to Trash`, `Open` (allow/destructive buttons), etc. |
| `tcc` / `tcc_file_access` | `Don’t Allow` / `Do Not Allow` / `Deny` / `不允许` / `拒绝` / `不予允许` | `Cancel` / `取消` (logged as `reason=fallback_cancel`) | `Allow` / `OK` and other allow buttons; note that `Done` is not allowed for the tcc branch |

Hard-coded never-selected titles (no configuration can override this): `ok`, `allow`, `open`, `open anyway`, `still open`, `move to trash`, `delete`, `好`, `允许`, `打开`, `仍要打开`, `移到废纸篓`, `删除`.

The Internet-download confirmation dialog has `Cancel` / `Open`: the policy picks `Cancel`; `Open`, like `Open Anyway`, is permanently denylisted and can never be selected.

Other safety rules:

- Only buttons with `enabled == true` can ever be selected.
- If the same normalized title appears more than once (even if one is disabled) → treated as ambiguous, returns `none`, no click.
- The `buttonTitle` returned to the click layer is always the **original string** from the snapshot; the click does an exact match — no fuzzy matching and no coordinate clicking.
- If classification says `app_dialog` / `not_dialog`, or the policy returns `none` (no safe button / ambiguous buttons) → always skip and leave the dialog alone.

### 5.3 Timeout state machine (manager)

1. **Detect**: the watcher catches a dialog → `ax.snapshot()` → `manager:scan(snapshot)`.
2. **Pre-check**: `classify` → `kind`; only `tcc_file_access` / `tcc` / `gatekeeper` continue. The `action` from `policy.decide` must be something other than `none` and `buttonTitle` must be non-empty, otherwise no timer is created (debug `skip`, logged once per key).
3. **Timer**: create a `timeout` timer (default 15s) and log `detected` (app / pid / kind / action / buttonTitle / timeout / key / time).
4. **User handles it first**: the window is destroyed, or the sweep finds it no longer capturable → `close(key)`, cancel the timer, log `closed_pending`, **no click**.
5. **Re-check at timeout**: re-capture with `capture(key)`:
   - window gone → `closed_before_timeout`, no click;
   - `fingerprint` differs from detection time → `aborted_changed`, no click;
   - re-run `classify` + `decide`; `action` or `buttonTitle` differs from detection time → `aborted_policy_changed`, no click.
6. **Click**: only if all three checks pass, locate the unique enabled button by its original title and `AXPress` it. Failure logs `press_failed` (error). The key is marked "handled" before clicking so that repainting during verification does not start another round.
7. **Verify**: re-capture after `verifyDelay` (default 1.0s); window gone → `result_success`; still there → up to `verifyAttempts` (default 2) captures; if still there → `result_unknown` (warn). If a window-close event arrives during verification → `result_success` with `reason=window_closed`.
8. **dryRun**: only logs `dry_run` (the button that would be clicked), no click; verification still runs by contract, so **it usually ends with `result_unknown` — that is expected**.
9. **Multiple dialogs**: each window is timed independently by key `pid:windowID`; they do not affect each other.

### 5.4 Deduplication and reloads

- Repeated `scan` calls for the same key with the same `fingerprint` **do not reset the timer** (so every AX notification does not restart the 15 seconds).
- If the content of the same window changes (`fingerprint` changes) → cancel the old timer, start a new one from the new snapshot, log `changed_restart` (warn).
- A handled key goes into `done` and is ignored until the window closes (`close`).
- Reload Config / `stop()` cancels all detection and verification timers and clears state; cumulative counters are preserved for `probe` to inspect history.

---

## 6. Installation and configuration

### 6.1 Prerequisites

**Hammerspoon must be granted Accessibility permission**, otherwise AX reads and clicks all fail (leaving only logs, never a misclick):

- System Settings → Privacy & Security → Accessibility → enable Hammerspoon.
- In the Console, check with `hs.accessibilityState()`.

Installation is covered in [README](../README.md) (git clone / Release zip / manual copy into `~/.hammerspoon/Spoons/`). Once installed, enable it in your `~/.hammerspoon/init.lua`:

```lua
hs.loadSpoon("DialogGuard")
spoon.DialogGuard:start({
	enabled = true,
	timeout = 15,
	debug = false,
})
```

Then choose **Hammerspoon → Reload Config**. `start()` is idempotent; repeated calls return the same instance.

### 6.2 Configuration fields

Configuration is a **shallow merge**: write only what you want to change; `nil` does not override a default.

| Field | Default | Description |
|-------|---------|-------------|
| `enabled` | `true` | Master switch. When `false`, only the `disabled` log line is written and no watcher is installed |
| `timeout` | `15` | Seconds to wait after detecting a target dialog; `< 0` is treated as 0 |
| `debug` | `false` | Enable debug-level logs (`skip`, `observer_attached`, etc.); debug logs are not written to the file by default |
| `dryRun` | `false` | Only logs the button that would be clicked; still runs verification, so it usually ends with `result_unknown` |
| `verifyDelay` | `1.0` | Delay before the first verification capture (seconds) |
| `verifyAttempts` | `2` | Maximum verification capture attempts (`< 1` is treated as 1) |
| `sweepInterval` | `5.0` | Low-frequency fallback sweep interval (seconds); `<= 0` disables the sweep |
| `logFile` | `~/Library/Logs/DialogGuard.log` | Append-only file log; pass `false` to disable (Console output remains) |

The `timeout` trade-off: a smaller value frees blocked tasks sooner, but makes it more likely to act on a window the user is just about to click; the 15s default leaves room for a human response.

### 6.3 Disabling

- Temporarily: set `enabled = false` in your `~/.hammerspoon/init.lua`, then Reload Config.
- Permanently: comment out / remove the `hs.loadSpoon("DialogGuard")` and `spoon.DialogGuard:start(...)` block, then Reload Config.
- At runtime: run `dialogguard.stop()` in the Console (it comes back after a restart or Reload Config).

---

## 7. Logging

By default it appends to `~/Library/Logs/DialogGuard.log` (override with `logFile`; `false` disables file output); lines also go to the Hammerspoon Console, and the last 200 entries are kept in memory for `probe`.

Line format: `YYYY-MM-DD HH:MM:SS [HH:MM:SS] event key=value ...`, with a fixed field order. Below are real log excerpts (`timeout=15` is the default, `timeout=6` was a test instance); the field format matches the current build:

```text
2026-10-22 22:21:23 [22:21:23] detected app=UserNotificationCenter pid=7488 kind=tcc_file_access action=deny buttonTitle=Don’t Allow timeout=15 key=7488:10086 time=1792678883
2026-10-22 22:21:39 [22:21:39] action app=UserNotificationCenter pid=7488 action=deny buttonTitle=Don’t Allow key=7488:10086 fingerprint=37c7e9c3:144
2026-10-22 22:21:39 [22:21:39] result_success action=deny buttonTitle=Don’t Allow attempts=1 reason=window_closed key=7488:10086
```

Gatekeeper (a timeout=6 test instance):

```text
2026-10-22 22:18:25 [22:18:25] detected app=CoreServicesUIAgent pid=1010 kind=gatekeeper action=cancel buttonTitle=Cancel timeout=6 key=1010:10021 time=1792678705
2026-10-22 22:18:32 [22:18:32] action app=CoreServicesUIAgent pid=1010 action=cancel buttonTitle=Cancel key=1010:10021 fingerprint=9299825d:214
2026-10-22 22:18:33 [22:18:33] result_success app=CoreServicesUIAgent pid=1010 action=cancel buttonTitle=Cancel attempts=1 key=1010:10021
```

Event table:

| Event | Level | Meaning |
|-------|-------|---------|
| `started` / `disabled` | info | Started successfully (includes timeout / dryRun / debug / sweepInterval) / configured off |
| `detected` | info | Timer created |
| `skip` | debug | Non-target dialog, `app_dialog`, or policy `none`; logged once per key |
| `changed_restart` | warn | Same window changed content; old timer cancelled and restarted from the new snapshot |
| `closed_pending` | info | Window closed while still counting and before any click (user handled it) |
| `closed_before_timeout` | info | Window already gone at timeout; no click |
| `aborted_changed` | warn | `fingerprint` changed at timeout; click aborted |
| `aborted_policy_changed` | warn | Re-classification at timeout differs from detection; click aborted |
| `dry_run` | info | dryRun mode: only logs the button that would be clicked |
| `action` | info | `AXPress` submitted (whether it closed is confirmed by verification) |
| `press_failed` | error | `AXPress` failed (window gone / button missing / duplicate titles / button disabled / AX rejected) |
| `result_success` | info | Verification confirmed the dialog is gone; `reason=window_closed` means a close event confirmed it |
| `result_unknown` | warn | Verification attempts exhausted and the window is still there (cannot confirm) |
| `internal_error` | error | A dependency call raised (classify / decide / capture / after); action abandoned |
| `watcher_started` / `watcher_stopped` | info | Watcher start/stop (includes sweepInterval) |
| `observer_attached` / `observer_failed` / `observer_start_failed` | debug / warn / warn | Result of attaching an AX observer to a system agent |

Key convention: **`success` is only logged after the dialog is confirmed gone; anything that cannot be confirmed is logged as `unknown`.** Do not treat `action` as success.

---

## 8. Console diagnostics

In the Hammerspoon Console (after start, `_G.dialogguard` is available):

| Command | Purpose | Read-only |
|---------|---------|-----------|
| `dialogguard.probe:windows()` | List all windows, marking dialogs with `*` (to confirm whether a window counts as a dialog) | ✅ yes |
| `dialogguard.probe:dump()` | Per-dialog `key/pid/app/subrole/desc/texts/buttons` + `classify` + `planned_action` | ✅ yes |
| `dialogguard.probe:tree()` | AX element tree of dialogs (default depth 6, with role/subrole/title/value/id/actions) | ✅ yes |
| `dialogguard.probe:status()` | Cumulative counters, pending timers, last 15 log lines | ✅ yes |
| `dialogguard.status()` | Config summary (enabled/timeout/dryRun/debug) + the above | ✅ yes |
| `dialogguard.manager:stats()` / `:pending()` | Raw counters / pending map keyed by key (with `remaining` seconds) | ✅ yes |
| `dialogguard.stop()` | Stop the watcher and all timers (comes back after Reload Config) | ⚠️ stops protection |

Suggested troubleshooting order: `windows()` to confirm the window exists → `dump()` to inspect `classify` and `planned_action` → `tree()` to check whether the button titles match the allowlist.

---

## 9. Testing and real-hardware results

### 9.1 Unit tests (pure Lua, no Hammerspoon)

```bash
cd ~/.hammerspoon/Spoons/DialogGuard.spoon
lua tests/run.lua            # exit code 0 = pass, 1 = fail
./tests/run-tests.sh         # prints the Lua version and forwards the exit code
```

- The pure-logic layer (config / classify / policy / manager) does not `require` any `hs.*` and runs under any Lua 5.4+; on this machine (Homebrew Lua 5.5.1) **all 103 tests pass**.
- Coverage: subrole normalization, curly-quote/case/whitespace normalization, Gatekeeper's dual condition and multiple wording generations (including the Internet-download confirmation dialog: English and Chinese, no false positive when the owner does not match, `none` when only Open exists, still picks Cancel when button order changes), multiple TCC permission phrases (file access / screen recording / local network / Bluetooth), folder-keyword upgrade, button allowlist and denylist (Allow/Open/OK/Move to Trash are never selected), duplicate-title ambiguity, disabled buttons, independent timers for multiple dialogs, repeated scan not resetting the timer, fingerprint-change restart, the three abort paths at timeout, dryRun, press failure, verification retries, `close()` semantics at each phase, `stop()` cleanup.
- Real-hardware behavior (AX reads, `AXPress`, whether the OS really closes the dialog) is **out of unit-test scope** and must be verified as in 9.2.

### 9.2 Real-hardware reproduction steps

> ⚠️ **Warning**: the steps below create **real system dialogs** and may leave a TCC record for the throwaway test app on this Mac. Do not do this on someone else's machine, during a demo, or in production hours; delete `/tmp/dgprobe` afterwards, and **never click `Move to Trash` on a Gatekeeper dialog** (it really deletes files).

**Prepare the TCC probe**: a minimal `.app` that calls `opendir()` on a protected folder at launch (replace `Desktop` with `Documents` / `Downloads` to test the other two) and writes the result to a file (after a denial you should see `errno=1`):

```bash
mkdir -p /tmp/dgprobe && cd /tmp/dgprobe
cat > doc.m <<'EOF'
#import <Cocoa/Cocoa.h>
#include <dirent.h>
#include <errno.h>
#include <stdio.h>

int main(void) {
	@autoreleasepool {
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

		const char *dir = [[NSHomeDirectory() stringByAppendingString:@"/Desktop"] UTF8String];
		DIR *d = opendir(dir);
		int err = errno;
		FILE *f = fopen("/tmp/dgprobe/doc-result.txt", "w");
		if (f) { fprintf(f, "opendir=%p errno=%d\n", (void *)d, err); fclose(f); }
		if (d) closedir(d);

		NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(300, 300, 320, 160)
			styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
			backing:NSBackingStoreBuffered defer:NO];
		[w setTitle:@"DocProbe"];
		[w makeKeyAndOrderFront:nil];
		[NSApp run];
	}
	return 0;
}
EOF

mkdir -p DocProbe.app/Contents/MacOS
clang -fobjc-arc -framework Cocoa -o DocProbe.app/Contents/MacOS/DocProbe doc.m

cat > DocProbe.app/Contents/Info.plist <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>CFBundleIdentifier</key><string>local.dgprobe.docprobe</string>
	<key>CFBundleExecutable</key><string>DocProbe</string>
	<key>CFBundleName</key><string>DocProbe</string>
	<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF

# ad-hoc signing (the signing state affects the dialog host and wording; do not skip this)
codesign --force --sign - DocProbe.app
open DocProbe.app
```

Do not click the dialog yet: use `dialogguard.probe:dump()` to confirm it is visible and classified as `tcc_file_access`. To manually verify that a denial really takes effect, click `Don’t Allow` within 15 seconds, then check `/tmp/dgprobe/doc-result.txt` (it should show `errno=1`). Run `dialogguard.stop()` first if you do not want automatic handling to interfere.

**Prepare the Gatekeeper probe**: an `.app` of the same structure (window title `GKProbe`); after building, apply the variant, then set the quarantine attribute and `open` it:

```bash
# "is damaged" variant: arm64 + ad-hoc signing
xattr -w com.apple.quarantine "0081;00000000;Safari;" /tmp/dgprobe/GKProbe.app
open /tmp/dgprobe/GKProbe.app

# "not verified / Not Opened" variant: unsigned + x86_64 (needs Rosetta on Apple Silicon)
# build the same source with clang -arch x86_64; do not codesign
xattr -w com.apple.quarantine "0081;00000000;Safari;" /tmp/dgprobe/GKX86.app
open /tmp/dgprobe/GKX86.app
```

**Observe**: any of the following — the `DialogGuard` classification lines in the Hammerspoon Console, `~/Library/Logs/DialogGuard.log`, or `dialogguard.probe:dump()`. Re-enumerate windows after each action to confirm whether the dialog really disappeared; for TCC also check the probe app's output (`opendir` returned NULL, `errno` is 1).

### 9.3 Real-hardware results

| Experiment | Trigger | Observation |
|------------|---------|-------------|
| TCC Documents / Desktop / Downloads | probe calls `opendir` at launch | filter `windowCreated` fires; window gone within ~1.5s of `AXPress` on `Don’t Allow`; `opendir` returned NULL with `errno=1` (EPERM) and continued |
| Gatekeeper "is damaged" | quarantine + `open` | filter cannot see it; `allWindows`/`app:allWindows` have it; AX observer's `AXWindowCreated`/`AXFocusedWindowChanged` fire; window gone after `Cancel`, process never started |
| Gatekeeper "Not Opened" | unsigned x86_64 + quarantine | matched text and classified as `gatekeeper` (initially misclassified as `app_dialog`; phrases and the `Done` candidate were added); buttons `Move to Trash` / `Done` / `Help`, no `Cancel`; after `AXPress` on `Done` the window closed (Gatekeeper window count = 0), the GKX86 process never started, `Move to Trash` untouched |
| Gatekeeper Internet-download confirmation | notarized third-party app (e.g. TmpDisk) `ditto`'d to a new /tmp path + quarantine + `open` | host `CoreServicesUIAgent`, `subrole=AXSystemDialog`, `desc="alert"`; buttons `Cancel` / `Open` / `Help`; with a timeout=5 test instance: `detected kind=gatekeeper action=cancel buttonTitle=Cancel` → `action` after 5s → `result_success` 1s later (`attempts=1`); dialog gone, test app never started (`Open` untouched) |
| Negative samples | MenuBarAgent / ChatGPT / Cua / Notification Center | all `app_dialog` / `not_dialog`; no timer, no click |
| User handles it first | manually dismiss during the countdown | only `closed_pending`; no `action` / `result_*` |
| End-to-end (real config) | one TCC round and one Gatekeeper round | `detected` → `action` → `result_success`, `attempts=1` |

---

## 10. Requirements and hard limits

- **Runs only inside a logged-in graphical session.** Hammerspoon is a GUI agent: when the user logs out, the tool stops with the session; if Hammerspoon crashes, is not running, or the config is not loaded, there is **no protection at all**.
- **Unreliable while the screen is locked / at the login window / during fast user switching.** AX queries and clicks may fail, and the system may defer the dialog until after unlock; these scenarios are **not tested** — do not treat them as covered.
- **Only "deny / cancel".** It never clicks allow or open, never bypasses TCC / Gatekeeper, never modifies system settings or the TCC database, and never disables SIP.
- **Wording and button-name changes cause missed dialogs.** Detection depends on phrases and a button allowlist; when macOS changes wording, the lists must be updated (an intentional trade-off: rather miss than misclick).
- **Internet-download confirmation detection depends on question phrases** (e.g. `are you sure you want to open it`). If the wording changes, the dialog is missed — again, "rather miss than click `Open`".
- **Not handled**: ordinary app dialogs, file pickers, password/authentication prompts, notification banners, menu-bar widgets.
- **No guarantee about the requester's behavior.** After a denial the requesting process gets an explicit failure (EPERM for TCC file access in our test), but how gracefully it handles that is up to it; whether the system remembers the denial and whether it asks again were not verified in this phase.
- **Not a replacement for MDM / PPPC configuration.** For long-term, stable allow/deny behavior, use configuration profiles at the organization level instead of UI automation.
- **Clicking is "exact title matching"** and depends on the AX structure; when a window is not AX-accessible (permission missing, system anomaly) it only fails and logs — it never clicks blindly.

---

## 11. Resource usage (measured on this machine)

- Idle CPU (5s sweep): **0%–0.2%**, occasional peaks below 1%; with the sweep set to 2s the peak was about 2% — which is why the default is 5s.
- Hammerspoon process RSS is about **120MB** (including the existing AutoIme, hotkeys, etc.); enabling/disabling DialogGuard changes it by **<1MB**.
- Each pending dialog holds only: 1 timer + 1 snapshot + 1 pending record; the in-memory log ring buffer holds 200 entries.
- Mostly event-driven (window filter + AX observer); the only timer is the low-frequency sweep.

---

## 12. Troubleshooting FAQ

**Q: The dialog appeared but nothing happened?**
A: Check in order — ① is `hs.accessibilityState()` true and is Hammerspoon enabled under Accessibility; ② does `dialogguard.probe:dump()` show the dialog and what `classify` says; ③ if `kind=app_dialog`, the system wording did not match any phrase (the phrase list in the code needs updating, not a config change); ④ is there a `detected` line in the log? Without `detected`, no timer was created.

**Q: The log has `skip` — is something broken?**
A: `skip` is debug-level and means "this window must not be touched" (ordinary dialog, notification, or no safe button). That is the intended behavior; set `debug=true` to see it.

**Q: I am worried about misclicks and want to observe first?**
A: Set `dryRun = true`; it only logs `dry_run` and does not click. Watch the logs for a while, then turn it off. To stop immediately, set `enabled = false` and Reload Config, or run `dialogguard.stop()` in the Console.

**Q: How do I confirm that a click actually worked?**
A: Look for `result_success` (`attempts` is the verification round; `reason=window_closed` means a close event confirmed it). Having `action` but no `result_success` means it could not be confirmed — check for `result_unknown`.

**Q: Where is the log?**
A: `~/Library/Logs/DialogGuard.log` (append-only), also printed to the Hammerspoon Console. If the file cannot be opened it fails silently and does not affect the main flow; pass `logFile = false` to keep only Console output.

**Q: How do I run the unit tests? Do I need Hammerspoon?**
A: No. `cd ~/.hammerspoon/Spoons/DialogGuard.spoon && lua tests/run.lua`; requires Lua 5.4+ (`brew install lua`). Exit code 0/1.

**Q: Why can't `hs.window.filter` see the Gatekeeper dialog?**
A: It is not in `visibleWindows()`, so the filter receives no event; that is why the AX observer is required (see §4).

**Q: Can it handle microphone/camera/screen-recording permission prompts?**
A: When the text matches a TCC phrase it is handled as `tcc`, but in this phase only file access (Documents/Desktop/Downloads) was verified item by item. Other types are "not verified".

---

## 13. Future work (out of scope for this phase)

- **Alerts**: notify on `result_unknown` / `press_failed` / long-pending dialogs via Bark / Telegram (nobody watches the Console on an unattended Mac).
- **Per-app / per-type configuration**: only a global switch and `kind`-level handling exist today; could decide by requester bundle id, or disable handling for certain dialog types.
- **SpoonInstall source registration**: after registering with a SpoonInstall source, `spoon.SpoonInstall:andUse("DialogGuard", { start = true })` would install it in one line (not done yet).
- **More verification**: Chinese system wording, lock-screen/login-window behavior, whether Automation TCC dialogs exist at all.
- **Wording maintenance**: quickly re-check the phrase list after system upgrades (use `probe:dump()` to collect new wording).
