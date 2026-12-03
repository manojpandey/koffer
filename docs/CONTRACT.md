# Koffer: module contract

Koffer is a macOS 14+ menu bar app that backs a folder up to the cloud by wrapping `rclone`.
This file fixes the seams between modules so
several people can build in parallel. **Match the names and signatures here exactly.**

## Ground rules (everyone)

- Swift tools 5.9, Swift 5 language mode, macOS 14. SwiftPM only, no Xcode project.
- **No macros**: no `@Observable`, no `#Preview`, no Swift Testing. Use `ObservableObject` +
  `@Published`, and XCTest. (The app must build with only the Command Line Tools.)
- **No `@State`** (nor `@Binding`, `@AppStorage`, `@FocusState`) in views: on newer SDKs these can be macros that the
  Command Line Tools cannot expand. Keep view state as `@Published` properties on `AppModel`.
- No third-party dependencies.
- There is no Swift compiler in the authoring environment; CI on macOS is the compiler.
  Write conservative, explicit Swift: annotate types where inference could be ambiguous,
  avoid clever generics, mark UI types `@MainActor`, and double-check every API name.
- Plain words in anything the user sees: "Backing up", "New", "Moved", "Removed (kept in <removed folder name>)".
- Do not run `git`. The orchestrator commits.
- Only touch the files listed for your module.

## Targets

- `KofferCore` (`Sources/KofferCore`): Foundation (+ Combine) only. No AppKit/SwiftUI.
- `Koffer` (`Sources/Koffer`): the app. SwiftUI + AppKit. Depends on `KofferCore`.
- `KofferCoreTests` (`Tests/KofferCoreTests`): XCTest; fixtures in `Fixtures/` are real
  rclone v1.71 `--use-json-log` output, loaded via `Bundle.module.url(forResource:withExtension:subdirectory: "Fixtures")`.

`Sources/KofferCore/Models.swift` already exists and is final: `SyncJob`, `PrivatePathRule`, `KofferConfig`, `EngineStatus`,
`SyncProgress`, `ChangeKind`, `ChangeItem`, `PreviewResult`, `RunOutcome`, `RunRecord`, and the
service protocols `Notifying`, `PowerKeeping`, `HistoryStoring`.

## Module A: engine (KofferCore)

Files: everything in `Sources/KofferCore` except `Models.swift`, `HistoryStore.swift`, `Formatting.swift`;
all of `Tests/KofferCoreTests` except `HistoryStoreTests.swift`, `FormattingTests.swift`.

Public surface the app relies on:

```swift
public struct EngineServices {
    public var notifier: Notifying
    public var power: PowerKeeping
    public var history: HistoryStoring
    public init(notifier: Notifying, power: PowerKeeping, history: HistoryStoring)
}

@MainActor
public final class SyncEngine: ObservableObject {
    @Published public private(set) var status: EngineStatus          // starts .idle
    @Published public private(set) var progress: SyncProgress
    @Published public private(set) var activeJobID: String?          // job being previewed/synced
    @Published public private(set) var preview: PreviewResult?       // last dry-run result
    @Published public private(set) var history: [RunRecord]          // newest first, max 20
    @Published public private(set) var jobs: [SyncJob]               // persisted
    @Published public private(set) var removedBytes: [String: Int64] // job id -> size of its removedRoot
    @Published public private(set) var rclonePath: String?           // nil = rclone not installed
    @Published public private(set) var needsReconnect: Bool          // token expired
    @Published public private(set) var mountedVolumes: Set<String>
    @Published public private(set) var statusJobID: String?         // job `status` is about; nil = all jobs

    public init(services: EngineServices)

    public func job(id: String) -> SyncJob?
    public func isAvailable(_ job: SyncJob) -> Bool      // enabled, and requiredVolume (if any) mounted
    public func setEnabled(_ enabled: Bool, jobID: String)
    public func setAutoSync(_ on: Bool, jobID: String)

    public func syncNow(jobID: String)                   // no-op if busy
    public func previewChanges(jobID: String)            // dry run; on success fills `preview` and sets job.previewApproved = true
    public func cancel()                                 // stop cleanly -> .paused("Stopped by you")

    public func volumeMounted(_ name: String)            // waits ~10 s, then auto-syncs eligible jobs
    public func volumeUnmounted(_ name: String)          // stops a running job on that volume -> .paused
    public func networkChanged(isOnline: Bool)           // offline mid-sync -> .paused

    public func refreshRemovedSize(jobID: String)        // fills removedBytes[jobID]
    public func emptyRemovedItems(jobID: String)         // `rclone purge <removedRoot>`; UI confirms first
    public func recheckRclone()                          // re-run the locator
    public func reconnectCommand(for jobID: String) -> String  // e.g. "rclone config reconnect onedrive:"
}
```

