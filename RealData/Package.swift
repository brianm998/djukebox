// swift-tools-version:6.0
// SPDX-License-Identifier: MIT
//
// The slow, real-data suite. Not part of any test-step suite: run it with
// scripts/test-real-data.sh, which makes the audio fixtures, starts the real
// server and sets the RD_* environment these tests read.
import PackageDescription

let package = Package(
    name: "RealData",
    platforms: [
        .macOS(.v14),
    ],
    dependencies: [
        .package(path: "../DJukeboxCommon"),
        .package(path: "../DJukeboxClient"),
    ],
    targets: [
        .testTarget(
            name: "RealDataTests",
            dependencies: [
                .product(name: "DJukeboxClient", package: "DJukeboxClient"),
                .product(name: "DJukeboxCommon", package: "DJukeboxCommon"),
            ],
            path: "Tests/RealDataTests"),
    ],
    swiftLanguageModes: [.v6]
)
