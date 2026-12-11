// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CombinedSessionTracker",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "2.4.0")
    ],
    targets: [
        .target(
            name: "TrackerDesignSystem",
            path: "Sources/TrackerDesignSystem"
        ),
        .target(
            name: "GPTTrackerFeature",
            dependencies: ["TrackerDesignSystem"],
            path: "Sources/GPTSessionPinger",
            exclude: ["App.swift"]
        ),
        // Opt-in side-by-side Codex allowance harness. Dependency-free and
        // referenced by no production target; only its own test target uses it.
        .target(
            name: "CodexParityHarness",
            path: "Sources/CodexParityHarness"
        ),
        // Developer-only fixture formatter for the harness above. It runs no
        // helper and contacts no account; no production target or script
        // references it, and the app build does not copy it anywhere.
        .executableTarget(
            name: "CodexParityPreview",
            dependencies: ["CodexParityHarness"],
            path: "Sources/CodexParityPreview"
        ),
        .executableTarget(
            name: "CombinedSessionTracker",
            dependencies: [
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                "TrackerDesignSystem",
                "GPTTrackerFeature"
            ],
            path: "Sources/ClaudeSessionPinger",
            linkerSettings: []
        ),
        .executableTarget(
            name: "SessionPingerWakeHelper",
            path: "Sources/SessionPingerWakeHelper",
            linkerSettings: [
                .linkedFramework("CoreFoundation"),
                .linkedFramework("IOKit")
            ]
        ),
        .testTarget(
            name: "CombinedSessionTrackerTests",
            dependencies: ["CombinedSessionTracker", "TrackerDesignSystem"],
            path: "Tests/ClaudeSessionPingerTests"
        ),
        .testTarget(
            name: "GPTTrackerFeatureTests",
            dependencies: ["GPTTrackerFeature", "TrackerDesignSystem"],
            path: "Tests/GPTSessionPingerTests"
        ),
        .testTarget(
            name: "CodexParityHarnessTests",
            dependencies: ["CodexParityHarness", "GPTTrackerFeature"],
            path: "Tests/CodexParityHarnessTests"
        )
    ]
)
