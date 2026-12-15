import XCTest
@testable import MediaOrganizer

final class OrganizerTests: XCTestCase {
    private var root: URL!
    private var downloads: URL!
    private var home: URL!
    private var desktop: URL!
    private var organizer: Organizer!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OrganizerTests-\(UUID().uuidString)")
        downloads = root.appendingPathComponent("Downloads")
        home = root.appendingPathComponent("Home")
        desktop = home.appendingPathComponent("Desktop")
        try? FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        organizer = Organizer(watchedFolders: [downloads], settleSeconds: 3, homeDirectory: home)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func makeFile(_ name: String, in folder: URL? = nil, contents: String = "x",
                          modified: Date? = nil) throws -> URL {
        let dir = folder ?? downloads!
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        if let modified {
            try FileManager.default.setAttributes(
                [.modificationDate: modified], ofItemAtPath: url.path)
        }
        return url
    }

    func testClassifierGroups() {
        XCTAssertEqual(Classifier.group(forFileName: "photo.JPG"), .images)
        XCTAssertEqual(Classifier.group(forFileName: "Screenshot 2026-12-15 at 9.00.00 AM.png"), .screenshots)
        XCTAssertEqual(Classifier.group(forFileName: "Screen Shot 2026-12-15 at 9.00.00.png"), .screenshots)
        XCTAssertTrue(Classifier.isScreenshotName("my screenshot final.png"))
        XCTAssertFalse(Classifier.isScreenshotName("photo.png"))
        XCTAssertEqual(Classifier.group(forFileName: "clip.mkv"), .videos)
        XCTAssertEqual(Classifier.group(forFileName: "song.flac"), .music)
        XCTAssertEqual(Classifier.group(forFileName: "report.pdf"), .documents)
        XCTAssertEqual(Classifier.group(forFileName: "backup.tar.gz"), .archives)
        XCTAssertEqual(Classifier.group(forFileName: "setup.dmg"), .apps)
        XCTAssertEqual(Classifier.group(forFileName: "main.swift"), .code)
        XCTAssertEqual(Classifier.group(forFileName: "mystery.xyz"), .other)
        XCTAssertEqual(Classifier.group(forFileName: "noext"), .other)
    }

    func testPartialDownloadsDetected() {
        XCTAssertTrue(Classifier.isPartialDownload("movie.mp4.crdownload"))
        XCTAssertTrue(Classifier.isPartialDownload("file.part"))
        XCTAssertTrue(Classifier.isPartialDownload("file.download"))
        XCTAssertFalse(Classifier.isPartialDownload("photo.jpg"))
    }

    func testCandidatesSkipHiddenPartialAndSubfolders() throws {
        _ = try makeFile("a.jpg")
        _ = try makeFile(".hidden.jpg")
        _ = try makeFile("movie.mp4.crdownload")
        _ = try makeFile("inner.jpg", in: downloads.appendingPathComponent("MyFolder"))

        let names = organizer.candidateFiles().map(\.lastPathComponent)
        XCTAssertEqual(names, ["a.jpg"])
    }

    func testSettledRequiresAgeAndOldModification() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let file = try makeFile("old.jpg", modified: t0.addingTimeInterval(-100))

