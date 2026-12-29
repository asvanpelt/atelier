import Foundation
import AppKit

final class VolumeMonitor: @unchecked Sendable {
    var onMount: (@MainActor (URL) -> Void)?
    var onUnmount: (@MainActor (URL) -> Void)?

    private var mountObserver: NSObjectProtocol?
    private var unmountObserver: NSObjectProtocol?

    func start() {
        stop()
        let workspace = NSWorkspace.shared
        let notificationCenter = workspace.notificationCenter

        mountObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self.onMount?(url) }
        }

        unmountObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { self.onUnmount?(url) }
        }
    }

    func stop() {
        if let observer = mountObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            mountObserver = nil
        }
        if let observer = unmountObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            unmountObserver = nil
        }
    }

    deinit {
        stop()
    }
}
