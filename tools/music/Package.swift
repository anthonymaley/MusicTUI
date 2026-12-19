// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "music",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "CTerminalSignal",
            path: "CTerminalSignal",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "music",
            dependencies: [
                "CTerminalSignal",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "Sources"
        ),
        .testTarget(
            name: "MusicTests",
            dependencies: ["music"],
            path: "Tests/MusicTests",
            // Read by path (`#filePath`), like the other fixtures here.
            exclude: ["Fixtures"]
        ),
    ]
)
