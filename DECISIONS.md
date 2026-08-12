# Design Reasoning (from project kickoff discussion)

This captures the *why* behind PHASES.md and CLAUDE.md that isn't otherwise
written down anywhere durable — the rejected alternatives and tradeoffs
discussed when this project was scoped out of FocusStream. Not a live
decisions log in FocusStream's `decisions/` sense (no adopted-SPEC.md
pointer system exists here yet) — just the reasoning preserved before
context was lost to a tool switch.

## Why this is a separate project, not part of FocusStream

FocusStream's Chrome extension and this native macOS app are different
runtimes with different permission models and different debugging tools
entirely. Forcing native capture into FocusStream's repo would mean its
CLAUDE.md documentation map (SPEC.md/spec/capture.md/spec/display.md) either
awkwardly grows a third capture surface, or two unrelated mental models live
under one roof. A separate repo also makes Phase 0's "throwaway, prove it or
kill it" spirit literal — the whole thing can be deleted without touching
FocusStream if the signal turns out weak.

Cost accepted knowingly: Phase 2 (bridging the extension in) is the one
point where changes must be coordinated across both repos.

## Why Accessibility API window titles, not full screen/content scraping

Three tiers of possible capture depth were considered:
1. **Frontmost app + window title** (`NSWorkspace` + `AXUIElement`) — cheap,
   one permission, no per-app special-casing needed.
2. **Window title still, but apps that manage many documents/tabs
   internally** (VS Code, Terminal) — title bar usually still reflects the
   active document/tab even without deeper tree-walking.
3. **Full accessibility-tree walking to read tab bars, document lists, or
   on-screen content** — app-specific, brittle across app updates, and the
   same category of invasiveness as screen recording.

