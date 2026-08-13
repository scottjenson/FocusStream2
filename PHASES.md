# Project Phases — Native macOS Capture (working title)

**Context:** This project is the system-wide successor to FocusStream (a Chrome
extension that tracks web-attention intent — see that project's SPEC.md for
the capture/display model this one is deliberately mirroring). FocusStream
proved that per-signal activity counts (keystrokes, clicks, scroll, clipboard,
media) drive a useful "intent" timeline for the browser. The question this
project exists to answer: **can the same intent model work system-wide, across
native macOS apps, not just web pages?**

This is a **research exploration, not production code.** The goal is to
determine if this is a good idea at all. Privacy/permission concerns (Input
Monitoring is architecturally identical to a keylogger) are accepted and
deferred — solvable later, at an OS level, if and only if this proves valuable
enough to pursue for real. Do not let production-hardening concerns block
phase progress; each phase's validation bar is about *signal and model*, not
robustness.

## How to use this document

Each phase has a **goal** (what it proves) and a **validation gate** (what
must be true before starting the next phase). Work phase by phase, in order —
later phases assume earlier ones are validated, not just "done." If a
phase's validation fails, stop and reconsider the model before proceeding —
don't patch around a failed gate.

Phases 0–1 do not require the browser/extension side at all and can be built
in complete isolation. Phase 2 is the one point where this project and
FocusStream (the Chrome extension repo) must both be touched — expect to work
across two repos for that phase only.

---

## Phase 0 — Prove the signal exists

**Goal:** Determine whether the Accessibility API + a global event tap (Input
Monitoring) can produce app-level intent data rich enough to be worth building
on. A throwaway CLI tool — no storage, no UI, stdout/console dump only.

**Build:**
- `NSWorkspace.frontmostApplication` watcher (app name, bundle ID, window
  title via `AXUIElement`/`kAXTitleAttribute`).
- `CGEventTap` counting keydowns, mouse clicks, scroll events — counts only,
  never content/identity (mirrors FocusStream's `keyboard: 87`-style discrete
  signal counters — never *which* keys).
- Cut/copy/paste counted via the same `CGEventTap`, matching Cmd+X/C/V
  keydowns by physical keycode — never inspects clipboard content. Replaces
  an earlier `NSPasteboard.changeCount`-polling approach, which turned out
  structurally blind to paste (a read, not a write) and collapsed rapid
  copies into one event (see `DECISIONS.md`).
- Join all of the above into one record per app-focus window, printed to
  stdout (or dumped to a file on exit) — no persistence layer.

**Validation gate — all must hold before Phase 1:**
- Permission prompts (Accessibility, Input Monitoring) behave predictably
  across rebuilds — not a dead end for dev iteration (a stable ad-hoc code
  signature should stop repeat prompts; confirm this).
- `CGEventTap` reliably delivers key/click/scroll counts without dropped
  events or noticeable system lag.
- Window titles from real daily apps (TextEdit, VS Code, Photoshop/Preview,
  whatever is actually used day to day) are rich enough to serve as a
  document-identity proxy — spot-check against real specimens, don't guess.
- Frontmost-app changes and event-tap timestamps join into one coherent,
  attributable record (a keystroke can be correctly assigned to the app that
  was frontmost when it landed).

**If this fails:** stop. No downstream phase is worth building on a weak or
unreliable signal.

---

## Phase 1 — Native capture app stands alone

**Goal:** A real (if minimal) LaunchAgent that captures app-level sessions —
admission filtering, heartbeat-style windowing, idle/lock detection — mirroring
the concepts already proven in FocusStream's `content.js`/`background.js`,
writing to its own local SQLite store. No browser involved.

**Build:**
- Persistent background process (LaunchAgent, `LSUIElement` — no Dock icon),
  restart-on-crash via launchd `KeepAlive`.
