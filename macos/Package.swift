// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "vision-cua",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "vision-cua", targets: ["VisionCUA"])
    ],
    targets: [
        .executableTarget(
            name: "VisionCUA",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreImage"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Carbon")
            ]
        )
    ]
)
