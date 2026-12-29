import GRDB

enum M006_LibraryRootStorageKind {
    static func migrate(_ db: GRDB.Database) throws {
        try db.execute(sql: "ALTER TABLE library_roots ADD COLUMN storage_kind TEXT NOT NULL DEFAULT 'local'")
    }
}