- Session-block model equivalent to FocusStream's `SessionBlock`, substituting
  app+window identity for URL identity (app name, bundle ID, window title,
  start/end epoch-ms, per-signal activity totals, heartbeats).
- SQLite storage, schema deliberately reserving the merge keys Phase 2 will
  need (see below) even though nothing consumes them yet.
- Idle/lock detection equivalent to FocusStream's idle-split and lock-interval
  logic (event-tap idle-since is simpler to derive here than Chrome's `idle`
  permission was).
- **Per-app screenshot capture** (added 2026-08-12, retroactive scope
  addition — CLAUDE.md's original "window title is the ceiling" line is
  superseded, see DECISIONS.md). Mirrors FocusStream's own snapshot-preview
  feature: one screenshot per session, downscaled and stored keyed by
  session id, never embedded in the session row itself. Mechanism:
  `ScreenCaptureKit` (`SCScreenshotManager.captureImage`), window-scoped (not
  full-screen), triggered off the same frontmost-app-change event already
  driving session open/close. Requires the **Screen Recording** TCC
  permission — a third grant beyond Accessibility/Input Monitoring — and,
  confirmed via a standalone spike, a real `NSApplication` run loop
  (`.accessory` activation policy), not the bare `RunLoop.main.run()` the
  rest of Phase 1 uses; `SCScreenshotManager` hard-crashes
  (`CGS_REQUIRE_INIT`) without one.

