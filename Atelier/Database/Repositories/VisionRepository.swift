import Foundation
import GRDB

final class VisionRepository: @unchecked Sendable {
    private let db: Database

    init(db: Database) {
        self.db = db
    }

    // MARK: - Estado del análisis

    private static let pendingAnalysis = """
        media_type = 'image' AND deleted_at IS NULL \
        AND id NOT IN (SELECT asset_id FROM vision_analyses)
        """

    /// Fotos que Vision todavía no analizó, de la más nueva a la más vieja.
    func assetsPendingAnalysis() async throws -> [Asset] {
        let pool = try db.pool
        return try await pool.read { db in
            try Asset.fetchAll(db, sql: """
                SELECT * FROM assets WHERE \(Self.pendingAnalysis) ORDER BY created_at DESC, id DESC
                """)
        }
    }

    func pendingAnalysisCount() async throws -> Int {
        let pool = try db.pool
        return try await pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE \(Self.pendingAnalysis)") ?? 0
        }
    }

    func isAnalyzed(assetId: Int64) async throws -> Bool {
        let pool = try db.pool
        return try await pool.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM vision_analyses WHERE asset_id = ?)", arguments: [assetId]
            ) ?? false
        }
    }

    func markAnalyzed(assetId: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO vision_analyses (asset_id, analyzed_at) VALUES (?, ?)",
                arguments: [assetId, Date()]
            )
        }
    }

    /// El archivo cambió: vuelve a quedar pendiente y sus embeddings ya no valen.
    func invalidateAnalysis(assetId: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM vision_analyses WHERE asset_id = ?", arguments: [assetId])
            try db.execute(
                sql: "UPDATE face_observations SET embedding = NULL, cluster_id = NULL WHERE asset_id = ?",
                arguments: [assetId]
            )
        }
    }

    // MARK: - Classifications

    /// Reemplaza las clasificaciones del asset; una lista vacía las borra.
    func saveClassifications(assetId: Int64, _ classifications: [VisionClassification]) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM vision_classifications WHERE asset_id = ?", arguments: [assetId])
            for item in classifications {
                try db.execute(
                    sql: """
                        INSERT OR REPLACE INTO vision_classifications (asset_id, label, confidence)
                        VALUES (?, ?, ?)
                        """,
                    arguments: [assetId, item.label, item.confidence]
                )
            }
        }
    }

    func classificationsFor(assetId: Int64) async throws -> [VisionClassification] {
        let pool = try db.pool
        return try await pool.read { db in
            try VisionClassification
                .filter(VisionClassification.Columns.assetId == assetId)
                .order(VisionClassification.Columns.confidence.desc)
                .fetchAll(db)
        }
    }

    /// Etiquetas detectadas y en cuántas fotos aparece cada una.
    func labelCounts() async throws -> [(label: String, count: Int)] {
        let pool = try db.pool
        return try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT label, COUNT(*) AS n FROM vision_classifications
                WHERE \(Self.liveAsset) GROUP BY label ORDER BY n DESC, label
                """).map { ($0["label"], $0["n"]) }
        }
    }

    /// Una fila por foto analizada, para exportar.
    func analysisExport() async throws -> [(path: String, labels: String, persons: String, text: String)] {
        let pool = try db.pool
        return try await pool.read { db in
            func grouped(_ sql: String) throws -> [Int64: [String]] {
                try Row.fetchAll(db, sql: sql).reduce(into: [:]) { $0[$1[0], default: []].append($1[1]) }
            }
            let labels = try grouped("SELECT asset_id, label FROM vision_classifications ORDER BY confidence DESC")
            let persons = try grouped("""
                SELECT DISTINCT f.asset_id, p.name FROM face_observations f JOIN persons p ON p.id = f.person_id
                WHERE f.is_confirmed = 1 ORDER BY p.name
                """)
            let texts = try grouped("SELECT asset_id, text FROM ocr_fts")
            return try Row.fetchAll(db, sql: """
                SELECT id, file_path FROM assets
                WHERE deleted_at IS NULL AND id IN (SELECT asset_id FROM vision_analyses)
                ORDER BY file_path
                """).map { row in
                let id: Int64 = row["id"]
                return (
                    row["file_path"],
                    labels[id, default: []].joined(separator: ", "),
                    persons[id, default: []].joined(separator: ", "),
                    texts[id, default: []].joined(separator: " ")
                )
            }
        }
    }

    // MARK: - OCR

    func saveOCR(assetId: Int64, text: String, language: String?) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "DELETE FROM ocr_fts WHERE asset_id = ?",
                arguments: [assetId]
            )
            guard !text.isEmpty else { return }
            try db.execute(
                sql: "INSERT INTO ocr_fts (asset_id, text, language) VALUES (?, ?, ?)",
                arguments: [assetId, text, language ?? ""]
            )
        }
    }

    func ocrTextFor(assetId: Int64) async throws -> String? {
        let pool = try db.pool
        return try await pool.read { db in
            try String.fetchOne(db, sql:
                "SELECT text FROM ocr_fts WHERE asset_id = ?",
                arguments: [assetId]
            )
        }
    }

    // MARK: - Face Observations

    /// Concilia una nueva detección con las caras guardadas del asset. Las que
    /// siguen en el mismo lugar se conservan (con su persona, rechazos y
    /// embedding); se agregan las nuevas y se borran las sin asignar que ya no
    /// aparecen. Insertar todo de nuevo duplicaba las caras ya asignadas.
    func reconcileFaces(assetId: Int64, detected: [FaceObservation], contentChanged: Bool) async throws {
        let pool = try db.pool
        try await pool.write { db in
            var remaining = try FaceObservation
                .filter(FaceObservation.Columns.assetId == assetId)
                .fetchAll(db)
                .sorted { ($0.personId != nil ? 0 : 1) < ($1.personId != nil ? 0 : 1) }

            for var face in detected {
                if let index = remaining.firstIndex(where: { $0.overlap(with: face) > 0.5 }) {
                    let kept = remaining.remove(at: index)
                    if contentChanged {
                        try db.execute(
                            sql: "UPDATE face_observations SET embedding = NULL, cluster_id = NULL WHERE id = ?",
                            arguments: [kept.id]
                        )
                    }
                } else {
                    try face.insert(db)
                }
            }

            for stale in remaining where stale.personId == nil {
                try db.execute(sql: "DELETE FROM face_observations WHERE id = ?", arguments: [stale.id])
            }
        }
    }

    func deleteDuplicateUnassignedFaces() async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: """
                DELETE FROM face_observations
                WHERE person_id IS NULL
                  AND is_confirmed = 0
                  AND id NOT IN (
                    SELECT MIN(id)
                    FROM face_observations
                    WHERE person_id IS NULL
                      AND is_confirmed = 0
                    GROUP BY asset_id,
                             ROUND(bbox_x, 6),
                             ROUND(bbox_y, 6),
                             ROUND(bbox_w, 6),
                             ROUND(bbox_h, 6)
                  )
                """)
        }
    }

    func facesFor(assetId: Int64) async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation
                .filter(FaceObservation.Columns.assetId == assetId)
                .fetchAll(db)
        }
    }

    func unconfirmedFaces(limit: Int = 50) async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation
                .filter(FaceObservation.Columns.personId != nil)
                .filter(FaceObservation.Columns.isConfirmed == false)
                .limit(limit)
                .fetchAll(db)
        }
    }

    func confirmFace(id: Int64, personId: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE face_observations SET person_id = ?, is_confirmed = 1, cluster_id = NULL WHERE id = ?",
                arguments: [personId, id]
            )
            try db.execute(
                sql: "DELETE FROM face_rejections WHERE face_observation_id = ? AND person_id = ?",
                arguments: [id, personId]
            )
        }
    }

    /// Desasigna la cara y recuerda el descarte para que la autoasignación no
    /// la devuelva a la misma persona.
    func rejectFace(id: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO face_rejections (face_observation_id, person_id)
                SELECT id, person_id FROM face_observations WHERE id = ? AND person_id IS NOT NULL
                """, arguments: [id])
            try db.execute(
                sql: "UPDATE face_observations SET person_id = NULL, is_confirmed = 0 WHERE id = ?",
                arguments: [id]
            )
        }
    }

    func rejectedPersons() async throws -> [Int64: Set<Int64>] {
        let pool = try db.pool
        return try await pool.read { db in
            var result: [Int64: Set<Int64>] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT face_observation_id, person_id FROM face_rejections") {
                result[row["face_observation_id"], default: []].insert(row["person_id"])
            }
            return result
        }
    }

    // Las caras de archivos eliminados se conservan por si el archivo vuelve,
    // pero no se muestran ni se procesan.
    private static let liveAsset = "asset_id IN (SELECT id FROM assets WHERE deleted_at IS NULL)"

    private static let currentEmbedding = """
        length(embedding) = \(512 * MemoryLayout<Float>.size) \
        AND embedding_version = \(FaceObservation.currentEmbeddingVersion)
        """

    /// Caras sin persona ni cluster.
    func unclusteredFaces(limit: Int = 500) async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation.fetchAll(db, sql: """
                SELECT * FROM face_observations
                WHERE person_id IS NULL AND cluster_id IS NULL AND \(Self.liveAsset)
                ORDER BY asset_id DESC, id
                LIMIT ?
                """, arguments: [limit])
        }
    }

    func unassignedFaceCount() async throws -> Int {
        let pool = try db.pool
        return try await pool.read { db in
            try Int.fetchOne(db, sql:
                "SELECT COUNT(*) FROM face_observations WHERE person_id IS NULL AND \(Self.liveAsset)"
            ) ?? 0
        }
    }

    func confirmedFacesFor(personId: Int64) async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation
                .filter(FaceObservation.Columns.personId == personId)
                .filter(FaceObservation.Columns.isConfirmed == true)
                .filter(sql: Self.liveAsset)
                .fetchAll(db)
        }
    }

    func mergePersons(from sourceId: Int64, into targetId: Int64) async throws {
        guard sourceId != targetId else { return }
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE face_observations SET person_id = ? WHERE person_id = ?",
                arguments: [targetId, sourceId]
            )
            try db.execute(sql: """
                INSERT OR IGNORE INTO face_rejections (face_observation_id, person_id)
                SELECT face_observation_id, ? FROM face_rejections WHERE person_id = ?
                """, arguments: [targetId, sourceId])
            try db.execute(sql: "DELETE FROM persons WHERE id = ?", arguments: [sourceId])
        }
    }

    func updateEmbedding(id: Int64, data: Data) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE face_observations SET embedding = ?, embedding_version = ? WHERE id = ?",
                arguments: [data, FaceObservation.currentEmbeddingVersion, id]
            )
        }
    }

    func updateCluster(id: Int64, clusterId: Int64?) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE face_observations SET cluster_id = ? WHERE id = ?",
                arguments: [clusterId, id]
            )
        }
    }

    func facesWithEmbeddingUnassigned() async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation.fetchAll(db, sql: """
                SELECT * FROM face_observations
                WHERE person_id IS NULL
                  AND is_confirmed = 0
                  AND \(Self.liveAsset)
                  AND \(Self.currentEmbedding)
                  AND id IN (
                    SELECT MIN(id)
                    FROM face_observations
                    WHERE person_id IS NULL
                      AND is_confirmed = 0
                      AND \(Self.currentEmbedding)
                    GROUP BY asset_id,
                             ROUND(bbox_x, 6),
                             ROUND(bbox_y, 6),
                             ROUND(bbox_w, 6),
                             ROUND(bbox_h, 6)
                  )
                """)
        }
    }

    func facesNeedingEmbedding() async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation.fetchAll(db, sql: """
                SELECT * FROM face_observations
                WHERE (\(Self.currentEmbedding)) IS NOT 1 AND \(Self.liveAsset)
                ORDER BY asset_id, id
                """)
        }
    }

    func confirmedFacesWithEmbedding() async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation.fetchAll(db, sql: """
                SELECT * FROM face_observations
                WHERE person_id IS NOT NULL
                  AND is_confirmed = 1
                  AND \(Self.currentEmbedding)
                """)
        }
    }

    /// Sustituye todos los clusters en una sola transacción. Una cara asignada
    /// a mano mientras se calculaba conserva su persona.
    func applyClustering(persons: [Int64: Int64], clusters: [Int64: Int64]) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(sql: "UPDATE face_observations SET cluster_id = NULL WHERE cluster_id IS NOT NULL")
            for (faceId, personId) in persons {
                try db.execute(sql: """
                    UPDATE face_observations SET person_id = ?, is_confirmed = 1
                    WHERE id = ? AND person_id IS NULL AND EXISTS (SELECT 1 FROM persons WHERE id = ?)
                    """, arguments: [personId, faceId, personId])
            }
            for (faceId, clusterId) in clusters {
                try db.execute(
                    sql: "UPDATE face_observations SET cluster_id = ? WHERE id = ? AND person_id IS NULL",
                    arguments: [clusterId, faceId]
                )
            }
        }
    }

    /// Cada cluster con su cantidad de caras y una de muestra, de mayor a menor.
    func clusterSummary() async throws -> [(clusterId: Int64, count: Int, sample: FaceObservation)] {
        let pool = try db.pool
        return try await pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT f.*, g.c AS cluster_count
                FROM face_observations f
                JOIN (
                    SELECT cluster_id, COUNT(*) AS c, MIN(id) AS sample
                    FROM face_observations
                    WHERE person_id IS NULL
                      AND is_confirmed = 0
                      AND cluster_id IS NOT NULL
                      AND \(Self.liveAsset)
                    GROUP BY cluster_id
                ) g ON g.sample = f.id
                ORDER BY g.c DESC, g.cluster_id
                """)
            return try rows.map { row in
                (row["cluster_id"] as Int64, row["cluster_count"] as Int, try FaceObservation(row: row))
            }
        }
    }

    func facesInCluster(_ clusterId: Int64) async throws -> [FaceObservation] {
        let pool = try db.pool
        return try await pool.read { db in
            try FaceObservation.fetchAll(db, sql: """
                SELECT * FROM face_observations
                WHERE cluster_id = ?
                  AND person_id IS NULL
                  AND is_confirmed = 0
                  AND \(Self.liveAsset)
                ORDER BY asset_id DESC, id ASC
                """, arguments: [clusterId])
        }
    }

    func assignClusterToPerson(clusterId: Int64, personId: Int64) async throws {
        let pool = try db.pool
        try await pool.write { db in
            try db.execute(
                sql: "UPDATE face_observations SET person_id = ?, is_confirmed = 1, cluster_id = NULL WHERE cluster_id = ? AND person_id IS NULL",
                arguments: [personId, clusterId]
            )
        }
    }

    func faceCountFor(personId: Int64) async throws -> Int {
        let pool = try db.pool
        return try await pool.read { db in
            try Int.fetchOne(db, sql:
                "SELECT COUNT(*) FROM face_observations WHERE person_id = ? AND is_confirmed = 1 AND \(Self.liveAsset)",
                arguments: [personId]
            ) ?? 0
        }
    }

    func faceCountFor(clusterId: Int64) async throws -> Int {
        let pool = try db.pool
        return try await pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM face_observations
                WHERE cluster_id = ? AND person_id IS NULL AND is_confirmed = 0 AND \(Self.liveAsset)
                """, arguments: [clusterId]) ?? 0
        }
    }
}
