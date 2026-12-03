import Foundation

// v0.5: instant changes. What was on this disk after the last clean backup, how to compare the disk with it
// (stat only, never reading file contents), and the pure decisions the engine makes from that comparison.
// The engine wiring lives in SyncEngine.swift.

/// What changed on this disk since the last clean backup, found by comparing it with Koffer's record of the disk.
/// No rclone, no network: changes made in the cloud are only seen by a full check.
public struct QuickChanges: Equatable {
    public let jobID: String
    /// When the backup the record is from started (what "since" refers to).
    public let since: Date
    public let checkedAt: Date
    /// Kinds `.new`, `.replaced` (changed), `.moved` (with `newPath`), `.removed`. New, changed, moved, removed;
    /// each group sorted by path.
    public let items: [ChangeItem]
    /// When the last full backup (rclone compared everything, cloud included) ended cleanly.
    public let lastFullSync: Date
    /// Bytes of the new and changed files.
    public let uploadBytes: Int64

    public init(jobID: String, since: Date, checkedAt: Date, items: [ChangeItem], lastFullSync: Date, uploadBytes: Int64) {
        self.jobID = jobID
        self.since = since
        self.checkedAt = checkedAt
        self.items = items
        self.lastFullSync = lastFullSync
        self.uploadBytes = uploadBytes
    }

    public func items(_ kind: ChangeKind) -> [ChangeItem] { items.filter { $0.kind == kind } }
    public func count(_ kind: ChangeKind) -> Int { items(kind).count }
    public var isEmpty: Bool { items.isEmpty }
    /// Moves and removals need `rclone sync`; a quick backup only uploads.
    public var hasMovesOrRemovals: Bool {
        return items.contains(where: { $0.kind == .moved || $0.kind == .removed })
    }
}

/// Which way the last "Back up now" (or automatic backup) of a job went.
public enum RunKind: String, Equatable {
    /// Only the new and changed files were uploaded (`rclone copy --files-from-raw`).
    case quick
    /// `rclone sync`: everything compared, the cloud included.
    case full
    /// Nothing changed on the disk since the last backup, and the last full check is recent: rclone didn't run.
    case nothingNew
}

/// `<manifestDirectory>/<jobID>.local.json`: the files on this disk after the last clean backup.
struct LocalIndex: Codable, Equatable {
    struct Entry: Codable, Equatable {
        /// Relative to the job's folder, "/"-separated.
        var path: String
        /// Bytes. -1 marks an entry Koffer is unsure about (it shows as changed, or as removed when it's gone).
        var size: Int64
        /// Modification date, seconds since 1970 with fractions. -1 with size -1 (see `size`).
        var mtime: Double
    }

    /// The job's folder and destination when the record was made. It only counts for a job with both unchanged.
    var source: String
    var destination: String
    /// When the backup the record describes started (file dates are compared with the real clock).
    var date: Date
    /// When the last full backup ended cleanly. Quick backups carry it forward unchanged.
    var lastFullSync: Date
    var files: [Entry]

    /// An entry that compares as changed with any real file.
    static func unsure(_ path: String) -> Entry {
        return Entry(path: path, size: -1, mtime: -1)
    }
}

/// Reads and writes `<directory>/<jobID>.local.json`, next to the cloud record (`<jobID>.json`).
struct LocalIndexStore {
    let directory: URL

    func url(jobID: String) -> URL {
        let bad: Set<Character> = ["/", ":", "\\"]
        var name: String = String(jobID.map { bad.contains($0) ? "_" : $0 })
        if name.isEmpty || name.hasPrefix(".") { name = "_" + name }
        return directory.appendingPathComponent(name + ".local.json", isDirectory: false)
    }

