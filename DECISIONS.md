# Design Reasoning

The *why* behind PHASES.md and CLAUDE.md — decisions and their rejected
alternatives, kept so reasoning isn't lost.

**Before adding an entry, apply this test:** if this specific finding
disappeared, would someone redo a dead end or repeat a mistake? If yes,
it belongs here — as the decision and the reason, in the past tense, done.
If the honest answer is "no, it just documents that we worked on this,"
it doesn't belong here — it belongs in a commit message or session memory
instead, not here as well.

**Template for a new entry** — fill this in, don't exceed it:

```
## <Decision, stated as the thing now true — not the topic explored>

<1-2 sentences: what was decided, and what alternative(s) it was decided
over, if there were real ones.>
<1-2 sentences: the reason — the constraint or finding that makes this the
right call.>
<Optional, its own short paragraph, only if a future reader would
otherwise redo dead-end work to rediscover it: rejected fallbacks tried,
in one line each — no per-attempt narrative, just name + why it failed.>
<Optional, 1 sentence, only if a future reader would otherwise redo it:
"Accepted gap: ...">
```

Two short paragraphs is the target; three (decision, reason, one more —
gap or rejected-alternatives, not both) is the ceiling. A fourth
paragraph, per-attempt narrative, or specific numbers/timestamps not
load-bearing to the decision are the signal to stop — either the finding
isn't resolved into a decision yet (say so in one line and stop) or
what's being written is debugging log, not a decision.

**Where the debugging narrative actually goes:** git commit messages (for
what changed and why, tied to the diff itself) and session memory (for
project-state tracking across conversations). This file is not a backup
copy of either — if you're about to write "found via spike, confirmed
live, then re-tested, results were..." stop and ask whether that's a
decision or a log entry before adding it here.

## Why this is a separate project, not part of FocusStream

Different runtimes, different permission models, different debugging
tools. A separate repo also makes Phase 0's "throwaway, prove it or kill
it" spirit literal — deletable without touching FocusStream if the signal
turns out weak. Cost accepted: Phase 2 (bridging the extension in) is the
one point where both repos must be touched together.

## Capture depth ceiling: window title, not accessibility-tree walking

Three tiers considered: (1) frontmost app + window title, (2) same but
relying on title bars to reflect active document/tab in multi-doc apps,
(3) full AX-tree walking to read tab bars/document lists/on-screen
content. Tier 3 rejected — app-specific, brittle across app updates, same
invasiveness class as screen recording. Window title is the accepted
ceiling for document identity; per-document editing state (which tab,
dirty buffer) is an accepted gap.

