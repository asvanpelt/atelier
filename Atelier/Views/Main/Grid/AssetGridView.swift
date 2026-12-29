import SwiftUI
import AppKit

struct AssetGridView: NSViewRepresentable {
    @Binding var assets: [Asset]
    var cellSize: CGFloat
    var isBlurred: Bool
    var reloadToken: Int
    var onSelect: ((Asset) -> Void)?
    var onShowInfo: ((Asset) -> Void)?
    var onDoubleClick: ((Asset) -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        let layout = createLayout(size: cellSize)
        // El coordinator nace con estos assets, así que updateNSView no los
        // detecta como cambio y el layout quedaba sin proporciones.
        layout.items = assets

        let collectionView = NSCollectionView()
        collectionView.collectionViewLayout = layout
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.register(AssetCell.self, forItemWithIdentifier: AssetCell.identifier)
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)

        scrollView.documentView = collectionView
        context.coordinator.collectionView = collectionView

        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        let assetsChanged = coordinator.reloadToken != reloadToken
            || coordinator.assets.map(\.id) != assets.map(\.id)
        let blurChanged = coordinator.isBlurred != isBlurred

        // reloadData descarta la selección; se restaura por id.
        let selectedIDs = assetsChanged ? coordinator.selectedAssetIDs : []

        coordinator.assets = assets
        coordinator.reloadToken = reloadToken
        coordinator.onSelect = onSelect
        coordinator.onShowInfo = onShowInfo
        coordinator.onDoubleClick = onDoubleClick
        coordinator.isBlurred = isBlurred

        if let layout = coordinator.collectionView?.collectionViewLayout as? MasonryCollectionViewLayout {
            let sizeChanged = coordinator.currentCellSize != cellSize
            if sizeChanged {
                coordinator.currentCellSize = cellSize
                layout.cellWidth = cellSize
            }
            if assetsChanged || sizeChanged {
                layout.items = assets
            }
        }

        if assetsChanged {
            coordinator.collectionView?.reloadData()
            coordinator.restoreSelection(selectedIDs)
        } else if blurChanged, let cv = coordinator.collectionView {
            for item in cv.visibleItems() {
                if let cell = item as? AssetCell {
                    cell.isBlurred = isBlurred
                    cell.updateBlur()
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(assets: assets, onSelect: onSelect, onShowInfo: onShowInfo, onDoubleClick: onDoubleClick, isBlurred: isBlurred, cellSize: cellSize, reloadToken: reloadToken)
    }

    private func createLayout(size: CGFloat) -> MasonryCollectionViewLayout {
        let layout = MasonryCollectionViewLayout()
        layout.cellWidth = size
        layout.spacing = 24
        layout.sectionInset = NSEdgeInsets(top: 24, left: 24, bottom: 24, right: 24)
        return layout
    }

    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var assets: [Asset]
        var onSelect: ((Asset) -> Void)?
        var onShowInfo: ((Asset) -> Void)?
        var onDoubleClick: ((Asset) -> Void)?
        var isBlurred: Bool
        var currentCellSize: CGFloat
        var reloadToken: Int
        weak var collectionView: NSCollectionView?

        init(assets: [Asset], onSelect: ((Asset) -> Void)?, onShowInfo: ((Asset) -> Void)?, onDoubleClick: ((Asset) -> Void)?, isBlurred: Bool, cellSize: CGFloat, reloadToken: Int) {
            self.assets = assets
            self.onSelect = onSelect
            self.onShowInfo = onShowInfo
            self.onDoubleClick = onDoubleClick
            self.isBlurred = isBlurred
            self.currentCellSize = cellSize
            self.reloadToken = reloadToken
        }

        @MainActor var selectedAssetIDs: Set<Int64> {
            let paths = collectionView?.selectionIndexPaths ?? []
            return Set(paths.compactMap { $0.item < assets.count ? assets[$0.item].id : nil })
        }

        @MainActor func restoreSelection(_ ids: Set<Int64>) {
            guard !ids.isEmpty else { return }
            let paths = assets.indices
                .filter { assets[$0].id.map(ids.contains) ?? false }
                .map { IndexPath(item: $0, section: 0) }
            collectionView?.selectionIndexPaths = Set(paths)
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
            assets.count
        }

        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: AssetCell.identifier, for: indexPath)
            if let cell = item as? AssetCell, indexPath.item < assets.count {
                cell.isBlurred = isBlurred
                cell.onShowInfo = onShowInfo
                cell.onDoubleClick = onDoubleClick
                cell.configure(with: assets[indexPath.item])
            }
            return item
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            guard let indexPath = indexPaths.first, indexPath.item < assets.count else { return }
            onSelect?(assets[indexPath.item])
        }
    }
}
