// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FocusStream2",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "FocusStream2",
            path: "Sources/FocusStream2",
            resources: [
                // Sources/FocusStream2/Dashboard/ (Phase 5 fork) — served
                // by OverlayPanel's nc:// WKURLSchemeHandler, not loaded
                // via file:// (see that file for why). Lives inside this
                // target's own path deliberately: SwiftPM's `resources:`
                // can't reach outside a target's own `path` with `../`
                // (same constraint NativeMessagingHost's file symlinks
                // work around for *source* files, see that target's
                // comment), and unlike source files, a resource symlink
                // doesn't survive SwiftPM's copy step — it copies the
                // symlink itself, not its target, producing a dangling
                // link in the built bundle. .copy preserves the directory
                // as plain files at a known bundle-relative path rather
                // than letting SwiftPM process/rename them.
                .copy("Dashboard")
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("WebKit") // OverlayPanel.swift (Phase 4)
            ]
        ),
        // Screenshot capture spike — see PHASES.md / DECISIONS.md.
        // Deliberately a separate binary/target: its own Screen Recording
        // TCC identity, independent of the already-working Accessibility +
        // Input Monitoring grants on the main FocusStream2 executable, and
        // trivial to delete if the spike doesn't pan out.
        .executableTarget(
            name: "ScreenshotSpike",
            path: "Sources/ScreenshotSpike"
        ),
        // Phase 2 — Native Messaging host. Separate binary deliberately:
        // Chrome launches native messaging hosts as their own short-lived
        // process per connection (stdin/stdout protocol), so this can never
        // be the same executable as the long-running LaunchAgent.
        // Storage.swift/WebSessionBlock.swift/AppSession.swift are
        // symlinked into Sources/NativeMessagingHost/ (SwiftPM's `sources:`
        // can't reach outside a target's own `path` with `../`) rather than
        // depending on the FocusStream2 target, to avoid pulling in
        // AppKit/ScreenCaptureKit/CGEventTap machinery this process has no
        // business touching. Single source of truth via the symlink — edit
        // the files under Sources/FocusStream2/, not the links.
        .executableTarget(
            name: "NativeMessagingHost",
            path: "Sources/NativeMessagingHost",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
