import GRDB

enum M002_VectorTables {
    // La migración quedó vacía a propósito: una migración condicional se
    // registra como aplicada aunque no cree nada, y las tablas no se crearían
    // nunca en instalaciones existentes. La creación vive ahora en
    // ensureVectorTables, que corre en cada arranque de forma idempotente.
    static func migrate(_ db: GRDB.Database) throws {
        // Se mantiene registrada para no romper el historial del migrador.
    }

    static func ensureVectorTables(_ pool: DatabasePool) throws {
        try pool.write { db in
            guard sqliteVecAvailable(db) else {
                Logger.database.warning("sqlite-vec no está disponible. Las tablas vectoriales no se crearán.")
                return
            }

            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS face_embeddings USING vec0(
                    embedding FLOAT[128]
                )
                """)

            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS clip_embeddings USING vec0(
                    embedding FLOAT[512]
                )
                """)

            try db.execute(sql: """
                CREATE VIRTUAL TABLE IF NOT EXISTS vision_embeddings USING vec0(
                    embedding FLOAT[768]
                )
                """)

            Logger.database.info("Tablas vectoriales disponibles")
        }
    }

    private static func sqliteVecAvailable(_ db: GRDB.Database) -> Bool {
        do {
            _ = try Row.fetchOne(db, sql: "SELECT vec_version()")
            return true
        } catch {
            return false
        }
    }
}
