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
