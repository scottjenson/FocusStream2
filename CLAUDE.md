# Native macOS Capture (working title)

Research exploration: can FocusStream's web-attention "intent" model
(per-signal activity — keystrokes, clicks, scroll, clipboard, media — driving
a chronological, weighted timeline) work **system-wide**, across native macOS
apps, not just web pages? Not production code. Goal is a go/no-go answer, not
a shippable tool. See `PHASES.md` for the phased build plan and validation
gates — read it before starting any work here, and check the current phase's
gate before moving to the next.

## Relationship to FocusStream

This project is the system-wide successor to FocusStream (a separate repo —
a Chrome extension). FocusStream proved the *model* (session-block capture,
per-signal activity totals, admission filters, heartbeat windowing,
idle/lock detection, a scored/tiered timeline display). This project reuses
those **concepts**, not the code — the actual capture mechanism is completely
different (native macOS APIs vs. DOM events). Read FocusStream's `SPEC.md`
(and `spec/capture.md`, `spec/display.md`) once to understand the model
being mirrored; don't expect to port JS directly.

Phase 2 onward requires touching both repos (Native Messaging bridge). When
that phase is reached, FocusStream's own CLAUDE.md governs changes made
*there* — its "spec changes approved before code changes" rule applies
regardless of which repo initiated the work.

## Stack

- **Swift**, targeting macOS. No cross-platform ambition — this explicitly
  leans on macOS-only APIs (Accessibility, `CGEventTap`, `NSWorkspace`), so
  there's no reason to add abstraction for portability.
- No app-lifecycle chrome needed — this runs as a background **LaunchAgent**
  (`LSUIElement = true`, no Dock icon, no menu bar UI required unless useful
  for debugging). `launchd` handles process supervision (`KeepAlive`,
  restart-on-crash) — don't hand-roll keepalive logic.
- Storage: SQLite (via `SQLite.swift` or raw C API — pick whichever is less
  friction; this is a research prototype, not a place to evaluate ORMs).
  Schema conventions carried over from FocusStream's `SessionBlock` — see
  `PHASES.md` Phase 1 for the required fields.
- Phase 0 has no persistence at all — stdout/console only. Don't build
  storage before Phase 0's validation gate is met.

## Required macOS permissions

- **Accessibility** (`AXIsProcessTrusted`) — frontmost app + window title.
- **Input Monitoring** (`CGEventTap` / `IOHIDCheckAccess`) — global
  keystroke/click/scroll *counts only*, never identity or content. This is
  architecturally the same capability class as a keylogger; that's a known,
  accepted trade-off for this research phase (see PHASES.md's framing), not
  an oversight to flag repeatedly.
- Both are granted via System Settings → Privacy & Security, per-app,
  no App Store review needed for local unsigned/dev-signed builds.
- **Dev-signing note:** an unstable code signature re-triggers permission
  prompts on every rebuild. Sign with a stable identity (ad-hoc or a local
  self-signed cert) early to stop this from becoming dev-loop friction —
  confirm this actually holds during Phase 0 (it's listed as a Phase 0
  validation item, not an assumption to take on faith).

## What NOT to capture

Mirrors FocusStream's existing privacy posture — carry it over deliberately,
don't relitigate it per phase:
- Keystroke/click counts only, never identity (no keylogging of *content*,
  ever — the count is the signal, same as FocusStream's `keyboard: 87`).
- No clipboard *contents* — only whether `NSPasteboard.changeCount` moved.

**Superseded 2026-08-12 (Scott's call, discussed and deliberate — see
DECISIONS.md):** this section previously also said "no screen recording, no
per-app content/screenshot scraping... window title is the ceiling for
document identity." That line is no longer true. FocusStream's own new
screenshot-based display (replacing its colored-block model) needs a native
per-app screenshot equivalent to work, so this project now captures one
screenshot per session — mirroring FocusStream's own snapshot-preview
feature (one image per session, downscaled, stored keyed by session id,
never embedded in the session row). This is a real privacy-posture change,
stated here on purpose rather than silently expanded, the same way
FocusStream's own snapshot decision doc states its property change out
loud. Mechanism, TCC permission (Screen Recording), and spike findings are
in PHASES.md Phase 1 and DECISIONS.md. What still holds: no keystroke/click
*content*, no clipboard *contents* — those two lines above are unaffected.

## Logging convention

Carry over FocusStream's convention: liberal `print`/logging with a
consistent prefix (e.g. `[NC capture]`, `[NC bridge]` once Phase 2 exists) so
output is filterable. Log lifecycle transitions (app focus change, session
start/end, permission state changes) — this is a research tool; the logs
*are* the primary debugging surface until Phase 3 gives it a real UI.

## Workflow

- Discuss before coding (per global CLAUDE.md) — this applies doubly here
  since the whole point of phasing is to validate before building further.
- Never `git commit`/`git push` without explicit approval.
- The purpose of this project is to explore and understand. While we want to
  by default follow spec.md and decisions.md, we may revisit them. If that
  happens, it's an important moment to stop, discuss, and redocument.
- Check the current phase's validation gate in `PHASES.md` honestly before
  starting the next phase's work. A gate that hasn't been checked isn't
  passed.
