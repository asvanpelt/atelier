import Foundation
import GRDB

// El pool solo se asigna en setup(), antes de compartir la instancia.
final class Database: @unchecked Sendable {
    private var dbPool: DatabasePool?

    var pool: DatabasePool {
        get throws {
            guard let pool = dbPool else {
                throw DatabaseError.notSetup
            }
            return pool
        }
    }

    enum DatabaseError: Error {
        case notSetup
    }

    func setup() throws {
        let appSupport = AppConstants.appSupportDir

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: AppConstants.thumbnailsDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: AppConstants.organizeTrashDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: AppConstants.backupsDir, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: AppConstants.cachesDir, withIntermediateDirectories: true)

        try setup(at: AppConstants.databaseURL, backupsDir: AppConstants.backupsDir)
    }

    func setup(at dbURL: URL, backupsDir: URL) throws {
        let isExisting = FileManager.default.fileExists(atPath: dbURL.path)

        // prepareDatabase corre en cada conexión del pool (writer y readers);
        // estos PRAGMAs son por-conexión y no servirían aplicados solo al writer.
        // WAL y foreign_keys ya los garantiza GRDB para DatabasePool.
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA cache_size = -64000")
            try db.execute(sql: "PRAGMA mmap_size = 268435456")
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
        }
        let pool = try DatabasePool(path: dbURL.path, configuration: config)

        let migrator = Self.makeMigrator()
        if isExisting, try pool.read({ try !migrator.hasCompletedMigrations($0) }) {
            try Self.backup(pool, to: backupsDir)
        }
        try migrator.migrate(pool)
        try M002_VectorTables.ensureVectorTables(pool)
        self.dbPool = pool
    }

    private static func backup(_ pool: DatabasePool, to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent("pre-migracion-\(formatter.string(from: Date())).db")
        try pool.backup(to: DatabaseQueue(path: url.path))
        Logger.database.info("Backup previo a la migración: \(url.path)")
    }

    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("M001_InitialSchema") { db in
            try M001_InitialSchema.migrate(db)
        }
        migrator.registerMigration("M002_VectorTables") { db in
            try M002_VectorTables.migrate(db)
        }
        migrator.registerMigration("M003_OrganizeEngine") { db in
            try M003_OrganizeEngine.migrate(db)
        }
        migrator.registerMigration("M004_AssetSource") { db in
            try M004_AssetSource.migrate(db)
        }
        migrator.registerMigration("M005_FaceClustering") { db in
            try M005_FaceClustering.migrate(db)
        }
        migrator.registerMigration("M006_LibraryRootStorageKind") { db in
            try M006_LibraryRootStorageKind.migrate(db)
        }
        migrator.registerMigration("M007_FaceEmbeddingReset") { db in
            try M007_FaceEmbeddingReset.migrate(db)
        }
        migrator.registerMigration("M008_FaceEmbeddingVersion") { db in
            try M008_FaceEmbeddingVersion.migrate(db)
        }
        migrator.registerMigration("M009_VisionAnalyses") { db in
            try M009_VisionAnalyses.migrate(db)
        }
        return migrator
    }
}
