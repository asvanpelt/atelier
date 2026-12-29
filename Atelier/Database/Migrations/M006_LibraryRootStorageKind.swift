import GRDB

enum M006_LibraryRootStorageKind {
    static func migrate(_ db: GRDB.Database) throws {
        // Hubo builds en los que M001 ya creaba la columna.
        let exists = try db.columns(in: "library_roots").contains { $0.name == "storage_kind" }
        guard !exists else { return }
        try db.execute(sql: "ALTER TABLE library_roots ADD COLUMN storage_kind TEXT NOT NULL DEFAULT 'local'")
    }
}
