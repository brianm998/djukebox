// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "djukebox_server",
    platforms: [
       .macOS(.v13)
    ],
    dependencies: [
        // 💧 A server-side Swift web framework.
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.4"),
        // Live Activity push (APNs, token auth).
        .package(url: "https://github.com/vapor/apns.git", from: "5.1.0"),
        .package(path: "../DJukeboxCommon")
    ],
    targets: [
        // system sqlite3 (ships in the macOS/iOS SDKs).
        // No external package / network fetch; nothing touches Package.resolved.
        .systemLibrary(name: "CSQLite"),
        .target(name: "App", dependencies: [
            .product(name: "Vapor", package: "vapor"),
            .product(name: "VaporAPNS", package: "apns"),
            .product(name: "DJukeboxCommon", package: "DJukeboxCommon"),
            .product(name: "DJukeboxLiveActivityShared", package: "DJukeboxCommon"),
            "CSQLite"
        ]),
        .executableTarget(name: "Run", dependencies: ["App"]),
        .testTarget(name: "AppTests", dependencies: [
            .target(name: "App"),
            "CSQLite",
            .product(name: "XCTVapor", package: "vapor"),
        ])
    ],
    swiftLanguageModes: [.v6]
)