Behaviour the engine owns: locating rclone (`/opt/homebrew/bin/rclone`, `/usr/local/bin/rclone`),
building the command, safety validation, pre-flight (source exists and is not empty, network,
`rclone about --json` free space vs. new data + 10%), running the child process, parsing JSON
logs into `SyncProgress`, classifying errors into plain words, writing log files, history via
`services.history`, notifications via `services.notifier`, sleep prevention via `services.power`,
and loading/saving `KofferConfig` at `~/Library/Application Support/Koffer/config.json`
(seeded with `KofferConfig()` = test job only; `jobs` mirrors `config.jobs`). On launch, if
`config.json` is missing the seed is written. The file is hand-editable; decode failures must
surface as `.needsAttention("Koffer's settings file can't be read")`, never silently reset.

**This repository is public.** No real folder names, volume names, remote paths or e-mail
addresses in source, tests, comments or docs. Use made-up names in tests ("Archive", "Private Papers", "MyDisk").
The user's real jobs live only in their local config.json.

Logs: `~/Library/Logs/Koffer/<jobID>_<yyyy-MM-dd_HHmm>.log` (raw rclone JSON lines), plus a copy
in `job.extraLogDirectory` when set and writable.

## Module B: persistence + formatting (KofferCore)

Files: `Sources/KofferCore/HistoryStore.swift`, `Sources/KofferCore/Formatting.swift`,
`Tests/KofferCoreTests/HistoryStoreTests.swift`, `Tests/KofferCoreTests/FormattingTests.swift`.

```swift
public final class HistoryStore: HistoryStoring {
    public init(fileURL: URL? = nil)   // default ~/Library/Application Support/Koffer/history.json
    public func load() -> [RunRecord]  // newest first, max 20; never throws, returns [] on any problem
    public func append(_ record: RunRecord)
}

public enum Format {
    public static func bytes(_ n: Int64) -> String            // "1.2 GB", "340 MB", "12 KB" (decimal units like Finder)
    public static func speed(_ bytesPerSecond: Double) -> String  // "4.1 MB/s"
    public static func duration(_ t: TimeInterval) -> String  // "3h 12m", "4m 05s", "12s"
    public static func eta(_ seconds: Double?) -> String      // "about 2h 40m left", "less than a minute left", "" when nil
    public static func count(_ n: Int) -> String              // "1,204"
    public static func summary(_ r: RunRecord) -> String      // "312 new files, 1,204 moved, 0 errors, 3h 12m"
    public static func relativeDay(_ date: Date, now: Date) -> String // "Today 14:02", "Yesterday 09:10", "12 Nov 18:30"
}
```

## Module C: system services (app target)

Files: `Sources/Koffer/Services/*.swift`.

```swift
@MainActor final class VolumeWatcher {            // NSWorkspace didMount/didUnmount
    init(onMount: @escaping (String) -> Void, onUnmount: @escaping (String) -> Void)
    func start()
    static func currentVolumes() -> Set<String>   // names under /Volumes
}
final class NetworkWatcher {                      // NWPathMonitor
    init(onChange: @escaping (Bool) -> Void)      // called on main queue
    func start()
}
final class PowerAssertion: PowerKeeping          // IOPMAssertionCreateWithName, PreventUserIdleSystemSleep
final class Notifier: NSObject, Notifying, UNUserNotificationCenterDelegate {
    func requestPermission()
}
enum LoginItem {                                  // SMAppService.mainApp
    static var isEnabled: Bool { get }
    static func setEnabled(_ on: Bool) throws
}
enum TerminalLauncher { static func run(_ command: String) }   // opens Terminal.app and runs the command (via a temp .command file + NSWorkspace.open)
enum TestFolder { static func createIfMissing(at path: String) } // makes ~/Koffer Test with a few small text files and generated PNGs
```

