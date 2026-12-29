import Foundation

final class FileWatcher: @unchecked Sendable {
    private var pollingTask: Task<Void, Never>?
    private var watchedRoots: [LibraryRoot] = []
    private var lastCheck: [URL: Date] = [:]
    private var lastRootScan: [Int64: Date] = [:]
    var onChange: (([LibraryRoot]) -> Void)?
    let scanInterval: TimeInterval
    let networkScanInterval: TimeInterval

    init(scanInterval: TimeInterval = 30, networkScanInterval: TimeInterval = 300) {
        self.scanInterval = scanInterval
        self.networkScanInterval = networkScanInterval
    }

    func watch(roots: [LibraryRoot]) {
        stop()
        watchedRoots = roots
        lastCheck = [:]
        lastRootScan = [:]

        // La enumeración recursiva corre fuera del main thread (con
        // bibliotecas grandes congelaba la UI cada ciclo); el callback
        // vuelve al MainActor.
        pollingTask = Task.detached(priority: .utility) { [weak self] in
            // La primera pasada solo registra el estado actual sin notificar:
            // antes reportaba la biblioteca entera y provocaba un re-escaneo
            // completo de todos los roots al poco de arrancar.
            self?.checkForChanges(notify: false)
            while !Task.isCancelled {
                guard let self else { return }
                try? await Task.sleep(for: .seconds(self.scanInterval))
                guard !Task.isCancelled else { return }
                self.checkForChanges(notify: true)
            }
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        watchedRoots = []
    }

    func triggerScan() {
        checkForChanges(notify: true)
    }

    private func checkForChanges(notify: Bool) {
        let now = Date()
        var changedRoots: [LibraryRoot] = []

        for root in watchedRoots where isDueForScan(root, now: now) {
            let fsItems = allMediaFiles(in: root.url)
            if !fsItems.isEmpty {
                changedRoots.append(root)
            }
            if let id = root.id {
                lastRootScan[id] = now
            }
        }

        guard notify, !changedRoots.isEmpty, let onChange else { return }
        Task { @MainActor in
            onChange(changedRoots)
        }
    }

    private func isDueForScan(_ root: LibraryRoot, now: Date) -> Bool {
        guard let id = root.id else { return true }
        guard let lastScan = lastRootScan[id] else { return true }

        let interval = root.storageKind.isNetworkMounted
            ? max(scanInterval, networkScanInterval)
            : scanInterval

        return now.timeIntervalSince(lastScan) >= interval
    }

    private func allMediaFiles(in directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var files: [URL] = []

        for case let fileURL as URL in enumerator {
            let filename = fileURL.lastPathComponent
            guard !filename.hasPrefix("._"), fileURL.isImage || fileURL.isVideo else { continue }

            let lastMod: Date? = lastCheck[fileURL]
            let currentMod = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate

            if lastMod == nil || currentMod != lastMod {
                files.append(fileURL)
            }
            // Sin fecha legible se guarda un centinela: asignar nil borraría
            // la clave y el archivo se reportaría como nuevo en cada pasada.
            lastCheck[fileURL] = currentMod ?? .distantPast
        }

        return files
    }
}
