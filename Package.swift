// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FOS",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "FOS", targets: ["FOS"])
    ],
    targets: [
        .executableTarget(
            name: "FOS",
            path: "Sources/FOS",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "FOSTests",
            dependencies: ["FOS"],
            path: "Tests/FOSTests"
        )
    ]
)
