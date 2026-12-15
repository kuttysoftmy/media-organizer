import Foundation

/// Polls the watched folders and auto-moves settled files.
/// Group comes from extension rules first; when an AI provider is
/// configured its suggestion wins, and any AI failure falls back to rules.
final class WatcherService {
    private let settings: Settings
    private(set) var organizer: Organizer
    private var task: Task<Void, Never>?

    var onMove: ((MoveRecord) -> Void)?
    var onStatus: ((String) -> Void)?
    private(set) var lastAIError: String?

    init(settings: Settings = .shared) {
        self.settings = settings
        self.organizer = Organizer(
            watchedFolders: settings.watchedFolders,
            settleSeconds: settings.settleSeconds
        )
        self.organizer.onMove = { [weak self] record in
            self?.onMove?(record)
        }
    }

    func reloadSettings() {
        organizer = Organizer(
            watchedFolders: settings.watchedFolders,
            settleSeconds: settings.settleSeconds
        )
        organizer.onMove = { [weak self] record in
            self?.onMove?(record)
        }
    }

    func start() {
        organizer.createStandardFolders()
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.scanOnce()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// One pass. With force=false only settled files move (the auto path).
    /// force=true (Scan Now button) also moves files stable across 0.3s.
    func scanOnce(force: Bool = false) async {
        let now = Date()
        for file in organizer.candidateFiles() {
            if force {
                guard await isStableNow(file) else { continue }
            } else {
                guard organizer.isSettled(file, now: now) else { continue }
            }
            await organize(file)
        }
    }

    private func isStableNow(_ url: URL) async -> Bool {
        func size() -> Int64? {
            // Fresh read each time: URL resource values may be cached.
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value
        }
        guard let first = size() else { return false }
        try? await Task.sleep(nanoseconds: 300_000_000)
        return size() == first
    }

    private func organize(_ file: URL) async {
        var group = Classifier.group(forFileName: file.lastPathComponent)
        var tags: [String] = []

        if let client = AIClientFactory.client(for: settings.provider) {
            do {
                let suggestion = try await client.suggest(for: file, settings: settings)
                group = suggestion.group
                tags = suggestion.tags
                lastAIError = nil
            } catch {
                lastAIError = error.localizedDescription
                onStatus?("AI fail, rules use panren: \(error.localizedDescription)")
            }
        }

        do {
            try organizer.move(file, to: group, tags: tags)
        } catch {
            organizer.forget(file)
            onStatus?("Move mudiyala: \(file.lastPathComponent)")
        }
    }
}
