// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FocusStream2",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "FocusStream2",
            path: "Sources/FocusStream2",
            linkerSettings: [
                .linkedLibrary("sqlite3")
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
        )
    ]
)