**Superseded 2026-08-12 (Scott's call):** FocusStream's new
screenshot-based display needs a native per-app screenshot equivalent.
Added as a deliberate pivot, not Tier-3 creep — screenshots are one
uniform OS capture call, not per-app special-casing — but it does cross
the "window title is the ceiling" line, so it's recorded here and in
CLAUDE.md rather than silently expanded. See "Per-app screenshot capture"
below.

## Input Monitoring (CGEventTap) accepted despite being keylogger-adjacent

Accessibility alone gives presence, not intent — a global event tap
(counts only, never content/identity) is the only way to get system-wide
keystroke/click/scroll intent signal. Named as a real trust cost (macOS
surfaces this permission distinctly; long-term use would face real
scrutiny), accepted anyway because this is a research prototype: if the
intent model proves valuable, the privacy/permission problem is worth
solving properly later (potentially OS-level), not before knowing if the
idea has legs. Precedent: this capability stack matches existing
time-tracking apps (RescueTime, Timing, ActivityWatch, WakaTime).

## Storage: native app owns SQLite, not `chrome.storage.local`

`chrome.storage.local` is invisible outside the extension sandbox.
Considered relaying sessions live via Native Messaging with no shared
store, vs. the native app owning a real SQLite file that the extension
exports into. **Decided: the native app owns storage**, once the ambition
became "native app is the product, browser is a data source" — driven by
the global-hotkey/overlay goal, which needs an OS-wide hotkey no Chrome
extension can register. SQLite also gives paging/queries for free instead
of hand-rolled retention pruning.

## Browser-suppression rule (double-counting)

Once both the native app and extension capture simultaneously, the native
app's `NSWorkspace` watcher would otherwise double-count every moment
Chrome is frontmost (once as "app: Chrome," once as the extension's
URL-level session). **Rule:** the native app suppresses activity
accrual and AX title/doc-change watching for known browser bundle IDs,
recording only a coarse presence session for time the extension doesn't
cover (browser chrome itself — settings, new-tab page). This is a
capture-time decision, not a later reconciliation — the native app simply
never records data destined to collide with the extension's.

Browser sessions still open/close normally (so there's no timeline gap)
and still pass the normal admission filter — only activity counts are
suppressed, not the session's existence.

**Scope: `browserBundleIds` = Chrome only**, not Safari/Firefox/Edge — no
extension exists for those, so suppressing them would only discard real
signal with nothing making up the gap. Safari is unsupported for now, not
a bug; revisit only if it gets its own extension.

## Cut/copy/paste: keystroke-only, no clipboard content ever

`NSPasteboard.changeCount` polling can't see paste (a read) and can't
distinguish cut/copy. Counting Cmd+C/X/V keydowns via the existing event
tap gives the same counts-only privacy posture as keys/clicks/scroll.
**Gap accepted:** menu-bar/right-click copy-paste is invisible (no
keystroke fires) — would need AX menu-tree walking, the same Tier-3
territory already ruled out. Not fixing unless the model proves out.

## TCC grants and ad-hoc signing: sign with a fixed identifier-based requirement

Ad-hoc signing (`codesign -s -`) pins its designated requirement to a
`cdhash` (content hash) by default, even with `--identifier` set — so TCC
grants silently break on every rebuild (new bytes → new cdhash), even
though the identifier stays fixed. **Fix:** sign with an explicit
`designated => identifier "..."` requirement (`scripts/build.sh`), which
survives rebuilds. Confirmed stable across clean rebuilds.

**Standing lesson:** a `true` readout from `AXIsProcessTrusted()` or a
toggled-on entry in System Settings is not sufficient evidence data is
actually flowing — the UI can lag real enforcement in either direction.
Cross-check against real captured output (a real window title, nonzero
heartbeat count), and test via the LaunchAgent path specifically — running
the binary from an already-trusted Terminal can ride on the terminal's own
trust and give a false pass.

## stdout must be line-buffered under launchd

Swift's `print()` block-buffers stdout (~4KB) when not attached to a TTY
— true for any `launchd`-redirected log — making a healthy process look
frozen for long stretches. Fixed with `setvbuf(stdout, nil, _IOLBF, 0)` at
startup. Logs are this project's primary debugging surface until Phase 3,
so a live-tailable log matters more than block-buffering's usual
performance case.

## No dedicated sleep/wake handling — lock/unlock covers it

Confirmed this Mac always locks the screen on sleep, so lock/unlock (already
implemented) is a strict superset of sleep/wake for session-boundary
purposes — no separate `NSWorkspace.willSleep`/`.didWake` observers added.
**Not a universal guarantee** — if lock-on-sleep is ever disabled, this
coverage silently disappears; cheap to revisit (mirror the lock/unlock
split) if that setting changes or a different machine is used.

## Display: browser engine, native shell

A native app can host a `WKWebView` pointed at local HTML/JS, so
FocusStream's `dashboard/timeline.js` and scoring (`window.FS_SCORING`)
can survive largely unchanged as content inside a native window. This is
why Phase 3 is scoped as porting/hosting, not redesigning.

## Per-app screenshot capture (2026-08-12)

FocusStream replaced its colored-block ribbon with a screenshot-based
display; matching it natively needs an equivalent capture mechanism.
Scott's call to treat this as a deliberate, named pivot on the "window
title is the ceiling" line (see above), not silent scope-creep.

**Mechanism:** `ScreenCaptureKit`'s `SCScreenshotManager.captureImage`,
window-scoped to the frontmost app's pid, triggered on the session's
first heartbeat (not open — the window may not be rendered yet at the
open instant). Suppressed for browser sessions (extension owns Chrome's
screenshot). Requires the Screen Recording TCC permission, a third grant
beyond Accessibility/Input Monitoring, granted via an explicit
System-Settings toggle rather than a self-resolving dialog.

**Requires a real `NSApplication` run loop, not a bare `RunLoop.main.run()`**
— `SCScreenshotManager` needs a live WindowServer connection the bare form
never establishes. This is why the whole app runs under `.accessory`
activation policy (still the LSUIElement-equivalent no-Dock-icon shape)
instead of a plain CLI run loop, and why session shutdown is fully async
(await pending capture → insert → only then `storage.close()`).

**Storage:** files on disk (`~/.focusstream2/snapshots/<session-id>.jpg`),
path in a nullable `sessions.snapshot_path` column — never inline in the
row, so a full-table read never risks pulling image bytes (mirrors
FocusStream's `snap:<id>` separation).

**Not yet explored:** capture triggered off in-app doc/window switches
(currently only app-switches); failure modes (DRM'd video, secure fields,
minimized windows); multi-window heuristic correctness beyond "largest
on-screen window."

## Use LaunchServices display name for app_name, not `localizedName`

`NSRunningApplication.localizedName` returns an app's self-declared
`CFBundleName` ("Code" for VS Code), not what Cmd+Tab/Dock/Finder actually
show ("Visual Studio Code"). Fixed by using
`FileManager.default.displayName(atPath:)` on the app's `bundleURL`,
confirmed to match Cmd+Tab across several real apps; falls back to
`localizedName` only when `bundleURL` is nil (background/system processes
that never appear in Cmd+Tab anyway).

## Doc-switch must key on window identity, not title text (2026-08-13)

A real session (one untitled TextEdit document, never navigated away)
was splitting into multiple rows because `doc_switch` fired on **any**
`kAXTitleChangedNotification`, including a cosmetic rename as part of
saving ("Untitled" → "Untitled.rtf") — noise, not a real boundary.

**Fix:** distinguish the two AX notifications. A genuinely different
`AXUIElement` window (`kAXFocusedWindowChangedNotification`, confirmed via
`CFEqual` identity, not title text — two windows can share a title, and
one window's title can change without a switch) is a real switch and
closes/reopens a session. `kAXTitleChangedNotification` on the
already-tracked window now only corrects the current session's title/path
in place — no new row. Window/document **identity** is the real signal;
text is not, even when the two look similar from the outside.

**Known residual gap, accepted:** the 1.5s poll fallback (for apps that
don't emit AX notifications reliably) has no window-identity signal
available and is structurally stuck comparing title strings — same
false-positive exposure, for whichever minority of apps land on that path.

## "Click to reopen" for app sessions: ceiling found, workaround in progress

The web side's launcher story is solid (a session's URL reopens it
directly). The native equivalent needs a file path per session.

**`kAXDocumentAttribute` alone: well under 50% coverage**, measured
across a real day's data, unevenly across apps — strong for some (Preview),
near-absent for others (Finder, Acorn, most utilities).

**Fallbacks tried and rejected**, each confirmed against real running
apps, not assumed: open-file-descriptor walk (no real document candidates
on any tested app — apps don't hold the displayed doc open via a live
fd); `LSSharedFileList` recents (requires Full Disk Access, a 4th
sensitive TCC grant); `AXProxy` window attribute (never carries document
identity beyond what AXDocument already gave). AppleScript recovers some
real gaps (e.g. Finder's current folder) but triggers a separate, visible
Automation permission prompt per target app — doesn't scale for a tool
meant to work across arbitrary apps.

**Current approach, spot-validated 2026-08-14:** for document-based apps
specifically (the actually-relevant population — Acorn, TextEdit,
Preview, Office apps, not Finder/utilities), the window title is usually
close to the real filename. `DocPathResolver.swift` uses Spotlight's
`kMDItemLastUsedDate` recency signal as a fallback when AXDocument is
empty: a file opened via Launch Services gets this timestamp set within
~1s, and Spotlight's index catches up within single-digit seconds
(measured live: ~8.4s for one real document). No new TCC permission
required. Triggered off title/doc-change events, retried on the existing
10s heartbeat cadence, capped at 3 attempts; a session that closes before
resolution finishes just persists with no path, doesn't block on it.
Checked directly against SQLite (not just the dashboard) on a real
overnight capture run: 14/17 TextEdit/Preview sessions resolved a correct
`document_path`, all 3 misses were legitimate non-document states (open
dialog, unsaved-untitled doc, one transient nil-title window), not
resolver failures — small single-day sample, not the full coverage sweep,
but enough to close Phase 3's gate on this point (see PHASES.md).
Original investigation scripts (`doc_title_resolve.py`, `DocPathProbe/`)
live on in `spike/scratch/` if the reasoning behind this approach needs
re-deriving.

**Consequence if broader coverage turns out too low to be useful:**
doesn't kill the project — app sessions can still render in the timeline
(already proven) without click-to-reopen, an explicit scope cut. Whether
that's acceptable vs. a browser-only pivot is Scott's call.

**Standing caution:** `tccutil reset` commands are system-wide, not scoped
to one app or test target — confirm that's intended before running one.

## `app://<bundleId>` synthetic URL retired; app sessions carry a genuinely null `url`

The forked `timeline.js`/`assembly.js`/`scoring.js` (Phase 5) is entirely
URL-shaped — `hostOf()` parses `s.url` for identity, three admission
filters in `assembly.js` gate on `s.url` truthiness. The original 5c plan
gave every app session a fake `app://<bundleId>` URL so that code didn't
need to change. Decided instead (2026-08-16/17 discussion) to make `url`
genuinely `null` for app sessions and teach the few real consumers to
handle that directly: `hostOf()` branches on `source === "app"` and
returns `appName`; the three admission filters admit on `source === "app"`
as an OR alongside the url check. `document_path` (already carried
through since Phase 5a) is the real reopen target.

**Why not just patch the fake URL's consumers piecemeal:** a call-site
audit found only two real consumers of `url`-as-identity (`hostOf()`,
downstream `assembly.js` grouping that reads its output) plus the three
admission gates — small enough that removing the placeholder outright was
cheaper and more honest than continuing to launder app identity through a
fake URL string.

**Deliberately NOT changed:** `tabId` — `DashboardQuery.stableTabId
(bundleId)` still gives every app session of one app the same synthetic
tab id, which keeps chain/container plumbing (`treeRootsOf`,
`parseSessions`' `runTail`) *able* to treat same-app sessions as related,
even though nothing currently exercises that path meaningfully for apps
(see "Containers deferred for app sessions" below). Scott's call: don't
foreclose an app-side container concept later by ripping out the one
field a future version of that idea would need. **Accepted gap:** this
means a transit-rejected app-session stub can still falsely
"exit-inherit" via `parseSessions`' `runTail` `tab_closed`-succession
logic, since all same-bundle sessions share one synthetic tabId — a real
but currently-unobserved risk, left as-is rather than fixed.

## Containers deferred for app sessions, not ruled out

FocusStream's container mechanism (`spec/display.md` §6) exists to answer
one specifically web-shaped question: did the user's actions in *other,
spawned tabs* belong to the story of this tab (`openerTabId` lineage, the
middle-click-batch pattern, "returning to LinkedIn"). Native apps have no
analogous spawn-tree phenomenon — a document window doesn't "open" other
windows the way a page opens tabs, and Phase 1's capture doesn't record
anything like an opener edge for apps.

Decided (2026-08-17, Scott's call) not to invent an app-side container
concept now: real usage may show a genuine "leave a document, do
something in the browser, come back" pattern worth modeling later
(document-identity chaining within a time gap, as the native analog of
"same tab"), but there's no data yet to design against, and forcing an
answer now risks modeling nothing real. App sessions render today as
Phase 5's simplest case — a thread of length 1 — same fallback the spec
already defines for an unmerged session. `tabId` synthesis was kept intact
specifically so this stays revisitable (see the `app://` retirement entry
above) rather than a foreclosed dead end.

## Click-to-open routes through `nc://open` for BOTH web and app sessions, not `window.open()`

`window.open(url)` inside `OverlayPanel`'s `WKWebView` does not escape to
a real browser — there's no `WKUIDelegate` implementing
`createWebViewWith:for:windowFeatures:`, so WebKit's default behavior is
to navigate the SAME webview to that URL in place. Found live 2026-08-17:
clicking an expanded web card loaded Google Calendar directly into the
overlay panel, fully interactive (real right-click context menu), instead
of opening Safari/Chrome.

Rather than add a `WKUIDelegate`/navigation-policy interception layer,
web URLs were routed through the same `nc://open/<sessionId>` bridge
already built for app documents (5c) — `DashboardQuery.openTarget`
resolves a session's `url` or `document_path` fresh by id and
`OverlayPanel` calls `NSWorkspace.shared.open` on whichever applies. One
native "leave the panel for real" code path for both sources, rather than
one per source. The panel also now hides itself (`orderOut`) after a
successful open — matches Phase 4's "hidden on release or dismiss"
framing, and since `show()` already reloads the page from scratch on
every open, no separate state-reset (e.g. `cardExpandedKey`) was needed
to make the next hotkey-press start clean.
