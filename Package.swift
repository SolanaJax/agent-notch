// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentNotch",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AgentNotch", targets: ["AgentNotch"]),
        .library(name: "AgentNotchCore", targets: ["AgentNotchCore"])
    ],
    targets: [
        // Deprecated Security.framework calls that are still the only way to read the
        // login keychain silently, isolated so the deprecation is acknowledged once.
        .target(name: "LegacyKeychainShim", linkerSettings: [.linkedFramework("Security")]),
        // Everything that reads transcripts, processes, credentials and usage. No AppKit or SwiftUI.
        .target(name: "AgentNotchCore", dependencies: ["LegacyKeychainShim"]),
        // The overlay app: panels, views, settings window, window focusing.
        .executableTarget(name: "AgentNotch", dependencies: ["AgentNotchCore"]),
        // Framework-free checks that run with the Command Line Tools alone: `swift run agentnotch-selftest Tests/Fixtures`.
        .executableTarget(name: "agentnotch-selftest", dependencies: ["AgentNotchCore"]),
        .testTarget(name: "AgentNotchTests", dependencies: ["AgentNotchCore"], path: "Tests", sources: ["AgentNotchTests"], resources: [.copy("Fixtures")])
    ]
)
