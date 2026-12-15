import Foundation

/// Polls the watched folders and auto-moves settled files.
/// Rules move files instantly (never blocked by AI). AI then runs in
/// the background: strict-JSON suggestions correct the group, others
/// only add tags. Unknown-extension files wait for AI in parallel,
/// falling back to Other.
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
    /// Known-extension files move by rules immediately; unknown ones are
    /// collected and asked to AI in parallel below.
    func scanOnce(force: Bool = false) async {
        let now = Date()
        var unknown: [URL] = []
        for file in organizer.candidateFiles() {
            if force {
                guard await isStableNow(file) else { continue }
            } else {
                guard organizer.isSettled(file, now: now) else { continue }
            }
            let ruleGroup = Classifier.group(forFileName: file.lastPathComponent)
            if ruleGroup == .other, AIClientFactory.client(for: settings.provider) != nil {
                unknown.append(file)
                continue
            }
            if let dest = moveNow(file, group: ruleGroup, tags: []) {
                scheduleBackgroundAI(at: dest, ruleGroup: ruleGroup)
            }
        }
        if !unknown.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for file in unknown {
                    group.addTask { [weak self] in
                        await self?.organizeUnknown(file)
                    }
                }
            }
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

    @discardableResult
    private func moveNow(_ file: URL, group: MediaGroup, tags: [String]) -> URL? {
        do {
            return try organizer.move(file, to: group, tags: tags)
        } catch {
            organizer.forget(file)
            onStatus?("Move mudiyala: \(file.lastPathComponent)")
            return nil
        }
    }

    /// AI after the instant rules move: strict suggestions may correct
    /// the group, any suggestion may add tags. Failures only update the
    /// panel's AI error line — they never block or undo the move.
    private func scheduleBackgroundAI(at dest: URL, ruleGroup: MediaGroup) {
        guard let client = AIClientFactory.client(for: settings.provider) else { return }
        let settings = self.settings
        Task { [weak self] in
            guard let self else { return }
            do {
                let suggestion = try await client.suggest(for: dest, settings: settings)
                self.lastAIError = nil
                if suggestion.strict, suggestion.group != ruleGroup {
                    _ = try? self.organizer.correctMove(at: dest, to: suggestion.group, tags: suggestion.tags)
                } else if !suggestion.tags.isEmpty {
                    _ = self.organizer.updateTags(at: dest, tags: suggestion.tags)
                }
            } catch {
                self.lastAIError = error.localizedDescription
            }
        }
    }

    private func organizeUnknown(_ file: URL) async {
        var group: MediaGroup = .other
        var tags: [String] = []
        if let client = AIClientFactory.client(for: settings.provider) {
            do {
                let suggestion = try await client.suggest(for: file, settings: settings)
                group = suggestion.group
                tags = suggestion.tags
                lastAIError = nil
            } catch {
                lastAIError = error.localizedDescription
            }
        }
        moveNow(file, group: group, tags: tags)
    }
}