## Module D: UI (app target)

Files: `Sources/Koffer/KofferApp.swift`, `Sources/Koffer/AppModel.swift`, `Sources/Koffer/Views/*.swift`.

`AppModel` (`@MainActor final class AppModel: ObservableObject`) owns the `SyncEngine` and the
Module C services, wires watchers to the engine, and is created once in `KofferApp`.
`KofferApp` is `@main`, a `MenuBarExtra` with `.menuBarExtraStyle(.window)`; the label shows a
status icon (idle / syncing with % / done / needs attention). UI reads engine state only through
the published properties above and uses `Format` for every number.

## Module E: build, CI, docs

Files: `scripts/*`, `.github/workflows/*`, `README.md`, `Resources/*`.

---

# v0.2 additions: everything through the panel, no Terminal

Product rule: the user never opens Terminal. Installing rclone, checking the connection, signing in again,
creating a backup, choosing and creating cloud folders all happen in the UI.

## Engine additions (Module A)

```swift
public struct EngineError: Error, Equatable { public let message: String; public init(_ message: String) }

public enum RemoteState: Equatable {
    case unknown
    case checking
    case connected(used: Int64?, total: Int64?, free: Int64?)
    case failed(String)            // plain words; e.g. "OneDrive needs you to sign in again"
}

public enum TaskState: Equatable { case idle, running(String), failed(String), succeeded }

extension SyncEngine {
    @Published public private(set) var remotes: [String]                     // e.g. ["onedrive:"], from `rclone listremotes`
    @Published public private(set) var remoteStates: [String: RemoteState]   // keyed by remote name with colon
    @Published public private(set) var installState: TaskState               // installing rclone
    @Published public private(set) var reconnectState: TaskState             // signing in again

    public func refreshRemotes(force: Bool)      // listremotes, then `about --json` per remote; skips if checked < 60 s ago unless force; no-op while a backup runs
    public func listFolders(remote: String, path: String) async -> Result<[String], EngineError>   // folder names, sorted, `lsjson --dirs-only`
    public func createFolder(remote: String, path: String) async -> Result<Bool, EngineError>      // `rclone mkdir`; true on success
    public func proposedJob(name: String, source: String, remote: String, remotePath: String) -> SyncJob
        // destination = remote + remotePath; removedRoot = sibling folder "_<last component>_removed";
        // requiredVolume = volume name when source is under /Volumes/<name>/...; enabled = true; previewApproved = false;
        // autoSyncOnMount = (requiredVolume != nil); unique id derived from the name
    public func addJob(_ job: SyncJob) -> SafetyVerdict     // SafetyRules.check, then save to config; .refused(reason) changes nothing
    public func removeJob(id: String) -> SafetyVerdict      // forgets the job in config only; never touches the cloud; refused while that job runs
    public var homebrewPath: String? { get }                // /opt/homebrew/bin/brew or /usr/local/bin/brew if executable
    public func installRclone()                             // see below; ends with recheckRclone() and refreshRemotes(force: true)
    public func reconnect(remote: String)                   // see below
}
```

`installRclone()`: if Homebrew exists run `brew install rclone` as a child process (installState = .running("Installing rclone with Homebrew…")).
Otherwise download the official build for this Mac's CPU from `https://downloads.rclone.org/rclone-current-osx-<arm64|amd64>.zip`
with URLSession, unzip with `/usr/bin/ditto -x -k`, and place the binary at
`~/Library/Application Support/Koffer/bin/rclone` (chmod 755). `RcloneLocator.defaultCandidates` gains that path (last).
Failure -> `.failed(plain words)`; never leave a half-written binary in place.

`reconnect(remote:)`: must work without Terminal. rclone's sign-in opens the default browser by itself and waits on a
local callback. Drive it as a child process and answer its prompts programmatically (investigate with the real binary:
`rclone config reconnect <remote>: --help`, `--auto-confirm`, and the `--non-interactive` / `--continue --state --result`
protocol). reconnectState = .running("Waiting for you to sign in in your browser…") with a timeout (5 min) and cancel via `cancelReconnect()`.
On success: needsReconnect = false, refreshRemotes(force: true).

`SafetyRules.assertSafe` must keep refusing anything destructive; `mkdir`, `listremotes`, `lsjson`, `config reconnect` are allowed, `purge` only on a removedRoot.

