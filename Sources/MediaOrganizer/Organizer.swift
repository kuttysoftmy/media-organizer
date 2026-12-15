import Foundation

/// Destination groups. Images, screenshots, videos, music and documents
/// go to folders inside the user profile (~/Pictures, ~/Pictures/Screenshot,
/// ~/Videos, ~/Music, ~/Documents). Archives, Apps, Code and Other stay
/// inside the source watched folder.
enum MediaGroup: String, CaseIterable, Codable {
    case images = "Images"
    case screenshots = "Screenshot"
    case videos = "Videos"
    case music = "Music"
    case documents = "Documents"
    case archives = "Archives"
    case apps = "Apps"
    case code = "Code"
    case other = "Other"

    var folderName: String { rawValue }

    init?(aiName: String) {
        let normalized = aiName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for group in MediaGroup.allCases where group.rawValue.lowercased() == normalized {
            self = group
            return
        }
        // Common AI answers that should still land in a sensible folder.
        switch normalized {
        case "screenshot", "screenshots", "screen shot", "screen shots", "capture", "captures":
            self = .screenshots
        case "image", "photo", "picture", "pictures", "photos":
            self = .images
        case "video", "movie", "movies":
            self = .videos
        case "audio", "song", "songs":
            self = .music
        case "doc", "document", "file", "files":
            self = .documents
        case "installer", "installers", "application", "applications":
            self = .apps
        case "programming", "developer":
            self = .code
        default:
            return nil
        }
    }
}

enum Classifier {
    private static let byExtension: [String: MediaGroup] = {
        var map: [String: MediaGroup] = [:]
        let table: [(MediaGroup, [String])] = [
            (.images, ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif",
                       "tiff", "tif", "bmp", "svg", "avif", "raw", "cr2", "nef", "psd"]),
            (.videos, ["mp4", "mov", "mkv", "avi", "webm", "m4v", "3gp", "wmv", "flv"]),
            (.music, ["mp3", "wav", "flac", "aac", "ogg", "m4a", "opus", "aif", "aiff"]),
            (.documents, ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
                          "txt", "md", "rtf", "odt", "epub", "csv"]),
            (.archives, ["zip", "tar", "gz", "bz2", "xz", "7z", "rar", "tgz"]),
            (.apps, ["dmg", "pkg", "deb", "rpm", "iso", "exe", "msi"]),
            (.code, ["swift", "py", "js", "ts", "java", "c", "h", "cpp", "hpp",
                     "html", "css", "json", "yml", "yaml", "sh", "rb", "go", "rs",
                     "php", "sql"]),
        ]
        for (group, exts) in table {
            for ext in exts { map[ext] = group }
        }
        return map
    }()

    /// Browser partial-download suffixes: never move these, the download
    /// is still writing them.
    static let partialExtensions: Set<String> = [
        "crdownload", "part", "partial", "download", "tmp", "opdownload", "aria2",
    ]

    /// macOS screenshot names look like "Screenshot 2026-12-15 at x.png"
    /// or "Screen Shot 2026-12-15 at x.png".
    static func isScreenshotName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return lowered.contains("screenshot") || lowered.contains("screen shot")
    }

    static func group(forFileName name: String) -> MediaGroup {
        if isScreenshotName(name) { return .screenshots }
        let ext = (name as NSString).pathExtension.lowercased()
        return byExtension[ext] ?? .other
    }

    static func isPartialDownload(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return partialExtensions.contains(ext)
    }
}

struct MoveRecord: Equatable, Codable {
    let fileName: String
    let group: MediaGroup
    let tags: [String]
    let destinationName: String
    let date: Date
}

/// Rule-based organizer core. No UI, no network: unit-testable.
/// Safety rules: recursive scan, but hidden folders, *_files asset
/// folders, app bundles and already-organized destination folders are
/// skipped; partial downloads skipped; a file must stay unchanged for
/// `settleSeconds`; never overwrite. Move history persists to disk.
final class Organizer {
    let watchedFolders: [URL]
    let settleSeconds: Int
    let fileManager: FileManager
    /// User profile folder: destination base for Pictures/Music/Videos/etc.
    let homeDirectory: URL
    /// Desktop gets screenshots-only treatment in candidateFiles().
    let desktopFolder: URL
    /// Where move history is persisted (survives relaunch).
    let historyFile: URL

    private var seen: [URL: (size: Int64, firstSeen: Date)] = [:]
    private let lock = NSLock()
    private(set) var history: [MoveRecord] = []

    var onMove: ((MoveRecord) -> Void)?

    init(watchedFolders: [URL], settleSeconds: Int, fileManager: FileManager = .default,
         homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
         desktopFolder: URL? = nil, historyFile: URL? = nil) {
        self.watchedFolders = watchedFolders
        self.settleSeconds = settleSeconds
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory
        self.desktopFolder = desktopFolder ?? homeDirectory.appendingPathComponent("Desktop")
        let resolvedHistoryFile = historyFile
            ?? homeDirectory.appendingPathComponent(
                "Library/Application Support/MediaOrganizer/history.json")
        self.historyFile = resolvedHistoryFile
        self.history = Self.loadHistory(from: resolvedHistoryFile)
    }

    private static func loadHistory(from file: URL) -> [MoveRecord] {
        guard let data = try? Data(contentsOf: file),
              let records = try? JSONDecoder().decode([MoveRecord].self, from: data)
        else { return [] }
        return records
    }

    private func saveHistory() {
        lock.lock(); let snapshot = Array(history.suffix(200)); lock.unlock()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? fileManager.createDirectory(
            at: historyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: historyFile, options: .atomic)
    }

