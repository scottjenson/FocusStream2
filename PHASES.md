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

Detailed bug histories, rejected approaches, and investigation trails live in
`DECISIONS.md` and project memory — this document tracks plan and status
only. Don't re-add narrated debugging logs here.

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

**Status: gate passed.** Frontmost-app watcher, event-tap-based key/click/
scroll/cut/copy/paste counters, and stable ad-hoc code signing (no repeat
permission prompts across rebuilds) all confirmed working.

---

## Phase 1 — Native capture app stands alone

**Goal:** A real (if minimal) LaunchAgent that captures app-level sessions —
admission filtering, heartbeat-style windowing, idle/lock detection — mirroring
the concepts already proven in FocusStream's `content.js`/`background.js`,
writing to its own local SQLite store. No browser involved.

**Status: gate passed.** LaunchAgent runs persistently (`launchd`
`KeepAlive`), session model mirrors `SessionBlock` (app+window identity in
place of URL identity), SQLite storage in place, idle/lock detection working.

**Per-app screenshot capture** (scope added 2026-08-12 — see DECISIONS.md;
supersedes this project's original "no screenshots" posture): one
screenshot per session via `ScreenCaptureKit`, downscaled, stored keyed by
session id (`~/.focusstream2/snapshots/<id>.jpg`, referenced by
`sessions.snapshot_path`), never embedded in the row. Requires Screen
Recording TCC (a third grant beyond Accessibility/Input Monitoring). Built,
integrated into the live app, and confirmed working end-to-end including
through shutdown. Not yet explored: capture triggered off in-app doc/window
switches (currently only app-switches), multi-window heuristic correctness
beyond "largest on-screen window."

**Schema notes carried into Phase 2:** a `source` discriminator column
(`"app"` vs `"web"`); epoch-ms wall-clock timestamps throughout; the
**browser-suppression rule** (when a known browser is frontmost, this app
only records time the extension doesn't already cover — otherwise Phase 2
double-counts every moment Chrome is frontmost).

---

## Phase 2 — Bridge the extension in

**Goal:** Chrome becomes a data source, not a database owner. FocusStream's
`background.js` relays SessionBlocks to this project's SQLite store via Chrome
Native Messaging, instead of writing `chrome.storage.local`.

**Touches both repos:**
- This project: implements the Native Messaging host (stdin/stdout protocol
  handler) that receives SessionBlocks and writes them into the same SQLite
  store as Phase 1, tagged `source: "web"`.
- FocusStream: `background.js` relays finalized SessionBlocks over Native
  Messaging instead of (or alongside) `chrome.storage.local`. Per
  FocusStream's own CLAUDE.md, spec-first changes there normally apply —
  Scott explicitly relaxed that for this debug-bridge stage (see that
  repo's `decisions/capture_design.md`, "Native Messaging debug bridge");
  SPEC.md itself was deliberately not updated yet.

**Screenshot bridging:** both sides capture one screenshot per session,
keyed by session id, pruned with the session — lifecycle already agrees.
Representation is converged: web-sourced screenshots decode to ordinary
files in the same `~/.focusstream2/snapshots/` directory, referenced by
`snapshot_path` exactly like app-sourced ones (no source-conditional
loading logic, ever). `Storage.insert` takes an explicit `snapshotPath`
parameter rather than deriving it from filesystem state, so both producers
(native heartbeat capture, bridge-decoded web capture) go through it the
same way.

**Status (2026-08-13): plumbing built and confirmed live against real
Chrome + real native app — gate not formally closed.** `NativeMessagingHost`
target, `Storage.insertWebSession`, host manifest + install/uninstall
wiring, `background.js` dual-write (chrome.storage.local unchanged +
best-effort relay), and full screenshot bridging are all in place and
verified: `source='web'` rows land with correct URLs/titles/activity counts
and viewable snapshots.

**Not yet validated:** real concurrent web+app double-counting under
sustained use, native-app-down resilience, and — per Scott's framing —
the deeper integration bugs are expected to surface once the Phase 3
display is actually rendering this data, not from plumbing-level testing
alone. Treat this as "the wiring works, the stress-test hasn't happened,"
not "done."

**If this fails:** isolate the fix to the bridge itself — Phase 1's capture
and the extension's capture are each independently proven, so bugs here are
integration bugs, not model bugs.

---

## Phase 3 — Native display

**Goal:** Port FocusStream's `dashboard/timeline.js` (and its supporting
display code) into a `WKWebView` hosted inside a native window, reading from
this project's SQLite store instead of `chrome.storage.local` — validating
"the browser engine renders it, the native app hosts it."

**Validation gate — all must hold before Phase 4:**
- FocusStream's existing scoring/rendering logic (§6 of its SPEC.md) works
  against the new data source with routing changes only — no redesign
  required.
- The dashboard renders both `source` kinds (`"app"` and `"web"`) in one
  coherent chronological stream — additive change to the display model, not
  a rework.
- Performance holds reading from SQLite at whatever volume Phases 1–2 have
  actually accumulated by this point (not synthetic/small-scale data).
- App sessions carry a reliably resolvable file path so "click to reopen"
  works for the app side the way a URL does for the web side (see below).

**Approach:** rather than build the real `WKWebView`/native-window
integration up front, a throwaway spike (`spike/`) dumps SQLite → JSON
shaped like FocusStream's `SessionBlock` and feeds it to an **unmodified**
copy of `dashboard/timeline.js`, to validate the rendering model cheaply
before committing to native scaffolding.

**Status: gate closed 2026-08-14, deliberately incomplete.** This is a
research prototype — closing the gate means "enough signal to move
forward," not "no bugs remain." Real gaps are expected to keep surfacing;
the point of Phase 4/5 is to get to an interactive prototype that finds
and fixes them faster than static spike passes can. Checked against each
gate criterion honestly:

- **Rendering model: holds.** Combined app+web sessions render as one
  coherent chronological ribbon; merge/chain/container logic works
  correctly on real app data once fed correctly-shaped input.
- **Both `source` kinds in one stream: holds.** Confirmed additive, no
  rework of `timeline.js`.
- **Performance at real volume: adequate, not rigorously measured.** The
  live overnight capture run (still ongoing) produced 579 sessions
  (459 app / 120 web) with no observed slowdown in the spike dashboard.
  Not stress-tested beyond that.
- **Click-to-reopen: capture-side confirmed, dashboard-side not built.**
  `DocPathResolver`'s Spotlight-recency fallback was checked directly
  against SQLite (not just eyeballed in the dashboard) on real TextEdit/
  Preview sessions: 14/17 resolved a correct `document_path`, and the 3
  misses were all legitimate non-document states (file-open dialog,
  unsaved-untitled doc, one transient nil-title window) — not resolver
  failures. Sample is small and single-day, not the full coverage sweep
  originally scoped. Separately, and not yet fixed: `spike/dump_sessions.py`
  never reads `document_path` into `sessions.json`, so the dashboard
  itself can't click-to-reopen today even though the underlying data
  exists — deferred to Phase 5 rather than patched into the throwaway
  mapper now.
- **Two real capture bugs found and fixed** in `main.swift` (app display
  name; a doc-switch false-firing on cosmetic title-text changes) — see
  DECISIONS.md.
- **Standing architectural tension, not yet resolved:** `SessionBlock` is
  entirely web-shaped (URL-keyed identity, tab/opener concepts); native apps
  have no real equivalent. The spike works around this in the mapper only
  (synthetic `app://<bundleId>` URLs, composed titles) by deliberate choice,
  to avoid forking the well-tuned `timeline.js`. Carried into Phase 5 rather
  than resolved here.

**Accepted as open, carried forward rather than blocking:** full-day
coverage sweep for `DocPathResolver`, dashboard-side path wiring, and the
`SessionBlock` native-identity question all move to Phase 5 (or get
revisited if Phase 4 surfaces something sharper). The overnight capture
LaunchAgent is left running — no reason to stop it; more real data only
helps later phases.

---

## Phase 4 — Global hotkey + Expose-style overlay

**Status: starting 2026-08-14**, following Phase 3 gate closure above.

**Goal:** The actual product moment this whole project exists to reach — a
system-wide hotkey (held anywhere in the OS) pops a borderless panel showing
the Phase 3 view.

**Build:**
- Global hotkey registration (`NSEvent.addGlobalMonitorForEvents` or
  equivalent) independent of which app currently has focus.
- A borderless/floating panel window, shown on trigger, hidden on release or
  dismiss, hosting the Phase 3 `WKWebView` view.

**Progress (2026-08-16): hotkey + panel mechanics confirmed working,
static placeholder content only.**

- **Hotkey (`HotkeyWatcher.swift`): Control+Option+Command+H.** Chosen and
  discussed 2026-08-16 — deliberately a separate, dedicated `CGEventTap`
  from `EventCounter`'s (main.swift), not a branch on the shared one:
  `EventCounter` is `.listenOnly` by design (must never consume/alter
  events, a passive counter); the hotkey needs to *consume* the chord
  (`.defaultTap`, returns `nil` on match) so it doesn't leak into whatever
  app is frontmost, and keeping the two taps separate means a bug in
  hotkey matching can't affect the signal-counting the rest of the app
  depends on. Verified live: 12/12 presses logged with no misses and no
  leakage into the two frontmost apps tested against.
- **Panel (`OverlayPanel.swift`): `NSPanel` + `.nonactivatingPanel` +
  `.floating` level**, hosting a `WKWebView`, centered on whichever screen
  the cursor is on (not the main window's screen — matters for a
  global-hotkey overlay). Hotkey toggles show/hide. Confirmed working live.
- **Content is a static placeholder string** (`OverlayPanel.swift`'s
  `placeholderHTML`) — deliberately, to prove the hotkey/panel/webview-
  hosting mechanics in isolation before any rendering-code complexity
  (Phase 5's fork/audit work) gets anywhere near it.

**Not yet built / open questions carried forward:**
- **Real content.** Wiring FocusStream's (forked) rendering code into this
  panel is Phase 5 work, not Phase 4 — see Phase 5 below. Once it lands,
  this phase's "does the webview reload each time it's shown, or stay warm
  and get pushed fresh data" question (raised 2026-08-15, still
  undecided) becomes live — it's the same bridge-design question as
  Phase 5's 5c (native reopen bridge), worth deciding once for both rather
  than twice.
- **Panel polish untouched:** no dismiss-on-click-outside or Escape-key
  handling yet; multi-monitor/Spaces behavior beyond cursor-screen
  centering unexercised; whether `.nonactivatingPanel` (chosen so the
  overlay doesn't steal focus for a glance-and-dismiss feel) still behaves
  correctly once the content inside is actually clickable (a static
  placeholder can't test this) is unverified.

**Validation gate:** N/A — this is the last phase. Success here *is* the
research question answered: is a system-wide, intent-weighted "what have I
been doing" overlay actually a good idea, assuming Phases 0–3 held up on
their own terms.

---

## Phase 5 — Bring web rendering into this repo

Raised 2026-08-14: if Phase 3's combined-data model proves out, the natural
next step is to move FocusStream's web rendering code (`dashboard/`,
`timeline.js`, scoring) into this project directly, rather than continuing
to treat it as an external, spike-only dependency — making the display
properly interactive instead of a static JSON-dump spike.

**Decision (2026-08-16, Scott's call): hard fork, not shared/reused code.**
`timeline.js`/`dashboard.js` become this project's own files, copied in and
maintained here, not an external dependency FocusStream continues to own.

**Why fork, not reuse:** an audit of `timeline.js`/`dashboard.js` (24 call
sites reading URL/title/tabId/openerTabId or calling `hostOf()`/
`siteNameOf()`) found that web-vs-app differences aren't a few isolated
branches — nearly every identity-bearing code path (grouping key, display
name, reopen target, tab/opener tree) needs source-aware handling. Keeping
that shared with FocusStream would mean every future app-driven change
either threads a `source` branch through code FocusStream's own spec-first
process governs, or keeps quietly relaxing that process the way the Phase 2
dual-write already did — eroding the "FocusStream stays a standalone
extension" goal a second time, in the same direction. Forking stops that
erosion: FocusStream's rendering code no longer needs to know this project
exists, matching (mostly) how its capture code already doesn't once the
dual-write is in place.

**Known cost, accepted:** no automatic convergence. Bugfixes/scoring tuning
made in FocusStream's `timeline.js` after the fork point won't propagate
here. FocusStream's `siteNameOf()` in particular is still actively tuned
(dated comments through 2026-08-02) — expect real drift over time, not a
one-time cost. No sync mechanism planned yet; revisit periodically
(manually diff and port web-side fixes) if drift starts costing real bugs,
rather than building sync machinery preemptively.

**Sequencing:** fork happens first, before any source-aware branching work
(5b below) — branching a file you're about to fork means redoing that work
twice.

**Fork done (2026-08-16).** `index.html`, `dashboard.js`, `timeline.js`,
`transit.js` copied from `spike/dashboard/` into `Sources/Dashboard/` —
byte-identical at copy time, now this project's own maintained files.
`spike/dashboard/` (including its `sessions.json` dump and 335-file
snapshot copy — a subset of the real, permanent `~/.focusstream2/
snapshots/` store, not a second independent collection) and
`spike/dump_sessions.py` were deleted: both were one-time bridges to prove
the rendering model cheaply before committing to real scaffolding (Phase
3's stated purpose), and that job is done — `Sources/Dashboard/` is now
the real target, and what it needs next is a *live* data path (5a/5c
below), not a better static-JSON dumper, so keeping the old dump script
around would have meant maintaining a tool with no future use rather than
a useful fixture.

**Scope, from the call-site audit (2026-08-15):**

- **5a — Live data path.** `Sources/Dashboard/` currently has no data
  source at all (the JSON-dump path it was fed from is deleted). Needs a
  replacement that includes `document_path` (the mapper never carried it —
  the literal cause of "click to reopen does nothing for app rows" from
  Phase 3) and, per Phase 4's still-open question, a decision on whether
  the webview reloads/re-dumps on each hotkey trigger or stays warm and
  gets pushed fresh data — this is the same bridge-design question as 5c
  below, worth deciding once for both rather than twice.
- **5b — Source-aware identity/display pass.** Branch `hostOf()`,
  `siteNameOf()`'s call sites, admission filters (`s.url` truthiness
  gates), and search/grouping (`dashboard.js`'s `matches()`/`byUrl`) on
  `source`, preferring `appName`/`document_path` over URL-inference for app
  rows. Mechanical, bounded — no open design questions, the audit is
  effectively the ticket list. Fixing `hostOf()` and `siteNameOf()`
  resolves most downstream call sites for free, since they're consumers of
  those two functions' output.
- **5c — Native reopen bridge.** New capability, not a branch:
  `chrome.tabs.create` (the web reopen mechanism) has no native-app
  equivalent. Needs a real webview → Swift bridge to open a document/reveal
  a file. Scope alongside Phase 4's live-data bridge (webview reading
  SQLite live rather than a static dump) — same mechanism shape, worth
  building once for both.
- **5d — Tab/opener tree question (open design decision, not yet
  resolved).** `tabId`/`openerTabId` model real browser tab-spawn lineage;
  native apps have no equivalent, and faking it (current spike: stable hash
  of bundle id) doesn't approximate anything real — it just makes every
  session of one app falsely look like one continuous chain. Needs an
  explicit decision before 5b's chaining/merge logic is written for app
  rows: either app sessions get no tree at all (isolated leaves — honest,
  loses same-app chaining), or a native-appropriate tree concept gets
  invented (e.g. chain by `document_path` equality within a time gap, as
  the native analog of "same tab"). Discuss and decide separately — don't
  bundle into 5b's mechanical branching.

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
