import GRDB

enum M008_FaceEmbeddingVersion {
    static func migrate(_ db: GRDB.Database) throws {
        // Los embeddings de caras alineadas no se pueden comparar con los
        // anteriores. Con la versión, los viejos se ignoran y se recalculan en
        // "Reagrupar caras" sin borrar nada.
        try db.alter(table: "face_observations") { table in
            table.add(column: "embedding_version", .integer).notNull().defaults(to: 1)
        }
    }
}
