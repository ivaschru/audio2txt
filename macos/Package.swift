// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Audio2TXT",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .executableTarget(
            name: "Audio2TXT",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "CloudTests", dependencies: ["Audio2TXT"], path: "Tests/Cloud"),
    ],
    swiftLanguageModes: [.v5]
)
