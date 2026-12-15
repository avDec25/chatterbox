// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Chatterbox",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Chatterbox", resources: [.copy("Focus"), .copy("Icons"), .copy("install-hooks.sh")])
    ]
)
