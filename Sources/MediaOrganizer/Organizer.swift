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
/// Safety rules: surface-level scan only (files directly inside watched
/// folders; subfolder contents are never touched); hidden and partial
/// files skipped; a file must stay unchanged for `settleSeconds`;
/// never overwrite. Move history persists to disk.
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

    /// Surface-level only: regular files directly inside the watched
    /// folders. Files inside subfolders are never touched — app/profile
    /// folders like FirefoxPortable stay intact. Hidden files and
    /// partial downloads are skipped. On Desktop only screenshots count.
    func candidateFiles() -> [URL] {
        var result: [URL] = []
        for root in watchedFolders {
            let isDesktop = Self.normalizedPath(root) == Self.normalizedPath(desktopFolder)
            guard let entries = try? fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []
            ) else { continue }
            for url in entries where !url.lastPathComponent.hasPrefix(".") {
                if Classifier.isPartialDownload(url.lastPathComponent) { continue }
                if isDesktop, !Classifier.isScreenshotName(url.lastPathComponent) { continue }
                let isFile = (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile ?? false
                guard isFile else { continue }
                // Already where the rules want it (e.g. a document inside
                // Documents itself): never a candidate, so it cannot loop
                // through organize/AI attempts forever.
                let dest = destinationFolder(
                    for: Classifier.group(forFileName: url.lastPathComponent), in: root)
                if Self.normalizedPath(dest) == Self.normalizedPath(url.deletingLastPathComponent()) {
                    continue
                }
                result.append(url)
            }
        }
        return result.sorted { $0.path < $1.path }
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
        guard let root = sourceWatchedRoot(for: fileURL) else {
            throw OrganizerError.outsideWatchedFolder
        }
        let (destination, moved) = try performMove(fileURL, to: group, root: root)
        guard moved else { return fileURL }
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

    /// Background AI correction: move an already-moved file to the AI's
    /// group and update its history record in place (no duplicate record).
    @discardableResult
    func correctMove(at destURL: URL, to group: MediaGroup, tags: [String]) throws -> MoveRecord {
        lock.lock()
        guard let index = findRecordIndex(for: destURL) else {
            lock.unlock()
            throw OrganizerError.recordNotFound
        }
        let original = history[index]
        lock.unlock()

        let root = sourceRoot(for: destURL)
        let (newDest, _) = try performMove(destURL, to: group, root: root)

        lock.lock()
        let updated = MoveRecord(
            fileName: original.fileName, group: group, tags: tags,
            destinationName: newDest.lastPathComponent, date: original.date)
        history[index] = updated
        lock.unlock()
        saveHistory()
        onMove?(updated)
        return updated
    }

    /// Attach AI tags to an existing move record. Returns the updated
    /// record, or nil when no record matches the destination file.
    @discardableResult
    func updateTags(at destURL: URL, tags: [String]) -> MoveRecord? {
        lock.lock()
        guard let index = findRecordIndex(for: destURL) else {
            lock.unlock()
            return nil
        }
        let old = history[index]
        let updated = MoveRecord(
            fileName: old.fileName, group: old.group, tags: tags,
            destinationName: old.destinationName, date: old.date)
        history[index] = updated
        lock.unlock()
        saveHistory()
        onMove?(updated)
        return updated
    }

    /// Caller must hold lock.
    private func findRecordIndex(for destURL: URL) -> Int? {
        let parentName = destURL.deletingLastPathComponent().lastPathComponent
        return history.lastIndex(where: {
            $0.destinationName == destURL.lastPathComponent
                && parentFolderName(for: $0.group) == parentName
        })
    }

    private func parentFolderName(for group: MediaGroup) -> String {
        switch group {
        case .images: return "Pictures"
        case .screenshots: return "Screenshot"
        case .videos: return "Videos"
        case .music: return "Music"
        case .documents: return "Documents"
        case .archives, .apps, .code, .other: return group.folderName
        }
    }

    private func sourceWatchedRoot(for fileURL: URL) -> URL? {
        watchedFolders.first(where: {
            Self.normalizedPath(fileURL).hasPrefix(Self.normalizedPath($0) + "/")
        })
    }

    /// Root to resolve source-relative destinations from: the watched
    /// folder containing the file, or (for already-moved files) two
    /// levels above it.
    private func sourceRoot(for url: URL) -> URL {
        if let watched = sourceWatchedRoot(for: url) { return watched }
        return url.deletingLastPathComponent().deletingLastPathComponent()
    }

    /// Returns (destination, moved). moved=false means already in place.
    private func performMove(_ fileURL: URL, to group: MediaGroup, root: URL) throws -> (URL, Bool) {
        let folder = destinationFolder(for: group, in: root)
        if Self.normalizedPath(folder) == Self.normalizedPath(fileURL.deletingLastPathComponent()) {
            forget(fileURL)
            return (fileURL, false)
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
        return (destination, true)
    }
}

enum OrganizerError: Error {
    case outsideWatchedFolder
    case recordNotFound
}