    /// The record for this job, or nil when there is none, it can't be read, or it is for another folder or destination.
    func load(jobID: String, source: String, destination: String) -> LocalIndex? {
        guard let data = try? Data(contentsOf: url(jobID: jobID)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let index = try? decoder.decode(LocalIndex.self, from: data) else { return nil }
        guard LocalIndexStore.sameSource(index.source, source),
              ManifestStore.sameDestination(index.destination, destination) else { return nil }
        return index
    }

    /// Written to a temporary file first and renamed into place, so a crash never leaves half a record.
    func save(_ index: LocalIndex, jobID: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let data: Data = try encoder.encode(index)
        try data.write(to: url(jobID: jobID), options: [.atomic])
    }

    func remove(jobID: String) {
        try? FileManager.default.removeItem(at: url(jobID: jobID))
    }

    static func sameSource(_ a: String, _ b: String) -> Bool {
        let na: String = SafetyRules.normalizeLocal(a.trimmingCharacters(in: .whitespaces))
        let nb: String = SafetyRules.normalizeLocal(b.trimmingCharacters(in: .whitespaces))
        return na == nb
    }
}

/// Walking the disk and comparing it with the record. Pure functions; nothing here runs rclone.
enum LocalSnapshot {
    /// Two modification dates closer than this are the same (a Double of seconds since 1970 keeps about 0.2 µs).
    static let dateTolerance: Double = 0.000_01

    /// Folders the sync never sends (`--exclude ".Spotlight-V100/**"`, `".Trashes/**"`), at any depth.
    static let excludedFolderNames: Set<String> = [".Spotlight-V100", ".Trashes"]

    /// File names the sync never sends (`--exclude ".DS_Store"`, `"._*"`), at any depth.
    static func isExcludedFileName(_ name: String) -> Bool {
        return name == ".DS_Store" || name.hasPrefix("._")
    }

    struct WalkResult: Equatable {
        /// Regular files, sorted by path.
        var entries: [LocalIndex.Entry]
        /// Folders or files that couldn't be read.
        var unreadable: Int
        /// Files modified after `notModifiedAfter`, recorded as unsure entries.
        var skippedRecent: Int
    }