    /// Creates the standard profile folders if they do not exist yet:
    /// ~/Pictures, ~/Pictures/Screenshot, ~/Music, ~/Videos.
    func createStandardFolders() {
        for folder in [
            homeDirectory.appendingPathComponent("Pictures", isDirectory: true),
            homeDirectory.appendingPathComponent("Pictures/Screenshot", isDirectory: true),
            homeDirectory.appendingPathComponent("Music", isDirectory: true),
            homeDirectory.appendingPathComponent("Videos", isDirectory: true),
        ] {
            try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    private func fileSizeAndDate(_ url: URL) -> (size: Int64, modified: Date)? {
        // FileManager attributes are read fresh every call. URL resource
        // values can be cached per URL instance, which would hide writes.
        guard let attrs = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date
        else { return nil }
        return (size.int64Value, modified)
    }

    /// Regular files anywhere under the watched folders (recursive),
    /// excluding hidden entries, partial downloads, HTML asset folders
    /// (*_files), bundles, and the already-organized destination folders
    /// directly under a watched root. On Desktop only screenshots count.
    func candidateFiles() -> [URL] {
        var result: [URL] = []
        for root in watchedFolders {
            // Compare normalized paths: trailing slashes differ between
            // enumerator URLs and hand-built URLs.
            let isDesktop = Self.normalizedPath(root) == Self.normalizedPath(desktopFolder)
            guard let enumerator = fileManager.enumerator(
                at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey]
            ) else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    if shouldSkipDirectory(url, root: root) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                if name.hasPrefix(".") { continue }
                if Classifier.isPartialDownload(name) { continue }
                if isDesktop, !Classifier.isScreenshotName(name) { continue }
                if values?.isRegularFile == true { result.append(url) }
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    private func shouldSkipDirectory(_ url: URL, root: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") { return true }        // .git, .cache, hidden dirs
        if name.hasSuffix("_files") { return true }   // HTML asset folders stay intact
        if name == "node_modules" { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        if ["app", "photoslibrary", "musiclibrary"].contains(ext) { return true }
        // Already-organized groups living directly under a watched root.
        if Self.normalizedPath(url.deletingLastPathComponent()) == Self.normalizedPath(root),
           ["Archives", "Apps", "Code", "Other"].contains(name) { return true }
        return false
    }

    private static func normalizedPath(_ url: URL) -> String {
        // Enumerator URLs resolve symlinks (/private/var/...), hand-built
        // URLs may not (/var/...). Resolve both sides before comparing.
        var path = url.resolvingSymlinksInPath().path
        while path.hasSuffix("/"), path.count > 1 { path.removeLast() }
        return path
    }

    /// True only when the file was seen unchanged at least `settleSeconds`
    /// ago and its last modification is also that old.
    func isSettled(_ url: URL, now: Date) -> Bool {
        guard let current = fileSizeAndDate(url) else { return false }
        lock.lock(); defer { lock.unlock() }
        if let previous = seen[url], previous.size == current.size {
            return now.timeIntervalSince(previous.firstSeen) >= Double(settleSeconds)
                && now.timeIntervalSince(current.modified) >= Double(settleSeconds)
        }
        seen[url] = (current.size, now)
        return false
    }

    func forget(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        seen.removeValue(forKey: url)
    }

    /// Where a group goes: profile folders for media/documents,
    /// a subfolder of the source watched folder for the rest.
    func destinationFolder(for group: MediaGroup, in root: URL) -> URL {
        switch group {
        case .images:
            return homeDirectory.appendingPathComponent("Pictures", isDirectory: true)
        case .screenshots:
            return homeDirectory.appendingPathComponent("Pictures/Screenshot", isDirectory: true)
        case .videos:
            return homeDirectory.appendingPathComponent("Videos", isDirectory: true)
        case .music:
            return homeDirectory.appendingPathComponent("Music", isDirectory: true)
        case .documents:
            return homeDirectory.appendingPathComponent("Documents", isDirectory: true)
        case .archives, .apps, .code, .other:
            return root.appendingPathComponent(group.folderName, isDirectory: true)
        }
    }

    /// Moves a file into its destination folder (see destinationFolder).
    /// On name conflict it picks "name 2.ext",
    /// "name 3.ext", ... and never overwrites an existing file.
    @discardableResult
    func move(_ fileURL: URL, to group: MediaGroup, tags: [String] = [], now: Date = Date()) throws -> URL {
        guard let root = watchedFolders.first(where: { fileURL.path.hasPrefix($0.path + "/") }) else {
            throw OrganizerError.outsideWatchedFolder
        }
        let folder = destinationFolder(for: group, in: root)
        // Already in the destination folder (e.g. a document that came
        // from Documents itself): nothing to move.
        if Self.normalizedPath(folder) == Self.normalizedPath(fileURL.deletingLastPathComponent()) {
            forget(fileURL)
            return fileURL
        }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)

        let base = (fileURL.lastPathComponent as NSString).deletingPathExtension
        let ext = (fileURL.lastPathComponent as NSString).pathExtension
        var destination = folder.appendingPathComponent(fileURL.lastPathComponent)
        var counter = 2
        while fileManager.fileExists(atPath: destination.path) {
            let newName = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            destination = folder.appendingPathComponent(newName)
            counter += 1
        }

        try fileManager.moveItem(at: fileURL, to: destination)
        forget(fileURL)
        let record = MoveRecord(
            fileName: fileURL.lastPathComponent,
            group: group,
            tags: tags,
            destinationName: destination.lastPathComponent,
            date: now
        )
        lock.lock(); history.append(record); lock.unlock()
        saveHistory()
        onMove?(record)
        return destination
    }
}

enum OrganizerError: Error {
    case outsideWatchedFolder
}
