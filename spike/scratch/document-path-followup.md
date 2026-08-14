# Follow-up: tested your proposed resolver against real data, results are poor

Thanks for the earlier proposal (title parsing → Spotlight candidate
generation → weighted scoring using open-file-descriptors + LSSharedFileList
recents + title-context alignment + recency). I built a standalone probe
implementing the signals and ran it against real, currently-running apps on
my Mac — including the two apps that are my actual problem cases (Finder,
and Acorn, an image editor). Results were poor enough that I want to report
them back before pursuing this direction further.

## What I tested and found

**1. `LSSharedFileList` / per-app recent-documents (your +30 pts signal):
not accessible without an additional permission you didn't mention.**

The backing store, `~/Library/Application Support/com.apple.sharedfilelist`,
requires Full Disk Access — confirmed by testing directory access from a
plain unsandboxed Swift script with no special entitlements:
`FileManager.contentsOfDirectory` failed with "Operation not permitted."
This project already requires three sensitive TCC grants (Accessibility,
Input Monitoring, Screen Recording); adding Full Disk Access for one
scoring signal is a real cost you didn't account for in the design.

**2. Open file descriptors via `libproc`/`proc_pidinfo` (your +50 pts
signal, the highest-weighted one): returned ZERO real candidates on every
app I tested, including both of my actual gap cases.**

I walked the open vnode file descriptors (via `PROC_PIDLISTFDS` +
`PROC_PIDFDVNODEPATHINFO`, exactly as you specified) for: VS Code, WhatsApp,
Xcode, Finder, QuickTime Player, uTorrent Web, Chrome, Terminal, Preview,
Acorn, and TextEdit.

- For **Preview**, where I independently know the ground truth (AXDocument
  reliably reports `fireplace2.jpeg`), the open FD list contained nothing
  but Metal shader caches (`ci_stdlib.metallib`, etc.) and CoreImage
  framework resources — no trace of the actual displayed image file at all.
  Preview evidently doesn't hold the file open via a live file descriptor
  the whole time it's displayed (reads once into memory, or uses some other
  resource path).
- For **Acorn** (my actual problem app — window title "mastodon_logo", no
  extension, AXDocument unavailable), the FD list was HTTP storage caches
  and Core Data caches — again nothing resembling the actual open image.
- For **Finder** (my other actual problem app), the FD list was just
  `/dev/null` — nothing at all.
- Every other app's FD list was pure framework/resource noise
  (`.pak`/`.dat`/`icudtl.dat`/`.metallib` files, HTTPStorages sqlite caches,
  container lock files) — no app in the entire test set showed its
  actual open document via a raw file descriptor.

This is the highest-weighted signal in your scoring scheme and it produced
a real candidate path for exactly zero of eleven tested apps. It doesn't
appear to be a viable signal for "the file this app currently has open" on
modern macOS apps at all, at least not via this API.

**3. Spotlight-by-filename (your Step 2): never got a chance to run for
either of my real gap apps, because Step 1's title-parsing can't extract a
filename from them in the first place.**

Your own pipeline gates Spotlight on having extracted a plausible filename
from the window title first. But:
- Finder's window title is just "Desktop" (a folder name, no file, no
  extension) — there's no file to search for.
- Acorn's window title is "mastodon_logo" (no extension at all — it's
  likely truncated/derived from the image's internal name, not a real
  filename on disk) — searching Spotlight for a file literally named
  "mastodon_logo" with no extension is unlikely to find the actual PNG/JPEG
  on disk, and I didn't get a confident candidate.

So even setting aside whether Spotlight-by-filename is reliable in
general, it structurally can't help with the two apps I most need it for,
because the title itself doesn't contain the information the pipeline
needs to start.

## The actual question now

Given:
- The open-FD signal (your dominant scoring weight) appears to not reflect
  how modern macOS apps handle "currently displayed document" at all — at
  least Preview and Acorn, both tested live, show nothing useful there.
- The recent-documents signal requires Full Disk Access, a permission grant
  I'd need to add and justify.
- Title-based filename extraction — the thing every other signal in your
  pipeline depends on to even start — fails for apps whose titles don't
  contain a real filename (Finder's folder names, Acorn's apparently
  internal/derived document names with no extension).

**Is there a different signal or approach for "what file does this
specific frontmost window represent" that doesn't depend on any of these
three techniques?** I'm specifically stuck on: apps whose AXDocument
attribute is empty/unavailable (Finder, Acorn, and apparently VS Code
returns an empty string rather than unavailable), where the window title
also doesn't contain a literal, searchable filename.

Alternatively — is the honest answer that this class of app (document
identity not exposed via any introspectable API, title not even a
filename) is simply out of reach without per-app custom integration, and a
general-purpose "click to reopen" tool needs to gracefully degrade to "no
file available" for these rather than guess? I'd rather hear that
plainly than keep chasing signals that don't hold up against real apps.
