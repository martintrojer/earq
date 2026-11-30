// swift-tools-version: 5.9
import Foundation
import PackageDescription

// With only Command Line Tools installed, swift-testing macros need an explicit plugin path.
let cltTestingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSettings: [SwiftSetting] =
    FileManager.default.fileExists(atPath: cltTestingPlugins)
    ? [.unsafeFlags(["-plugin-path", cltTestingPlugins])] : []

let package = Package(
    name: "earq",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "earq", targets: ["earq"]),
        .executable(name: "earqd", targets: ["earqd"]),
        .library(name: "EarqCore", targets: ["EarqCore"]),
    ],
    targets: [
        .target(
            name: "earq_dsp", path: "Sources/earq_dsp",
            cSettings: [.unsafeFlags(["-std=c11"])]),
        .target(name: "EarqCore", dependencies: ["earq_dsp"], path: "Sources/EarqCore"),
        .executableTarget(name: "earq", dependencies: ["EarqCore"], path: "Sources/earq"),
        .executableTarget(name: "earqd", dependencies: ["EarqCore", "earq_dsp"], path: "Sources/earqd"),
        .testTarget(
            name: "EarqDSPTests", dependencies: ["earq_dsp"], path: "Tests/EarqDSPTests", swiftSettings: testSettings),
        .testTarget(
            name: "EarqCoreTests", dependencies: ["EarqCore"], path: "Tests/EarqCoreTests", swiftSettings: testSettings),
        .testTarget(
            name: "EarqdTests", dependencies: ["EarqCore"], path: "Tests/EarqdTests", swiftSettings: testSettings),
    ]
)
