import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var watcher: WatcherService!
    private var statusController: StatusBarController!
    private var settingsWindow: SettingsWindowController!
    private var settingsObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let settingsWindow = SettingsWindowController()
        self.settingsWindow = settingsWindow

        let watcher = WatcherService()
        self.watcher = watcher

        let statusController = StatusBarController(watcher: watcher, settingsWindow: settingsWindow)
        self.statusController = statusController

        watcher.onMove = { [weak self] _ in
            // A successful move clears any stale status/error line.
            DispatchQueue.main.async { self?.statusController.setStatusMessage("") }
        }
        watcher.onStatus = { [weak self] message in
            DispatchQueue.main.async { self?.statusController.setStatusMessage(message) }
        }

        settingsObserver = NotificationCenter.default.addObserver(
            forName: Settings.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watcher.reloadSettings()
                self?.statusController.refresh()
            }
        }

        watcher.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        watcher?.stop()
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
