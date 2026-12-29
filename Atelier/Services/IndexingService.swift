import Foundation
import ImageIO
import CryptoKit
@preconcurrency import AVFoundation

final class IndexingService: @unchecked Sendable {
    private let assetRepo: AssetRepository
    private let rootRepo: LibraryRootRepository
    private let fileHasher: FileHasher
    private let thumbnailService: ThumbnailService
    private let bookmarkManager: BookmarkManager
    private let visionService: VisionService
    private let visionRepo: VisionRepository
    private let clusteringService: FaceClusteringService

    var onProgress: ((_ current: Int, _ total: Int) -> Void)?
    var onAssetIndexed: ((Asset) -> Void)?

    init(
        assetRepo: AssetRepository,
        rootRepo: LibraryRootRepository,
        fileHasher: FileHasher,
        thumbnailService: ThumbnailService,
        bookmarkManager: BookmarkManager,
        visionService: VisionService,
        visionRepo: VisionRepository,
        clusteringService: FaceClusteringService
    ) {
        self.assetRepo = assetRepo
        self.rootRepo = rootRepo
        self.fileHasher = fileHasher
        self.thumbnailService = thumbnailService
        self.bookmarkManager = bookmarkManager
        self.visionService = visionService
        self.visionRepo = visionRepo
        self.clusteringService = clusteringService
    }

