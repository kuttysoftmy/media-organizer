// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MediaOrganizer",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "MediaOrganizer", targets: ["MediaOrganizer"])
    ],
    targets: [
        .executableTarget(
            name: "MediaOrganizer",
            path: "Sources/MediaOrganizer"
        ),
        .testTarget(
            name: "MediaOrganizerTests",
            dependencies: ["MediaOrganizer"],
            path: "Tests/MediaOrganizerTests"
        )
    ]
)
