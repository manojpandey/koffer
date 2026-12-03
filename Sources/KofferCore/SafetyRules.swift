import Foundation

public enum SafetyVerdict: Equatable {
    case ok
    /// Plain-words reason the job or command was refused.
    case refused(String)

    public var isOK: Bool {
        if case .ok = self { return true }
        return false
    }

    public var reason: String? {
        if case .refused(let r) = self { return r }
        return nil
    }
}

/// An rclone location split into remote ("onedrive:", or "" for a local path) and path inside it.
public struct RcloneLocation: Equatable {
    public var remote: String
    public var path: String
    public var isLocal: Bool { remote.isEmpty }

    /// "/abs/path" -> local. "name:path" -> remote. Anything else (relative path) -> nil.
    /// Paths with "." or ".." parts are refused (nil): rclone resolves them, so "x:Backup/_removed/.."
    /// would really mean "x:Backup" and slip past the overlap checks.
    public static func parse(_ raw: String) -> RcloneLocation? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.isEmpty { return nil }
        if s.hasPrefix("/") {
            let local: String = SafetyRules.normalizeLocal(s)
            if RcloneLocation.hasDotParts(local) { return nil }
            return RcloneLocation(remote: "", path: local)
        }
        guard let idx = s.firstIndex(of: ":") else { return nil }
        let remote = String(s[...idx])
        if remote.count < 2 { return nil }
        let rest = String(s[s.index(after: idx)...])
        if RcloneLocation.hasDotParts(rest) { return nil }
        // Drop leading, trailing and doubled slashes, as rclone does.
        let parts: [String] = rest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return RcloneLocation(remote: remote, path: parts.joined(separator: "/"))
    }

    static func hasDotParts(_ path: String) -> Bool {
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            let t = part.trimmingCharacters(in: .whitespaces)
            if t == "." || t == ".." { return true }
        }
        return false
    }

    /// True when `self` is `other` or lies inside it. Case-insensitive (OneDrive and APFS usually are).
    public func isSameOrInside(_ other: RcloneLocation) -> Bool {
        guard remote.lowercased() == other.remote.lowercased() else { return false }
        let a = path.lowercased()
        let b = other.path.lowercased()
        if other.isLocal {
            if b == "/" { return true }
            return a == b || a.hasPrefix(b + "/")
        }
        if b.isEmpty { return true }
        return a == b || a.hasPrefix(b + "/")
    }
}