        XCTAssertFalse(organizer.isSettled(file, now: t0), "first sight is never settled")
        XCTAssertFalse(organizer.isSettled(file, now: t0.addingTimeInterval(2)))
        XCTAssertTrue(organizer.isSettled(file, now: t0.addingTimeInterval(4)))
    }

    func testRecentlyModifiedFileNeverSettles() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let file = try makeFile("fresh.jpg", modified: t0)

        _ = organizer.isSettled(file, now: t0)
        // Someone touches the file at t0+9 (size unchanged, mtime fresh):
        // at t0+10 the seen-age passes but the mtime age (1s) must block it.
        try FileManager.default.setAttributes(
            [.modificationDate: t0.addingTimeInterval(9)], ofItemAtPath: file.path)
        XCTAssertFalse(organizer.isSettled(file, now: t0.addingTimeInterval(10)))
    }

    func testChangedSizeResetsSettleTimer() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let file = try makeFile("growing.jpg", contents: "a", modified: t0.addingTimeInterval(-100))

        _ = organizer.isSettled(file, now: t0)
        try Data("longer contents".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: t0.addingTimeInterval(-100)], ofItemAtPath: file.path)
        XCTAssertFalse(organizer.isSettled(file, now: t0.addingTimeInterval(10)),
                       "size changed, timer must restart")
    }

    func testMoveCreatesGroupFolderAndRecordsHistory() throws {
        let file = try makeFile("photo.jpg")
        let dest = try organizer.move(file, to: .images)

        XCTAssertEqual(dest.path, home.appendingPathComponent("Pictures/photo.jpg").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(organizer.history.count, 1)
        XCTAssertEqual(organizer.history.first?.group, .images)
    }

    func testMoveNeverOverwritesExistingFile() throws {
        _ = try makeFile("photo.jpg", in: home.appendingPathComponent("Pictures"),
                         contents: "old")
        let file = try makeFile("photo.jpg", contents: "new")
        let dest = try organizer.move(file, to: .images)

        XCTAssertEqual(dest.lastPathComponent, "photo 2.jpg")
        let kept = try String(contentsOf: home.appendingPathComponent("Pictures/photo.jpg"),
                              encoding: .utf8)
        XCTAssertEqual(kept, "old", "existing file must stay untouched")
    }

    func testMoveOutsideWatchedFolderThrows() throws {
        let outside = try makeFile("elsewhere.jpg", in: root.appendingPathComponent("Elsewhere"))
        XCTAssertThrowsError(try organizer.move(outside, to: .images)) { error in
            XCTAssertEqual(error as? OrganizerError, .outsideWatchedFolder)
        }
    }

    func testAIGroupAliases() {
        XCTAssertEqual(MediaGroup(aiName: "Images"), .images)
        XCTAssertEqual(MediaGroup(aiName: "screenshot"), .screenshots)
        XCTAssertEqual(MediaGroup(aiName: "Screenshots"), .screenshots)
        XCTAssertEqual(MediaGroup(aiName: "Photos"), .images)
        XCTAssertEqual(MediaGroup(aiName: "installer"), .apps)
        XCTAssertNil(MediaGroup(aiName: "banana"))
        XCTAssertNil(MediaGroup(aiName: ""))
    }

    func testDestinationsGoToProfileFolders() throws {
        let video = try makeFile("clip.mp4")
        XCTAssertEqual(try organizer.move(video, to: .videos).path,
                       home.appendingPathComponent("Videos/clip.mp4").path)

        let song = try makeFile("track.mp3")
        XCTAssertEqual(try organizer.move(song, to: .music).path,
                       home.appendingPathComponent("Music/track.mp3").path)

        let doc = try makeFile("report.pdf")
        XCTAssertEqual(try organizer.move(doc, to: .documents).path,
                       home.appendingPathComponent("Documents/report.pdf").path)

        let archive = try makeFile("backup.zip")
        XCTAssertEqual(try organizer.move(archive, to: .archives).path,
                       downloads.appendingPathComponent("Archives/backup.zip").path)
    }

    func testDesktopCandidatesAreScreenshotsOnly() throws {
        _ = try makeFile("Screenshot 2026-12-15 at 9.00.00 AM.png", in: desktop)
        _ = try makeFile("notes.txt", in: desktop)
        _ = try makeFile("photo.png", in: desktop)

        let desktopOrganizer = Organizer(watchedFolders: [desktop], settleSeconds: 3,
                                         homeDirectory: home)
        let names = desktopOrganizer.candidateFiles().map(\.lastPathComponent)
        XCTAssertEqual(names, ["Screenshot 2026-12-15 at 9.00.00 AM.png"])
    }

    func testDesktopScreenshotMovesToPicturesScreenshot() throws {
        let file = try makeFile("Screenshot 2026-12-15 at 9.00.00 AM.png", in: desktop)
        let desktopOrganizer = Organizer(watchedFolders: [desktop], settleSeconds: 3,
                                         homeDirectory: home)
        let dest = try desktopOrganizer.move(
            file, to: Classifier.group(forFileName: file.lastPathComponent))

        XCTAssertEqual(dest.path, home.appendingPathComponent(
            "Pictures/Screenshot/Screenshot 2026-12-15 at 9.00.00 AM.png").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
    }

    func testDocumentAlreadyInDocumentsStaysPut() throws {
        let documents = home.appendingPathComponent("Documents")
        let file = try makeFile("keep.pdf", in: documents)
        let documentsOrganizer = Organizer(watchedFolders: [documents], settleSeconds: 3,
                                           homeDirectory: home)

        let result = try documentsOrganizer.move(file, to: .documents)
        XCTAssertEqual(result.path, file.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertTrue(documentsOrganizer.history.isEmpty,
                      "no-op move must not be recorded")
    }

    func testCreateStandardFolders() {
        organizer.createStandardFolders()
        for name in ["Pictures", "Pictures/Screenshot", "Music", "Videos"] {
            var isDir: ObjCBool = false
            let path = home.appendingPathComponent(name).path
            XCTAssertTrue(FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue,
                          "\(name) must be created")
        }
    }
}
