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
        // Fixture-only side-by-side preview app. Built only by
        // Scripts/build_rust_preview_app.sh; no production target links it. It
        // uses TrackerDesignSystem components alone (GPTTrackerFeature's stores
        // are internal and open the real defaults and Keychain), and
        // CodexParityHarness for the Codex merge.
        .executableTarget(
            name: "CombinedSessionTrackerRustPreview",
            dependencies: ["TrackerDesignSystem", "CodexParityHarness"],
            path: "Sources/CombinedSessionTrackerRustPreview"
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
        ),
        .testTarget(
            name: "RustPreviewTests",
            dependencies: ["CombinedSessionTrackerRustPreview", "CodexParityHarness", "TrackerDesignSystem", "CombinedSessionTracker", "GPTTrackerFeature"],
            path: "Tests/RustPreviewTests"
        )
    ]
)
