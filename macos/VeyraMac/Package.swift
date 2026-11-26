// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VeyraMac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "VeyraMac", targets: ["VeyraMac"])
    ],
    targets: [
        .executableTarget(
            name: "VeyraMac",
            resources: [
                .copy("Shaders/VeyraShaders.metal")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("MetalFX"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit")
            ]
        ),
        .testTarget(
            name: "VeyraMacTests",
            dependencies: ["VeyraMac"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
