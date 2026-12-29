import GRDB

enum M009_VisionAnalyses {
    static func migrate(_ db: GRDB.Database) throws {
        // Registro propio: una foto sin caras, texto ni etiquetas también
        // cuenta como analizada y no tiene que quedar pendiente para siempre.
        try db.execute(sql: """
            CREATE TABLE vision_analyses (
                asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
                analyzed_at DATETIME NOT NULL
            )
            """)
        try db.execute(sql: """
            INSERT INTO vision_analyses (asset_id, analyzed_at)
            SELECT id, CURRENT_TIMESTAMP FROM assets
            WHERE id IN (SELECT asset_id FROM vision_classifications)
               OR id IN (SELECT asset_id FROM face_observations)
               OR id IN (SELECT asset_id FROM ocr_fts)
            """)
    }
}
