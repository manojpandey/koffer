import XCTest
@testable import KofferCore

/// v0.5 "instant changes": the record of the disk, the walk, the comparison and the quick-path decision.
/// Pure functions and temporary folders only; no rclone.
final class LocalIndexTests: XCTestCase {
    private var base: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = try makeTempDirectory("koffer-index")
    }

    override func tearDownWithError() throws {
        if let b = base { try? fm.removeItem(at: b) }
    }

    private func e(_ path: String, _ size: Int64, _ mtime: Double) -> LocalIndex.Entry {
        return LocalIndex.Entry(path: path, size: size, mtime: mtime)
    }

    private func paths(_ items: [ChangeItem], _ kind: ChangeKind) -> [String] {
        return items.filter { $0.kind == kind }.map { $0.path }
    }

    // MARK: - Comparing

    func testNewChangedAndRemoved() {
        let index: [LocalIndex.Entry] = [e("A/same.jpg", 10, 100), e("A/bigger.jpg", 10, 100), e("A/touched.jpg", 10, 100),
                                         e("B/gone.txt", 5, 50)]
        let current: [LocalIndex.Entry] = [e("A/same.jpg", 10, 100), e("A/bigger.jpg", 12, 100), e("A/touched.jpg", 10, 101.5),
                                           e("C/new.txt", 3, 300)]
        let items: [ChangeItem] = LocalSnapshot.diff(index: index, current: current)
        XCTAssertEqual(paths(items, .new), ["C/new.txt"])
        XCTAssertEqual(paths(items, .replaced), ["A/bigger.jpg", "A/touched.jpg"])
        XCTAssertEqual(paths(items, .removed), ["B/gone.txt"])
        XCTAssertTrue(paths(items, .moved).isEmpty, "a 3-byte file and a 5-byte file are not one file")
        XCTAssertEqual(items.first(where: { $0.path == "A/bigger.jpg" })?.size, 12, "the size on the disk now")
        XCTAssertEqual(LocalSnapshot.uploadBytes(items), 3 + 12 + 10)
        XCTAssertEqual(items.map { $0.kind }, [.new, .replaced, .replaced, .removed], "new, changed, moved, removed")
    }

    func testNothingChanged() {
        let index: [LocalIndex.Entry] = [e("a", 1, 1), e("b/c", 2, 2)]
        XCTAssertTrue(LocalSnapshot.diff(index: index, current: index).isEmpty)
        XCTAssertTrue(LocalSnapshot.diff(index: [], current: []).isEmpty)
        // Dates that differ only by rounding (well under a microsecond) are the same date.
        XCTAssertTrue(LocalSnapshot.diff(index: [e("a", 1, 1_800_000_000.123456)],
                                         current: [e("a", 1, 1_800_000_000.1234562)]).isEmpty)
    }

    func testMoveNeedsSameSizeAndDate() {
        let index: [LocalIndex.Entry] = [e("Old/photo.jpg", 10, 100), e("Old/other.jpg", 10, 100)]
        let current: [LocalIndex.Entry] = [e("New/photo.jpg", 10, 100), e("New/other.jpg", 10, 200)]
        let items: [ChangeItem] = LocalSnapshot.diff(index: index, current: current)
        let moved: [ChangeItem] = items.filter { $0.kind == .moved }
        XCTAssertEqual(moved.count, 1)
        XCTAssertEqual(moved.first?.path, "Old/photo.jpg")
        XCTAssertEqual(moved.first?.newPath, "New/photo.jpg")
        XCTAssertEqual(moved.first?.size, 10)
        XCTAssertEqual(paths(items, .new), ["New/other.jpg"], "same size, another date: not a move")
        XCTAssertEqual(paths(items, .removed), ["Old/other.jpg"])
    }

    func testMovesAreOneToOneAndPreferTheSameName() {
        let index: [LocalIndex.Entry] = [e("A/img.jpg", 10, 100), e("B/other.jpg", 10, 100)]
        let current: [LocalIndex.Entry] = [e("C/other.jpg", 10, 100), e("C/img.jpg", 10, 100), e("D/third.jpg", 10, 100)]
        let items: [ChangeItem] = LocalSnapshot.diff(index: index, current: current)
        let moved: [ChangeItem] = items.filter { $0.kind == .moved }
        XCTAssertEqual(moved.map { $0.path + " -> " + ($0.newPath ?? "") }, ["A/img.jpg -> C/img.jpg", "B/other.jpg -> C/other.jpg"])
        XCTAssertEqual(paths(items, .new), ["D/third.jpg"], "each old file pairs with one new file at most")
        XCTAssertTrue(paths(items, .removed).isEmpty)

        // Without a same-name candidate, the first by path.
        let renamed: [ChangeItem] = LocalSnapshot.diff(index: [e("A/b.jpg", 10, 100), e("A/a.jpg", 10, 100)],
                                                       current: [e("Z/c.jpg", 10, 100)])
        XCTAssertEqual(renamed.filter { $0.kind == .moved }.map { $0.path }, ["A/a.jpg"])
        XCTAssertEqual(paths(renamed, .removed), ["A/b.jpg"])
        // Same name preferred even when it is not the first by path.
        let leaf: [ChangeItem] = LocalSnapshot.diff(index: [e("A/a.jpg", 10, 100), e("A/b.jpg", 10, 100)],
                                                    current: [e("Z/b.jpg", 10, 100)])
        XCTAssertEqual(leaf.filter { $0.kind == .moved }.map { $0.path }, ["A/b.jpg"])
    }

    func testUnsureEntriesCountAsChangedOrRemoved() {
        let index: [LocalIndex.Entry] = [LocalIndex.unsure("a.txt"), LocalIndex.unsure("b.txt"), e("c.txt", 4, 10)]
        let items: [ChangeItem] = LocalSnapshot.diff(index: index, current: [e("a.txt", 4, 10), e("d.txt", 4, 10)])
        XCTAssertEqual(paths(items, .replaced), ["a.txt"])
        XCTAssertEqual(paths(items, .removed), ["b.txt"])
        XCTAssertNil(items.first(where: { $0.kind == .removed })?.size, "an unsure size is unknown")
        // d.txt (4 bytes, date 10) pairs with c.txt, never with an unsure entry.
        XCTAssertEqual(items.filter { $0.kind == .moved }.map { $0.path }, ["c.txt"])
    }

    // MARK: - Deciding

    func testQuickPathDecision() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let week: TimeInterval = EngineEnvironment.defaultFullCheckInterval
        let recent: Date = now.addingTimeInterval(-3600)
        func changes(_ items: [ChangeItem]) -> Result<QuickChanges, EngineError> {
            return .success(QuickChanges(jobID: "a", since: recent, checkedAt: now, items: items, lastFullSync: recent,
                                         uploadBytes: LocalSnapshot.uploadBytes(items)))
        }
        func decide(record: Bool = true, last: Date? = recent, interval: TimeInterval = week, pending: Bool = false,
                    scan: Result<QuickChanges, EngineError>?) -> QuickPathDecision {
            return SyncEngine.quickPathDecision(hasRecord: record, lastFullSync: last, now: now, interval: interval,
                                                reportPending: pending, scan: scan)
        }
        let newFile = ChangeItem(kind: .new, path: "a.txt", size: 3)
        let changed = ChangeItem(kind: .replaced, path: "b.txt", size: 4)

        XCTAssertEqual(decide(scan: changes([newFile, changed])), .quick)
        XCTAssertEqual(decide(scan: changes([])), .nothingNew)
        guard case .full = decide(record: false, scan: changes([newFile])) else { return XCTFail("no record") }
        guard case .full(let old) = decide(last: now.addingTimeInterval(-week - 1), scan: changes([])) else { return XCTFail("old") }
        XCTAssertTrue(old.contains("7 days"), old)
        guard case .full = decide(last: now.addingTimeInterval(60), scan: changes([newFile])) else { return XCTFail("clock went back") }
        guard case .full = decide(interval: 0, scan: changes([])) else { return XCTFail("interval 0 = always full") }
        guard case .full = decide(pending: true, scan: changes([newFile])) else { return XCTFail("decision pending") }
        guard case .full = decide(scan: nil) else { return XCTFail("no scan") }
        guard case .full = decide(scan: .failure(EngineError("2 items in the folder couldn't be read"))) else { return XCTFail("failed scan") }
        guard case .full(let why) = decide(scan: changes([newFile, ChangeItem(kind: .removed, path: "c.txt", size: 1)])) else {
            return XCTFail("removal")
        }
        XCTAssertTrue(why.contains("removed"), why)
        guard case .full = decide(scan: changes([ChangeItem(kind: .moved, path: "x", newPath: "y", size: 1)])) else {
            return XCTFail("move")
        }
        guard case .full = decide(scan: changes([ChangeItem(kind: .new, path: "two\nlines.txt", size: 1)])) else {
            return XCTFail("a name with a line break can't be listed")
        }
    }

    // MARK: - Updating the records after a quick backup

    func testRecordAfterAQuickBackup() {
        let start = Date(timeIntervalSince1970: 1_000)
        let index = LocalIndex(source: "/Volumes/MyDisk/Archive", destination: "onedrive:Archive", date: start,
                               lastFullSync: start, files: [e("a.txt", 1, 10), e("b.txt", 2, 20), e("keep.txt", 3, 30)])
        let uploaded: [LocalIndex.Entry] = [e("b.txt", 5, 50), e("new.txt", 6, 60), e("busy.txt", 7, 70)]
        let later = Date(timeIntervalSince1970: 2_000)
        let next: LocalIndex = LocalSnapshot.afterQuickBackup(index, uploaded: uploaded, date: later) { (path: String) -> LocalIndex.Entry? in
            if path == "busy.txt" { return LocalIndex.Entry(path: path, size: 8, mtime: 80) }   // changed during the run
            return uploaded.first(where: { $0.path == path })
        }
        XCTAssertEqual(next.files, [e("a.txt", 1, 10), e("b.txt", 5, 50), LocalIndex.unsure("busy.txt"),
                                    e("keep.txt", 3, 30), e("new.txt", 6, 60)])
        XCTAssertEqual(next.date, later)
        XCTAssertEqual(next.lastFullSync, start, "a quick backup is not a full check")

        let unfinished: LocalIndex = LocalSnapshot.afterUnfinishedQuickBackup(index, attempted: uploaded)
        XCTAssertEqual(unfinished.files, [e("a.txt", 1, 10), LocalIndex.unsure("b.txt"), LocalIndex.unsure("busy.txt"),
                                          e("keep.txt", 3, 30), LocalIndex.unsure("new.txt")])
        XCTAssertEqual(unfinished.date, start)
    }

    func testCloudRecordAfterAQuickBackup() {
        let decomposed: String = "Caf\u{65}\u{301}/menu.txt"
        let precomposed: String = "Caf\u{E9}/menu.txt"
        let manifest = CloudManifest(destination: "onedrive:Archive", date: Date(timeIntervalSince1970: 1_000),
                                     files: [CloudManifest.Entry(path: "a.txt", size: 1),
                                             CloudManifest.Entry(path: precomposed, size: 2)])
        let next: CloudManifest = LocalSnapshot.manifestAfterQuickBackup(
            manifest, uploaded: [e("a.txt", 9, 1), e("b.txt", 3, 1), e(decomposed, 4, 1)], date: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(next.files.map { $0.path }, ["a.txt", precomposed, "b.txt"], "the same name in either Unicode form is one file")
        XCTAssertEqual(next.files.map { $0.size }, [9, 4, 3])
        XCTAssertEqual(next.date, Date(timeIntervalSince1970: 2_000))

        // And the cloud check treats both forms as the same file (Swift strings compare canonically).
        let detection = CloudDeletions.detect(manifest: CloudManifest(destination: "x:y", date: Date(), files: [CloudManifest.Entry(path: decomposed, size: 4)]),
                                              cloud: [CloudManifest.Entry(path: precomposed, size: 4)]) { (_: String) -> LocalFileInfo? in
            return LocalFileInfo(size: 4, modified: Date(timeIntervalSince1970: 0))
        }
        XCTAssertTrue(detection.candidates.isEmpty)
        XCTAssertEqual(detection.extrasCount, 0)
    }

    // MARK: - Storing

    func testStoreKeepsTheRecordForTheSameFolderAndDestinationOnly() throws {
        let store = LocalIndexStore(directory: base.appendingPathComponent("manifests", isDirectory: true))
        let index = LocalIndex(source: "/Volumes/MyDisk/Archive", destination: "onedrive:Backups/Archive",
                               date: Date(timeIntervalSince1970: 1_800_000_000.25), lastFullSync: Date(timeIntervalSince1970: 1_800_000_100.5),
                               files: [e("A/photo.jpg", 123, 1_799_999_999.123456), LocalIndex.unsure("B/x.txt")])
        XCTAssertNil(store.load(jobID: "archive", source: index.source, destination: index.destination))
        try store.save(index, jobID: "archive")
        XCTAssertEqual(store.url(jobID: "archive").lastPathComponent, "archive.local.json")
        XCTAssertEqual(store.load(jobID: "archive", source: "/Volumes/MyDisk/Archive/", destination: "onedrive:Backups/Archive/"), index)
        XCTAssertNil(store.load(jobID: "archive", source: "/Volumes/MyDisk/Other", destination: index.destination))
        XCTAssertNil(store.load(jobID: "archive", source: index.source, destination: "onedrive:Backups/Other"))
        XCTAssertNil(store.load(jobID: "photos", source: index.source, destination: index.destination))
        // Next to the cloud record, never the same file.
        XCTAssertNotEqual(store.url(jobID: "archive"), ManifestStore(directory: store.directory).url(jobID: "archive"))
        store.remove(jobID: "archive")
        XCTAssertNil(store.load(jobID: "archive", source: index.source, destination: index.destination))
    }

    // MARK: - Walking the disk

    private func write(_ root: URL, _ relative: String, _ text: String = "x") throws {
        let url = root.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
        try Data(text.utf8).write(to: url)
    }

    func testWalkSeesWhatTheSyncSends() throws {
        let root = base.appendingPathComponent("Archive", isDirectory: true)
        try write(root, "a.txt", "hello")
        try write(root, "Sub/b.txt")
        try write(root, ".hidden")
        try write(root, "._x/inner.txt")           // "._*" matches file names only
        try write(root, "Pkg.app/Contents/z")     // package contents are files like any other
        try write(root, ".DS_Store")
        try write(root, "Sub/._b.txt")
        try write(root, ".Spotlight-V100/store.db")
        try write(root, "Deep/.Trashes/501/old.txt")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.txt").path, withDestinationPath: "a.txt")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("LinkDir").path,
                                  withDestinationPath: root.appendingPathComponent("Sub").path)
        let date = Date(timeIntervalSince1970: 1_700_000_000.5)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: root.appendingPathComponent("a.txt").path)

        guard case .success(let result) = LocalSnapshot.walk(source: root.path) else { return XCTFail("walk failed") }
        XCTAssertEqual(result.entries.map { $0.path },
                       ["._x/inner.txt", ".hidden", "Pkg.app/Contents/z", "Sub/b.txt", "a.txt"])
        XCTAssertEqual(result.unreadable, 0)
        let a = try XCTUnwrap(result.entries.first(where: { $0.path == "a.txt" }))
        XCTAssertEqual(a.size, 5)
        XCTAssertEqual(a.mtime, date.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(LocalSnapshot.stat(source: root.path, relativePath: "a.txt")?.size, 5)
        XCTAssertNil(LocalSnapshot.stat(source: root.path, relativePath: "link.txt"), "links are skipped")
        XCTAssertNil(LocalSnapshot.stat(source: root.path, relativePath: "missing.txt"))

        // A folder given through a link is followed, as rclone does.
        let viaLink = base.appendingPathComponent("ArchiveLink")
        try fm.createSymbolicLink(atPath: viaLink.path, withDestinationPath: root.path)
        guard case .success(let linked) = LocalSnapshot.walk(source: viaLink.path) else { return XCTFail("walk via link failed") }
        XCTAssertEqual(linked.entries.map { $0.path }, result.entries.map { $0.path })

        guard case .failure = LocalSnapshot.walk(source: base.appendingPathComponent("Nope").path) else {
            return XCTFail("a missing folder fails")
        }
    }

    func testWalkMarksFilesModifiedAfterTheStartAsUnsure() throws {
        let root = base.appendingPathComponent("Archive", isDirectory: true)
        try write(root, "before.txt")
        try write(root, "during.txt")
        let start = Date()
        try fm.setAttributes([.modificationDate: start.addingTimeInterval(-60)], ofItemAtPath: root.appendingPathComponent("before.txt").path)
        try fm.setAttributes([.modificationDate: start.addingTimeInterval(5)], ofItemAtPath: root.appendingPathComponent("during.txt").path)
        guard case .success(let result) = LocalSnapshot.walk(source: root.path, notModifiedAfter: start) else {
            return XCTFail("walk failed")
        }
        XCTAssertEqual(result.skippedRecent, 1)
        XCTAssertEqual(result.entries.first(where: { $0.path == "before.txt" })?.size, 1)
        XCTAssertEqual(result.entries.first(where: { $0.path == "during.txt" }), LocalIndex.unsure("during.txt"),
                       "its real size and date are not recorded, so it shows as changed next time")
        guard case .success(let now) = LocalSnapshot.walk(source: root.path) else { return XCTFail("walk failed") }
        XCTAssertEqual(LocalSnapshot.diff(index: result.entries, current: now.entries).map { $0.path }, ["during.txt"])
    }

    func testWalkIsQuickForTensOfThousandsOfFiles() throws {
        let root = base.appendingPathComponent("Big", isDirectory: true)
        for folder in 0..<100 {
            let dir = root.appendingPathComponent("Folder \(folder)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
            for file in 0..<250 {
                _ = fm.createFile(atPath: dir.appendingPathComponent("file_\(file).jpg").path, contents: Data([1, 2, 3]), attributes: nil)
            }
        }
        let started = Date()
        guard case .success(let result) = LocalSnapshot.walk(source: root.path) else { return XCTFail("walk failed") }
        let items: [ChangeItem] = LocalSnapshot.diff(index: result.entries, current: result.entries)
        let seconds: TimeInterval = Date().timeIntervalSince(started)
        XCTAssertEqual(result.entries.count, 25_000)
        XCTAssertTrue(items.isEmpty)
        XCTAssertLessThan(seconds, 3.0, "walk and compare of 25,000 files took \(seconds) s")
    }
}
