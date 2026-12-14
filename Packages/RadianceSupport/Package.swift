// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "RadianceSupport",
    platforms: [
        .macOS(.v26),
        .iOS(.v26),
        .visionOS(.v26)
    ],
    products: [
        .library(
            name: "RadianceSupport",
            targets: ["RadianceSupport"]
        )
    ],
    targets: [
        .target(
            name: "RadianceSupport",
            swiftSettings: [
                .defaultIsolation(MainActor.self)
            ]
        ),
        .testTarget(
            name: "RadianceSupportTests",
            dependencies: ["RadianceSupport"]
        )
    ],
    swiftLanguageModes: [.v6]
)