Tier 3 was explicitly ruled out. It mirrors why FocusStream's own capture
already scopes to the *active* tab only, never all open tabs — the "only
what's frontmost/focused counts" philosophy carries over directly. Window
title is the accepted ceiling for document identity; per-document editing
state inside apps like VS Code or Photoshop (e.g. "which tab," "dirty
buffer") stays out of reach, named as an accepted gap.

**Superseded 2026-08-12 (Scott's call).** FocusStream shipped a new
screenshot-based display (replacing its colored-block timeline), which
needs a native per-app screenshot equivalent to work at all. Scott decided
to add this as a real pivot, not a Tier-3 creep — screenshots are a
different capability than accessibility-tree walking (no per-app
special-casing, no brittleness across app updates; it's one uniform OS
capture call), but they do cross the exact line this section drew ("window
title is the ceiling"). Treated deliberately: discussed first, this entry
written, CLAUDE.md's "What NOT to capture" section updated with its own
superseded-note rather than silently edited. See "Per-app screenshot
capture" below for the mechanism and spike findings.

## Why Input Monitoring (CGEventTap) is in scope despite being
   keylogger-adjacent

FocusStream's real value is *intent* signal — keystroke/click/scroll/
clipboard counts distinguishing active editing from a window merely being
open. The Accessibility API alone (window title + focus) cannot produce
that; it only gives "presence," not "intent." A global event tap
(`CGEventTap`, gated by the Input Monitoring permission) is the only way to
get system-wide keystroke/click/scroll *counts* — architecturally the same
capability class a keylogger uses, though this project counts events only
and never records identity or content (mirrors FocusStream's
`keyboard: 87`-style counters).

This was named as a real trust cost, not hand-waved: macOS surfaces Input
Monitoring distinctly from Accessibility in its permission prompts, and
long-term/shared use of code with this capability would face real
scrutiny (e.g. flagged by antivirus/EDR tooling regardless of intent).

**Decision:** accepted anyway, explicitly *because* this is a research
prototype, not production code. The premise (from the user): if the intent
model proves valuable enough to pursue for real, the privacy/permission
problem becomes worth solving properly later, potentially at an OS level
(i.e., this becomes a feature an OS vendor builds with proper sandboxing/
disclosure, not a hand-rolled hack). Solving that problem now, before
knowing whether the underlying idea has legs, would be solving it for
nothing.

**Precedent noted:** this capability stack (frontmost-app tracking + window
title + global keystroke/click counts + clipboard-change detection) is not
novel — it's what existing time-tracking apps (RescueTime, Timing,
ActivityWatch, WakaTime's system tracker) already do. ActivityWatch in
particular is open-source and worth a look as a reference implementation,
possibly a component to borrow rather than rebuild.

## Storage: why SQLite-owned-by-the-native-app, not `chrome.storage.local`
   shared directly

`chrome.storage.local` is invisible outside the Chrome extension sandbox —
a native process has no API to read/write it directly. Two options were
weighed:

- **Option A — Native Messaging as the live bridge**, letting the extension
  push sessions into the native app (or vice versa) without either side
  owning a shared file. Reuses FocusStream's existing `SessionBlock`
  handling almost entirely; less work short-term.
- **Option B — the native app owns a real file-based SQLite database**, and
  the extension exports into it via Native Messaging (the only sanctioned
  door out of the extension sandbox — no direct filesystem access from
  extension JS).

**Decision: Option B**, once the project's ambition expanded to "the native
app is the product, the browser is just another data source" (driven by the
global-hotkey / Expose-style overlay goal, which cannot be owned by a Chrome
extension — OS-wide hotkeys need a native app; `chrome.commands` only works
while Chrome has focus). A real file-based DB is the right foundation once
two independent capture sources exist, and SQLite gives paging/queries for
free instead of hand-rolled retention pruning (which is how FocusStream's
own `chrome.storage.local` retention currently works, and was explicitly
not something to replicate a second time).

## The double-counting risk (browser-suppression rule)

Once both the native app and the extension are capturing simultaneously
(post Phase 2), the native app's `NSWorkspace` watcher will see "Chrome is
focused" as an app-level event at the same time the extension reports a
URL-level session underneath it. Without a rule, that time window gets
counted twice — once as "app: Chrome," once as "web: gmail.com."

**Rule adopted:** the native app suppresses/demotes its own app-level record
whenever the frontmost app is a known browser bundle ID, deferring to the
extension's finer-grained session for that window. It only falls back to a
coarse "app: Chrome" record for browser time the extension doesn't cover
(browser chrome itself — settings, new-tab page — which FocusStream's
capture spec already treats as a gap, so this is consistent with existing
philosophy, not a new exception).

This has to be designed into Phase 1's schema even though it only matters
once Phase 2 exists — retrofitting a `source` discriminator and suppression
logic after the fact would be more disruptive than reserving it upfront.

## In-app window/title watching: native apps only, never Chrome tabs (2026-08-10)

Phase 0 testing showed `NSWorkspace.didActivateApplicationNotification`
alone misses in-app document changes (switching images in Preview, switching
files in TextEdit) — it only fires on app-to-app switches. Fix: watch
`kAXFocusedWindowChangedNotification` (+ `kAXTitleChangedNotification` as a
fallback, since window title is unreliable at focus-change time — apps like
Preview report "(no title)" until the document finishes loading) per
frontmost app, plus a cheap periodic poll of the focused window's title as a
safety net for apps that don't emit AX notifications reliably.

**Considered and rejected:** unifying this with Chrome's tab-switching under
one "document identity changed" event. Rejected because they are not the
same signal — Chrome tab switches are already tracked with real identity
(URL, tabId, `chrome.webNavigation` events) by the existing extension
(`spec/capture.md` §3–4 in the FocusStream repo); AX title-diffing on
Chrome's window would only produce a degraded, title-only shadow of data the
extension already has precisely. Bolting title-diffing onto Chrome risks
double-counting/conflicting with the real tab session once Phase 2's bridge
exists, and pushes an arbitration problem onto the display layer that's
cheap to avoid at capture and expensive to debug once baked into stored
history.

**Decision:** the new AX window/title-watching logic applies to non-browser
apps only. Known browser bundle IDs (Chrome, Safari, ...) keep getting the
existing coarse `NSWorkspace` app-focus logging and nothing more — no
title-diff events, no window-change events. This is the Phase 0-era version
of the browser-suppression rule (§ above), applied one phase early because
there's no persistence yet to get wrong.

**Scope accepted:** Safari has no extension in this project (Safari Web
Extensions are a separate, heavier build, out of scope). The demo is Chrome
+ native macOS apps only; Safari is simply unsupported for now, not a bug to
chase. Two independent capture services (native AX app + Chrome extension)
is the accepted architecture for this research phase — not a compromise to
resolve now; revisit only if the underlying model proves valuable enough to
pursue for real.

## Cut/copy/paste: keystroke-only, no clipboard content ever (2026-08-10)

`NSPasteboard.changeCount` polling can't see paste (a read, not a write) and
can't distinguish cut/copy. Fix: count Cmd+C/X/V keydowns via the existing
`CGEventTap` — same counts-only privacy posture as keys/clicks/scroll,
zero clipboard content inspection, ever.

**Gap accepted:** menu-bar and right-click "Copy"/"Paste" invocations are
invisible to this (no keystroke fires). Seeing those needs AX menu-tree
walking — same fragile, app-specific "Tier 3" territory already ruled out
for document content. Not solving now; revisit only if the model proves out.

**Future direction (not Phase 0):** a hybrid is possible — `NSPasteboard.
changeCount` polling for copy/cut (mechanism-agnostic: catches menu/
right-click writes too, at the cost of re-introducing event-collapsing and
merging cut+copy into one signal), keyboard detection kept for paste (no
write-side signal exists for reads). Revisit only if keyboard-only copy
proves to undercount real usage.

## Heartbeat flush on app-switch (2026-08-10)

Testing showed activity in the tail of a 10s window (after the last
heartbeat, before the next) was silently lost if you switched apps before
the timer fired — the fixed timer and app-switches are independent, so a
switch never got credit for pending counts. Fix: flush (print + reset)
counters on every app-focus change too, attributed to the outgoing app;
suppressed when empty so quiet switches don't spam a zero-activity line.

## stdout block-buffering made a healthy LaunchAgent look frozen (Phase 1, 2026-08-10)

First live LaunchAgent install produced ~10 minutes of apparent silence in
`stdout.log` despite the process being healthy (idle in its run loop, no
deadlock/crash-loop) — Swift's `print()` block-buffers stdout (~4KB) when
not attached to a TTY, true for every `launchd`-redirected log. Output was
never lost, just sitting unflushed.

**Fix:** `setvbuf(stdout, nil, _IOLBF, 0)` at process start, forcing
line-buffering. Logs are this project's primary debugging surface until
Phase 3 (per CLAUDE.md), so a live-tailable log matters more than the usual
block-buffering performance case.

**Also confirmed:** direct-terminal invocation (`.build/release/FocusStream2`
run from an already-trusted Terminal.app/iTerm2) is not a representative
test of first-run permission behavior — a child process can ride on the
parent terminal's existing trust without ever triggering its own prompt.
The LaunchAgent path (`launchd`-started, no trusted parent) is the honest
test of what a fresh install actually prompts for.

## TCC grants silently invalidated by ad-hoc signing's cdhash-pinned designated requirement (2026-08-10 → resolved 2026-08-11)

Across two sessions, `Accessibility trusted: false` / `Input Monitoring
granted: false` kept recurring at LaunchAgent startup — `universalAccessAuthWarn`
firing repeatedly, real window titles never arriving (`title=(no title)`) —
**despite System Settings showing FocusStream2 listed and toggled on** in
both panes. A reboot (which clears TCC daemon state that UI toggling
doesn't reach) did not fix it either, ruling out simple daemon-state
staleness.

**Root cause, found via `tccd`'s own logs** (`log show --predicate
'process == "tccd"'`): `Failed to match existing code requirement for
subject ... and service kTCCServiceListenEvent`. Plain ad-hoc signing
(`codesign -s -`) defaults its *designated requirement* to a `cdhash H"..."`
pin (the content hash) **even when `--identifier` is set** — so TCC's
grant-matching silently breaks on every rebuild (new bytes → new cdhash),
independent of the identifier staying fixed. This corrects the earlier
"Stable ad-hoc signing" finding below, which verified identifier stability
but never checked what the designated requirement actually pinned to —
that was the real mechanism, not identifier drift.

**Fix:** `scripts/build.sh` now signs with an explicit requirement,
`designated => identifier "com.jenson.focusstream2.native"`, passed via
`codesign -r <file>` (note: the literal-text form `-r '=...'` reliably
fails to parse from the shell here; a temp file works). Confirmed stable
across two clean rebuilds via `codesign -d -r-`. Changing the requirement
form once more changes code identity, so permissions needed one more
manual re-grant (remove-and-re-add in both panes) — expected not to recur
on future rebuilds.

**Standing lesson:** a `true`/toggled-on readout from
`AXIsProcessTrusted()`/`CGPreflightListenEventAccess()` or System Settings
is not sufficient evidence real data is flowing — the UI list can lag
actual enforcement in both directions (shows on when denied; may not list
an entry that's actually granted). Always cross-check against `tccd`'s own
logs and real captured output (a real window title, a nonzero heartbeat
count) before trusting either signal alone.

## Browser-suppression: a capture-time decision, not a later reconciliation (Phase 1, 2026-08-10)

Phase 1 initially considered tagging coarse browser-frontmost sessions
(e.g. an `is_browser_chrome` column) so Phase 2's bridge could later query
and reconcile against them. **Rejected**: this treats "no double telemetry"
as an encoding/query problem to solve after the fact, when it's actually a
capture problem — the native app should simply never record data destined
to collide with the extension's, not record it and sort it out later.

The real difficulty: while a browser is frontmost, Phase 1 cannot tell
*which* of two situations it's in — genuine tab/URL activity (which the
Chrome extension will independently and precisely capture once Phase 2
exists) vs. browser chrome itself (new-tab page, settings — which no
content script ever runs on, so no extension session will ever cover it).
It only knows "Chrome is frontmost," not which surface has focus. Since
most Chrome-frontmost time is the former by volume, recording real activity
counts for either case risks the exact double-count this rule exists to
prevent, the moment Phase 2 lands.

**Decision:** browser sessions are presence-only. A session still
opens/closes normally for timeline continuity (app=Chrome, start/end,
end_reason) — so there's no gap in "what was I doing" — but
`SessionManager.accrueHeartbeat` never calls `AppSession.accrue()` for a
known browser bundle ID; it calls a new no-op-activity `touch()` that only
advances `endTimeMs`. Key/click/scroll/copy/cut/paste stay 0 always for
these rows. Phase 2's bridge then only ever *adds* web sessions on top —
there is nothing to subtract, reconcile, or query against, because
app-side activity for browsers never existed in the first place.

Browser sessions still pass Phase 1's rung-1 admission filter normally
(duration ≥ 2s admits regardless of the now-permanent zero activity) — a
real Chrome-frontmost stretch still shows up on the timeline, just without
activity counts; only sub-2s glances get blip-discarded, same as any app.

## Safari/Firefox/Edge are not suppressed — Chrome only (caught 2026-08-10)

`browserBundleIds` originally listed all four major browsers, and both the
Phase 0 window-title-watching suppression and today's Phase 1
activity-accrual suppression applied to the whole set uniformly. This was a
bug, caught in review before it shipped further: the entire justification
for suppressing capture on a browser is "the extension covers this more
precisely" (window/doc-title watching, Phase 0) or "the extension will
double-count this" (activity accrual, above) — and per this project's own
existing scope note ("Scope accepted": Safari has no extension, Safari Web
Extensions are out of scope; "the demo is Chrome + native macOS apps only")
**no extension exists for Safari, Firefox, or Edge.** Suppressing capture
for them wasn't deferring to a more precise source — it was just discarding
real signal (window titles, then activity counts) with nothing anywhere
making up the gap.

**Fix:** `browserBundleIds` now contains only `com.google.Chrome`. Safari,
Firefox, and Edge get zero special-casing — full AX window/title watching
and full key/click/scroll/copy/cut/paste accrual, identical treatment to
any ordinary native app like TextEdit. If Safari support is ever added on
the extension side, its bundle ID would need to move into this set at that
point, not before.

## Fixed --identifier across rebuilds (Phase 0 gate, 2026-08-10 — see correction above)

Plain `swift build` leaves the binary ad-hoc signed with an identifier
SwiftPM derives from the build path (`FocusStream2-<hash-of-path>`) — drifts
across checkouts/build dirs, which would re-trigger TCC prompts. Fixed via
`--identifier` in `scripts/build.sh`. **Identifier stability alone turned
out insufficient** — see "TCC grants silently invalidated by ad-hoc
signing's cdhash-pinned designated requirement" above for the fuller,
corrected finding (the designated *requirement form* matters, not just the
identifier).

## No dedicated sleep/wake handling — lock/unlock covers it (2026-08-11)

Phase 1's gate asks for survival across "sleep/wake, log-out/log-in,
crash-restart." Only lock/unlock is implemented (`NSWorkspace` screen
lock/unlock observation); there are no `NSWorkspace.willSleep`/`.didWake`
observers. Considered adding them, then didn't:

**Reasoning:** unlike FocusStream's `chrome.idle`-based sleep/wake
detection (which only splits *its own* web-tab sessions and has no
visibility into this app's data), this project's gap would be real if it
existed — a session left open across a sleep would otherwise accrue
wall-clock duration for a period the machine was frozen. But confirmed
(2026-08-11: this Mac always locks the screen on sleep) that lock fires as
a strict superset of sleep here — every sleep is also a lock, so lock/unlock
already produces the split sleep/wake would add. Verified live: put the
Mac to sleep ~30s mid-session, woke it — the open Code session closed
cleanly at the lock boundary (`doc_switch` → `loginwindow` blip →
`screen locked`), no session spanned the sleep, real activity resumed
cleanly post-unlock.

**Not a universal guarantee** — if lock-on-sleep is ever disabled (System
Settings → Lock Screen), this coverage silently disappears. Not fixing
proactively: consistent with this project's "prove the model first" spirit,
and cheap to revisit (add the two `NSWorkspace` notifications, mirror the
existing lock/unlock split) if that setting ever changes or a different
machine is used.

## Display: browser engine, native shell

"Renders with the browser engine, but that's a separate discussion" was
resolved as: a native app can host a `WKWebView` pointed at local HTML/JS,
so FocusStream's existing `dashboard/timeline.js` and scoring logic
(`window.FS_SCORING`) can survive largely unchanged as the content *inside*
a native window, rather than needing a UI rewrite. This is why Phase 3 is
scoped as porting/hosting, not redesigning.

## Per-app screenshot capture (2026-08-12)

FocusStream replaced its colored-block ribbon with a screenshot-based
display (`decisions/snapshot_implementation.md` there: one screenshot per
session, captured at transit-qualification, downscaled, stored keyed by
session id under `snap:<id>`, never inline in the session row, shown as the
entire card face at the HIGH tier). For that model to extend to native
apps, this project needs an equivalent capture mechanism. Scott's call:
treat this as a real, deliberate pivot on the "window title is the
ceiling" privacy line (see the superseded note above and in CLAUDE.md), not
a quiet scope-creep — but fold it into Phase 1 retroactively rather than
inventing a new phase number, since Phase 1 is where the app itself lives
and the gate gets its own separately-tracked sub-section instead of being
silently rewritten as if it always covered this (see PHASES.md).

**Prototype-first approach:** built a standalone spike
(`Sources/ScreenshotSpike`, a second SwiftPM executable target, not folded
into the main `FocusStream2` binary) before committing to any schema or
SessionManager integration — deliberately learn the mechanism's real
constraints first rather than spec blind.

**Mechanism:** `ScreenCaptureKit`'s `SCScreenshotManager.captureImage`,
targeting a specific window (via `SCShareableContent` filtered by the
frontmost app's pid — reusing the same `NSWorkspace.frontmostApplication`
identity Phase 0 already keys off, no new matching scheme). Window-scoped,
not full-screen — mirrors `captureVisibleTab`'s tab-scoping on the web
side. Triggered off the same `NSWorkspace.didActivateApplicationNotification`
event that already drives session open/close.

**Why a separate target, not a flag in the main app:** Screen Recording is
a third TCC permission class, independent of the already-working
Accessibility + Input Monitoring grants. An unproven capability that might
still be rejected shouldn't risk disturbing signing/entitlements on the
process that's already stable and granted (Phase 1's gate is closed);
a second binary gets its own TCC identity and is trivial to delete if the
idea doesn't pan out. Extended `scripts/build.sh` to take a target name and
sign each with its own identifier (`com.jenson.focusstream2.shotspike` vs
`.native`), reusing the identifier-based (not cdhash-pinned) designated
requirement from the earlier TCC-stability fix.

**Real finding, not anticipated going in:** `SCScreenshotManager.captureImage`
hard-crashes (`Assertion failed: (did_initialize), function
CGS_REQUIRE_INIT` → SIGABRT) under the bare `RunLoop.main.run()` pattern
Phase 0's `main.swift` uses successfully for `NSWorkspace`/`AXUIElement`/
`CGEventTap`. Bisected via isolated repro files (stripped down from the
full spike to find the exact call that crashed) — confirmed
`SCShareableContent` enumeration alone is fine; the crash is specifically
in the capture call. Root cause: ScreenCaptureKit needs a live
WindowServer connection, which a bare CLI process's run loop never
establishes; wrapping the same code in a real `NSApplication` run loop
(`app.setActivationPolicy(.accessory)` — the LSUIElement-equivalent, no
Dock icon — then `app.run()`, capturing from
`applicationDidFinishLaunching`) fixed it immediately, no other changes
needed. This means Phase 1's screenshot capture can't reuse the existing
`main.swift` run-loop pattern as-is; it needs an `NSApplication`-based
entry point once wired into the real app (still LaunchAgent-compatible —
`.accessory` policy is the same "no Dock icon" property `LSUIElement`
gives a full app bundle).

**Spike results (confirmed 2026-08-12):**
- Screen Recording preflight (`CGPreflightScreenCaptureAccess`) returned
  `true` without an explicit prompt from Terminal — flagged at the time as
  possibly inherited from the invoking terminal's own trust, the same
  "child rides on parent's grant" pattern seen with Accessibility during
  Phase 0, and *not yet* the honest LaunchAgent-context test.
  **Correction, same day, once actually installed via `scripts/install.sh`
  as a real LaunchAgent:** that suspicion was right — it was a false
  positive. In a genuine no-trusted-parent context, `SCShareableContent`
  threw `-3801 "The user declined TCCs for application, window, display
  capture"` until Screen Recording was explicitly granted through the
  System Settings pane macOS auto-opened. Unlike Accessibility/Input
  Monitoring's prompt-dialog flow, Screen Recording's first-run UX is a
  System Settings deep-link, not a dialog, and it does not self-resolve —
  a human has to flip the toggle. Once granted, capture succeeded
  repeatedly across several real apps with zero further prompts, so the
  existing stable-identifier signing fix (DECISIONS.md, "TCC grants
  silently invalidated...") does cover this third permission the same as
  the other two — it just needed a real grant first, which Terminal's
  inherited trust had been masking.
- Capture is real and correct: a VS Code window screenshot came back
  sharp, fully legible text, no black/DRM-style frame, correctly scoped to
  just that window (not full-screen).
- Timing: ~120ms for the raw `captureImage` call, ~375ms total including
  downscale (CoreImage) + JPEG re-encode + disk write.
- Size: ~120KB per capture at 1280px-wide target width / JPEG quality 0.6 —
  same knobs FocusStream currently uses for its (larger, HIGH-tier
  card-sized) web snapshots, same order of magnitude in output size.

**Not yet explored (deferred, tracked in PHASES.md's screenshot sub-gate):**
capture triggered off in-app document/window switches rather than just
app-switches; failure modes (DRM'd video, secure text fields, minimized
windows — FocusStream's web-side soft-fail list is the template to mirror);
which window to pick for multi-window apps (spike currently just takes
largest on-screen window per pid, unvalidated as the right heuristic);
actual storage schema (file path vs. blob, still open per PHASES.md); and
wiring into the live `SessionManager`/`Storage` — the spike is deliberately
standalone with zero session-model integration.

## Screenshot capture wired into the live app (2026-08-12)

Once the spike above proved the mechanism, folded it into `FocusStream2`
itself (`Sources/FocusStream2/Snapshot.swift`) — Scott's call to proceed
straight to real integration rather than staying spike-only, since Phase 2
needs both sides capturing comparable data and that requires the real
`SessionManager`/`Storage` wiring, not a standalone harness.

**Storage:** files on disk (`~/.focusstream2/snapshots/<session-id>.jpg`),
path in a new nullable `sessions.snapshot_path` column — chosen over a
BLOB column specifically to keep the never-inline-in-the-row property
FocusStream's own `snap:<id>` separation has (a full-table read must never
risk pulling image bytes).

**Trigger:** first heartbeat a session sees (not session-open) — mirrors
FocusStream's original pre-unification rule ("first heartbeat only, no
refresh"), not the later multi-arm transit-unification (duration timer +
signal cues), which is more machinery than this research prototype's
10s-heartbeat model needs: by heartbeat time the window is both rendered
and still known-frontmost, which is what the render-readiness problem
actually required. Suppressed for browser sessions, same rule as activity
counts (the extension owns Chrome's screenshot).

**Entry-point change forced by the spike's finding:** `main.swift` moved
from top-level statements + `RunLoop.main.run()` to an
`NSApplicationDelegate` + `NSApplication.run()` (`.accessory` activation
policy, so it's still the LSUIElement-equivalent no-Dock-icon shape) —
required because `SCScreenshotManager` needs the WindowServer connection
only a real `NSApplication` establishes (see the spike entry above).

**A new race, found live, not anticipated going in:** the first
integrated test hit `[NC storage] prepare failed: bad parameter or other
API misuse` on shutdown. Cause: `closeCurrentSession` now dispatches its
insert/discard inside an unstructured `Task` (needed to await any
in-flight `snapshotTask` first — the same fix FocusStream's own
"heartbeat-path race" applied). `SessionManager.shutdown()` used to be
fully synchronous, so the SIGINT handler could safely call
`sessionManager.shutdown()` then immediately `storage.close()` — but with
the insert now async, `storage.close()` ran while that Task was still
mid-insert, corrupting the handle out from under it.

**Fix:** `closeCurrentSession` returns its `Task<Void, Never>?` (callers
that don't care — `handleDocChanged`, `checkIdleSplit` — just ignore it);
`SessionManager.shutdown()` and `AppDelegate.shutdown()` are both now
`async` and await the full chain (pending capture → insert → only then
`storage.close()`); the SIGINT handler hands off to a `Task` (`signal()`'s
handler itself can't be `async`) and calls `exit(0)` only after shutdown
actually completes. Verified live: a Ctrl-C mid-session no longer throws,
and the closing session's row lands correctly before the process exits.

**Verified live (2026-08-12):** a real VS Code→Bionic app switch produced
a correct, viewable 112KB/1200×760 screenshot on the heartbeat trigger, a
skip-not-crash when the frontmost app moved on before capture could fire
(the wrong-app guard in `Snapshot.capture` doing its job), and a clean
SIGINT shutdown with the final session's row intact. A follow-up combined
run (TextEdit, single process lifetime) captured a screenshot on the
heartbeat trigger *and* survived SIGINT shutdown in the same run, with
`snapshot_path` correctly populated and the file present on disk — closes
the capture-through-shutdown race with an actual combined observation,
not just the structural argument.
