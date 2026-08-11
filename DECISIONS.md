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
`stdout.log` — no new `app-focus` lines despite real app switches
happening, with the last line cut off mid-string (`"...reason="` with
nothing after it). Extensive live debugging (`sample`, `log show`,
`launchctl print`) showed the process was actually healthy the entire
time — idle in its run loop, no deadlock, no crash-loop (three different
PIDs across the session turned out to be our own manual
uninstall/install cycles, not autonomous restarts).

**Root cause:** Swift's `print()` block-buffers stdout (~4KB) whenever it
isn't attached to a TTY — true for every `launchd`-redirected LaunchAgent
log. Output was never lost, just sitting in an unflushed buffer; reading
the log file mid-buffer produced the misleading "frozen/truncated" symptom.
Separately and correctly diagnosed in the same session: Input Monitoring
had never actually been granted (no system prompt ever fired for it,
unlike Accessibility, which did) — fixed by manually adding the binary via
System Settings → Privacy & Security → Input Monitoring → "+". That part
was a real, distinct issue, not a buffering artifact.

**Fix:** `setvbuf(stdout, nil, _IOLBF, 0)` at process start, forcing
line-buffering regardless of TTY status. Since logs are this project's
primary debugging surface until Phase 3 gives it a real UI (per
CLAUDE.md's logging convention), the usual performance case for block
buffering doesn't apply here — a live-tailable log matters more.

**Also confirmed in the same session:** direct-terminal invocation
(`.build/release/FocusStream2` run straight from an already-trusted
Terminal.app/iTerm2) is not a representative test of first-run permission
behavior — a child process can produce real AX data without ever
triggering its own visible prompt, riding on the parent terminal's
existing trust. The LaunchAgent path (`launchd`-started, no trusted
parent) is the honest test of what a fresh install actually prompts for.

**Open item, not resolved tonight — narrowed but not root-caused:** after
the buffering fix, `Accessibility trusted: false` / `Input Monitoring
granted: false` printed at every LaunchAgent startup, `universalAccessAuthWarn`
(macOS's own re-authorization warning process) fired on every single
launch, and real window titles never came through (`title=(no title)` on
genuine app switches) — all of this **despite System Settings showing
FocusStream2 listed and toggled on in both Accessibility and Input
Monitoring the entire time.**

Ruled out via a controlled test: unloaded and reloaded the exact same
already-built binary (no rebuild in between) and got `false`/`false`
identically both times — so this is **not** about CDHash changing across
rebuilds (Step 0's identifier-stability fix is confirmed still correctly
holding the identifier fixed; that was never in question). The System
Settings toggle state is desynced from actual TCC enforcement for this
binary specifically, consistently, regardless of rebuild.

**Next step, untried:** reboot (clears TCC daemon state that UI
toggling/unload-reload cycles don't reach) — planned for the next session.
If reboot alone doesn't fix it, try removing FocusStream2 from both
System Settings lists via "−" and letting the next launch generate a
genuinely fresh entry, rather than trusting a toggle on a possibly-stale
existing one.

**Standing lesson, applies to all future testing:** a `true` readout from
`AXIsProcessTrusted()`/`CGPreflightListenEventAccess()` — or a toggle shown
as "on" in System Settings — is not sufficient evidence real data is
flowing. Always cross-check against actual output (a real window title on
a real app switch, a nonzero heartbeat count) before trusting either
signal alone; tonight showed both can be wrong independently of each
other.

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

## Stable ad-hoc signing across rebuilds (Phase 0 gate, confirmed 2026-08-10)

Phase 0's validation gate required confirming, not assuming, that permission
prompts (Accessibility, Input Monitoring) behave predictably across
rebuilds — a stable code signature was named as the fix but never actually
verified. Closed out before starting Phase 1:

**Finding:** plain `swift build` leaves the binary ad-hoc signed with an
identifier SwiftPM derives from the build path
(`FocusStream2-<hash-of-path>`) — this drifts across checkouts/build dirs,
which would re-trigger TCC prompts. Explicitly re-signing with a fixed
`--identifier` (`codesign -s - --identifier com.jenson.focusstream2.native
--force`) keeps the identifier constant across a full clean rebuild
(`rm -rf .build && swift build`), confirmed by inspecting `codesign -dvvv`
before/after. The CDHash (content hash) changes every rebuild as expected —
that's harmless; TCC keys grants on the identifier + ad-hoc signing form,
not CDHash equality.

**Not verified:** a live round-trip (grant permission via System Settings,
rebuild, relaunch, confirm no re-prompt) — deferred as unnecessary given the
identifier-stability mechanism is what TCC documentedly keys on. Revisit if
prompts actually resurface during Phase 1 dev.

**Fix landed:** `scripts/build.sh`, wrapping `swift build` + the fixed-identifier
codesign step in one command, so the dev loop stays one command and the
identifier lives in one tracked place.

## Display: browser engine, native shell

"Renders with the browser engine, but that's a separate discussion" was
resolved as: a native app can host a `WKWebView` pointed at local HTML/JS,
so FocusStream's existing `dashboard/timeline.js` and scoring logic
(`window.FS_SCORING`) can survive largely unchanged as the content *inside*
a native window, rather than needing a UI rewrite. This is why Phase 3 is
scoped as porting/hosting, not redesigning.
