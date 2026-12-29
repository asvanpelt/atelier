import Foundation

final class FileWatcher: @unchecked Sendable {
    private typealias Snapshot = [String: Date]

    private var pollingTask: Task<Void, Never>?
    private let lock = NSLock()
    // Último estado visto de cada carpeta, por ruta. Protegido por `lock`.
    private var snapshots: [String: Snapshot] = [:]
    var onChange: (@MainActor ([LibraryRoot]) -> Void)?
    let scanInterval: TimeInterval
    let networkScanInterval: TimeInterval

    init(scanInterval: TimeInterval = 30, networkScanInterval: TimeInterval = 300) {
        // Con 0 el sondeo sería un bucle continuo.
        self.scanInterval = max(5, scanInterval)
        self.networkScanInterval = max(self.scanInterval, networkScanInterval)
    }

    func watch(roots: [LibraryRoot]) {
        pollingTask?.cancel()
        let paths = Set(roots.map(\.path))
        // Las carpetas que ya se vigilaban conservan su estado.
        lock.withLock { snapshots = snapshots.filter { paths.contains($0.key) } }

        // La enumeración recursiva corre fuera del main thread (con
        // bibliotecas grandes congelaba la UI cada ciclo); el callback
        // vuelve al MainActor.
        pollingTask = Task.detached(priority: .utility) { [weak self] in
            var lastScan: [String: Date] = [:]
            while !Task.isCancelled {
                guard let interval = self?.poll(roots: roots, lastScan: &lastScan) else { return }
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        lock.withLock { snapshots = [:] }
    }

    private func poll(roots: [LibraryRoot], lastScan: inout [String: Date]) -> TimeInterval {
        var changed: [LibraryRoot] = []

        for root in roots {
            let interval = root.storageKind.isNetworkMounted ? networkScanInterval : scanInterval
            if let last = lastScan[root.path], Date.now.timeIntervalSince(last) < interval { continue }
            // Un disco desconectado no es un cambio en la carpeta.
            guard root.exists, let current = snapshot(of: root.url), !Task.isCancelled else { continue }
            lastScan[root.path] = .now

            // La primera pasada solo registra el estado: avisar provocaría un
            // re-escaneo de toda la biblioteca al arrancar.
            let previous = lock.withLock { snapshots.updateValue(current, forKey: root.path) }
            if let previous, previous != current {
                changed.append(root)
            }
        }

        if !changed.isEmpty, !Task.isCancelled, let onChange {
            Task { @MainActor [changed] in onChange(changed) }
        }
        return scanInterval
    }

    private func snapshot(of directory: URL) -> Snapshot? {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return nil }

        var files: Snapshot = [:]
        for case let fileURL as URL in enumerator where fileURL.isIndexableMedia {
            let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            files[fileURL.path] = modified ?? .distantPast
        }
        return files
    }
}
