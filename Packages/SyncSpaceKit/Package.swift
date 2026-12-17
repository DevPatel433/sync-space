// swift-tools-version: 5.10
import PackageDescription

// Dependency rules (enforced by the compiler, because a target can only import what it lists):
//
//   SyncCore        <- nothing (Foundation only: domain, CRDT merge, ports)
//   SyncEngine      <- SyncCore                      (sync actor, repositories)
//   Persistence     <- SyncCore                      (SwiftData LocalStore)
//   Networking      <- SyncCore                      (REST + SSE RemoteAPI, Keychain)
//   SyncTesting     <- SyncCore                      (in-memory store, loopback server, doubles)
//   DesignSystem    <- nothing                       (tokens + SwiftUI components)
//   Feature*        <- SyncCore, DesignSystem        (never SyncEngine / Persistence / Networking)
//
// The app target is the only place that knows the concrete types and wires them together.

let strictConcurrency: [SwiftSetting] = [.enableUpcomingFeature("StrictConcurrency")]

let package = Package(
    name: "SyncSpaceKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "SyncCore", targets: ["SyncCore"]),
        .library(name: "SyncEngine", targets: ["SyncEngine"]),
        .library(name: "Persistence", targets: ["Persistence"]),
        .library(name: "Networking", targets: ["Networking"]),
        .library(name: "SyncTesting", targets: ["SyncTesting"]),
        .library(name: "DesignSystem", targets: ["DesignSystem"]),
        .library(name: "FeatureProjects", targets: ["FeatureProjects"]),
        .library(name: "FeatureBoard", targets: ["FeatureBoard"]),
        .library(name: "FeatureTask", targets: ["FeatureTask"]),
        .library(name: "FeatureSync", targets: ["FeatureSync"]),
    ],
    targets: [
        // Domain & infrastructure
        .target(name: "SyncCore", swiftSettings: strictConcurrency),
        .target(name: "SyncEngine", dependencies: ["SyncCore"], swiftSettings: strictConcurrency),
        .target(name: "Persistence", dependencies: ["SyncCore"], swiftSettings: strictConcurrency),
        .target(name: "Networking", dependencies: ["SyncCore"], swiftSettings: strictConcurrency),
        .target(name: "SyncTesting", dependencies: ["SyncCore"], swiftSettings: strictConcurrency),

        // UI
        .target(name: "DesignSystem", swiftSettings: strictConcurrency),
        .target(name: "FeatureProjects", dependencies: ["SyncCore", "DesignSystem"], swiftSettings: strictConcurrency),
        .target(name: "FeatureBoard", dependencies: ["SyncCore", "DesignSystem"], swiftSettings: strictConcurrency),
        .target(name: "FeatureTask", dependencies: ["SyncCore", "DesignSystem"], swiftSettings: strictConcurrency),
        .target(name: "FeatureSync", dependencies: ["SyncCore", "DesignSystem"], swiftSettings: strictConcurrency),

        // Tests
        .testTarget(name: "SyncCoreTests", dependencies: ["SyncCore", "SyncTesting"]),
        .testTarget(name: "SyncEngineTests", dependencies: ["SyncEngine", "SyncTesting", "SyncCore"]),
        .testTarget(name: "PersistenceTests", dependencies: ["Persistence", "SyncEngine", "SyncTesting", "SyncCore"]),
        .testTarget(name: "NetworkingTests", dependencies: ["Networking", "SyncCore"]),
        .testTarget(
            name: "FeatureTests",
            dependencies: ["FeatureProjects", "FeatureBoard", "FeatureTask", "FeatureSync", "SyncEngine", "SyncTesting", "SyncCore"]
        ),
    ]
)
