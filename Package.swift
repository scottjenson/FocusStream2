// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FocusStream2",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "FocusStream2",
            path: "Sources/FocusStream2",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
