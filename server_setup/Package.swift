// swift-tools-version:6.0
import PackageDescription

// "DJukebox Server Setup": installs the server with its own installer script.
// scripts/build_server_setup_app.sh turns the executable into the .app.
let package = Package(
    name: "server_setup",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "DJukeboxServerSetup", targets: ["DJukeboxServerSetup"]),
    ],
    targets: [
        .target(name: "ServerSetupCore"),
        .executableTarget(name: "DJukeboxServerSetup", dependencies: ["ServerSetupCore"]),
        .testTarget(name: "ServerSetupTests",
                    dependencies: ["ServerSetupCore", "DJukeboxServerSetup"]),
    ],
    swiftLanguageModes: [.v6]
)
