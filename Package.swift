// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "Burn",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BurnCore", targets: ["BurnCore"]),
        // Exported so another package can build its own burn-control entry on this core.
        .library(name: "BurnControl", targets: ["BurnControl"]),
        .library(name: "UsageWatchCore", targets: ["UsageWatchCore"]),
        .library(name: "UsageWatchModels", targets: ["UsageWatchModels"]),
        .executable(name: "burn", targets: ["burn"]),
        .executable(name: "BurnApp", targets: ["BurnApp"]),
        .executable(name: "burn-control", targets: ["BurnControlCommand"]),
        .executable(name: "burn-claude", targets: ["BurnClaude"]),
    ],
    targets: [
        // The build profile's Swift values (Sources/BurnProfile/BuildProfile.swift).
        .target(name: "BurnProfile"),
        .target(name: "BurnCore", dependencies: ["BurnProfile"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "burn", dependencies: ["BurnCore"]),
        // The hotkey and window toggle (the original Control app's pattern), apart from the app so they can be tested.
        .target(name: "BurnAppSupport", linkerSettings: [.linkedFramework("Carbon")]),
        .executableTarget(name: "BurnApp", dependencies: ["BurnCore", "BurnAppSupport"]),

        .target(name: "UsageWatchModels"),
        .target(name: "NonInteractiveKeychainBridge", linkerSettings: [.linkedFramework("Security")]),
        .target(
            name: "UsageWatchCore",
            dependencies: ["UsageWatchModels", "NonInteractiveKeychainBridge", "BurnProfile"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // The Claude helper: account switching on stdin and the `note-limit` rate-limit hook.
        .executableTarget(name: "BurnClaude", dependencies: ["UsageWatchCore"]),

        // Control's window controller, run headless, plus the request queue and status file.
        .target(name: "BurnControl", dependencies: ["UsageWatchCore", "UsageWatchModels", "BurnProfile"]),
        // burn-control: the core with no ops (ControlComposition.public).
        .executableTarget(name: "BurnControlCommand", dependencies: ["BurnControl"]),

        .testTarget(name: "BurnCoreTests", dependencies: ["BurnCore", "BurnProfile"]),
        .testTarget(name: "BurnAppSupportTests", dependencies: ["BurnAppSupport"]),
        .testTarget(name: "BurnControlTests", dependencies: ["BurnControl", "UsageWatchCore", "UsageWatchModels"]),
        .testTarget(name: "UsageWatchCoreTests", dependencies: ["UsageWatchCore", "NonInteractiveKeychainBridge"]),
    ]
)
