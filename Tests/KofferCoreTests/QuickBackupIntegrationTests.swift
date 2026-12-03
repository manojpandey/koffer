import XCTest
@testable import KofferCore

/// v0.5 "instant changes", end to end with the real rclone against local folders ("remotes"): the record of the
/// disk, quick "What will change?", quick "Back up now" (`rclone copy`), and when the full backup still runs.
/// Skipped when rclone is not installed.
final class QuickBackupIntegrationTests: XCTestCase {
    private var base: URL!
    private var src: URL!
    private var dst: URL!
    private var removed: URL!
    private var manifests: URL!
    private var notifier: FakeNotifier!
    private var power: FakePower!
    private var historyStore: FakeHistory!
    private var clock: TestClock!

    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = try makeTempDirectory("koffer-quick")
        src = base.appendingPathComponent("src", isDirectory: true)
        dst = base.appendingPathComponent("dst", isDirectory: true)
        removed = base.appendingPathComponent("removed", isDirectory: true)
        manifests = base.appendingPathComponent("manifests", isDirectory: true)
        try fm.createDirectory(at: src, withIntermediateDirectories: true, attributes: nil)
        try fm.createDirectory(at: base.appendingPathComponent("home"), withIntermediateDirectories: true, attributes: nil)
        notifier = FakeNotifier()
        power = FakePower()
        historyStore = FakeHistory()
        clock = TestClock()
    }

    override func tearDownWithError() throws {
        if let b = base { try? fm.removeItem(at: b) }
    }

    // MARK: - Helpers

    private static func findRclone() async -> String? {
        if let path = RcloneLocator().locate() { return path }
        let result = await RcloneRunner.capture(executablePath: "/usr/bin/which", arguments: ["rclone"], timeout: 10)
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.status == 0 && !path.isEmpty && FileManager.default.isExecutableFile(atPath: path) { return path }
        return nil
    }

    private func job(requiredVolume: String? = nil, autoSync: Bool = false, approved: Bool = false) -> SyncJob {
        return SyncJob(id: "archive", name: "Archive", source: src.path, destination: dst.path,
                       removedRoot: removed.path, requiredVolume: requiredVolume, autoSyncOnMount: autoSync,
                       enabled: true, previewApproved: approved)
    }

    private var logs: URL { return base.appendingPathComponent("logs", isDirectory: true) }
    private var scratch: URL { return base.appendingPathComponent("scratch", isDirectory: true) }

    @MainActor
    private func makeEngine(job: SyncJob, rclone: String) throws -> SyncEngine {
        let configURL = base.appendingPathComponent("config/config.json")
        try ConfigStore(fileURL: configURL).save(KofferConfig(jobs: [job]))
        let testClock: TestClock = clock
        let env = EngineEnvironment(configURL: configURL, logDirectory: logs,
                                    rcloneCandidates: [rclone], mountDelay: 0.1, interruptGrace: 5,
                                    homeDirectory: base.appendingPathComponent("home").path,
                                    volumesDirectory: nil,
                                    now: { () -> Date in testClock.now },
                                    manifestDirectory: manifests,
                                    scratchDirectory: scratch)
        let services = EngineServices(notifier: notifier, power: power, history: historyStore)
        return SyncEngine(services: services, environment: env)
    }

    @MainActor
    private func makeRealEngine(job: SyncJob) async throws -> SyncEngine {
        guard let rclone = await QuickBackupIntegrationTests.findRclone() else {
            throw XCTSkip("rclone is not installed; skipping integration tests")
        }
        return try makeEngine(job: job, rclone: rclone)
    }

    private func write(_ relative: String, _ text: String) throws {
        let url = src.appendingPathComponent(relative)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: nil)
        try Data(text.utf8).write(to: url)
    }

    private func read(_ root: URL, _ relative: String) throws -> String {
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    /// 5 photos + 1 note = 6 files, each with unique content. Moves the test clock past their dates: the cloud
    /// record's date comes from the clock, the files' dates from the real one.
    private func makeSourceFiles() throws {
        for i in 1...5 {
            try write("A/photos/img_\(i).jpg", String(repeating: "photo \(i) ", count: 200 + i))
        }
        try write("B/note.txt", "a small note")
        clock.now = Date().addingTimeInterval(1)
    }

    private func files(under root: URL) -> [String] {
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [], errorHandler: nil) else { return [] }
        var out: [String] = []
        let prefix = root.resolvingSymlinksInPath().path + "/"
        for case let url as URL in e {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            if values?.isRegularFile == true {
                let full = url.resolvingSymlinksInPath().path
                out.append(full.hasPrefix(prefix) ? String(full.dropFirst(prefix.count)) : full)
            }
        }
        return out.sorted()
    }

    @MainActor
    private func waitUntil(_ seconds: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @MainActor
    private func runSync(_ engine: SyncEngine) async {
        engine.syncNow(jobID: "archive")
        await engine.currentTask?.value
    }

    @MainActor
    private func runPreview(_ engine: SyncEngine) async {
        engine.previewChanges(jobID: "archive")
        await engine.currentTask?.value
    }

    /// The rclone verbs the engine started since `start`, without the background size check of the removed folder.
    @MainActor
    private func verbs(_ engine: SyncEngine, since start: Int) -> [String] {
        return Array(engine.rcloneVerbs.dropFirst(start)).filter { $0 != "size" }
    }

    private func logText(_ path: String?) throws -> String {
        return try String(contentsOfFile: try XCTUnwrap(path), encoding: .utf8)
    }

    // MARK: - Quick preview, quick backup, nothing new, back to the full backup

    @MainActor
    func testQuickPreviewThenQuickBackup() async throws {
        try makeSourceFiles()
        let engine = try await makeRealEngine(job: job())
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        // The record of the disk, next to the record of the cloud.
        XCTAssertTrue(fm.fileExists(atPath: manifests.appendingPathComponent("archive.local.json").path))
        let index: LocalIndex = try XCTUnwrap(engine.localIndex(for: job()))
        XCTAssertEqual(index.files.map { $0.path }, files(under: src))
        XCTAssertTrue(index.files.allSatisfy { $0.size > 0 })
        XCTAssertEqual(index.lastFullSync.timeIntervalSince1970, clock.now.timeIntervalSince1970, accuracy: 0.001)
        let dryRuns: Int = engine.dryRunCount
        XCTAssertEqual(dryRuns, 1)

        // Two new files and one changed.
        let oldPhoto: String = try read(src, "A/photos/img_1.jpg")
        try write("B/new one.txt", "first new file")
        try write("C/D/#2 new.txt", "second new file")    // "#..." would be a comment in a plain --files-from list
        try write("A/photos/img_1.jpg", "edited photo")
        clock.now = clock.now.addingTimeInterval(60)

        await runPreview(engine)
        XCTAssertEqual(engine.status, .idle)
        XCTAssertEqual(engine.dryRunCount, dryRuns, "no rclone dry run")
        let preview: PreviewResult = try XCTUnwrap(engine.preview)
        XCTAssertTrue(preview.isQuick)
        XCTAssertEqual(preview.since, index.date)
        XCTAssertEqual(preview.lastFullSync, index.lastFullSync)
        XCTAssertEqual(preview.items(.new).map { $0.path }, ["B/new one.txt", "C/D/#2 new.txt"])
        XCTAssertEqual(preview.items(.replaced).map { $0.path }, ["A/photos/img_1.jpg"])
        XCTAssertEqual(preview.items.count, 3, "exactly those")
        XCTAssertEqual(preview.uploadBytes, Int64("first new file".utf8.count + "second new file".utf8.count + "edited photo".utf8.count))
        XCTAssertEqual(engine.job(id: "archive")?.previewApproved, true)
        XCTAssertTrue(historyStore.records.count == 1, "a preview is not a run")

        let quick: Result<QuickChanges, EngineError> = await engine.quickChanges(jobID: "archive")
        guard case .success(let changes) = quick else { return XCTFail("quickChanges failed: \(quick)") }
        XCTAssertEqual(changes.items, preview.items)
        XCTAssertEqual(changes.uploadBytes, preview.uploadBytes)

        // "Back up now": one rclone copy of exactly those files.
        let before: Int = engine.rcloneVerbs.count
        clock.now = clock.now.addingTimeInterval(60)
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        XCTAssertEqual(engine.lastRunKind["archive"], .quick)
        let ran: [String] = verbs(engine, since: before)
        XCTAssertEqual(ran.filter { $0 == "copy" }.count, 1, "\(ran)")
        XCTAssertTrue(ran.allSatisfy { $0 == "copy" || $0 == "about" }, "only the copy (and the free-space check): \(ran)")
        XCTAssertEqual(engine.dryRunCount, dryRuns)
        let record: RunRecord = try XCTUnwrap(engine.history.first)
        XCTAssertEqual(record.outcome, .completed)
        XCTAssertEqual(record.uploaded, 3)
        XCTAssertEqual(record.moved, 0)
        XCTAssertEqual(record.removed, 0)
        XCTAssertEqual(record.errors, 0)
        XCTAssertEqual(notifier.finished.count, 2)
        XCTAssertEqual(power.begins, 2)
        XCTAssertEqual(power.ends, 2)
        XCTAssertEqual(engine.progress.filesTotal, 3)

        XCTAssertEqual(files(under: dst), files(under: src), "the three files arrived, nothing else changed")
        XCTAssertEqual(try read(dst, "A/photos/img_1.jpg"), "edited photo")
        XCTAssertEqual(try read(dst, "C/D/#2 new.txt"), "second new file")
        // The old version of the changed file is kept in the removed-items folder, under this run's date.
        let kept: [String] = files(under: removed)
        XCTAssertEqual(kept.count, 1, "\(kept)")
        let keptPath: String = try XCTUnwrap(kept.first)
        XCTAssertNotNil(keptPath.range(of: #"^\d{4}-\d{2}-\d{2}_\d{4}/A/photos/img_1\.jpg$"#, options: .regularExpression), keptPath)
        XCTAssertEqual(try read(removed, keptPath), oldPhoto)
        let log: String = try logText(record.logPath)
        XCTAssertTrue(log.contains("Quick backup: 3 files"), log)
        XCTAssertTrue(log.contains("Copied ("), "rclone's own lines are in the log")
        XCTAssertTrue(fm.fileExists(atPath: scratch.path))
        XCTAssertTrue(((try? fm.contentsOfDirectory(atPath: scratch.path)) ?? []).isEmpty, "the list of files is cleaned up")

        // Both records know the new files; the full check date stays.
        let after: LocalIndex = try XCTUnwrap(engine.localIndex(for: job()))
        XCTAssertEqual(after.lastFullSync, index.lastFullSync, "a quick backup is not a full check")
        XCTAssertEqual(after.files.map { $0.path }, files(under: src))
        XCTAssertTrue(after.files.allSatisfy { $0.size > 0 })
        let manifest: CloudManifest = try XCTUnwrap(ManifestStore(directory: manifests).load(jobID: "archive", destination: dst.path))
        XCTAssertEqual(manifest.files.map { $0.path }.sorted(), files(under: dst))
        XCTAssertEqual(manifest.files.first(where: { $0.path == "A/photos/img_1.jpg" })?.size, Int64("edited photo".utf8.count))
        let again: Result<QuickChanges, EngineError> = await engine.quickChanges(jobID: "archive")
        guard case .success(let noChanges) = again else { return XCTFail("quickChanges failed") }
        XCTAssertTrue(noChanges.isEmpty)

        // Nothing new: no rclone at all.
        let beforeNothing: Int = engine.rcloneVerbs.count
        clock.now = clock.now.addingTimeInterval(60)
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        XCTAssertEqual(engine.lastRunKind["archive"], .nothingNew)
        XCTAssertEqual(verbs(engine, since: beforeNothing), [])
        XCTAssertEqual(engine.history.first?.message, SyncEngine.nothingNewMessage)
        XCTAssertEqual(engine.history.first?.uploaded, 0)
        XCTAssertEqual(engine.history.first?.outcome, .completed)
        XCTAssertEqual(notifier.finished.count, 2, "nothing happened, nothing to tell")
        XCTAssertTrue(try logText(engine.history.first?.logPath).contains(SyncEngine.nothingNewMessage))

        // A file deleted on this disk: the full backup.
        try fm.removeItem(at: src.appendingPathComponent("B/note.txt"))
        let beforeFull: Int = engine.rcloneVerbs.count
        clock.now = clock.now.addingTimeInterval(60)
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertTrue(verbs(engine, since: beforeFull).contains("sync"))
        XCTAssertEqual(engine.dryRunCount, dryRuns + 1)
        XCTAssertEqual(engine.history.first?.removed, 1)
        XCTAssertTrue(try logText(engine.history.first?.logPath).contains("Full check: 0 moved and 1 removed on this disk"))
        XCTAssertEqual(files(under: dst), files(under: src))
        let refreshed: LocalIndex = try XCTUnwrap(engine.localIndex(for: job()))
        XCTAssertEqual(refreshed.lastFullSync.timeIntervalSince1970, clock.now.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertFalse(refreshed.files.contains(where: { $0.path == "B/note.txt" }))

        // Forgetting the backup forgets the record of the disk too.
        XCTAssertEqual(engine.removeJob(id: "archive"), .ok)
        XCTAssertFalse(fm.fileExists(atPath: manifests.appendingPathComponent("archive.local.json").path))
        XCTAssertNil(engine.lastRunKind["archive"])
    }

    @MainActor
    func testAMovedFileTakesTheFullPath() async throws {
        try makeSourceFiles()
        let engine = try await makeRealEngine(job: job())
        await runSync(engine)
        clock.now = clock.now.addingTimeInterval(60)
        // Moved to another folder under the same name (what rclone's modtime,leaf matching pairs up).
        try fm.createDirectory(at: src.appendingPathComponent("C"), withIntermediateDirectories: true, attributes: nil)
        try fm.moveItem(at: src.appendingPathComponent("B/note.txt"), to: src.appendingPathComponent("C/note.txt"))
        await runPreview(engine)
        XCTAssertEqual(engine.preview?.isQuick, true)
        XCTAssertEqual(engine.preview?.items(.moved).map { $0.path + " -> " + ($0.newPath ?? "") },
                       ["B/note.txt -> C/note.txt"])
        XCTAssertEqual(engine.preview?.items.count, 1)
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertEqual(engine.history.first?.moved, 1)
        XCTAssertEqual(engine.history.first?.uploaded, 0)
        XCTAssertEqual(files(under: dst), files(under: src))
    }

    // MARK: - The full check at least weekly

    @MainActor
    func testAFullCheckAtLeastWeekly() async throws {
        try makeSourceFiles()
        let engine = try await makeRealEngine(job: job())
        await runSync(engine)
        XCTAssertEqual(engine.dryRunCount, 1)

        // Eight days later, nothing changed: still a full backup.
        clock.now = clock.now.addingTimeInterval(8 * 24 * 3600)
        var before: Int = engine.rcloneVerbs.count
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertTrue(verbs(engine, since: before).contains("sync"))
        XCTAssertTrue(try logText(engine.history.first?.logPath).contains("Full check: the last full check was more than 7 days ago"))
        XCTAssertEqual(engine.dryRunCount, 2)

        // Another eight days, a new file: "What will change?" is the full check too, and "Back up now" uses it.
        clock.now = clock.now.addingTimeInterval(8 * 24 * 3600)
        try write("B/new.txt", "new")
        await runPreview(engine)
        XCTAssertEqual(engine.preview?.isQuick, false, "a full check is due, so the preview is the full one")
        XCTAssertEqual(engine.preview?.count(.new), 1)
        XCTAssertEqual(engine.dryRunCount, 3)
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertEqual(engine.dryRunCount, 3, "the fresh preview stood in for the dry run")
        XCTAssertEqual(engine.history.first?.uploaded, 1)

        // The full backup reset the clock for the next week: the next change is quick again.
        try write("B/newer.txt", "newer")
        clock.now = clock.now.addingTimeInterval(60)
        before = engine.rcloneVerbs.count
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .quick)
        XCTAssertFalse(verbs(engine, since: before).contains("sync"))
        XCTAssertEqual(engine.history.first?.uploaded, 1)
        XCTAssertEqual(files(under: dst), files(under: src))
    }

    @MainActor
    func testAutomaticRunsAreAlwaysFull() async throws {
        try makeSourceFiles()
        let engine = try await makeRealEngine(job: job(requiredVolume: "MyDisk", autoSync: true, approved: true))
        engine.volumeMounted("MyDisk")
        let first: Bool = await waitUntil(60) { historyStore.records.count == 1 && !engine.status.isBusy }
        XCTAssertTrue(first)
        if let task = engine.currentTask { await task.value }
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertNotNil(engine.localIndex(for: job(requiredVolume: "MyDisk", autoSync: true, approved: true)))

        try write("B/new.txt", "new")
        let before: Int = engine.rcloneVerbs.count
        engine.volumeUnmounted("MyDisk")
        engine.volumeMounted("MyDisk")
        let second: Bool = await waitUntil(60) { historyStore.records.count == 2 && !engine.status.isBusy }
        XCTAssertTrue(second)
        if let task = engine.currentTask { await task.value }
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertTrue(verbs(engine, since: before).contains("sync"))
        XCTAssertFalse(verbs(engine, since: before).contains("copy"))
        XCTAssertEqual(engine.history.first?.uploaded, 1)
        XCTAssertTrue(try logText(engine.history.first?.logPath).contains("Full check: started automatically"))
    }

    // MARK: - Changes in the cloud wait for the full check

    @MainActor
    func testCloudDeletionsWaitForTheFullCheck() async throws {
        try makeSourceFiles()
        let engine = try await makeRealEngine(job: job())
        await runSync(engine)
        try fm.removeItem(at: dst.appendingPathComponent("B/note.txt"))   // deleted in the cloud

        // Nothing changed on the disk: nothing to do, and the cloud is not listed.
        let before: Int = engine.rcloneVerbs.count
        let listings: Int = engine.cloudListingCount
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .nothingNew)
        XCTAssertEqual(verbs(engine, since: before), [])
        XCTAssertEqual(engine.cloudListingCount, listings)
        XCTAssertNil(engine.cloudDeletions["archive"])

        // "Check everything" finds it.
        engine.previewThoroughly(jobID: "archive")
        await engine.currentTask?.value
        XCTAssertEqual(engine.preview?.isQuick, false)
        XCTAssertEqual(engine.preview?.cloudDeleted.map { $0.path }, ["B/note.txt"])
        XCTAssertNotNil(engine.cloudDeletions["archive"])

        // While the decision waits, even a new file means the full backup, which stops to ask.
        try write("B/new.txt", "new")
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertEqual(engine.status, .needsAttention(SyncEngine.cloudDeletionsMessage(job: job())))
        XCTAssertFalse(fm.fileExists(atPath: dst.appendingPathComponent("B/new.txt").path))

        // A quick "What will change?" shows the waiting decision too.
        engine.dismissCloudDeletions(jobID: "archive")
        await runPreview(engine)
        XCTAssertEqual(engine.preview?.isQuick, true)
        XCTAssertEqual(engine.preview?.cloudDeleted.map { $0.path }, ["B/note.txt"])
    }

    // MARK: - Records only after clean runs

    /// A stand-in that runs the real rclone, except that a real `sync` or `copy` fails while `fail` exists.
    private func failingRclone(real: String, flag: URL) throws -> String {
        let script = base.appendingPathComponent("flaky-rclone")
        let failure = #"{"time":"2026-01-01T10:00:00Z","level":"error","msg":"Failed to copy: made-up failure","object":"B/note.txt"}"#
        let stats = #"{"time":"2026-01-01T10:00:01Z","level":"notice","msg":"stats","stats":{"bytes":0,"totalBytes":0,"transfers":0,"totalTransfers":0,"checks":0,"totalChecks":0,"errors":1,"elapsedTime":0.1}}"#
        let body = """
        #!/bin/sh
        if [ -f '\(flag.path)' ]; then
          case "$1" in
            sync|copy)
              case " $* " in *" --dry-run "*) ;; *)
                echo '\(failure)' >&2
                echo '\(stats)' >&2
                exit 1 ;;
              esac ;;
          esac
        fi
        exec '\(real)' "$@"

        """
        try Data(body.utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)], ofItemAtPath: script.path)
        return script.path
    }

    @MainActor
    func testRecordsOnlyAfterCleanRuns() async throws {
        guard let real = await QuickBackupIntegrationTests.findRclone() else {
            throw XCTSkip("rclone is not installed; skipping integration tests")
        }
        let flag = base.appendingPathComponent("fail")
        let engine = try makeEngine(job: job(), rclone: try failingRclone(real: real, flag: flag))
        try makeSourceFiles()

        // A full backup that fails leaves no record of the disk.
        try Data().write(to: flag)
        await runSync(engine)
        XCTAssertNotEqual(engine.status, .done)
        XCTAssertNil(engine.localIndex(for: job()))

        // A clean one does. A file modified after the backup started is recorded as unsure.
        try fm.removeItem(at: flag)
        try write("B/later.txt", "changed while the backup ran")
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(3600)],
                             ofItemAtPath: src.appendingPathComponent("B/later.txt").path)
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        let index: LocalIndex = try XCTUnwrap(engine.localIndex(for: job()))
        XCTAssertEqual(index.files.count, 7)
        XCTAssertEqual(index.files.first(where: { $0.path == "B/later.txt" }), LocalIndex.unsure("B/later.txt"))
        XCTAssertEqual(index.files.filter { $0.size > 0 }.count, 6)

        // A quick backup that fails keeps the record, with the files it tried marked unsure.
        try write("B/fresh.txt", "fresh")
        try Data().write(to: flag)
        clock.now = clock.now.addingTimeInterval(60)
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .quick)
        XCTAssertNotEqual(engine.status, .done)
        XCTAssertEqual(engine.history.first?.outcome, .failed)
        let marked: LocalIndex = try XCTUnwrap(engine.localIndex(for: job()))
        XCTAssertEqual(marked.files.first(where: { $0.path == "B/fresh.txt" }), LocalIndex.unsure("B/fresh.txt"))
        XCTAssertEqual(marked.lastFullSync, index.lastFullSync)

        // Then it works: the record has the real sizes again.
        try fm.removeItem(at: flag)
        clock.now = clock.now.addingTimeInterval(60)
        await runSync(engine)
        XCTAssertEqual(engine.status, .done)
        XCTAssertEqual(engine.lastRunKind["archive"], .quick)
        let fixed: LocalIndex = try XCTUnwrap(engine.localIndex(for: job()))
        XCTAssertEqual(fixed.files.first(where: { $0.path == "B/fresh.txt" })?.size, Int64("fresh".utf8.count))
        XCTAssertEqual(try read(dst, "B/fresh.txt"), "fresh")
        XCTAssertEqual(try read(dst, "B/later.txt"), "changed while the backup ran")

        // A full backup that fails drops the record: the next backup is a full one again.
        try fm.removeItem(at: src.appendingPathComponent("B/fresh.txt"))
        try Data().write(to: flag)
        clock.now = clock.now.addingTimeInterval(60)
        await runSync(engine)
        XCTAssertEqual(engine.lastRunKind["archive"], .full)
        XCTAssertNil(engine.localIndex(for: job()))
    }
}