    /// Every regular file under `source` with its size and modification date, the way `rclone sync` sees the folder:
    /// hidden files and package contents included, links skipped (rclone doesn't follow them without -L), the sync's
    /// excludes left out. Reads file metadata only. A file modified after `notModifiedAfter` may have changed while
    /// a backup ran: it goes in as an unsure entry (size -1), so it counts as changed next time, or as removed if
    /// it is gone by then. Safe to call off the main thread.
    static func walk(source: String, notModifiedAfter cutoff: Date? = nil) -> Result<WalkResult, EngineError> {
        let fm = FileManager()
        // rclone follows a link given as the folder itself, so start from where it points.
        let root: URL = URL(fileURLWithPath: source, isDirectory: true).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure(EngineError("The folder to back up can't be found. Is the disk plugged in?"))
        }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .contentModificationDateKey]
        let keySet: Set<URLResourceKey> = Set(keys)
        let errors = WalkErrorCounter()
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [],
                                             errorHandler: { (_: URL, _: Error) -> Bool in
            errors.count += 1
            return true
        }) else {
            return .failure(EngineError("The folder to back up can't be read."))
        }
        let limit: Double? = cutoff.map { (d: Date) -> Double in d.timeIntervalSince1970 }
        var entries: [LocalIndex.Entry] = []
        var skippedRecent: Int = 0
        // Names of the folders above the current item (the enumerator gives depth, not relative paths).
        var folders: [String] = []
        while let next = enumerator.nextObject() {
            guard let url = next as? URL else { continue }
            let level: Int = enumerator.level
            if level < 1 { continue }
            if folders.count > level - 1 {
                folders.removeSubrange((level - 1)..<folders.count)
            }
            guard folders.count == level - 1 else {
                // A folder above this one couldn't be read; its contents are counted with it.
                enumerator.skipDescendants()
                continue
            }
            let name: String = url.lastPathComponent
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keySet)
            } catch {
                errors.count += 1
                enumerator.skipDescendants()
                continue
            }
            if values.isSymbolicLink == true { continue }
            if values.isDirectory == true {
                if excludedFolderNames.contains(name) {
                    enumerator.skipDescendants()
                    continue
                }
                folders.append(name)
                continue
            }
            guard values.isRegularFile == true else { continue }
            if isExcludedFileName(name) { continue }
            guard let size = values.fileSize, let modified = values.contentModificationDate else {
                errors.count += 1
                continue
            }
            let mtime: Double = modified.timeIntervalSince1970
            let path: String = folders.isEmpty ? name : folders.joined(separator: "/") + "/" + name
            if let l = limit, mtime > l {
                skippedRecent += 1
                entries.append(LocalIndex.unsure(path))
                continue
            }
            entries.append(LocalIndex.Entry(path: path, size: Int64(size), mtime: mtime))
        }
        entries.sort { (a: LocalIndex.Entry, b: LocalIndex.Entry) -> Bool in a.path < b.path }
        return .success(WalkResult(entries: entries, unreadable: errors.count, skippedRecent: skippedRecent))
    }

    /// Size and modification date of one regular file inside `source` right now; nil when it is missing, a link
    /// or not a regular file.
    static func stat(source: String, relativePath: String) -> LocalIndex.Entry? {
        let root: URL = URL(fileURLWithPath: source, isDirectory: true).resolvingSymlinksInPath()
        let url: URL = root.appendingPathComponent(relativePath, isDirectory: false)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        if values.isSymbolicLink == true { return nil }
        guard values.isRegularFile == true, let size = values.fileSize, let modified = values.contentModificationDate else {
            return nil
        }
        return LocalIndex.Entry(path: relativePath, size: Int64(size), mtime: modified.timeIntervalSince1970)
    }

    static func sameFile(_ a: LocalIndex.Entry, _ b: LocalIndex.Entry) -> Bool {
        if a.size < 0 || b.size < 0 { return false }
        return a.size == b.size && abs(a.mtime - b.mtime) <= dateTolerance
    }

    /// What changed between the record (`index`) and the disk now (`current`):
    /// - new: on the disk, not in the record; changed (`.replaced`): same path, other size or modification date;
    /// - removed: in the record, not on the disk;
    /// - moved: a removed entry and a new one with the same size and modification date (renaming or moving a file
    ///   keeps both). One-to-one; a candidate with the same file name is preferred, then the first by path.
    /// Order: new, changed, moved, removed; each sorted by path (moves by their new path).
    static func diff(index: [LocalIndex.Entry], current: [LocalIndex.Entry]) -> [ChangeItem] {
        var recorded: [String: LocalIndex.Entry] = [:]
        for entry in index { recorded[entry.path] = entry }
        var onDisk: Set<String> = []
        var added: [LocalIndex.Entry] = []
        var changed: [ChangeItem] = []
        for entry in current.sorted(by: { (a: LocalIndex.Entry, b: LocalIndex.Entry) -> Bool in a.path < b.path }) {
            if onDisk.contains(entry.path) { continue }
            onDisk.insert(entry.path)
            if let old = recorded[entry.path] {
                if !sameFile(old, entry) {
                    changed.append(ChangeItem(kind: .replaced, path: entry.path, newPath: nil, size: entry.size))
                }
            } else {
                added.append(entry)
            }
        }
        var gone: [LocalIndex.Entry] = []
        for (path, entry) in recorded where !onDisk.contains(path) {
            gone.append(entry)
        }
        gone.sort { (a: LocalIndex.Entry, b: LocalIndex.Entry) -> Bool in a.path < b.path }

        // Moves: pair gone and added files with the same size and modification date.
        var goneBySize: [Int64: [LocalIndex.Entry]] = [:]
        for entry in gone where entry.size >= 0 {
            goneBySize[entry.size, default: []].append(entry)
        }
        var paired: Set<String> = []
        var moved: [ChangeItem] = []
        var newItems: [ChangeItem] = []
        for entry in added {
            var match: LocalIndex.Entry? = nil
            if let candidates = goneBySize[entry.size] {
                let leaf: String = leafName(entry.path)
                var firstSameDate: LocalIndex.Entry? = nil
                for candidate in candidates where !paired.contains(candidate.path) && sameFile(candidate, entry) {
                    if firstSameDate == nil { firstSameDate = candidate }
                    if leafName(candidate.path) == leaf {
                        match = candidate
                        break
                    }
                }
                if match == nil { match = firstSameDate }
            }
            if let m = match {
                paired.insert(m.path)
                moved.append(ChangeItem(kind: .moved, path: m.path, newPath: entry.path, size: entry.size))
            } else {
                newItems.append(ChangeItem(kind: .new, path: entry.path, newPath: nil, size: entry.size))
            }
        }
        var removed: [ChangeItem] = []
        for entry in gone where !paired.contains(entry.path) {
            removed.append(ChangeItem(kind: .removed, path: entry.path, newPath: nil, size: entry.size >= 0 ? entry.size : nil))
        }
        var result: [ChangeItem] = newItems
        result.append(contentsOf: changed)
        result.append(contentsOf: moved)
        result.append(contentsOf: removed)
        return result
    }

    static func leafName(_ path: String) -> String {
        if let slash = path.lastIndex(of: "/") { return String(path[path.index(after: slash)...]) }
        return path
    }

    /// Bytes of the new and changed items.
    static func uploadBytes(_ items: [ChangeItem]) -> Int64 {
        var total: Int64 = 0
        for item in items where item.kind == .new || item.kind == .replaced {
            total += max(0, item.size ?? 0)
        }
        return total
    }

    /// The record after a quick backup that ended cleanly. Each uploaded file goes in as it was before the upload
    /// (`uploaded`), if it is still exactly like that now (`now`); a file that changed or vanished during the run is
    /// marked unsure, so it counts as changed (or removed) next time. Everything else stays as it was.
    static func afterQuickBackup(_ index: LocalIndex, uploaded: [LocalIndex.Entry], date: Date,
                                 now: (String) -> LocalIndex.Entry?) -> LocalIndex {
        var byPath: [String: LocalIndex.Entry] = [:]
        for entry in index.files { byPath[entry.path] = entry }
        for entry in uploaded {
            if let current = now(entry.path), sameFile(current, entry) {
                byPath[entry.path] = entry
            } else {
                byPath[entry.path] = LocalIndex.unsure(entry.path)
            }
        }
        var result: LocalIndex = index
        result.files = byPath.values.sorted { (a: LocalIndex.Entry, b: LocalIndex.Entry) -> Bool in a.path < b.path }
        result.date = date
        return result
    }

    /// The record after a quick backup that did not end cleanly: every file it tried to upload is marked unsure,
    /// so the next check looks at it again (some may be in the cloud already, some not).
    static func afterUnfinishedQuickBackup(_ index: LocalIndex, attempted: [LocalIndex.Entry]) -> LocalIndex {
        var byPath: [String: LocalIndex.Entry] = [:]
        for entry in index.files { byPath[entry.path] = entry }
        for entry in attempted { byPath[entry.path] = LocalIndex.unsure(entry.path) }
        var result: LocalIndex = index
        result.files = byPath.values.sorted { (a: LocalIndex.Entry, b: LocalIndex.Entry) -> Bool in a.path < b.path }
        return result
    }

    /// The cloud record after a quick backup that ended cleanly: the uploaded paths are added (or their sizes
    /// updated), nothing else changes, and its date moves to this backup's start (files changed here after that
    /// are not taken as "deleted in the cloud").
    static func manifestAfterQuickBackup(_ manifest: CloudManifest, uploaded: [LocalIndex.Entry], date: Date) -> CloudManifest {
        // Keyed by String, which compares canonically: "Cafe\u{301}" (as a Mac disk may store it) and "Caf\u{E9}"
        // (as a cloud may list it) are one key.
        var position: [String: Int] = [:]
        var files: [CloudManifest.Entry] = manifest.files
        for (i, entry) in files.enumerated() {
            position[entry.path] = i
        }
        for entry in uploaded {
            if let i = position[entry.path] {
                files[i].size = entry.size
            } else {
                position[entry.path] = files.count
                files.append(CloudManifest.Entry(path: entry.path, size: entry.size))
            }
        }
        var result: CloudManifest = manifest
        result.files = files
        result.date = date
        return result
    }

    /// Why a quick backup can't list this path (rclone reads the list line by line), or nil.
    static func unlistablePath(_ items: [ChangeItem]) -> String? {
        for item in items where item.path.contains("\n") || item.path.contains("\r") {
            return item.path
        }
        return nil
    }
}

/// Counts errors reported by the directory enumerator's error handler.
final class WalkErrorCounter {
    var count: Int = 0
}

/// How "Back up now" goes, decided from the quick check (see `SyncEngine.quickPathDecision`).
enum QuickPathDecision: Equatable {
    case quick
    case nothingNew
    /// The full backup; the reason goes into the run's log ("Full check: <reason>").
    case full(String)
}
