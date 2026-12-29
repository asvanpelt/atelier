import Foundation
import GRDB

enum AssetFilter: Equatable, Sendable {
    case all
    case root(String)
    case tag(Int64)
    case person(Int64)
    case source(String, account: String?)
    /// Etiqueta exacta detectada por Vision.
    case label(String)
}

final class AssetRepository: @unchecked Sendable {
    private let db: Database

    init(db: Database) {
        self.db = db
    }

    // Patrón LIKE para "archivos bajo este root": con prefijo crudo,
    // /Fotos también casaría /Fotos2 y %/_ del path actuarían como comodines.
    private static func likeEscaped(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func rootPrefixPattern(_ rootPath: String) -> String {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        return likeEscaped(prefix) + "%"
    }

    func findAll(excludeDeleted: Bool = true) async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            var request = Asset.all()
            if excludeDeleted {
                request = request.filter(Asset.Columns.deletedAt == nil)
            }
            return try request.order(Asset.Columns.importedAt.desc).fetchAll(db)
        }
    }

    func findByPath(_ path: String) async throws -> Asset? {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset.filter(Asset.Columns.filePath == path).fetchOne(db)
        }
    }

    /// Puede haber varios archivos con el mismo contenido; incluye eliminados.
    func findAllByHash(_ hash: String) async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset
                .filter(Asset.Columns.fileHash == hash)
                .order(sql: "deleted_at IS NOT NULL, id")
                .fetchAll(db)
        }
    }

    func find(id: Int64) async throws -> Asset? {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset.fetchOne(db, key: id)
        }
    }

    func findByIds(_ ids: [Int64]) async throws -> [Asset] {
        guard !ids.isEmpty else { return [] }
        // json_each evita el límite de variables de SQLite con listas grandes.
        let json = "[" + ids.map(String.init).joined(separator: ",") + "]"
        let pool = try db.pool
        return try await pool.read { db in
            try Asset.fetchAll(db, sql: """
                SELECT * FROM assets
                WHERE deleted_at IS NULL
                  AND id IN (SELECT value FROM json_each(?))
                ORDER BY imported_at DESC
                """, arguments: [json])
        }
    }

    func count(excludeDeleted: Bool = true) async throws -> Int {
        let pool = try db.pool
        return try await pool.read { db in
            var request = Asset.all()
            if excludeDeleted {
                request = request.filter(Asset.Columns.deletedAt == nil)
            }
            return try request.fetchCount(db)
        }
    }

    func insert(_ asset: Asset) async throws -> Asset {
        let pool = try db.pool
        return try await pool.write { db in
            var asset = asset
            try asset.insert(db)
            return asset
        }
    }

    func upsert(_ asset: Asset) async throws -> Asset {
        let pool = try db.pool
        return try await pool.write { db in
            if let existing = try Asset
                .filter(Asset.Columns.filePath == asset.filePath)
                .fetchOne(db) {
                var updated = asset
                updated.id = existing.id
                try updated.update(db)
                return updated
            } else {
                var new = asset
                try new.insert(db)
                return new
            }
        }
    }

    func updatePath(id: Int64, newPath: String) async throws {
        let pool = try db.pool
        try await pool.write { db in
            // file_path es UNIQUE: una fila ya eliminada que tuvo esta misma
            // ruta bloquearía el cambio.
            if let staleId = try Int64.fetchOne(
                db,
                sql: "SELECT id FROM assets WHERE file_path = ? AND id != ? AND deleted_at IS NOT NULL",
                arguments: [newPath, id]
            ) {
                try db.execute(sql: "DELETE FROM ocr_fts WHERE asset_id = ?", arguments: [staleId])
                try db.execute(sql: "DELETE FROM assets WHERE id = ?", arguments: [staleId])
            }
            try db.execute(
                sql: "UPDATE assets SET file_path = ? WHERE id = ?",
                arguments: [newPath, id]
            )
        }
    }

    func revive(id: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: "UPDATE assets SET deleted_at = NULL WHERE id = ?", arguments: [id])
            // Puede traer embeddings anteriores a M007; con el archivo de
            // vuelta ya se pueden recalcular.
            try db.execute(sql: "UPDATE face_observations SET embedding = NULL WHERE asset_id = ?", arguments: [id])
        }
    }

    func markDeleted(id: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE assets SET deleted_at = ? WHERE id = ?",
                arguments: [Date(), id]
            )
        }
    }

    func markIndexed(id: Int64, version: Int = 1) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE assets SET indexed_at = ?, indexing_version = ? WHERE id = ?",
                arguments: [Date(), version, id]
            )
        }
    }

    func findByRoot(_ rootPath: String, includeDeleted: Bool = false) async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            var request = Asset
                .filter(Asset.Columns.filePath.like(Self.rootPrefixPattern(rootPath), escape: "\\"))
            if !includeDeleted {
                request = request.filter(Asset.Columns.deletedAt == nil)
            }
            return try request.fetchAll(db)
        }
    }

    func pendingIndex(count: Int) async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset
                .filter(Asset.Columns.indexedAt == nil)
                .filter(Asset.Columns.deletedAt == nil)
                .order(Asset.Columns.importedAt.asc)
                .limit(count)
                .fetchAll(db)
        }
    }

    func updateSource(id: Int64, source: String?, account: String?) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE assets SET source = ?, source_account = ? WHERE id = ?",
                arguments: [source, account, id]
            )
        }
    }

    func findBySource(_ source: String, account: String? = nil) async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            var request = Asset
                .filter(Asset.Columns.source == source)
                .filter(Asset.Columns.deletedAt == nil)
            if let account {
                request = request.filter(Asset.Columns.sourceAccount == account)
            }
            return try request.order(Asset.Columns.importedAt.desc).fetchAll(db)
        }
    }

    func sourceSummary() async throws -> [(source: String, count: Int)] {
        let pool = try db.pool
        return try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT source, COUNT(*) AS c
                FROM assets
                WHERE deleted_at IS NULL AND source IS NOT NULL
                GROUP BY source
                ORDER BY c DESC
                """).map { row in
                (row["source"] as String, row["c"] as Int)
            }
        }
    }

    func accountsForSource(_ source: String) async throws -> [(account: String, count: Int)] {
        let pool = try db.pool
        return try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT source_account, COUNT(*) AS c
                FROM assets
                WHERE deleted_at IS NULL AND source = ? AND source_account IS NOT NULL
                GROUP BY source_account
                ORDER BY c DESC
                """, arguments: [source]).map { row in
                (row["source_account"] as String, row["c"] as Int)
            }
        }
    }

    func allWithoutSource() async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset
                .filter(Asset.Columns.source == nil)
                .filter(Asset.Columns.deletedAt == nil)
                .fetchAll(db)
        }
    }

    func totalCount() async throws -> Int {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset
                .filter(Asset.Columns.deletedAt == nil)
                .fetchCount(db)
        }
    }

    /// Assets visibles para un filtro. Cada término de `query` debe aparecer en
    /// alguna fuente: ruta, texto OCR, clasificación de Vision, tag o persona.
    func find(filter: AssetFilter, query: String = "") async throws -> [Asset] {
        var conditions = ["a.deleted_at IS NULL"]
        var arguments = StatementArguments()

        switch filter {
        case .all:
            break
        case .root(let path):
            conditions.append("a.file_path LIKE ? ESCAPE '\\'")
            arguments += [Self.rootPrefixPattern(path)]
        case .tag(let id):
            conditions.append("a.id IN (SELECT asset_id FROM asset_tags WHERE tag_id = ?)")
            arguments += [id]
        case .person(let id):
            conditions.append("""
                a.id IN (SELECT asset_id FROM face_observations
                         WHERE person_id = ? AND (is_confirmed = 1 OR confidence > 0.65))
                """)
            arguments += [id]
        case .label(let label):
            conditions.append("a.id IN (SELECT asset_id FROM vision_classifications WHERE label = ?)")
            arguments += [label]
        case .source(let source, let account):
            conditions.append("a.source = ?")
            arguments += [source]
            if let account {
                conditions.append("a.source_account = ?")
                arguments += [account]
            }
        }

        for term in query.split(whereSeparator: \.isWhitespace).map(String.init) {
            let like = "%\(Self.likeEscaped(term))%"
            var sources = [
                "a.file_path LIKE ? ESCAPE '\\'",
                "a.id IN (SELECT asset_id FROM vision_classifications WHERE label LIKE ? ESCAPE '\\')",
                """
                a.id IN (SELECT at.asset_id FROM asset_tags at JOIN tags t ON t.id = at.tag_id
                         WHERE COALESCE(t.namespace || ':', '') || t.value LIKE ? ESCAPE '\\')
                """,
                """
                a.id IN (SELECT f.asset_id FROM face_observations f JOIN persons p ON p.id = f.person_id
                         WHERE f.is_confirmed = 1 AND p.name LIKE ? ESCAPE '\\')
                """,
            ]
            arguments += [like, like, like, like]
            // Un término sin letras ni números no genera tokens en FTS5.
            if term.contains(where: { $0.isLetter || $0.isNumber }) {
                sources.append("a.id IN (SELECT asset_id FROM ocr_fts WHERE text MATCH ?)")
                arguments += ["\"" + term.replacingOccurrences(of: "\"", with: "\"\"") + "\"*"]
            }
            conditions.append("(" + sources.joined(separator: " OR ") + ")")
        }

        let sql = "SELECT a.* FROM assets a WHERE "
            + conditions.joined(separator: " AND ")
            + " ORDER BY a.imported_at DESC"
        let pool = try db.pool
        return try await pool.read { [arguments] db in
            try Asset.fetchAll(db, sql: sql, arguments: arguments)
        }
    }

    func allPathsForRoot(_ rootPath: String) async throws -> Set<String> {
        let pool = try db.pool
        return try await pool.read { db in
            let paths = try String.fetchAll(db, sql:
                "SELECT file_path FROM assets WHERE file_path LIKE ? ESCAPE '\\' AND deleted_at IS NULL",
                arguments: [Self.rootPrefixPattern(rootPath)]
            )
            return Set(paths)
        }
    }
}