## UI additions (Module D)

No `@State`, `@Binding`, `@AppStorage`, `@FocusState` anywhere (see ground rules): every piece of view state is a
`@Published` property on an ObservableObject (`AppModel` or a new `NewBackupModel`), bound with `$model.property`.

- Connection row at the top of the panel for the selected job's remote: "OneDrive connected · 412 GB free of 1 TB", "Checking…",
  or a failure with a "Sign in again" button (-> engine.reconnect). Refresh when the panel appears.
- Every job shows its route: local folder -> remote:path (middle-truncated, selectable).
- rclone missing card: one "Install rclone" button (-> engine.installRclone) with progress and failure text. No commands shown.
- "New backup…" button opens a separate window (`Window` scene, id "new-backup", opened with `@Environment(\.openWindow)`;
  call `NSApp.activate(ignoringOtherApps: true)`), three steps on one screen:
  1. Folder on this Mac: "Choose…" -> NSOpenPanel (directories only).
  2. Where in the cloud: remote picker (if more than one) + a folder browser (breadcrumb, list of folders, double-click or
     chevron to enter, "New folder" with a name field that creates it immediately via engine.createFolder and enters it).
     The chosen destination must not be the remote's root.
  3. Name (prefilled from the local folder name) and a summary sentence: "Koffer will copy <local> to <remote:path>.
     Removed files are kept in <removed folder>." -> "Create backup" (engine.addJob; show the refusal reason inline if refused),
     then select the new job in the panel and offer "What will change?".
- Settings for a job gains "Forget this backup…" (confirmation; says nothing in the cloud is deleted) for non-built-in jobs.
- Reconnect card uses engine.reconnect / reconnectState instead of Terminal. `TerminalLauncher` is no longer used by the UI.

---

# v0.3: deleted in the cloud

Product rule: the disk stays the master, but a file the owner deletes in the cloud copy is not silently uploaded again.
Koffer notices, asks, and only touches the disk after an explicit choice, and then only by moving files to the Trash.

## Engine additions (Module A)

```swift
public struct CloudDeletionReport: Equatable {
    public let jobID: String
    public let detectedAt: Date
    public let items: [ChangeItem]          // kind .removed, path relative to job.source, size
    public let totalBytes: Int64
    public let extrasCount: Int             // in the cloud, not in the manifest, not on the disk (added/renamed there)
    public let looksLikeMassRemoval: Bool   // >= 500 files, or >= 50 files that are >= 25 % of the manifest
}

extension SyncEngine {
    @Published public private(set) var cloudDeletions: [String: CloudDeletionReport]   // job id -> pending report

    public func keepLocalAndRestoreCloud(jobID: String)                            // clear report, back up once without the check
    public func applyCloudDeletions(jobID: String) async -> Result<Int, EngineError> // re-verify, move to Trash, back up
    public func dismissCloudDeletions(jobID: String)                               // "Decide later": report stays, status -> .idle
    nonisolated public static func cloudDeletionsMessage(job: SyncJob) -> String   // "Some files were deleted in OneDrive. Choose what to do."
    nonisolated public static func cloudDisplayName(_ job: SyncJob) -> String      // "OneDrive", remote name, or "the backup copy"
    public static let massCloudDeletionRefusal: String
}

// EngineEnvironment gains (both with defaults, so existing callers compile):
public var manifestDirectory: URL           // default: "manifests" next to config.json
public var trashItem: (URL) throws -> Void  // default: EngineEnvironment.moveToTrash (FileManager.trashItem)

// Notifying gains (default no-op in a protocol extension):
func cloudDeletionsFound(job: SyncJob, count: Int)

// PreviewResult gains `cloudDeleted: [ChangeItem]` (init parameter defaults to []).
public static func SafetyRules.localFileInside(source: String, relativePath: String,
                                               fileManager: FileManager = .default) -> Result<URL, EngineError>
```

- **Manifest.** After a real backup that ends with exit 0, no errors and status `.done`, the engine runs
  `rclone lsjson <destination> -R --files-only --no-mimetype --no-modtime` with the sync's `--exclude`s and writes
  `<manifestDirectory>/<jobID>.json` atomically: `{destination, date (the run's start, seconds since 1970), files: [{path, size}]}`.
  A failed listing keeps the old manifest and adds a warning line to the run's log; the run is unaffected.
  A manifest whose `destination` differs from the job's current destination is ignored. `removeJob` deletes it.
