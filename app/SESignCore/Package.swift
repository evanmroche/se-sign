// swift-tools-version: 5.9
import PackageDescription

// The parsing, checks, keys, and relay client that decide what the owner sees.
// No third-party packages, by design (plan, part 3).
let package = Package(
    name: "SESignCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "SESignCore", targets: ["SESignCore"]),
        .executable(name: "se-sign-desk", targets: ["se-sign-desk"]),
    ],
    targets: [
        .target(name: "SESignCore"),
        // The Mac as a second signer, with the YubiKey (design: "Several signer devices").
        .executableTarget(name: "se-sign-desk", dependencies: ["SESignCore"]),
        .testTarget(name: "SESignCoreTests", dependencies: ["SESignCore"]),
        .testTarget(name: "SESignDeskTests", dependencies: ["se-sign-desk"]),
    ],
    swiftLanguageVersions: [.v5]
)
