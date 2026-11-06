// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

// One player for iOS and macOS (pubspec.yaml: sharedDarwinSource). The same
// sources build with CocoaPods: ../just_audio_engine.podspec.

import PackageDescription

let package = Package(
    name: "just_audio_engine",
    platforms: [
        .iOS("13.0"),
        .macOS("10.15")
    ],
    products: [
        .library(name: "just-audio-engine", targets: ["just_audio_engine"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "just_audio_engine",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ]
        )
    ]
)
