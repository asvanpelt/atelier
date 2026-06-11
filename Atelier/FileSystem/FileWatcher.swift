import Foundation

final class FileWatcher: @unchecked Sendable {
    private var pollingTask: Task<Void, Never>?
    private var watchedURLs: [URL] = []
    private var lastCheck: [URL: Date] = [:]
    var onChange: (([URL]) -> Void)?
    let scanInterval: TimeInterval

    init(scanInterval: TimeInterval = 30) {
        self.scanInterval = scanInterval
    }

    func watch(urls: [URL]) {
        stop()
        watchedURLs = urls
        lastCheck = [:]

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
        watchedURLs = []
    }

    func triggerScan() {
        checkForChanges(notify: true)
    }

    private func checkForChanges(notify: Bool) {
        let fsItems = watchedURLs.flatMap { root in
            allMediaFiles(in: root)
        }

        guard notify, !fsItems.isEmpty, let onChange else { return }
        Task { @MainActor in
            onChange(fsItems)
        }
    }

    private func allMediaFiles(in directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var files: [URL] = []

        for case let fileURL as URL in enumerator {
            guard fileURL.isImage || fileURL.isVideo else { continue }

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