- **Detection** runs at the start of every real backup and every preview, after the safety and source checks and
  before the dry run, only when a manifest exists. Candidates: in the manifest, missing from the cloud now, still on the
  disk under `job.source` as a regular file (no links anywhere on the way) with the same size and a modification date
  not later than the manifest date. A destination folder that is gone entirely ("directory not found", exit 3) counts
  as empty, except a folder on this Mac whose parent is missing (unplugged disk).
  No candidates: carry on as before (and drop any stale report). Candidates: no backup; publish the report, status
  `.needsAttention(cloudDeletionsMessage)`, `statusJobID = job.id`, and notify when the list is new. Automatic runs
  (disk plugged in, back online) never start for a job with a report. A preview publishes the report too and lists
  the files in `PreviewResult.cloudDeleted`; it doesn't change status beyond the usual `.idle`.
  If the listing fails while a report is waiting, the backup stops with the same message (no silent re-upload).
- **Decisions** are refused while another run is busy. `applyCloudDeletions` is refused without a report or for a mass
  removal; it lists the cloud again, re-checks each file (still missing there; same size and modification date here)
  and moves only those to the Trash through `SafetyRules.localFileInside` + `environment.trashItem` (the only place
  Koffer removes anything locally; never a hard delete). The first failure stops it:
  "Couldn't move <path> to the Trash: <reason>. Nothing else was changed after it." (the rest stays pending).
  On success it clears the report and starts a normal backup (which records a fresh manifest).

## UI additions (Module D)

- A "Deleted in <cloud>" card in the attention area while `engine.cloudDeletions[job.id]` exists: one sentence with
  count and size, a disclosure list of paths (200 max, "and N more"), a note about files added or renamed in the cloud,
  and "Delete from this disk…" (confirmation; hidden for a mass removal, with an explanation instead),
  "Put them back in <cloud>", "Decide later". The job's phase is "attention" while the report exists, so the backups
  list shows it. The result of "Delete from this disk…" is shown inline, or as a small note once the card is gone.
- The preview shows "Deleted in the cloud: N (they will be put back unless you choose otherwise)".
- View state lives in `@Published` properties on `AppModel` (`confirmCloudDelete`, `cloudDeletionsExpanded`,
  `previewCloudDeletedExpanded`, `cloudDeletionNote`), as before.

---

# v0.4: big folders

Product rule: on a big folder (hundreds of GB, tens of thousands of files) "What will change?" and "Back up now" show
what they are doing while they look, can be stopped, and get quick once the first clean backup is done.

## Engine additions (Module A)

```swift
// Models.swift: SyncProgress gains (defaults, so existing initialisers compile)
public var listed: Int = 0                 // stats `listed`: entries listed so far, both sides, folders included
public var currentChecks: [String] = []    // stats `checking`: paths being compared right now
public var checksFraction: Double? { get } // checksDone / checksTotal, nil until some checks are done

public enum RenameStrategy: String { case hash, modtimeLeaf
    public static func forJob(hasCleanRecord: Bool) -> RenameStrategy   // the one place the choice is made
}
RcloneCommand.sync(job:dryRun:date:timeZone:renameStrategy: RenameStrategy = .hash)
    // .modtimeLeaf adds "--track-renames-strategy", "modtime,leaf" right after "--track-renames"
RcloneCommand.listFiles(target:oneDriveDelta: Bool = false)   // appends "--onedrive-delta"
RcloneCommand.wantsOneDriveDelta(remoteType:backupBytes:driveUsedBytes:) -> Bool

extension SyncEngine {
    @Published public private(set) var busySince: Date?     // when the run/preview in flight started
    @Published public private(set) var isFirstCheck: Bool   // the run in flight matches renames by content (no record yet)
    public static let lookingMessage: String                // .preparing step while "Back up now" runs its dry run
    public static let previewReuseWindow: TimeInterval      // 600
}
```

