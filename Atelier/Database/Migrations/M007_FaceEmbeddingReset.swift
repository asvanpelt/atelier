import GRDB

enum M007_FaceEmbeddingReset {
    static func migrate(_ db: GRDB.Database) throws {
        // Los embeddings anteriores se calcularon sobre recortes deformados
        // (cuadrados en unidades normalizadas, no en píxeles) y no son
        // del todo comparables con los nuevos. Se recalculan en "Reagrupar
        // caras". Los de archivos eliminados se conservan: no hay de dónde
        // recalcularlos y pueden ser la única referencia de una persona.
        try db.execute(sql: """
            UPDATE face_observations SET embedding = NULL
            WHERE asset_id IN (SELECT id FROM assets WHERE deleted_at IS NULL)
            """)
        try db.execute(sql: "UPDATE face_observations SET cluster_id = NULL")

        // Al eliminar una persona, sus caras quedaban confirmadas sin persona
        // y no volvían a agruparse nunca.
        try db.execute(sql: "UPDATE face_observations SET is_confirmed = 0 WHERE person_id IS NULL")

        // Personas que el usuario descartó para una cara: la autoasignación
        // no debe volver a proponerlas.
        try db.execute(sql: """
            CREATE TABLE face_rejections (
                face_observation_id INTEGER NOT NULL,
                person_id INTEGER NOT NULL,
                PRIMARY KEY (face_observation_id, person_id),
                FOREIGN KEY (face_observation_id) REFERENCES face_observations(id) ON DELETE CASCADE,
                FOREIGN KEY (person_id) REFERENCES persons(id) ON DELETE CASCADE
            )
            """)
    }
}
