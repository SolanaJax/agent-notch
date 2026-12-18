// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentNotch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AgentNotch", targets: ["AgentNotch"]),
        .library(name: "AgentNotchCore", targets: ["AgentNotchCore"]),
        .executable(name: "agentnotch-bridge", targets: ["agentnotch-bridge"])
    ],
    targets: [
        // Deprecated Security.framework calls that are still the only way to read the
        // login keychain silently, isolated so the deprecation is acknowledged once.
        .target(name: "LegacyKeychainShim", linkerSettings: [.linkedFramework("Security")]),
        // The bridge's message format, field allowlist and socket client, shared by the
        // helper and the app so both read the same contract. Foundation only.
        .target(name: "AgentNotchBridgeKit"),
        // Everything that reads transcripts, processes, credentials and usage. No AppKit or SwiftUI.
        .target(name: "AgentNotchCore", dependencies: ["LegacyKeychainShim", "AgentNotchBridgeKit"]),
        // The helper Claude Code runs for the opt-in status line and lifecycle events. It
        // links the small kit only, so it starts fast, and never decides anything.
        .executableTarget(name: "agentnotch-bridge", dependencies: ["AgentNotchBridgeKit"]),
        // The overlay app: panels, views, settings window, window focusing.
        .executableTarget(name: "AgentNotch", dependencies: ["AgentNotchCore", "AgentNotchBridgeKit"]),
        // Framework-free checks that run with the Command Line Tools alone: `swift run agentnotch-selftest Tests/Fixtures`.
        .executableTarget(name: "agentnotch-selftest", dependencies: ["AgentNotchCore", "AgentNotchBridgeKit"]),
        .testTarget(name: "AgentNotchTests", dependencies: ["AgentNotchCore"], path: "Tests", sources: ["AgentNotchTests"], resources: [.copy("Fixtures")])
    ]
)
