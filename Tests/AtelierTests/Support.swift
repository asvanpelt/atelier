import AppKit
import Foundation
import GRDB
@testable import Atelier

/// Biblioteca temporal completa: base, carpeta con archivos y servicios.
/// Nunca toca Application Support del usuario.
final class TestLibrary: @unchecked Sendable {
    let base: URL
    let folder: URL
    let db = Database()
    let assets: AssetRepository
    let roots: LibraryRootRepository
    let tags: TagRepository
    let persons: PersonRepository
    let vision: VisionRepository
    let thumbnails: ThumbnailService
    let clustering: FaceClusteringService
    let indexing: IndexingService

    init() throws {
        base = URL(fileURLWithPath: FileManager.default.temporaryDirectory.canonicalPath)
            .appendingPathComponent("atelier-tests-\(UUID().uuidString)")
        folder = base.appendingPathComponent("Fotos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try db.setup(at: base.appendingPathComponent("test.db"), backupsDir: base.appendingPathComponent("backups"))
        assets = AssetRepository(db: db)
        roots = LibraryRootRepository(db: db)
        tags = TagRepository(db: db)
        persons = PersonRepository(db: db)
        vision = VisionRepository(db: db)
        thumbnails = ThumbnailService(cacheDir: base.appendingPathComponent("thumbs"))
        let visionService = VisionService()
        clustering = FaceClusteringService(visionRepo: vision, assetRepo: assets, visionService: visionService)
        indexing = IndexingService(
            assetRepo: assets, rootRepo: roots, fileHasher: FileHasher(),
            thumbnailService: thumbnails, bookmarkManager: BookmarkManager(),
            visionService: visionService, visionRepo: vision, clusteringService: clustering
        )
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    /// Un .mov no pasa por Vision, así que escanearlo es rápido y determinista.
    func write(_ name: String, _ content: String) throws {
        try Data(content.utf8).write(to: file(name))
    }

    func addRoot(_ url: URL? = nil, kind: LibraryRootStorageKind = .local) async throws -> LibraryRoot {
        try await roots.insert(LibraryRoot(
            id: nil, path: (url ?? folder).path, bookmarkData: Data(), label: nil,
            isExternal: kind != .local, storageKind: kind, lastScanAt: nil, enabled: true
        ))
    }

    func insertAsset(_ path: String, created: Date = Date(), deleted: Bool = false) async throws -> Int64 {
        try await assets.insert(Asset(
            id: nil, filePath: path, fileHash: UUID().uuidString, fileSize: 1, mimeType: "image/jpeg",
            mediaType: .image, width: 10, height: 10, durationMs: nil, createdAt: created,
            modifiedAt: created, importedAt: created, indexedAt: created, indexingVersion: 1,
            deletedAt: deleted ? Date() : nil, source: nil, sourceAccount: nil
        )).id!
    }

    func face(_ assetId: Int64, x: Double = 0.1, embedding: Data? = nil) -> FaceObservation {
        FaceObservation(
            id: nil, assetId: assetId, bboxX: x, bboxY: 0.1, bboxW: 0.2, bboxH: 0.2, quality: nil,
            personId: nil, confidence: nil, isConfirmed: false, isReference: false,
            embedding: embedding, clusterId: nil
        )
    }

    func saveFaces(_ faces: [FaceObservation]) async throws {
        try await db.pool.write { db in
            for var face in faces { try face.insert(db) }
        }
    }

    func person(_ name: String) async throws -> Int64 {
        try await persons.insert(Person(id: nil, name: name, namespace: nil, notes: nil, createdAt: Date())).id!
    }
}

/// Embedding unitario sobre el eje `axis`.
func unitEmbedding(_ axis: Int) -> Data {
    var values = [Float](repeating: 0, count: 512)
    values[axis] = 1
    return values.withUnsafeBufferPointer { Data(buffer: $0) }
}
