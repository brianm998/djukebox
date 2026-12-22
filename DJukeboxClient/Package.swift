// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DJukeboxClient",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "DJukeboxClient",
            targets: ["DJukeboxClient"]),
    ],
    dependencies: [
        .package(path: "../DJukeboxCommon"),
    ],
    targets: [
        // system sqlite3 (ships in the macOS/iOS SDKs; no external package).
        // Lives outside Sources/ because the DJukeboxClient target claims the
        // whole Sources/ directory.
        .systemLibrary(name: "CSQLite", path: "CSQLite"),
        .target(
            name: "DJukeboxClient",
            dependencies: [
                "DJukeboxCommon", "CSQLite",
                .product(name: "DJukeboxLiveActivityShared", package: "DJukeboxCommon"),
            ],
            path: "Sources"),
        .testTarget(
            name: "DJukeboxClientTests",
            dependencies: [
                "DJukeboxClient",
                .product(name: "DJukeboxLiveActivityShared", package: "DJukeboxCommon"),
            ],
            path: "Tests/DJukeboxClientTests"),
    ],
    swiftLanguageModes: [.v6]
)
