import Foundation

enum AIProvider: String, CaseIterable {
    case off
    case ollama
    case custom

    var label: String {
        switch self {
        case .off: return "Off (rules only)"
        case .ollama: return "Ollama (local)"
        case .custom: return "Custom URL (OpenAI-compatible)"
        }
    }
}

/// All user settings, persisted in UserDefaults.
/// Defaults: watch Downloads only, auto-move on, rules-only AI until
/// the user picks a provider, image content is NOT sent to AI.
final class Settings: ObservableObjectShim {
    static let shared = Settings()

    private let defaults = UserDefaults.standard

    private enum Key {
        static let provider = "ai.provider"
        static let ollamaURL = "ai.ollamaURL"
        static let ollamaModel = "ai.ollamaModel"
        static let customURL = "ai.customURL"
        static let customModel = "ai.customModel"
        static let customKey = "ai.customKey"
        static let sendImage = "ai.sendImage"
        static let watchDownloads = "watch.downloads"
        static let watchDocuments = "watch.documents"
        static let watchDesktop = "watch.desktop"
        static let settleSeconds = "watch.settleSeconds"
    }

    /// Posted whenever any setting changes, so the watcher/UI can reload.
    static let didChange = Notification.Name("mediaOrganizer.settingsChanged")

    var provider: AIProvider {
        get {
            let raw = defaults.string(forKey: Key.provider) ?? AIProvider.ollama.rawValue
            return AIProvider(rawValue: raw) ?? .ollama
        }
        set { defaults.set(newValue.rawValue, forKey: Key.provider); post() }
    }

    var ollamaURL: String {
        get { defaults.string(forKey: Key.ollamaURL) ?? "http://localhost:11434" }
        set { defaults.set(newValue, forKey: Key.ollamaURL); post() }
    }

    /// Empty means: ask Ollama /api/tags and use the first model listed.
    var ollamaModel: String {
        get { defaults.string(forKey: Key.ollamaModel) ?? "" }
        set { defaults.set(newValue, forKey: Key.ollamaModel); post() }
    }

    var customURL: String {
        get { defaults.string(forKey: Key.customURL) ?? "" }
        set { defaults.set(newValue, forKey: Key.customURL); post() }
    }

    var customModel: String {
        get { defaults.string(forKey: Key.customModel) ?? "" }
        set { defaults.set(newValue, forKey: Key.customModel); post() }
    }

    /// Stored locally in UserDefaults on this Mac only.
    var customAPIKey: String {
        get { defaults.string(forKey: Key.customKey) ?? "" }
        set { defaults.set(newValue, forKey: Key.customKey); post() }
    }

    /// Default false: AI sees filename only. Turn on to send image bytes
    /// (only sensible for local Ollama; with Custom URL images leave the Mac).
    var sendImageToAI: Bool {
        get { defaults.object(forKey: Key.sendImage) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.sendImage); post() }
    }

    var watchDownloads: Bool {
        get { defaults.object(forKey: Key.watchDownloads) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.watchDownloads); post() }
    }

    /// Default false: Downloads is the watched folder unless the user opts in.
    var watchDocuments: Bool {
        get { defaults.object(forKey: Key.watchDocuments) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.watchDocuments); post() }
    }

    /// Default true: screenshots lying on the Desktop are moved into
    /// ~/Pictures/Screenshot. Only screenshot-named files are touched.
    var watchDesktop: Bool {
        get { defaults.object(forKey: Key.watchDesktop) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.watchDesktop); post() }
    }

    /// Seconds a file must stay unchanged before it is moved (3...30).
    var settleSeconds: Int {
        get {
            let v = defaults.integer(forKey: Key.settleSeconds)
            return v == 0 ? 3 : min(30, max(3, v))
        }
        set { defaults.set(min(30, max(3, newValue)), forKey: Key.settleSeconds); post() }
    }

    var watchedFolders: [URL] {
        var folders: [URL] = []
        let home = FileManager.default.homeDirectoryForCurrentUser
        if watchDownloads {
            folders.append(home.appendingPathComponent("Downloads"))
        }
        if watchDocuments {
            folders.append(home.appendingPathComponent("Documents"))
        }
        if watchDesktop {
            folders.append(home.appendingPathComponent("Desktop"))
        }
        return folders
    }

    private func post() {
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// Tiny shim so Settings conforms without importing Combine in tests.
protocol ObservableObjectShim: AnyObject {}
