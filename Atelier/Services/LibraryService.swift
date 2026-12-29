import Foundation
import Observation

// @Observable para que las escenas (p. ej. Settings) reaccionen cuando
// las roots terminan de cargarse de forma asíncrona.
@MainActor
@Observable
final class LibraryService {
    private let rootRepo: LibraryRootRepository
    private let assetRepo: AssetRepository
    private let bookmarkManager: BookmarkManager
    private let thumbnailService: ThumbnailService

    var roots: [LibraryRoot] = []
    var onRootsChanged: (([LibraryRoot]) -> Void)?

    init(
        rootRepo: LibraryRootRepository,
        assetRepo: AssetRepository,
        bookmarkManager: BookmarkManager,
        thumbnailService: ThumbnailService
    ) {
        self.rootRepo = rootRepo
        self.assetRepo = assetRepo
        self.bookmarkManager = bookmarkManager
        self.thumbnailService = thumbnailService
    }

    func loadRoots() async {
        do {
            let loaded = await refreshStorageKinds(for: try await rootRepo.findAll())
            roots = loaded
            Logger.database.info("\(loaded.count) library roots cargadas")
            onRootsChanged?(loaded)
        } catch {
            Logger.database.error("Error cargando roots: \(error)")
        }
    }

    func addRoot(url: URL) async throws -> LibraryRoot {
        let path = url.standardized.path
        if let existing = try await rootRepo.findByPath(path) {
            return existing
        }

        let bookmarkData = try bookmarkManager.createBookmark(for: url)
        let storageKind = Self.storageKind(for: url)

        let root = LibraryRoot(
            id: nil,
            path: path,
            bookmarkData: bookmarkData,
            label: url.lastPathComponent,
            isExternal: storageKind != .local,
            storageKind: storageKind,
            lastScanAt: nil,
            enabled: true
        )

        let saved = try await rootRepo.insert(root)
        roots.append(saved)
        onRootsChanged?(roots)
        return saved
    }

    func removeRoot(id: Int64) async throws {
        if let root = roots.first(where: { $0.id == id }) {
            let assets = (try? await assetRepo.findByRoot(root.path)) ?? []
            for asset in assets {
                if let assetId = asset.id {
                    try? await assetRepo.markDeleted(id: assetId)
                }
                await thumbnailService.removeThumbnails(for: asset)
            }
        }
        try await rootRepo.delete(id: id)
        roots.removeAll { $0.id == id }
        onRootsChanged?(roots)
    }

    func pruneUnavailableAssets() async {
        let activeRoots = roots
        let assets = (try? await assetRepo.findAll()) ?? []

        for asset in assets {
            let belongsToActiveRoot = activeRoots.contains { root in
                asset.fileURL.isDescendant(of: root.url)
            }

            if !belongsToActiveRoot {
                await markDeletedAndRemoveThumbnails(asset)
                continue
            }

            let owningRoot = activeRoots.first { root in
                asset.fileURL.isDescendant(of: root.url)
            }
            if owningRoot?.storageKind == .networkMounted {
                continue
            }
            guard !asset.exists else { continue }
            await markDeletedAndRemoveThumbnails(asset)
        }
    }

    func resolveAccess(for root: LibraryRoot) -> URL? {
        do {
            let result = try bookmarkManager.resolveBookmark(root.bookmarkData)
            if bookmarkManager.startAccessing(result.url) {
                return result.url
            }
        } catch {
            Logger.filesystem.error("Error resolviendo bookmark para \(root.path): \(error)")
        }
        return nil
    }

    private func markDeletedAndRemoveThumbnails(_ asset: Asset) async {
        if let assetId = asset.id {
            try? await assetRepo.markDeleted(id: assetId)
        }
        await thumbnailService.removeThumbnails(for: asset)
    }

    private func refreshStorageKinds(for loaded: [LibraryRoot]) async -> [LibraryRoot] {
        var refreshed: [LibraryRoot] = []
        refreshed.reserveCapacity(loaded.count)

        for var root in loaded {
            guard root.exists else {
                refreshed.append(root)
                continue
            }

            let detected = Self.storageKind(for: root.url)
            if detected != root.storageKind, let id = root.id {
                root.storageKind = detected
                root.isExternal = detected != .local
                try? await rootRepo.updateStorageKind(id: id, storageKind: detected, isExternal: root.isExternal)
            }
            refreshed.append(root)
        }

        return refreshed
    }

    private static func storageKind(for url: URL) -> LibraryRootStorageKind {
        if let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
           values.volumeIsLocal == false {
            return .networkMounted
        }

        let path = url.standardized.path
        if path.hasPrefix("/Volumes/") {
            return .external
        }

        return .local
    }
}
