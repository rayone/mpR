// swift-tools-version: 6.2
import PackageDescription

// A convenience for `swift build` and IDEs. The shipping app is assembled by ./build.command, which compiles the same
// sources with swiftc. The folders under Sources/ are layers, not modules; ./layers.command enforces their direction.
let package = Package(
    name: "mpR",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "mpR", path: "Sources", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
