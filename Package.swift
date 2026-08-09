// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Pulsepond",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
    ],
    products: [
        .library(name: "Pulsepond", targets: ["Pulsepond"]),
    ],
    targets: [
        .target(
            name: "Pulsepond",
            resources: [.process("PrivacyInfo.xcprivacy")]
        ),
        .testTarget(name: "PulsepondTests", dependencies: ["Pulsepond"]),
    ]
)
