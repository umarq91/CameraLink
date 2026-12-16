// swift-tools-version:6.0
import PackageDescription

// Shared code for the iOS camera app, the macOS companion app and the test sender.
// The macOS app and the test sender also build directly with SwiftPM (no Xcode needed);
// the iOS app and the camera extension are built by the Xcode project generated from project.yml.
let package = Package(
    name: "CameraLink",
    platforms: [.macOS(.v15), .iOS(.v17)],
    products: [
        .library(name: "CameraLinkCore", targets: ["CameraLinkCore"]),
        .library(name: "CameraLinkMedia", targets: ["CameraLinkMedia"]),
        .library(name: "CameraLinkTransport", targets: ["CameraLinkTransport"]),
    ],
    targets: [
        .target(name: "CameraLinkCore"),
        .target(name: "CameraLinkMedia", dependencies: ["CameraLinkCore"]),
        .target(name: "CameraLinkTransport", dependencies: ["CameraLinkCore", "CameraLinkMedia"]),
        .executableTarget(name: "camlink-sim", dependencies: ["CameraLinkCore", "CameraLinkMedia", "CameraLinkTransport"]),
        .executableTarget(name: "CameraLinkMac", dependencies: ["CameraLinkCore", "CameraLinkMedia", "CameraLinkTransport"]),
        .testTarget(name: "CameraLinkTests", dependencies: ["CameraLinkCore", "CameraLinkMedia", "CameraLinkTransport"]),
    ],
    // AVFoundation/VideoToolbox callbacks are not yet annotated for strict Swift 6 concurrency;
    // Swift 5 mode keeps the media code readable. Thread confinement is documented per type.
    swiftLanguageModes: [.v5]
)