    func scanRoot(_ root: LibraryRoot) async {
        await Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self._scanRoot(root)
        }.value
    }

    private func _scanRoot(_ root: LibraryRoot) async {
        // Bajo sandbox, root.url (un path crudo) no otorga acceso tras
        // relanzar la app: hay que resolver el bookmark security-scoped.
        // Si la resolución falla (app sin sandbox), se usa el path tal cual.
        var url = root.url
        if let resolved = try? bookmarkManager.resolveBookmark(root.bookmarkData) {
            url = resolved.url
            if resolved.isStale,
               let rootId = root.id,
               let fresh = try? bookmarkManager.createBookmark(for: url) {
                try? await rootRepo.updateBookmark(id: rootId, data: fresh)
            }
        }
        let accessGranted = bookmarkManager.startAccessing(url)
        defer { if accessGranted { bookmarkManager.stopAccessing(url) } }

        guard FileManager.default.fileExists(atPath: url.path) else {
            Logger.indexing.warning("Root no accesible: \(root.path)")
            return
        }

        Logger.indexing.info("Escaneando \(root.path)")
        onProgress?(0, 0)

        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            Logger.indexing.warning("No se pudo enumerar root: \(root.path)")
            return
        }

        var processedCount = 0
        var lastProgressEmit: TimeInterval = 0
        let progressInterval: TimeInterval = 0.1
        var fsPaths = Set<String>()

        while let fileURL = enumerator.nextObject() as? URL {
            guard isIndexableMediaFile(fileURL) else { continue }

            processedCount += 1
            fsPaths.insert(fileURL.path)

            let now = Date.now.timeIntervalSinceReferenceDate
            if (now - lastProgressEmit) >= progressInterval {
                lastProgressEmit = now
                onProgress?(processedCount, 0)
            }

            let path = fileURL.path
            let existing = try? await assetRepo.findByPath(path)
            let resourceValues = try? fileURL.resourceValues(forKeys: [
                .creationDateKey,
                .contentModificationDateKey,
                .fileSizeKey
            ])

            let currentMod = resourceValues?.contentModificationDate ?? Date.now
            let currentSize = Int64(resourceValues?.fileSize ?? 0)
            let createdAt = resourceValues?.creationDate ?? currentMod

            if let existing {
                // La fecha persistida pierde la precisión sub-milisegundo de
                // APFS; una comparación exacta re-indexaba todo en cada escaneo.
                let modChanged = abs(existing.modifiedAt.timeIntervalSince(currentMod)) > 0.001
                if modChanged || existing.fileSize != currentSize {
                    do {
                        let asset = try await indexFile(
                            url: fileURL,
                            root: root,
                            existing: existing,
                            fileSize: currentSize,
                            createdAt: createdAt,
                            modifiedAt: currentMod
                        )
                        onAssetIndexed?(asset)
                    } catch {
                        Logger.indexing.error("Error reindexando \(path): \(error)")
                    }
                }
            } else {
                do {
                    let asset = try await indexFile(
                        url: fileURL,
                        root: root,
                        existing: nil,
                        fileSize: currentSize,
                        createdAt: createdAt,
                        modifiedAt: currentMod
                    )
                    onAssetIndexed?(asset)
                } catch {
                    Logger.indexing.error("Error indexando \(path): \(error)")
                }
            }
        }

        onProgress?(processedCount, processedCount)
        await detectDeletedOrMoved(rootPath: root.path, fsPaths: fsPaths)

        if let rootId = root.id {
            try? await rootRepo.updateLastScan(id: rootId, at: Date.now)
        }
    }

    func runVisionPipeline(asset: Asset, id: Int64) async {
        let url = asset.fileURL

        do {
            let result = try await visionService.runVision(url: url)
            let ocrResults = result.ocr
            let classifications = result.classifications
            let faces = result.faces

            let fullText = ocrResults.map(\.text).joined(separator: " ")
            if !fullText.isEmpty {
                let language = ocrResults.first?.language
                try await visionRepo.saveOCR(assetId: id, text: fullText, language: language)
            }

            if !classifications.isEmpty {
                let records = classifications.map {
                    VisionClassification(assetId: id, label: $0.label, confidence: $0.confidence)
                }
                try await visionRepo.saveClassifications(records)
            }

            try await visionRepo.deleteUnconfirmedFaces(assetId: id)
            if !faces.isEmpty {
                let records = faces.map {
                    FaceObservation(
                        id: nil, assetId: id,
                        bboxX: $0.bboxX, bboxY: $0.bboxY,
                        bboxW: $0.bboxW, bboxH: $0.bboxH,
                        quality: $0.quality, personId: nil,
                        confidence: nil, isConfirmed: false, isReference: false,
                        embedding: nil, clusterId: nil
                    )
                }
                try await visionRepo.saveFaceObservations(records)
                try await visionRepo.deleteDuplicateUnassignedFaces()
                let savedFaces = try await visionRepo.facesFor(assetId: id)
                for face in savedFaces where !VisionService.isFaceEmbeddingData(face.embedding) {
                    await clusteringService.computeEmbedding(for: face)
                }
            }

            Logger.indexing.info("Vision completado para \(url.lastPathComponent): OCR=\(ocrResults.count) Class=\(classifications.count) Faces=\(faces.count)")
        } catch {
            Logger.indexing.warning("Vision falló para \(url.path): \(error)")
        }
    }

    private func detectDeletedOrMoved(rootPath: String, fsPaths: Set<String>) async {
        do {
            let dbPaths = try await assetRepo.allPathsForRoot(rootPath)
            let missing = dbPaths.subtracting(fsPaths)

            for path in missing {
                guard let asset = try? await assetRepo.findByPath(path) else { continue }

                if let match = try? await assetRepo.findByHash(asset.fileHash),
                   let matchId = match.id,
                   let assetId = asset.id,
                   match.id != asset.id,
                   fsPaths.contains(match.filePath) {
                    do {
                        try await assetRepo.resolveMove(of: assetId, to: match.filePath, duplicateId: matchId)
                        Logger.indexing.info("Archivo movido: \(path) -> \(match.filePath)")
                    } catch {
                        Logger.indexing.error("Error resolviendo movimiento de \(path): \(error)")
                    }
                } else {
                    if let id = asset.id {
                        try? await assetRepo.markDeleted(id: id)
                        await thumbnailService.removeThumbnails(for: asset)
                        Logger.indexing.info("Archivo eliminado: \(path)")
                    }
                }
            }
        } catch {
            Logger.indexing.error("Error detectando eliminados: \(error)")
        }
    }

    private func indexFile(
        url: URL,
        root: LibraryRoot,
        existing: Asset? = nil,
        fileSize: Int64,
        createdAt: Date,
        modifiedAt: Date
    ) async throws -> Asset {
        let now = Date()
        let isNetworkMounted = root.storageKind.isNetworkMounted
        let mimeType = url.mimeType
        let mediaType = url.mediaType

        var existing = existing

        let hash = if isNetworkMounted {
            existing?.fileHash ?? Self.networkFingerprint(url: url, fileSize: fileSize, modifiedAt: modifiedAt)
        } else {
            try await fileHasher.hash(url: url)
        }

        if !isNetworkMounted, existing == nil,
           let moved = try? await assetRepo.findByHash(hash),
           let movedId = moved.id,
           moved.filePath != url.path,
           !FileManager.default.fileExists(atPath: moved.filePath) {
            try? await assetRepo.updatePath(id: movedId, newPath: url.path)
            existing = Asset(
                id: movedId,
                filePath: url.path,
                fileHash: moved.fileHash,
                fileSize: moved.fileSize,
                mimeType: moved.mimeType,
                mediaType: moved.mediaType,
                width: moved.width,
                height: moved.height,
                durationMs: moved.durationMs,
                createdAt: moved.createdAt,
                modifiedAt: moved.modifiedAt,
                importedAt: moved.importedAt,
                indexedAt: moved.indexedAt,
                indexingVersion: moved.indexingVersion,
                deletedAt: moved.deletedAt,
                source: moved.source,
                sourceAccount: moved.sourceAccount
            )
            Logger.indexing.info("Ruta actualizada por hash: \(moved.filePath) -> \(url.path)")
        }

        var asset = Asset(
            id: existing?.id,
            filePath: url.path,
            fileHash: hash,
            fileSize: fileSize,
            mimeType: mimeType,
            mediaType: mediaType,
            width: nil,
            height: nil,
            durationMs: nil,
            createdAt: createdAt,
            modifiedAt: modifiedAt,
            importedAt: existing?.importedAt ?? now,
            indexedAt: now,
            indexingVersion: 1,
            deletedAt: nil,
            source: nil,
            sourceAccount: nil
        )

        let detected = SourceDetector.detect(filename: url.lastPathComponent)
        if detected.source != .unknown {
            asset.source = detected.source.rawValue
            asset.sourceAccount = detected.account
        } else {
            asset.source = existing?.source
            asset.sourceAccount = existing?.sourceAccount
        }

        if isNetworkMounted {
            asset.width = existing?.width
            asset.height = existing?.height
            asset.durationMs = existing?.durationMs
        } else if mediaType == .image {
            if let dims = extractImageDimensions(url: url) {
                asset.width = dims.width
                asset.height = dims.height
            }
        } else if mediaType == .video {
            let meta = await extractVideoMetadata(url: url)
            asset.width = meta.width
            asset.height = meta.height
            asset.durationMs = meta.durationMs
        }

        let saved = try await assetRepo.upsert(asset)

        if !isNetworkMounted || saved.mediaType == .image {
            do {
                try await thumbnailService.generate(for: saved)
            } catch {
                Logger.indexing.warning("Thumbnail falló para \(url.path): \(error)")
            }
        }

        if !isNetworkMounted, saved.mediaType == .image, let savedId = saved.id {
            await runVisionPipeline(asset: saved, id: savedId)
        }

        return saved
    }

    private nonisolated static func networkFingerprint(url: URL, fileSize: Int64, modifiedAt: Date) -> String {
        let raw = "\(url.path)|\(fileSize)|\(modifiedAt.timeIntervalSinceReferenceDate)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { byte in
            String(byte, radix: 16, uppercase: false).padding(toLength: 2, withPad: "0", startingAt: 0)
        }.joined()
    }

    private func isIndexableMediaFile(_ fileURL: URL) -> Bool {
        let filename = fileURL.lastPathComponent
        guard !filename.hasPrefix("._") else { return false }
        return fileURL.isImage || fileURL.isVideo
    }

    private func extractImageDimensions(url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        return (w > 0 && h > 0) ? (w, h) : nil
    }

    private func extractVideoMetadata(url: URL) async -> (width: Int?, height: Int?, durationMs: Int?) {
        let asset = AVURLAsset(url: url)
        var width: Int?
        var height: Int?
        var durationMs: Int?

        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (naturalSize, preferredTransform) = try? await track.load(.naturalSize, .preferredTransform) {
            let size = naturalSize.applying(preferredTransform)
            width = Int(abs(size.width))
            height = Int(abs(size.height))
        }

        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite && seconds > 0 {
                durationMs = Int(seconds * 1000)
            }
        }

        return (width, height, durationMs)
    }
}