**Schema must reserve, even if unused until Phase 2:**
- A `source` discriminator column (`"app"` vs `"web"`).
- Epoch-ms timestamps in wall-clock time (no monotonic/relative clocks that
  would misalign once merged with the extension's data).
- The **browser-suppression rule**: when the frontmost app is a known browser
  bundle ID (Chrome, Safari, etc.), this app only records a session for time
  the extension does *not* already cover (browser chrome itself — settings,
  new-tab page — which FocusStream's own capture spec already treats as a
  gap). Otherwise Phase 2 double-counts every moment Chrome is frontmost:
  once as "app: Chrome" and once as the extension's URL-level session.
- A screenshot reference keyed by session id (file path or blob — TBD),
  pruned whenever its session is pruned. Same non-negotiable shape as
  FocusStream's `snap:<id>` keys: never inline in the row that's read on
  every query.

**Validation gate — all must hold before Phase 2:**
- Querying raw SQLite convincingly answers "what have I been doing on my Mac
  today" — same bar FocusStream holds itself to via `console.table`ing
  sessions.
- The process survives real-world conditions unattended: sleep/wake,
  log-out/log-in, crash-restart via `launchd`.
- The browser-suppression rule is implemented and testable, even though its
  counterpart (the extension side) doesn't exist yet.

**If this fails:** the capture model itself is wrong — fix before coupling
anything else to it. Do not proceed to bridging a broken foundation.

**Screenshot sub-gate (added 2026-08-12) — must hold before screenshots are
trusted as production-quality within Phase 1, separately from the gate
above, which was already closed (`649c0d0`) before this capability existed:**
- Standalone spike (`Sources/ScreenshotSpike`) proves the mechanism: captures
  a real, correctly-rendered, window-scoped JPEG of the frontmost app,
  ~120ms raw capture / ~375ms total including downscale+encode+write,
  ~120KB at 1280px-wide/quality-0.6 — same order of magnitude as
  FocusStream's web-side numbers. **Done, confirmed 2026-08-12.**
- Screen Recording TCC grant stability across rebuilds, using the same
  stable-identifier signing fix as the other two permissions. **Done,
  confirmed 2026-08-12 — corrected same day.** The initial Terminal-run
  preflight (`CGPreflightScreenCaptureAccess` → `true`) turned out to be
  the false positive this item worried about: inherited trust from
  Terminal.app's own grant, not a real grant for the binary. Installed via
  `scripts/install.sh` as an actual LaunchAgent (no trusted parent
  process) and got the real answer — `SCShareableContent` threw `-3801
  "The user declined TCCs for application, window, display capture"`
  until Screen Recording was explicitly granted via the System
  Settings pane macOS auto-opened (`Screen & System Audio Recording` —
  a distinct flow from Accessibility/Input Monitoring's prompt-dialog
  UX, requires a manual toggle, does not self-resolve). Once granted,
  captures succeeded cleanly and repeatedly across several real apps
  (System Settings, Terminal, Code) with zero further prompts —
  confirming the stable-identifier signing fix covers this third
  permission too, same as the other two.
- **Integrated into the live app, not just the spike** (`Snapshot.swift`,
  `AppSession`/`SessionManager`/`Storage`/`main.swift` all touched).
  **Done, confirmed 2026-08-12**: a real VS Code→Bionic switch produced a
  correct 112KB/1200×760 screenshot on the first-heartbeat trigger, keyed
  by session id in `sessions.snapshot_path`, file on disk under
  `~/.focusstream2/snapshots/`. Required moving `main.swift` off
  `RunLoop.main.run()` onto a real `NSApplication` run loop (the spike's
  `CGS_REQUIRE_INIT` finding applies to the whole app, not just the
  spike). Also surfaced and fixed a real shutdown race (storage closing
  while an async insert was still pending) — see DECISIONS.md, "Screenshot
  capture wired into the live app."
- **Combined capture-through-shutdown, done, confirmed 2026-08-12:** a
  single run (TextEdit) captured a screenshot on the heartbeat trigger and
  survived SIGINT shutdown with `snapshot_path` correctly populated in the
  row and the file present on disk — no corruption, no race.
- Still not explored: capture triggered off in-app doc/window switches
  (not just app-switches), failure modes (DRM'd video, secure fields,
  minimized windows — FocusStream's soft-fail list is the template),
  multi-window apps (currently picks largest on-screen window per app —
  untested whether that's the right heuristic).

---

## Phase 2 — Bridge the extension in

**Goal:** Chrome becomes a data source, not a database owner. FocusStream's
`background.js` relays SessionBlocks to this project's SQLite store via Chrome
Native Messaging, instead of writing `chrome.storage.local`.

**Touches both repos:**
- This project: implements the Native Messaging host (a small stdin/stdout
  protocol handler, registered via a native messaging manifest macOS/Chrome
  look up by name) that receives SessionBlocks and writes them into the same
  SQLite store as Phase 1, tagged `source: "web"`.
- FocusStream: `background.js` changes from writing `chrome.storage.local` to
  relaying finalized SessionBlocks out over Native Messaging. Per
  FocusStream's own CLAUDE.md, this requires a SPEC.md change proposed and
  approved there *before* code changes — do not treat this as exempt just
  because the initiating work is happening in this project.

**Screenshot bridging (discussed 2026-08-12, not yet built) — read before
touching either side's snapshot code:**

Both sides already independently capture one screenshot per session, keyed
by session id, pruned when the session is (FocusStream's `snap:<id>` in
`chrome.storage.local`; this project's `Snapshot.swift` writing
`~/.focusstream2/snapshots/<id>.jpg`, referenced by `sessions.snapshot_path`
— see DECISIONS.md, "Per-app screenshot capture" and "Screenshot capture
wired into the live app"). The lifecycle rules already agree; the
*representation* does not, and reconciling that is real bridge work, not a
relay no-op:

- **FocusStream's format:** a `data:image/jpeg;base64,...` string — text,
  ~33% larger than raw bytes, meant to be handed straight to an `<img src>`.
- **This project's format:** raw JPEG bytes in a file on disk; SQLite holds
  only the path.
- **Decided (Scott, 2026-08-12): converge on one shape.** Web-sourced
  screenshots must land as ordinary files in the same
  `~/.focusstream2/snapshots/` directory, referenced by `snapshot_path`
  exactly like app-sourced ones — not a second, source-conditional
  representation. Rejected alternative: keep `data:` URLs as a text column
  for web rows only — less bridge-side work, but it would force Phase 3's
  display code to branch on `source` just to load an image, permanently.
  `snapshot_path` should mean the same thing for every row, forever.

**What this requires building (not yet done):**
1. `background.js` relays the session's `data:` URL string alongside its
   SessionBlock over Native Messaging (one more field on a message the
   bridge needs to send anyway — not a new mechanism). Subject to
   FocusStream's own SPEC.md-approval-first rule, same as the rest of this
   bridge.
2. The native Native Messaging host decodes the base64 payload and writes
   it to `~/.focusstream2/snapshots/<session-id>.jpg` — same path
   convention `Snapshot.swift` already uses for app-sourced captures.
3. **`Storage.insert` needs a small refactor first.** It currently *derives*
   `snapshot_path` by checking the filesystem itself
   (`FileManager.default.fileExists`, see `Storage.swift`) — a pattern
   written assuming native capture, where by the time `insert` runs the
   file either already exists or never will. That assumption breaks once a
   second producer (the bridge) exists: for a web session the file is being
   *written as part of handling the incoming message*, not pre-existing at
   some earlier, unrelated point. Fix: change `insert` to take an explicit
   `snapshotPath: String?` parameter instead of re-deriving it from disk
   state, so both producers (native heartbeat capture, bridge-decoded web
   capture) call the same method the same way, honestly, rather than one of
   them racing a filesystem check the other doesn't need.

**Validation gate — all must hold before Phase 3:**
- Web and app sessions coexist in one SQLite store without double-counting —
  the Phase 1 browser-suppression rule actually holds under real, observed
  use (not just reasoned about).
- The bridge survives the native app being briefly down or restarted — Chrome
  must not lose data if this project's process isn't running when a session
  finalizes.
- FocusStream's existing capture-side behavior (admission filters, idle
  split, lock intervals) is unchanged from the extension's own perspective —
  this phase changes storage routing only, never capture logic.
- Web-sourced and app-sourced rows both resolve to a real, viewable
  screenshot file via `snapshot_path`, in the same directory, with no
  source-conditional logic needed to load one — the "one uniform shape"
  decision above actually holds under real, observed use.

**Status (2026-08-13): bare plumbing built and confirmed live, gate NOT
yet closed.** Scott approved relaxing FocusStream's own "spec-first" rule
for this one change, given both projects are still probing whether the
whole approach holds up — see that repo's `decisions/capture_design.md`,
"Native Messaging debug bridge" for the full story and the explicit note
that SPEC.md itself was deliberately NOT updated. Read that entry before
touching either side's bridge code again.

What exists now: `NativeMessagingHost` target (reads/writes Native
Messaging framing, loops for the connection's lifetime, acks each message),
`Storage.insertWebSession`, the Chrome host manifest + install.sh/
uninstall.sh wiring, `background.js` dual-writing (chrome.storage.local
unchanged + best-effort relay), all four of screenshot bridging's build
steps above done exactly as specced (including the `Storage.insert`
refactor, already merged separately — see git history). Confirmed against
real Chrome + real native app, not just the test harness: `source='web'`
rows landing in the real SQLite store with correct URLs/titles/activity
counts and real, viewable snapshot files via `snapshot_path`.

Two real bugs found and fixed getting there, both instructive for whatever
breaks next — full detail in FocusStream's `decisions/capture_design.md`:
1. `port.postMessage()` has no delivery callback; an immediate
   `port.disconnect()` right after it was tearing the port down before
   Chrome had launched the host and flushed the message — silent 100%
   failure, no thrown error, no `chrome.runtime.lastError` (self-initiated
   disconnects don't set it). Fixed properly with a real ack: the host
   writes a small framed JSON reply after handling each message;
   `background.js` waits for `port.onMessage` before disconnecting, with a
   5s timeout only as a dead-host safety net, never the expected path. (A
   first-pass fix used a flat `setTimeout(500)` instead — worked, but
   Scott correctly called it out as a latent flake; don't reintroduce that
   pattern.)
2. `Storage.swift` is shared via symlink between the always-running
   LaunchAgent (stdout is a free console) and the Native Messaging host
   (stdout is Chrome's strict protocol channel — nothing but frames may
   ever land there). A plain `print(...)` in `Storage.open()` was
   corrupting every ack after it. Fixed: all of `Storage.swift`'s logging
   goes through a `storageLog` helper that writes to stderr, never stdout.
   Any future file shared between these two targets needs the same
   discipline — stdout is not a safe default for anything reachable from
   `NativeMessagingHost`.

What's NOT yet validated (the gate items above are aspirational, not
closed): no real concurrent web+app double-counting check, no
native-app-down resilience check, and — per Scott's framing at the top of
this status note — the deeper bugs are expected to surface once the
ribbon/timeline display (Phase 3) is actually rendering this data, not
from plumbing-level testing alone. Don't treat this status block as
"Phase 2 done, move to Phase 3" — it's "the wiring works, the real
stress-test hasn't happened yet."

**If this fails:** isolate the fix to the bridge itself. By this point Phase
1's capture and the extension's capture are each independently proven, so
bugs here are integration bugs, not model bugs — don't go back and re-relitigate
either side's capture model to fix a bridging issue.

---

## Phase 3 — Native display

**Goal:** Port FocusStream's `dashboard/timeline.js` (and its supporting
display code) into a `WKWebView` hosted inside a native window, reading from
this project's SQLite store instead of `chrome.storage.local` — validating
"the browser engine renders it, the native app hosts it."

**Build:**
- A native window hosting `WKWebView`, pointed at local HTML/JS ported from
  FocusStream's `dashboard/`.
- A read path from SQLite into whatever shape `timeline.js` and
  `window.FS_SCORING` expect — adapting the data-access layer, not the
  scoring/rendering logic itself.

**Validation gate — all must hold before Phase 4:**
- FocusStream's existing scoring/rendering logic (§6 of its SPEC.md) works
  against the new data source with routing changes only — no redesign
  required.
- The dashboard renders both `source` kinds (`"app"` and `"web"`) in one
  coherent chronological stream — additive change to the display model, not
  a rework.
- Performance holds reading from SQLite at whatever volume Phases 1–2 have
  actually accumulated by this point (not synthetic/small-scale data).

**If this fails:** the display layer needs rework, not the data model — this
should be cheap to isolate since capture is already proven by Phases 1–2.

---

## Phase 4 — Global hotkey + Expose-style overlay

**Goal:** The actual product moment this whole project exists to reach — a
system-wide hotkey (held anywhere in the OS) pops a borderless panel showing
the Phase 3 view.

**Build:**
- Global hotkey registration (`NSEvent.addGlobalMonitorForEvents` or
  equivalent) independent of which app currently has focus.
- A borderless/floating panel window, shown on trigger, hidden on release or
  dismiss, hosting the Phase 3 `WKWebView` view.

**Validation gate:** N/A — this is the last phase. Success here *is* the
research question answered: is a system-wide, intent-weighted "what have I
been doing" overlay actually a good idea, assuming Phases 0–3 held up on
their own terms.

---

## Cross-cutting notes

- **Don't backfill.** Each phase's validation gate should be checked
  honestly before starting the next — the whole point of phasing this is to
  kill the project early and cheaply if the signal or model turns out weak,
  rather than discovering that at Phase 4.
- **Reuse FocusStream's concepts, not its code.** The session-lifecycle
  model (admission filters, heartbeat windowing, idle/lock handling) is
  proven and worth mirroring closely; the actual JS is browser-specific and
  won't port directly.
- **Phase 2 is the only phase requiring coordinated changes across two
  repos** — plan for that explicitly rather than discovering it mid-phase.
