import Foundation
import GRDB

final class LibraryRootRepository: @unchecked Sendable {
    private let db: Database

    init(db: Database) {
        self.db = db
    }

    func findAll() async throws -> [LibraryRoot] {
        let pool = try db.pool
        return try await pool.read { db in
            try LibraryRoot
                .filter(LibraryRoot.Columns.enabled == true)
                .fetchAll(db)
        }
    }

    func find(id: Int64) async throws -> LibraryRoot? {
        let pool = try db.pool
        return try await pool.read { db in
            try LibraryRoot.fetchOne(db, key: id)
        }
    }

    func findByPath(_ path: String) async throws -> LibraryRoot? {
        let pool = try db.pool
        return try await pool.read { db in
            try LibraryRoot.filter(LibraryRoot.Columns.path == path).fetchOne(db)
        }
    }

    func insert(_ root: LibraryRoot) async throws -> LibraryRoot {
        let pool = try db.pool
        return try await pool.write { db in
            var root = root
            try root.insert(db)
            return root
        }
    }

    func updateBookmark(id: Int64, data: Data) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE library_roots SET bookmark_data = ? WHERE id = ?",
                arguments: [data, id]
            )
        }
    }

    func updateLastScan(id: Int64, at date: Date) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE library_roots SET last_scan_at = ? WHERE id = ?",
                arguments: [date, id]
            )
        }
    }

    func updateStorageKind(id: Int64, storageKind: LibraryRootStorageKind, isExternal: Bool) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE library_roots SET storage_kind = ?, is_external = ? WHERE id = ?",
                arguments: [storageKind.rawValue, isExternal, id]
            )
        }
    }

    /// La carpeta cambió de ruta (renombrada, o el volumen montó con otro
    /// nombre): se actualizan el root y las rutas de sus assets a la vez.
    func relocate(id: Int64, from oldPath: String, to newPath: String) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: "UPDATE library_roots SET path = ? WHERE id = ?", arguments: [newPath, id])
            let oldPrefix = oldPath + "/"
            try db.execute(sql: """
                UPDATE OR IGNORE assets SET file_path = ? || substr(file_path, ?)
                WHERE substr(file_path, 1, ?) = ?
                """, arguments: [
                    newPath + "/",
                    oldPrefix.unicodeScalars.count + 1,
                    oldPrefix.unicodeScalars.count,
                    oldPrefix,
                ])
        }
    }

    func setEnabled(id: Int64, enabled: Bool) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE library_roots SET enabled = ? WHERE id = ?",
                arguments: [enabled, id]
            )
        }
    }

    func delete(id: Int64) async throws {
        let pool = try db.pool
        _ = try await pool.write { db in
            try LibraryRoot.deleteOne(db, key: id)
        }
    }
}
