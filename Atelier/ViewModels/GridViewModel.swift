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
    // El filtro se guarda como consulta, no como resultado: así reordenar o
    // refrescar tras un escaneo no lo pierde.
    private(set) var filter: AssetFilter = .all
    private(set) var searchQuery: String = ""
    /// Fuerza a redibujar las celdas aunque los assets sean los mismos.
    private(set) var reloadToken = 0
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
            let result = try await assetRepo.find(filter: filter, query: searchQuery)
            let total = try await assetRepo.totalCount()
            // Descartar si una carga más nueva ya arrancó.
            guard generation == loadGeneration else { return }
            assets = applyDisplayOptions(to: result)
            totalCount = total
        } catch {
            Logger.ui.error("Error cargando assets: \(error)")
        }
    }

    func apply(_ filter: AssetFilter) async {
        self.filter = filter
        await load()
    }

    func search(_ query: String) async {
        searchQuery = query
        await load()
    }

    func refresh() async {
        await load()
        reloadToken += 1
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
