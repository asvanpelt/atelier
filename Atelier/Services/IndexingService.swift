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

    private let scanLock = NSLock()
    private var scanningPaths = Set<String>()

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

    /// Devuelve false si ese root ya se estaba escaneando.
    @discardableResult
    func scanRoot(_ root: LibraryRoot) async -> Bool {
        let started = scanLock.withLock { scanningPaths.insert(root.path).inserted }
        guard started else {
            Logger.indexing.info("Escaneo ya en curso: \(root.path)")
            return false
        }
        await Task.detached(priority: .userInitiated) { [self] in
            await _scanRoot(root)
        }.value
        scanLock.withLock { _ = scanningPaths.remove(root.path) }
        return true
    }

    private func _scanRoot(_ initialRoot: LibraryRoot) async {
        // Bajo sandbox, root.url (un path crudo) no otorga acceso tras
        // relanzar la app: hay que resolver el bookmark security-scoped.
        // Si la resolución falla (app sin sandbox), se usa el path tal cual.
        var root = initialRoot
        let resolved = try? bookmarkManager.resolveBookmark(root.bookmarkData)
        if let resolved, let rootId = root.id {
            if resolved.isStale, let fresh = try? bookmarkManager.createBookmark(for: resolved.url) {
                try? await rootRepo.updateBookmark(id: rootId, data: fresh)
            }
        }
        let accessGranted = resolved.map { bookmarkManager.startAccessing($0.url) } ?? false
        defer { if accessGranted, let resolved { bookmarkManager.stopAccessing(resolved.url) } }

        // El bookmark sigue a la carpeta si se renombró. Escanear la ruta nueva
        // sin actualizar el root dejaba sus assets fuera de toda carpeta.
        if !root.exists, let resolved, let rootId = root.id {
            let newPath = resolved.url.canonicalPath
            if newPath != root.path, resolved.url.exists, !newPath.contains("/.Trash") {
                do {
                    try await rootRepo.relocate(id: rootId, from: root.path, to: newPath)
                    Logger.indexing.info("Carpeta reubicada: \(root.path) -> \(newPath)")
                    root.path = newPath
                } catch {
                    Logger.indexing.error("No se pudo reubicar \(root.path): \(error)")
                    return
                }
            }
        }

        guard root.exists else {
            Logger.indexing.warning("Root no accesible: \(root.path)")
            return
        }

        let scanURL = URL(fileURLWithPath: root.url.canonicalPath, isDirectory: true)

        // Una sola consulta en lugar de una por archivo. Incluye los eliminados:
        // si el archivo volvió, se recupera con sus tags y personas.
        let known: [String: Asset]
        do {
            known = Dictionary(
                try await assetRepo.findByRoot(scanURL.path, includeDeleted: true).map { ($0.filePath, $0) },
                uniquingKeysWith: { first, _ in first }
            )
        } catch {
            Logger.indexing.error("No se pudo leer la biblioteca de \(root.path): \(error)")
            return
        }

        Logger.indexing.info("Escaneando \(root.path)")
        onProgress?(0, 0)

        let unreadable = UnreadablePaths()
        guard let enumerator = FileManager.default.enumerator(
            at: scanURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { url, error in
                Logger.indexing.warning("No se pudo leer \(url.path): \(error)")
                unreadable.paths.append(url.path)
                return true
            }
        ) else {
            Logger.indexing.warning("No se pudo enumerar root: \(root.path)")
            return
        }

        var processedCount = 0
        var lastProgressEmit: TimeInterval = 0
        let progressInterval: TimeInterval = 0.1
        var fsPaths = Set<String>()

        while let fileURL = enumerator.nextObject() as? URL {
            guard fileURL.isIndexableMedia else { continue }

            let path = fileURL.path
            processedCount += 1
            fsPaths.insert(path)

            let now = Date.now.timeIntervalSinceReferenceDate
            if (now - lastProgressEmit) >= progressInterval {
                lastProgressEmit = now
                onProgress?(processedCount, 0)
            }

            let resourceValues = try? fileURL.resourceValues(forKeys: [
                .creationDateKey,
                .contentModificationDateKey,
                .fileSizeKey
            ])
            let currentMod = resourceValues?.contentModificationDate ?? Date.now
            let currentSize = Int64(resourceValues?.fileSize ?? 0)
            let createdAt = resourceValues?.creationDate ?? currentMod

            // La fecha persistida pierde la precisión sub-milisegundo de
            // APFS; una comparación exacta re-indexaba todo en cada escaneo.
            if let existing = known[path],
               abs(existing.modifiedAt.timeIntervalSince(currentMod)) <= 0.001,
               existing.fileSize == currentSize {
                if existing.deletedAt != nil {
                    await revive(existing, in: root)
                }
                continue
            }

            do {
                let asset = try await indexFile(
                    url: fileURL,
                    root: root,
                    existing: known[path],
                    fileSize: currentSize,
                    createdAt: createdAt,
                    modifiedAt: currentMod
                )
                onAssetIndexed?(asset)
            } catch {
                Logger.indexing.error("Error indexando \(path): \(error)")
            }
        }

        onProgress?(processedCount, processedCount)

        // Si el volumen se fue a mitad del escaneo, lo que falta no está
        // eliminado. Un disco externo o de red "vacío" suele ser lo mismo.
        guard root.exists, root.storageKind == .local || !fsPaths.isEmpty else {
            Logger.indexing.warning("Escaneo incompleto, no se marcan eliminados: \(root.path)")
            return
        }
        await markMissing(rootPath: scanURL.path, fsPaths: fsPaths, unreadable: unreadable.paths)

        if let rootId = root.id {
            try? await rootRepo.updateLastScan(id: rootId, at: Date.now)
        }
    }

    private func revive(_ asset: Asset, in root: LibraryRoot) async {
        guard let id = asset.id else { return }
        do {
            try await assetRepo.revive(id: id)
            var revived = asset
            revived.deletedAt = nil
            Logger.indexing.info("Archivo recuperado: \(asset.filePath)")
            if asset.mediaType == .image || !root.storageKind.isNetworkMounted {
                try? await thumbnailService.generate(for: revived)
            }
            onAssetIndexed?(revived)
        } catch {
            Logger.indexing.error("Error recuperando \(asset.filePath): \(error)")
        }
    }

    /// Devuelve `false` si no se pudo analizar; la foto queda pendiente.
    @discardableResult
    func runVisionPipeline(asset: Asset, id: Int64, contentChanged: Bool = false) async -> Bool {
        let url = asset.fileURL

        do {
            let result = try await visionService.runVision(url: url)
            let ocrResults = result.ocr
            let classifications = result.classifications
            let faces = result.faces

            let fullText = ocrResults.map(\.text).joined(separator: " ")
            // Se guardan también los resultados vacíos, que borran los anteriores.
            try await visionRepo.saveOCR(assetId: id, text: fullText, language: ocrResults.first?.language)
            try await visionRepo.saveClassifications(assetId: id, classifications.map {
                VisionClassification(assetId: id, label: $0.label, confidence: $0.confidence)
            })

            let detected = faces.map {
                FaceObservation(
                    id: nil, assetId: id,
                    bboxX: $0.bboxX, bboxY: $0.bboxY,
                    bboxW: $0.bboxW, bboxH: $0.bboxH,
                    quality: $0.quality, personId: nil,
                    confidence: nil, isConfirmed: false, isReference: false,
                    embedding: nil, clusterId: nil
                )
            }
            try await visionRepo.reconcileFaces(assetId: id, detected: detected, contentChanged: contentChanged)
            let pending = try await visionRepo.facesFor(assetId: id)
                .filter { !$0.hasCurrentEmbedding }
            await clusteringService.computeEmbeddings(for: pending)
            try await visionRepo.markAnalyzed(assetId: id)

            Logger.indexing.info("Vision completado para \(url.lastPathComponent): OCR=\(ocrResults.count) Class=\(classifications.count) Faces=\(faces.count)")
            return true
        } catch {
            Logger.indexing.warning("Vision falló para \(url.path): \(error)")
            return false
        }
    }

    // Los archivos movidos ya se resolvieron en indexFile, que reasigna la fila
    // original a la ruta nueva: lo que queda sin archivo está eliminado.
    private func markMissing(rootPath: String, fsPaths: Set<String>, unreadable: [String]) async {
        do {
            let seenIgnoringCase = Set(fsPaths.map { $0.lowercased() })
            let missing = try await assetRepo.findByRoot(rootPath).filter { !fsPaths.contains($0.filePath) }
            for asset in missing {
                let couldNotRead = unreadable.contains {
                    asset.filePath == $0 || asset.filePath.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/")
                }
                // Si existe pero no se vio, llegó durante el escaneo; salvo que
                // solo cambiaran mayúsculas en el nombre, que es la misma ruta.
                let appearedDuringScan = asset.exists && !seenIgnoringCase.contains(asset.filePath.lowercased())
                guard !couldNotRead, !appearedDuringScan, let id = asset.id else { continue }
                try await assetRepo.markDeleted(id: id)
                await thumbnailService.removeThumbnails(for: asset)
                Logger.indexing.info("Archivo eliminado: \(asset.filePath)")
            }
        } catch {
            Logger.indexing.error("Error detectando eliminados: \(error)")
        }
    }

    /// Fila cuyo archivo desapareció y tiene este mismo contenido: es el
    /// archivo antes de moverlo. Si su disco está desmontado no se puede saber.
    private func findMovedAsset(hash: String, newPath: String) async -> Asset? {
        let candidates = (try? await assetRepo.findAllByHash(hash)) ?? []
        return candidates.first {
            $0.filePath != newPath && !$0.exists && $0.fileURL.isVolumeMounted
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
            Self.networkFingerprint(url: url, fileSize: fileSize, modifiedAt: modifiedAt)
        } else {
            try await fileHasher.hash(url: url)
        }

        if !isNetworkMounted, existing == nil,
           let moved = await findMovedAsset(hash: hash, newPath: url.path),
           let movedId = moved.id {
            try await assetRepo.updatePath(id: movedId, newPath: url.path)
            existing = moved
            existing?.filePath = url.path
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

        // La miniatura se guarda por hash: la del contenido anterior sobra.
        let contentChanged = existing.map { $0.fileHash != hash } ?? false
        if contentChanged, let existing {
            await thumbnailService.removeThumbnails(for: existing)
            // En red no se analiza al escanear: tiene que quedar pendiente.
            if let savedId = saved.id { try await visionRepo.invalidateAnalysis(assetId: savedId) }
        }

        if !isNetworkMounted || saved.mediaType == .image {
            do {
                try await thumbnailService.generate(for: saved)
            } catch {
                Logger.indexing.warning("Thumbnail falló para \(url.path): \(error)")
            }
        }

        if !isNetworkMounted, saved.mediaType == .image, let savedId = saved.id {
            await runVisionPipeline(asset: saved, id: savedId, contentChanged: contentChanged)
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

// El manejador de errores del enumerador se invoca en el mismo hilo que lo recorre.
private final class UnreadablePaths: @unchecked Sendable {
    var paths: [String] = []
}
