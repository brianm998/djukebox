// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DJukeboxClient",
    platforms: [
        .macOS(.v13),
        .iOS(.v17),
    ],
    products: [
        .library(
            name: "DJukeboxClient",
            targets: ["DJukeboxClient"]),
        .library(
            name: "DJukeboxLiveActivityShared",
            targets: ["DJukeboxLiveActivityShared"]),
    ],
    dependencies: [
        .package(path: "../DJukeboxCommon"),
    ],
    targets: [
        // system sqlite3 (ships in the macOS/iOS SDKs; no external package).
        // Lives outside Sources/ because the DJukeboxClient target claims the
        // whole Sources/ directory.
        .systemLibrary(name: "CSQLite", path: "CSQLite"),
        // Live Activity model + App Intents shared by the app and the widget
        // extension. Must stay free of DJukeboxClient (extension memory limit)
        // and lives outside Sources/ for the same reason as CSQLite.
        .target(
            name: "DJukeboxLiveActivityShared",
            path: "LiveActivityShared"),
        .target(
            name: "DJukeboxClient",
            dependencies: ["DJukeboxCommon", "CSQLite", "DJukeboxLiveActivityShared"],
            path: "Sources"),
        .testTarget(
            name: "DJukeboxClientTests",
            dependencies: ["DJukeboxClient"],
            path: "Tests/DJukeboxClientTests"),
        .testTarget(
            name: "DJukeboxLiveActivitySharedTests",
            dependencies: ["DJukeboxLiveActivityShared"],
            path: "Tests/DJukeboxLiveActivitySharedTests"),
    ],
    swiftLanguageModes: [.v6]
)