/// Pure checks that run before anything touches rclone.
public enum SafetyRules {
    static func normalizeLocal(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Validates a job against the config. `homeDirectory` is injectable for tests.
    public static func check(job: SyncJob, config: KofferConfig,
                             homeDirectory: String = NSHomeDirectory()) -> SafetyVerdict {
        let rawSource = job.source.trimmingCharacters(in: .whitespaces)
        guard rawSource.hasPrefix("/") else {
            return .refused("The folder to back up must be a full path starting with /.")
        }
        let source = normalizeLocal(rawSource)
        // rclone follows a symlink given as the source, so check where it really points as well.
        let resolved = normalizeLocal((source as NSString).resolvingSymlinksInPath)
        let candidates: [String] = resolved == source ? [source] : [source, resolved]

        for candidate in candidates {
            let lowerSource = candidate.lowercased()

            // Folders the user wants left alone.
            for fragment in config.neverSync {
                let f = fragment.trimmingCharacters(in: .whitespaces).lowercased()
                if f.isEmpty { continue }
                if lowerSource.contains(f) {
                    return .refused("This folder is on the never-sync list (\(fragment)).")
                }
            }

            // Private folders that must never go to certain remotes.
            for rule in privateRules(for: job, config: config) where lowerSource.contains(rule) {
                return .refused("This folder is private and may not be sent to \(job.remoteName).")
            }

            // Whole disks, the home folder and other too-broad sources.
            let components: [String] = candidate.split(separator: "/").map(String.init)
            if components.isEmpty {
                return .refused("Backing up the whole computer is not allowed. Pick a folder.")
            }
            if components.count == 1 {
                return .refused("That folder is too broad to back up. Pick a folder inside it.")
            }
            if components[0].lowercased() == "volumes" && components.count <= 2 {
                return .refused("Backing up a whole disk is not allowed. Pick a folder on it.")
            }
            let home = normalizeLocal(homeDirectory).lowercased()
            if !home.isEmpty && lowerSource == home {
                return .refused("Backing up your whole home folder is not allowed. Pick a folder inside it.")
            }
        }

        // Destination and removed-items folder.
        let destinationRaw = job.destination.trimmingCharacters(in: .whitespaces)
        let removedRaw = job.removedRoot.trimmingCharacters(in: .whitespaces)
        if destinationRaw.isEmpty {
            return .refused("The job has no destination.")
        }
        if removedRaw.isEmpty {
            return .refused("The job has no folder for removed items.")
        }
        guard let destination = RcloneLocation.parse(destinationRaw) else {
            return .refused("The destination is not a valid rclone path (remote:folder).")
        }
        guard let removed = RcloneLocation.parse(removedRaw) else {
            return .refused("The removed-items folder is not a valid rclone path (remote:folder).")
        }
        if !destination.isLocal && destination.path.isEmpty {
            return .refused("Syncing to the top of \(destination.remote) is not allowed. Use a folder, like \(destination.remote)Backup.")
        }
        if destination.isLocal && destination.path == "/" {
            return .refused("Syncing to the top of the disk is not allowed.")
        }
        if !removed.isLocal && removed.path.isEmpty {
            return .refused("The removed-items folder can't be the top of \(removed.remote).")
        }
        if removed.isSameOrInside(destination) || destination.isSameOrInside(removed) {
            return .refused("The removed-items folder must be separate from the destination, not inside it.")
        }
        // A local destination must not overlap the source either.
        if destination.isLocal {
            let src = RcloneLocation(remote: "", path: source)
            if destination.isSameOrInside(src) || src.isSameOrInside(destination) {
                return .refused("The destination can't be inside the folder being backed up.")
            }
        }
        return .ok
    }

    /// "OneDrive:" and "onedrive" both become "onedrive", so a hand-written rule matches either way.
    static func remoteKey(_ remote: String) -> String {
        var r = remote.trimmingCharacters(in: .whitespaces).lowercased()
        while r.hasSuffix(":") { r.removeLast() }
        return r
    }

    /// Lower-cased private-path fragments that may not go to this job's remote.
    static func privateRules(for job: SyncJob, config: KofferConfig) -> [String] {
        let remote = remoteKey(job.remoteName)
        if remote.isEmpty { return [] }
        var result: [String] = []
        for rule in config.privatePaths {
            let f = rule.pathContains.trimmingCharacters(in: .whitespaces).lowercased()
            if f.isEmpty { continue }
            let forbidden: [String] = rule.forbiddenRemotes.map { remoteKey($0) }
            if forbidden.contains(remote) { result.append(f) }
        }
        return result
    }

    /// Checks every file a dry run would send (new, replaced, moved) against the never-sync list and the
    /// private folders. This catches a source that is a parent of a protected folder.
    public static func checkItems(_ items: [ChangeItem], job: SyncJob, config: KofferConfig) -> SafetyVerdict {
        var never: [String] = []
        for fragment in config.neverSync {
            let f = fragment.trimmingCharacters(in: .whitespaces).lowercased()
            if !f.isEmpty { never.append(f) }
        }
        let privateFragments: [String] = privateRules(for: job, config: config)
        if never.isEmpty && privateFragments.isEmpty { return .ok }

        let source = normalizeLocal(job.source.trimmingCharacters(in: .whitespaces))
        let resolved = normalizeLocal((source as NSString).resolvingSymlinksInPath)
        var bases: [String] = [source.lowercased()]
        if resolved != source { bases.append(resolved.lowercased()) }

        for item in items where item.kind != .removed {
            var paths: [String] = [item.path]
            if let n = item.newPath { paths.append(n) }
            for rel in paths {
                for base in bases {
                    let full = base + "/" + rel.lowercased()
                    for f in never where full.contains(f) {
                        return .refused("Nothing was sent: \(rel) is in a folder on the never-sync list (\(f)).")
                    }
                    for f in privateFragments where full.contains(f) {
                        return .refused("Nothing was sent: \(rel) is in a private folder that may not go to \(job.remoteName).")
                    }
                }
            }
        }
        return .ok
    }

    /// Final check on the exact argument list before it goes to rclone.
    /// `filesFromDirectory` (v0.5) is Koffer's own scratch folder: a quick backup's file list must be inside it.
    /// Without it, `copy` is refused.
    public static func assertSafe(arguments: [String], removedRoot: String, filesFromDirectory: String? = nil) -> SafetyVerdict {
        guard let verb = arguments.first else { return .refused("Empty rclone command.") }
        let lowered: [String] = arguments.map { $0.lowercased() }
        if lowered.contains("--delete-before") || lowered.contains(where: { $0.hasPrefix("--delete-before=") }) {
            return .refused("Refusing to run rclone with --delete-before.")
        }
        if lowered.contains("--delete-excluded") || lowered.contains(where: { $0.hasPrefix("--delete-excluded=") }) {
            return .refused("Refusing to run rclone with --delete-excluded.")
        }
        // v0.4: OneDrive's delta listing only for Koffer's own read-only listings.
        let deltaFlag: String = RcloneCommand.oneDriveDeltaFlag
        if verb != "lsjson" && lowered.contains(where: { $0 == deltaFlag || $0.hasPrefix(deltaFlag + "=") }) {
            return .refused("Koffer only uses --onedrive-delta to list files.")
        }
        switch verb {
        case "sync":
            guard let idx = arguments.firstIndex(of: "--backup-dir"), idx + 1 < arguments.count else {
                return .refused("Refusing to sync without a folder for removed items.")
            }
            guard let root = RcloneLocation.parse(removedRoot),
                  let backup = RcloneLocation.parse(arguments[idx + 1]),
                  backup.isSameOrInside(root) else {
                return .refused("The removed-items folder in the command does not match the job.")
            }
            if let problem = renameStrategyProblem(arguments) { return .refused(problem) }
            return .ok
        case "copy":
            return assertSafeCopy(arguments, removedRoot: removedRoot, filesFromDirectory: filesFromDirectory)
        case "about", "size", "version", "lsjson", "listremotes":
            // Read-only.
            return .ok
        case "mkdir":
            // Creates one folder; never removes anything.
            guard arguments.count == 2, RcloneLocation.parse(arguments[1]) != nil else {
                return .refused("Koffer only creates one folder at a time, given as remote:folder or a full path.")
            }
            return .ok
        case "config":
            return assertSafeConfig(arguments)
        case "purge":
            guard arguments.count >= 2 else { return .refused("Purge without a target.") }
            let target = arguments[1]
            guard let root = RcloneLocation.parse(removedRoot), let t = RcloneLocation.parse(target) else {
                return .refused("Refusing to purge an unknown path.")
            }
            if !root.isLocal && root.path.isEmpty {
                return .refused("Refusing to purge the top of \(root.remote).")
            }
            if root.isLocal && root.path == "/" {
                return .refused("Refusing to purge the top of the disk.")
            }
            if t.isSameOrInside(root) { return .ok }
            return .refused("Refusing to delete anything outside the removed-items folder.")
        default:
            return .refused("Koffer does not run 'rclone \(verb)'.")
        }
    }

    /// v0.5: `rclone copy` only in the exact shape of `RcloneCommand.copyFiles`: a folder on this Mac, the destination,
    /// one `--files-from-raw` list inside Koffer's scratch folder, `--no-traverse`, one `--backup-dir` inside the
    /// removed-items folder, and only the transfer and logging options Koffer uses. Anything else is refused
    /// (other flags, `--flag=value` spellings, filters, deletions, a second list).
    static func assertSafeCopy(_ arguments: [String], removedRoot: String, filesFromDirectory: String?) -> SafetyVerdict {
        guard arguments.count >= 3 else { return .refused("Incomplete rclone copy command.") }
        let sourceRaw: String = arguments[1]
        let destinationRaw: String = arguments[2]
        if sourceRaw.hasPrefix("-") || destinationRaw.hasPrefix("-") {
            return .refused("Koffer only copies from a folder to a destination.")
        }
        guard let source = RcloneLocation.parse(sourceRaw), source.isLocal, source.path != "/" else {
            return .refused("Koffer only copies from a folder on this Mac.")
        }
        guard let root = RcloneLocation.parse(removedRoot) else {
            return .refused("The removed-items folder in the command does not match the job.")
        }
        guard let destination = RcloneLocation.parse(destinationRaw) else {
            return .refused("The destination is not a valid rclone path (remote:folder).")
        }
        if destination.isSameOrInside(root) || root.isSameOrInside(destination) {
            return .refused("The removed-items folder must be separate from the destination, not inside it.")
        }
        let valued: Set<String> = [RcloneCommand.filesFromFlag, "--backup-dir", "--transfers", "--checkers", "--stats", "--log-level"]
        let bare: Set<String> = ["--no-traverse", "--use-json-log"]
        var lists: [String] = []
        var backups: [String] = []
        var noTraverse: Bool = false
        var i: Int = 3
        while i < arguments.count {
            let a: String = arguments[i]
            if bare.contains(a) {
                if a == "--no-traverse" { noTraverse = true }
                i += 1
                continue
            }
            guard valued.contains(a) else {
                return .refused("Koffer does not pass \(a) to rclone copy.")
            }
            guard i + 1 < arguments.count else { return .refused("\(a) needs a value.") }
            let value: String = arguments[i + 1]
            switch a {
            case RcloneCommand.filesFromFlag:
                lists.append(value)
            case "--backup-dir":
                backups.append(value)
            case "--transfers", "--checkers":
                guard let n = Int(value), n >= 1, n <= 64 else { return .refused("\(a) needs a small number.") }
            case "--log-level":
                let levels: Set<String> = ["DEBUG", "INFO", "NOTICE", "ERROR"]
                guard levels.contains(value) else { return .refused("Unknown log level \"\(value)\".") }
            default:
                break
            }
            i += 2
        }
        guard noTraverse else { return .refused("A quick backup must not list the whole cloud folder (--no-traverse).") }
        guard backups.count == 1, let backup = RcloneLocation.parse(backups[0]), backup.isSameOrInside(root) else {
            return .refused("Refusing to copy without the job's folder for removed items.")
        }
        guard lists.count == 1 else { return .refused("A quick backup needs exactly one list of files.") }
        guard let dirRaw = filesFromDirectory, dirRaw.hasPrefix("/") else {
            return .refused("Koffer only copies files from a list it wrote itself.")
        }
        let list: String = lists[0]
        if !list.hasPrefix("/") || RcloneLocation.hasDotParts(list) || !isStrictlyInside(list, dirRaw) {
            return .refused("Koffer only copies files from a list it wrote itself.")
        }
        return .ok
    }

    /// `--track-renames-strategy` (v0.4) is fine with `--track-renames` and only rclone's own strategies
    /// (hash, modtime, leaf, comma-separated). Nil when the arguments are fine.
    static func renameStrategyProblem(_ arguments: [String]) -> String? {
        let flag: String = "--track-renames-strategy"
        var values: [String] = []
        var i: Int = 0
        while i < arguments.count {
            let a: String = arguments[i]
            if a == flag {
                guard i + 1 < arguments.count else { return "--track-renames-strategy needs a value." }
                values.append(arguments[i + 1])
                i += 2
                continue
            }
            if a.hasPrefix(flag + "=") {
                values.append(String(a.dropFirst(flag.count + 1)))
            }
            i += 1
        }
        if values.isEmpty { return nil }
        if !arguments.contains("--track-renames") {
            return "--track-renames-strategy only makes sense with --track-renames."
        }
        let allowed: Set<String> = ["hash", "modtime", "leaf"]
        for value in values {
            let parts: [String] = value.split(separator: ",", omittingEmptySubsequences: false).map { String($0) }
            if parts.isEmpty { return "Unknown rename strategy \"\(value)\"." }
            for part in parts where !allowed.contains(part) {
                return "Unknown rename strategy \"\(value)\"."
            }
        }
        return nil
    }

    /// `rclone config ...`: only signing in again and reading the redacted settings of one remote.
    /// Creating, deleting, renaming remotes or changing their settings is refused.
    static func assertSafeConfig(_ arguments: [String]) -> SafetyVerdict {
        guard arguments.count >= 3 else { return .refused("Incomplete rclone config command.") }
        let sub: String = arguments[1]
        let name: String = arguments[2]
        let rest: [String] = Array(arguments.dropFirst(3))
        guard isPlainRemoteName(name) else { return .refused("That is not a remote name Koffer can use.") }
        switch sub {
        case "reconnect":
            guard name.hasSuffix(":") else { return .refused("rclone config reconnect needs a remote name ending in a colon.") }
            for a in rest where a != "--auto-confirm" {
                return .refused("Koffer does not pass \(a) to rclone config reconnect.")
            }
            return .ok
        case "redacted":
            guard rest.isEmpty else { return .refused("Koffer does not pass extra options to rclone config redacted.") }
            return .ok
        case "update":
            guard !name.hasSuffix(":") else { return .refused("rclone config update needs a remote name without a colon.") }
            guard !rest.isEmpty else { return .refused("Nothing to answer.") }
            for a in rest {
                if a == "--no-output" || a == "--auto-confirm" { continue }
                // config_* keys only answer rclone's sign-in questions; rclone never saves them.
                if a.hasPrefix("config_") && a.contains("=") { continue }
                return .refused("Koffer only answers rclone's sign-in questions; it does not change a remote's settings.")
            }
            return .ok
        default:
            return .refused("Koffer does not run 'rclone config \(sub)'.")
        }
    }

    /// "onedrive" or "onedrive:", without slashes, spaces at the ends, or a leading dash (which rclone would read as a flag).
    static func isPlainRemoteName(_ raw: String) -> Bool {
        var base: String = raw
        if base.hasSuffix(":") { base.removeLast() }
        if base.isEmpty || base.hasPrefix("-") { return false }
        if base != base.trimmingCharacters(in: .whitespacesAndNewlines) { return false }
        let bad: Set<Character> = [":", "/", "\\", "=", "\n", "\r"]
        for c in base where bad.contains(c) { return false }
        return true
    }
}
