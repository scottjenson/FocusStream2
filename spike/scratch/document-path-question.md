# macOS: reliably finding the file a frontmost window is showing

## Context

I'm building a macOS background utility (Swift, LaunchAgent, no Dock icon)
that logs "sessions" of app usage — which app was frontmost, for how long,
with a window title — into a local SQLite database. One planned feature is
a "click to reopen" launcher: clicking a logged session in a timeline UI
should reopen the actual file/document that was on screen at the time.

## What I've tried

Using the Accessibility API (`ApplicationServices`/`AXUIElement`), I read
`kAXDocumentAttribute` off the frontmost window:

```swift
let appElement = AXUIElementCreateApplication(pid)
var windowRef: CFTypeRef?
AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowRef)
var docRef: CFTypeRef?
AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &docRef)
// docRef, when present, is a file:// URL string
```

This works well for some apps (TextEdit, Preview, Terminal, Chrome — Chrome
returns the page URL here too) but returns "unavailable"
(`kAXErrorNoValue`/`kAXErrorAttributeUnsupported`) for a large fraction of
everyday apps — confirmed live against real running processes, not just
historical data:

- Finder: no `AXDocument` at all (window shows a folder, not a "document")
- Acorn (image editor): no `AXDocument` at all
- WhatsApp: no `AXDocument` at all
- VS Code: `AXDocument` attribute exists but returns an **empty string**
  (worse than absent — passes an "attribute exists" check but is useless)
- I also tried a nonstandard `"AXURL"` attribute as a fallback across every
  app tested (Chrome, Terminal, Preview, TextEdit, Finder, Acorn, WhatsApp,
  VS Code) — always `kAXErrorAttributeUnsupported`, no exceptions.

Across a day of real logged usage (~370 app-focus sessions across ~20
different apps), overall `AXDocument` coverage was well under 50%, with
wide per-app variance: Terminal 100% (but its "document" is a working
directory, not really "the open file" in the sense I want), Preview 100%,
TextEdit only 33%, VS Code ~11%, Finder/Acorn/most utility apps 0%.

## The actual question

`AXDocument` is a **standard NSAccessibility attribute apps opt into
implementing** (via `NSAccessibilityDocumentPath()`/`accessibilityDocument`
in AppKit, or `NSDocument` subclassing handling it automatically) — it's
not guaranteed, and clearly a lot of real, common apps (Finder, image
editors, Electron-ish apps, VS Code effectively) either don't implement it
correctly or don't implement it at all.

**Is there a more reliable way, on current macOS (Sequoia/Sonoma-class,
Swift, no App Store distribution constraints — this already requires
Accessibility + Input Monitoring + Screen Recording TCC permissions, so
another sensitive permission is an acceptable cost), to determine "what
file/document is the frontmost window currently showing"?**

Specifically interested in:
1. Is there a better standard API than `kAXDocumentAttribute` I'm missing —
   something at the window-server or Launch Services level rather than
   Accessibility?
2. Do private/undocumented APIs exist that cover this more completely (e.g.
   something CGWindowServer- or NSWindow-list-adjacent), and what's the
   real risk profile (do they tend to break across macOS point releases,
   are they App-Store-review-blocking — not a concern here since this is
   unsigned/dev-distributed — do they require additional entitlements)?
3. Is scripting (AppleScript/JXA `tell application "X" to get ...`) a
   viable *per-app* supplement for apps that support Apple Events/have a
   scripting dictionary, despite requiring per-app Automation permission
   grants and not covering apps with no scripting support?
4. Is there a fundamentally different approach — e.g. using
   `NSWorkspace`'s recent-documents / Launch Services shared file list,
   correlating against the frontmost app, or watching file-system access
   (a much heavier hammer) — that gets closer to "which file is actually
   open" than window-attribute introspection does?
5. Realistically, given Finder and image editors like Acorn returning
   nothing from `AXDocument` even live, is "near-100%-reliable, works for
   arbitrary third-party apps" simply not achievable on macOS without
   per-app integration work, and this is a known/accepted ceiling other
   similar tools (time-trackers, activity loggers) have run into?

I'd rather know the honest ceiling than keep probing variations of the
same API.
