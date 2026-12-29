// swift-tools-version: 6.0
// Alas — SwiftPM package for the native macOS shell.
//
// Products:
//   * AlasCore  — pure Swift domain logic (zero SwiftUI/AppKit), unit tested.
//   * AlasApp   — minimal SwiftUI placeholder executable (the real UI lands later;
//                 the XcodeGen project compiles Sources/AlasApp into Alas.app and
//                 AlasDev.app with the local AlasCore package dependency).
//
// Language mode: tools-version 6.0 => Swift 6 strict concurrency by default.
import PackageDescription

let package = Package(
    name: "Alas",
    platforms: [
        // macOS 26 (Tahoe) minimum: Liquid Glass APIs / Swift 6.4 toolchain baseline.
        .macOS("26.0"),
    ],
    products: [
        .library(name: "AlasCore", targets: ["AlasCore"]),
        .executable(name: "AlasApp", targets: ["AlasApp"]),
    ],
    targets: [
        .target(
            name: "AlasCore",
            path: "Sources/AlasCore"
        ),
        .executableTarget(
            name: "AlasApp",
            dependencies: ["AlasCore"],
            path: "Sources/AlasApp",
            exclude: ["Localizable.xcstrings"]
        ),
        .testTarget(
            name: "AlasCoreTests",
            dependencies: ["AlasCore"],
            path: "Tests/AlasCoreTests"
        ),
    ]
)
