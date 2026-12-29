// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SideCoveJITCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(
            name: "SideCoveJITCore",
            targets: ["SideCoveJITCore"]
        )
    ],
    dependencies: [
        .package(path: "../IDevice")
    ],
    targets: [
        .target(
            name: "SideCoveJITCore",
            dependencies: [
                .product(name: "IDevice", package: "IDevice")
            ],
            linkerSettings: [
                .linkedFramework("JavaScriptCore"),
                .linkedFramework("Network"),
                .linkedFramework("Security")
            ]
        )
    ]
)
