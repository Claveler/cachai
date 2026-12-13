// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Cachai",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Cachai",
            path: "Sources/Cachai",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
            ]
        )
    ]
)