- **Live, logged previews.** The preview's dry run and the dry run inside "Back up now" publish `progress` like a
  real sync (listed, checks, `currentChecks`). The preview writes `~/Library/Logs/Koffer/<jobID>_preview_<stamp>.log`
  (not copied to `extraLogDirectory`: a preview never changes the folder); a backup's dry run stays in the backup's log.
  While a preview checks the cloud copy the status is `.preparing(checkingCloudMessage)`, then `.previewing`;
  "Back up now" uses `.preparing(lookingMessage)` for its dry run. `cancel()` stops a preview cleanly: status `.idle`,
  no history entry, no `preview` published, `previewApproved` unchanged.
- **Rename strategy.** With a valid manifest (a clean backup with this version, so rclone has set the cloud's
  modification times) both the dry run and the real sync use `--track-renames-strategy modtime,leaf`: renames are
  still server-side moves and no file contents are read. Otherwise rclone's default (`hash`). `assertSafe` allows the
  flag on `sync` only with `--track-renames` and only rclone's strategies (hash, modtime, leaf), and still requires
  `--backup-dir` inside the removed-items folder.
- **No second dry run.** A manual "Back up now" uses the items and totals of the last "What will change?" (for the
  free-space check, `checkItems` against the settings as they are now, and the progress totals) when it is for the same
  job with the same source, destination and removed-items folder, finished less than 10 minutes ago, found nothing
  deleted in the cloud, nothing is waiting for a decision now, the rename strategy is the same, and no disk the job reads
  from was unplugged since it started (`volumeUnmounted` records the time). A new preview, a stopped or failed one, or
  the real sync of that job forgets it. Automatic runs always do their own dry run. The cloud-deletion check still runs
  before every backup. The backup's log says when a preview was used.
- **Cloud listings.** Koffer's own `lsjson -R` (manifest and cloud-deletion check) adds `--onedrive-delta` when the
  remote's type (from `listremotes --long`, cached until the next connection check) is `onedrive`, unless the last
  record says the backup is less than half of the drive's used space. Never on a sync: `assertSafe` refuses
  `--onedrive-delta` on anything but `lsjson`. After "Delete from this disk" the backup it starts uses the listing the
  decision just made (within 5 minutes, once) instead of listing again; the record after the backup always lists again.

## UI additions (Module D)

- While previewing or preparing (`AppModel.lookingProgress(for:)`), the hero shows the ring (checks-based once rclone
  has counted, otherwise circling) and plain lines: "Listing files… 12,400 found", "Comparing files… 8,400 of 22,000"
  or "Matching moved files…", the file being compared (middle-truncated, secondary), the elapsed time
  (`Format.duration`, ticking), and, when `engine.isFirstCheck`, one quiet line: "The first check compares file
  contents and can take a while for a large folder." While the cloud copy is checked: "Checking OneDrive…".
  The primary button reads "Stop" (`engine.cancel()`) for previews too.

---

# v0.5: instant changes

Product rule: once a folder has had a clean backup, "What will change?" answers in seconds and "Back up now" with
only new or changed files uploads just those. Anything that could lose or misplace data in the cloud (moves,
removals, changes made in the cloud) still goes through the full check, and the full check runs at least weekly.

## Engine additions (Module A)

```swift
// LocalIndex.swift
public struct QuickChanges: Equatable {
    public let jobID: String
    public let since: Date           // start of the backup the record describes
    public let checkedAt: Date
    public let items: [ChangeItem]   // .new, .replaced (changed), .moved (newPath), .removed; in that order, by path
    public let lastFullSync: Date    // last full backup (rclone sync) that ended cleanly
    public let uploadBytes: Int64    // new + changed
    // items(_:), count(_:), isEmpty, hasMovesOrRemovals
}
public enum RunKind: String { case quick, full, nothingNew }

// Models.swift: PreviewResult gains (defaults, so existing initialisers compile)
public var isQuick: Bool = false
public var since: Date? = nil
public var lastFullSync: Date? = nil

// EngineEnvironment gains (defaults)
public var fullCheckInterval: TimeInterval   // 7 days (EngineEnvironment.defaultFullCheckInterval)
public var scratchDirectory: URL             // "tmp" next to config.json: the quick backup's list of files

RcloneCommand.copyFiles(job:filesFrom:date:timeZone:) -> [String]
SafetyRules.assertSafe(arguments:removedRoot:filesFromDirectory: String? = nil)

extension SyncEngine {
    @Published public private(set) var lastRunKind: [String: RunKind]
    public func quickChanges(jobID: String) async -> Result<QuickChanges, EngineError>
    public func previewThoroughly(jobID: String)      // "Check everything": the v0.4 preview
    public static let quickLookMessage: String        // .preparing step while the disk is compared
    public static let nothingNewMessage: String       // history message of a backup that had nothing to do
}
```

