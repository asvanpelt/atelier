import SwiftUI
import Observation

enum AssetSortMode: String, CaseIterable, Identifiable {
    case importedNewest
    case importedOldest
    case createdNewest
    case createdOldest
    case modifiedNewest
    case modifiedOldest

    var id: String { rawValue }

    var label: String {
        switch self {
        case .importedNewest: "Descarga/importación reciente"
        case .importedOldest: "Descarga/importación antigua"
        case .createdNewest: "Creación reciente"
        case .createdOldest: "Creación antigua"
        case .modifiedNewest: "Modificación reciente"
        case .modifiedOldest: "Modificación antigua"
        }
    }
}

enum AssetTypeFilter: String, CaseIterable, Identifiable {
    case all
    case images
    case videos

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: "Todo"
        case .images: "Imágenes"
        case .videos: "Videos"
        }
    }

    var systemImage: String {
        switch self {
        case .all: "square.grid.2x2"
        case .images: "photo"
        case .videos: "film"
        }
    }
}

@MainActor
@Observable
final class GridViewModel {
    var assets: [Asset] = []
    var isLoading = false
    var isScanning = false
    var scanProgress: String = ""
    var totalCount: Int = 0
    var filterRootPath: String?
    var searchQuery: String = ""
    var cellSize: CGFloat = 200
    var sortMode: AssetSortMode = .importedNewest
    var typeFilter: AssetTypeFilter = .all

    private let assetRepo: AssetRepository
    private let thumbnailService: ThumbnailService
    // Contador de generación para descartar resultados de cargas viejas.
    private var loadGeneration = 0

    init(assetRepo: AssetRepository, thumbnailService: ThumbnailService) {
        self.assetRepo = assetRepo
        self.thumbnailService = thumbnailService
    }

    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer {
            if generation == loadGeneration { isLoading = false }
        }

        do {
            let result: [Asset]
            if !searchQuery.isEmpty {
                result = try await assetRepo.search(query: searchQuery, rootPath: filterRootPath)
            } else if let rootPath = filterRootPath {
                result = try await assetRepo.findByRoot(rootPath)
            } else {
                result = try await assetRepo.findAll(excludeDeleted: true)
            }
            let total = try await assetRepo.totalCount()
            // Descartar si una carga más nueva ya arrancó.
            guard generation == loadGeneration else { return }
            assets = applyDisplayOptions(to: result)
            totalCount = total
        } catch {
            Logger.ui.error("Error cargando assets: \(error)")
        }
    }

    func filterByRoot(_ rootPath: String?) async {
        filterRootPath = rootPath
        await load()
    }

    func filterByAssetIds(_ ids: [Int64]) async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer {
            if generation == loadGeneration { isLoading = false }
        }
        do {
            let result = try await assetRepo.findByIds(ids)
            let total = try await assetRepo.totalCount()
            // Descartar si una carga más nueva ya arrancó.
            guard generation == loadGeneration else { return }
            assets = applyDisplayOptions(to: result)
            totalCount = total
        } catch {
            Logger.ui.error("Error filtrando por ids: \(error)")
        }
    }

    func search(_ query: String) async {
        searchQuery = query
        await load()
    }

    func refresh() async {
        await load()
    }

    func setDisplayOptions(sortMode: AssetSortMode, typeFilter: AssetTypeFilter) async {
        self.sortMode = sortMode
        self.typeFilter = typeFilter
        await load()
    }

    func addAsset(_ asset: Asset) {
        if matchesTypeFilter(asset) {
            assets.append(asset)
            assets = sort(assets)
        }
        totalCount += 1
    }

    func thumbnailURL(for asset: Asset, size: Int = ThumbnailService.gridSize) -> URL? {
        let cache = AppConstants.thumbnailsDir
        let hashPrefix = String(asset.fileHash.prefix(8))
        let url = cache
            .appendingPathComponent("\(size)")
            .appendingPathComponent(hashPrefix)
            .appendingPathComponent("\(asset.id ?? 0).jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private func applyDisplayOptions(to assets: [Asset]) -> [Asset] {
        sort(assets.filter(matchesTypeFilter))
    }

    private func matchesTypeFilter(_ asset: Asset) -> Bool {
        switch typeFilter {
        case .all:
            true
        case .images:
            asset.mediaType == .image
        case .videos:
            asset.mediaType == .video
        }
    }

    private func sort(_ assets: [Asset]) -> [Asset] {
        assets.sorted { lhs, rhs in
            switch sortMode {
            case .importedNewest:
                compare(lhs.importedAt, rhs.importedAt, fallback: lhs.id ?? 0 > rhs.id ?? 0)
            case .importedOldest:
                compare(rhs.importedAt, lhs.importedAt, fallback: lhs.id ?? 0 < rhs.id ?? 0)
            case .createdNewest:
                compare(lhs.createdAt, rhs.createdAt, fallback: lhs.id ?? 0 > rhs.id ?? 0)
            case .createdOldest:
                compare(rhs.createdAt, lhs.createdAt, fallback: lhs.id ?? 0 < rhs.id ?? 0)
            case .modifiedNewest:
                compare(lhs.modifiedAt, rhs.modifiedAt, fallback: lhs.id ?? 0 > rhs.id ?? 0)
            case .modifiedOldest:
                compare(rhs.modifiedAt, lhs.modifiedAt, fallback: lhs.id ?? 0 < rhs.id ?? 0)
            }
        }
    }

    private func compare(_ lhs: Date, _ rhs: Date, fallback: Bool) -> Bool {
        if lhs == rhs { return fallback }
        return lhs > rhs
    }
}
