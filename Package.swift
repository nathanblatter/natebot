// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "natebot",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
    ],
    targets: [
        .executableTarget(
            name: "natebot",
            dependencies: [
                "InboxCore",
                "Checkins",
                "WebAccess",
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
            ],
            path: "natebot",
            exclude: ["Resources", "natebot.entitlements"],
            resources: [
                .copy("Resources/natebot.example.json")
            ]
        ),
        // Reads Messages for the daemon. Its own binary so that macOS's Full Disk
        // Access grant, which is tied to the exact build, survives natebot deploys.
        .executableTarget(name: "natebot-inbox", dependencies: ["InboxCore"], path: "natebot-inbox"),
        .target(name: "InboxCore", path: "InboxCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "Checkins", path: "Checkins"),
        .target(name: "WebAccess", path: "WebAccess"),
        .testTarget(name: "InboxCoreTests", dependencies: ["InboxCore"], path: "Tests/InboxCoreTests"),
        .testTarget(name: "CheckinsTests", dependencies: ["Checkins"], path: "Tests/CheckinsTests"),
        .testTarget(name: "WebAccessTests", dependencies: ["WebAccess"], path: "Tests/WebAccessTests"),
    ]
)