- **The record of the disk** ("local index"): after every real backup that ends like the manifest's condition
  (exit 0, no errors, status `.done`), `<manifestDirectory>/<jobID>.local.json` (atomic):
  `{source, destination, date (the run's start, real clock), lastFullSync, files: [{path, size, mtime}]}`, dates and
  mtimes as seconds since 1970 with fractions. Built by walking `job.source` off the main thread
  (`FileManager.enumerator`, metadata only): hidden files and package contents included, links skipped, the sync's
  excludes (`.DS_Store`, `._*`, `.Spotlight-V100/**`, `.Trashes/**`) left out, exactly as `rclone sync` sees it.
  A file modified after the run started goes in as an "unsure" entry (size and mtime -1), so it shows as changed
  next time (or as removed if it is gone). A record for another source or destination is ignored; `removeJob`
  deletes it. A full backup that does not end cleanly deletes it (the next backup is full); so does a walk with
  unreadable items.
- **Quick check** (`quickChanges`): walk the folder the same way and compare with the record: new (not in the record),
  changed (other size or mtime), removed (not on the disk), moved (a removed and a new entry with the same size and
  mtime; one-to-one; same file name preferred). No rclone, no network, never reads file contents.
- **"What will change?"** (`previewChanges`) is quick when there is a record and the last full backup is within
  `fullCheckInterval`: it publishes `preview` with `isQuick`, `since`, `lastFullSync` (and `cloudDeleted` from a
  pending report), sets `previewApproved`, and is back to `.idle` in seconds. No record, a full check due, or an
  unreadable folder: the full preview (`previewThoroughly`), as in v0.4.
- **"Back up now"** (manual only; automatic runs and "Put them back" are always full) is quick when all of these
  hold: a record; the last full backup within `fullCheckInterval`; no cloud-deletion report waiting; the comparison
  read the whole folder; it found only new and changed files (no moves, no removals) and none with a line break in
  its name. Then: `SafetyRules.checkItems` on those files and the free-space check (`about`) as for a full backup
  (a refusal stops the run: a full backup would refuse the same files), then one
  `rclone copy <source> <destination> --files-from-raw <list> --no-traverse --backup-dir <removedRoot>/<stamp>
  --transfers 4 --checkers 16 --use-json-log --stats 2s --log-level INFO`, the list in `scratchDirectory`, deleted
  afterwards. Progress, history (moved and removed are 0), notifications, log, sleep prevention as for a full
  backup. Clean: the uploaded files go into the record as they were before the upload (unsure if they changed during
  the run), the cloud record gets their paths and sizes and the run's start as its date; `lastFullSync` stays.
  Not clean: the files it tried are marked unsure. Nothing changed (and a full check within the interval):
  status `.done`, a history entry "Nothing new to back up" with a one-line log, no rclone, no notification.
  Anything else: the full backup; a full backup that ends cleanly writes a fresh record with `lastFullSync` = now.
  The run's log starts with "Quick backup: N files" or "Full check: <reason>".
- `assertSafe` allows `copy` only in exactly that shape: a folder on this Mac as source, one `--files-from-raw` list
  strictly inside `filesFromDirectory`, `--no-traverse`, one `--backup-dir` inside the removed-items folder, a
  destination outside it, and only `--transfers`, `--checkers`, `--stats`, `--log-level`, `--use-json-log` besides.
  No filters, no deletions, no `--flag=value` spellings, nothing else.
- Full syncs are unchanged (v0.4 `modtime,leaf` once there is a cloud record; no `--fast-list`, no delta on sync).

## UI additions (Module D)

- A quick preview's title is "Since the last backup (<relativeDay(since)>)", with the usual groups (moved shows the
  new path and "from <old path>"), a note when moves or removals make the next backup a full check, and a quiet line
  "Compares this disk with the last backup. Changes made in the cloud are checked by a full check, at least
  weekly — last full check <relativeDay(lastFullSync)>." with a "Check everything" link (`previewThoroughly`).
- "Check everything" is also in each backup's right-click / "…" menu. The primary button stays "Back up now".
