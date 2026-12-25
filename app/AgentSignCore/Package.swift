// swift-tools-version: 5.9
import PackageDescription

// The parsing, checks, keys, and relay client that decide what the owner sees.
// No third-party packages, by design (plan, part 3).
let package = Package(
    name: "AgentSignCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AgentSignCore", targets: ["AgentSignCore"]),
        .executable(name: "agent-sign-desk", targets: ["agent-sign-desk"]),
    ],
    targets: [
        .target(name: "AgentSignCore"),
        // The Mac as a second signer, with the YubiKey (design: "Several signer devices").
        .executableTarget(name: "agent-sign-desk", dependencies: ["AgentSignCore", "AgentSignDeskUI"]),
        // The window and the menu of the desk. They show plain values, so samples can fill them too.
        .target(name: "AgentSignDeskUI", dependencies: ["AgentSignCore"]),
        .testTarget(name: "AgentSignCoreTests", dependencies: ["AgentSignCore"]),
        .testTarget(name: "AgentSignDeskTests", dependencies: ["agent-sign-desk", "AgentSignDeskUI"]),
    ],
    swiftLanguageVersions: [.v5]
)
