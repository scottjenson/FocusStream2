// Phase 4 — global hotkey (Control+Option+Command+H, "H for History").
//
// Deliberately a SEPARATE CGEventTap from EventCounter's (main.swift),
// not a branch bolted onto it — discussed and decided 2026-08-16 (see
// PHASES.md Phase 4). EventCounter is `.listenOnly` by design (a passive
// counter that must never consume/alter events); this hotkey needs to
// CONSUME the combo (options: .defaultTap, return nil on match) so it
// doesn't leak into whatever app is frontmost — a mode that has no
// business living on the shared counter tap. Keeping them separate also
// means a bug in hotkey matching can't affect the signal-counting the
// rest of the app depends on, and vice versa.
//
// Placeholder step (Phase 4, first slice): log-only on trigger. No
// panel/WKWebView yet — that's the next slice, once this is confirmed
// firing reliably and not leaking into other apps.

import AppKit
import ApplicationServices

final class HotkeyWatcher {
    // ANSI US layout keycode for "H" — same table EventCounter's
    // keycodeC/X/V constants come from (main.swift).
    private static let keycodeH: Int64 = 4

    private static let requiredFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]

    // Modifier-flags mask we actually compare against. Real key events can
    // carry extra flags (e.g. .maskNonCoalesced, .maskSecondaryFn on some
    // keyboards) that aren't part of the chord — comparing raw equality
    // against `event.flags` would make the hotkey flaky depending on
    // keyboard hardware. Intersect with just the modifiers this chord
    // cares about before comparing.
    private static let relevantFlagsMask: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]

    private var tap: CFMachPort?

    var onTriggered: (() -> Void)?

    func start() {
        let eventMask: CGEventMask = 1 << CGEventType.keyDown.rawValue
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap, // NOT .listenOnly — must be able to consume the chord
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
                let watcher = Unmanaged<HotkeyWatcher>.fromOpaque(refcon).takeUnretainedValue()

                guard type == .keyDown else { return Unmanaged.passUnretained(event) }

                let keycode = event.getIntegerValueField(.keyboardEventKeycode)
                let flags = event.flags.intersection(HotkeyWatcher.relevantFlagsMask)

                if keycode == HotkeyWatcher.keycodeH && flags == HotkeyWatcher.requiredFlags {
                    print("[NC hotkey] Ctrl+Opt+Cmd+H triggered")
                    watcher.onTriggered?()
                    return nil // consume — don't let it reach the frontmost app
                }

                return Unmanaged.passUnretained(event) // not our chord — pass through untouched
            },
            userInfo: selfPtr
        ) else {
            print("[NC hotkey] FAILED to create event tap — check Input Monitoring permission")
            return
        }

        self.tap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        print("[NC hotkey] event tap installed — Ctrl+Opt+Cmd+H")
    }
}
