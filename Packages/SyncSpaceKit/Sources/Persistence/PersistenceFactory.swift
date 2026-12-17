import Foundation
import SwiftData
import SyncCore

public enum PersistenceFactory {
    /// Builds the container with the versioned schema and migration plan.
    /// - Parameter inMemory: `true` for tests, previews and UI-test runs (nothing touches disk).
    public static func makeContainer(inMemory: Bool = false, storeURL: URL? = nil, userID: String = "default") throws -> ModelContainer {
        let schema = Schema(versionedSchema: SyncSchemaV1.self)
        let configuration: ModelConfiguration
        if inMemory {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        } else {
            let url = try storeURL ?? defaultStoreURL(userID: userID)
            configuration = ModelConfiguration(schema: schema, url: url)
        }
        return try ModelContainer(for: schema, migrationPlan: SyncMigrationPlan.self, configurations: [configuration])
    }

    public static func makeStore(inMemory: Bool = false, storeURL: URL? = nil, userID: String = "default") throws -> SwiftDataStore {
        SwiftDataStore(modelContainer: try makeContainer(inMemory: inMemory, storeURL: storeURL, userID: userID))
    }

    /// `Application Support/SyncSpace/<user>.store` (one database per account, so signing in as someone else never mixes data), readable after first unlock so a background
    /// sync triggered by a silent push can still open it while the device is locked.
    public static func defaultStoreURL(userID: String = "default") throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("SyncSpace", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Best effort: iOS honours it; macOS (used by `swift test`) has no file protection classes and rejects the key.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        let safe = userID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        return directory.appendingPathComponent("\(safe.isEmpty ? "default" : safe).store")
    }
}
