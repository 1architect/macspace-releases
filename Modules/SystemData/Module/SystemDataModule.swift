import AppKit
import Foundation
import MacSpacePlatform
import MacSpaceSdk
import MacSpaceSystemDataPrivileged

@objc(MacSpaceSystemDataEntry)
public final class SystemDataEntry: MacSpaceModuleEntry, @unchecked Sendable {
    public override func makeModule() -> any MacSpaceModule { SystemDataModule() }
}

/// System Data: what fills it, and what is safe to free.
public struct SystemDataModule: MacSpaceModule, ModulePresentationReading {
    private let store = SystemDataStore()
    static let moduleID = "com.macspace.system-data"

    public init() {}

    public func presentation(context: ModuleContext, progress: @escaping LoadProgressSink) async -> ModulePresentation {
        let value = await snapshot(context: context, progress: progress)
        return ModulePresentation(tile: SystemDataScreenBuilder.tile(value),
                                  screen: SystemDataScreenBuilder.screen(value, cleanNonRecoverable: context.options.bool(CleanupBatch.nonRecoverableOptionID)))
    }

    public func invalidate() async { PurgeableDocuments.forget(); await store.invalidate() }

    public func tile(context: ModuleContext) async -> Tile {
        SystemDataScreenBuilder.tile(await snapshot(context: context))
    }

    public func tile(context: ModuleContext, progress: @escaping LoadProgressSink) async -> Tile {
        SystemDataScreenBuilder.tile(await snapshot(context: context, progress: progress))
    }

    public func screen(context: ModuleContext) async -> Screen {
        SystemDataScreenBuilder.screen(await snapshot(context: context), cleanNonRecoverable: context.options.bool(CleanupBatch.nonRecoverableOptionID))
    }

    /// The page, with the scan's progress: the paths measured, then the helper's measuring (`SystemDataStore`).
    public func screen(context: ModuleContext, progress: @escaping LoadProgressSink) async -> Screen {
        SystemDataScreenBuilder.screen(await snapshot(context: context, progress: progress), cleanNonRecoverable: context.options.bool(CleanupBatch.nonRecoverableOptionID))
    }

    public func status(context: ModuleContext) async -> (tile: Tile, screen: Screen)? {
        guard var snapshot = await store.liveCloudSnapshot() else { return nil }
        snapshot.choices = CacheChoices.load().applying(context.cleanupChoices)
        snapshot.logFloor = SystemLogFloor.load()
        snapshot.cleaner = CacheCleaner.read(context)
        return (SystemDataScreenBuilder.tile(snapshot), SystemDataScreenBuilder.screen(snapshot, cleanNonRecoverable: context.options.bool(CleanupBatch.nonRecoverableOptionID)))
    }

    /// The scan, with what the user chose on the caches page and in Settings, which changes without the Mac changing.
    private func snapshot(maxAge: TimeInterval = SystemDataStore.defaultMaxAge, context: ModuleContext,
                          progress: LoadProgressSink? = nil) async -> SystemDataSnapshot {
        var snapshot = await store.snapshot(maxAge: maxAge, privileged: context.privileged, progress: progress)
        snapshot.choices = CacheChoices.load().applying(context.cleanupChoices)
        snapshot.logFloor = SystemLogFloor.load()
        snapshot.cleaner = CacheCleaner.read(context)
        return snapshot
    }

    /// Actions that change only what the user chose, not the Mac: the scan is kept.
    static let choiceActions: Set<String> = ["saveCacheChoice"]

    public func perform(_ request: ActionRequest, context: ModuleContext, progress: @escaping ProgressSink) async -> ActionResult {
        do { for key in ["ids", "all"] { _ = try Selection.decodeIDs(request.parameters[key]) } }
        catch { return .failed(loc("Selected cleanup items changed. Review your selection again.")) }

        if request.parameters["automatic"] == "1", ["emptyTrash", "eraseUnifiedLog", "deleteVersions", "cleanAll"].contains(request.actionID),
           !context.options.bool(CleanupBatch.nonRecoverableOptionID) {
            return .failed(loc("Automatic cleanup is off for items that cannot be recovered."))
        }
        if Self.choiceActions.contains(request.actionID) { return Self.choose(request) }
        var request = request
        if request.moveToTrash == nil { request.moveToTrash = context.prefersTrash }
        let original = await snapshot(maxAge: 600, context: context)
        await store.beginMutation()
        var result = await handle(request, snapshot: original, context: context, progress: progress)
        if let updated = await store.reconcile(request, privileged: context.privileged, choices: CacheChoices.load().applying(context.cleanupChoices), cleaner: CacheCleaner.read(context)) {
            result.presentation = ModulePresentation(tile: SystemDataScreenBuilder.tile(updated), screen: SystemDataScreenBuilder.screen(updated, cleanNonRecoverable: context.options.bool(CleanupBatch.nonRecoverableOptionID)))
        }
        return result
    }

    private func handle(_ request: ActionRequest, snapshot: SystemDataSnapshot, context: ModuleContext, progress: @escaping ProgressSink) async -> ActionResult {
        let moveToTrash = request.moveToTrash == true
        switch request.actionID {
        case "removeDownloads":
            guard let source = snapshot.cloudSources.first(where: { $0.path == request.parameters["path"] }) else { return .failed(loc("Already gone")) }
            return CloudFileRows.start(source, moduleID: Self.moduleID, moduleName: "System Data", automatic: request.parameters["automatic"] == "1")
        case "clean":
            guard let id = request.parameters["id"], let item = snapshot.report.items.first(where: { $0.id == id }) else {
                return .failed(loc("Already gone"))
            }
            progress(ActionProgress(message: loc("Freeing space")))
            return Self.clean([item], moveToTrash: moveToTrash).actionResult
        case "cleanReports":
            progress(ActionProgress(message: loc("Freeing space")))
            return Self.cleanReports(snapshot.reports, moveToTrash: moveToTrash)
        case "deleteStagedUpdate":
            progress(ActionProgress(message: loc("Freeing space")))
            return await Self.viaHelper(SystemDataPrivilegedOperations.deleteStagedUpdate, context.privileged, as: StagedUpdateResult.self)
        case "deleteWallpaperDownloads":
            progress(ActionProgress(message: loc("Freeing space")))
            return await Self.viaHelper(SystemDataPrivilegedOperations.deleteWallpaperDownloads, context.privileged, as: WallpaperDownloadResult.self)
        case "deleteVersions":
            progress(ActionProgress(message: loc("Freeing space")))
            return await Self.viaHelper(SystemDataPrivilegedOperations.deleteVersions, context.privileged, as: VersionStoreResult.self)
        case "purgeAssets":
            progress(ActionProgress(message: loc("Freeing space")))
            if SystemDataScreenBuilder.hasUnusedLanguageModels(snapshot) {
                return await Task.detached(priority: .userInitiated) { Self.releaseUnusedModels(store: store) }.value
            }
            return Self.purgeAssets(store: store)
        case "freeCaches":
            // Confirmed with the open apps named (`CachesPage.quitNote`): they quit.
            guard snapshot.cleaner == .macSpace else { return .failed(loc("Already gone")) }
            let ids = Set(Selection.ids(request.parameters["ids"]))
            guard !ids.isEmpty else { return .failed(loc("Already gone")) }
            let available = CachesPage.entries(snapshot)
            let selected = available.filter { ids.contains($0.id) }
            guard Set(selected.map(\.id)).count == selected.count else {
                return .init(outcome: .needsAttention, message: loc("Selected cleanup items changed. Review your selection again."), refresh: true)
            }
            guard !selected.isEmpty else { return .succeeded(loc("Already gone")) }
            return await Self.freeCaches(selected, in: snapshot, quitApps: request.parameters["automatic"] != "1", moveToTrash: moveToTrash, progress: progress)
        case "openCleaner":
            if case let .app(_, url) = snapshot.cleaner { _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) }
            return ActionResult(outcome: .succeeded, message: "", refresh: false)
        case "emptyTrash":
            progress(ActionProgress(message: loc("Freeing space")))
            return Self.emptyTrash()
        case "eraseUnifiedLog":
            progress(ActionProgress(message: loc("Freeing space")))
            return await Self.eraseUnifiedLog(context.privileged)
        case "deleteSymbolicationCache":
            progress(ActionProgress(message: loc("Freeing space")))
            return await Self.viaHelper(SystemDataPrivilegedOperations.deleteSymbolicationCache, context.privileged, as: SymbolicationCacheResult.self)
        case "cleanAll":
            let log = SystemDataScreenBuilder.unifiedLogRow(snapshot) != nil
            var cleaned = await Self.cleanSafe(snapshot, store: store, quitApps: true, moveToTrash: moveToTrash, progress: progress, span: log ? 0...0.8 : 0...1)
            // The legacy manual aggregate also erases the log. Scheduled log cleanup requires the explicit nonrecoverable opt-in.
            if log {
                progress(ActionProgress(fraction: 0.85, message: loc("Freeing space")))
                let erased = await Self.eraseUnifiedLog(context.privileged)
                cleaned.freed += erased.freedBytes ?? 0
                cleaned.details += erased.details
                progress(ActionProgress(fraction: 1, message: loc("Freeing space")))
            }
            return .succeeded(Self.freedMessage(cleaned.freed), details: cleaned.details, freedBytes: cleaned.freed)
        default:
            return .failed(loc("Unknown action \(request.actionID)."))
        }
    }

    /// Resolve the saved category and cache choices against the new reading; automatic cache work never quits apps.
    public func autoClean(context: ModuleContext) async -> CleanupReport? {
        let snapshot = await snapshot(maxAge: 0, context: context)
        return await CleanupBatch.automatic(screen: SystemDataScreenBuilder.screen(snapshot, cleanNonRecoverable: context.options.bool(CleanupBatch.nonRecoverableOptionID)), context: context, perform: perform)
    }

    /// Everything Free frees, measured on the volume over the whole run. The chosen caches of open apps go only when `quitApps` (the
    /// user confirmed, with those apps named).
    static func cleanSafe(_ snapshot: SystemDataSnapshot, store: SystemDataStore, quitApps: Bool, moveToTrash: Bool, progress: @escaping ProgressSink,
                          span: ClosedRange<Double> = 0...1) async -> (freed: UInt64, details: [String]) {
        func at(_ share: Double) -> Double { span.lowerBound + (span.upperBound - span.lowerBound) * share }
        var details: [String] = []
        let before = DataVolume.freeBytes()
        let caches = CachesPage.chosen(snapshot)
        progress(ActionProgress(fraction: at(0.03), message: loc("Freeing space")))
        if !caches.isEmpty {
            details += await freeCaches(caches, in: snapshot, quitApps: quitApps, moveToTrash: moveToTrash, progress: progress, span: at(0.03)...at(0.6)).details
        }
        progress(ActionProgress(fraction: at(0.6), message: loc("Freeing space")))
        if snapshot.reports.totalBytes > 0 { details += cleanReports(snapshot.reports, moveToTrash: moveToTrash).details }
        progress(ActionProgress(fraction: at(0.75), message: loc("Freeing space")))
        if quitApps, SystemDataScreenBuilder.hasUnusedLanguageModels(snapshot), !snapshot.assetsRetrying, !snapshot.assetsHeld {
            details += await Task.detached(priority: .userInitiated) { releaseUnusedModels(store: store) }.value.details
        } else if (snapshot.purgeableAssetsBytes ?? 0) > 0, !snapshot.assetsRetrying, !snapshot.assetsHeld { details += purgeAssets(store: store).details }
        var freed: UInt64 = 0
        if let before, let after = DataVolume.freeBytes(), after > before { freed = after - before }
        return (freed, details)
    }

    // MARK: Actions

    /// Keeps what the user chose on the caches page (`CacheChoices`): the checked caches and header boxes. The page is built again
    /// from the scan already made.
    static func choose(_ request: ActionRequest) -> ActionResult {
        guard (try? Selection.decodeIDs(request.parameters["ids"])) != nil,
              (try? Selection.decodeIDs(request.parameters["all"])) != nil else { return .failed(loc("Selected cleanup items changed. Review your selection again.")) }
        var choices = CacheChoices.load()
        choices.chosen = Set(Selection.ids(request.parameters["ids"]))
        choices.all = Set(Selection.ids(request.parameters["all"]))
        choices.save()
        return ActionResult(outcome: .succeeded, message: "", refresh: true)
    }

    /// Frees the chosen caches one by one, telling the page which are gone as it goes (`ActionProgress.finished`), so their rows leave
    /// one after the other. With `quitApps` (Free was confirmed with the open apps named, `CachesPage.quitNote`), those apps are quit
    /// first, all of them before any cache, and are not opened again: the user opens them when they want. One that does not quit (it
    /// asked to save and the user kept it open) keeps its cache. Without it (automatic cleaning), the open apps' caches stay.
    /// `span` is the part of the action's progress bar this takes.
    static func freeCaches(_ entries: [CacheEntry], in snapshot: SystemDataSnapshot, quitApps: Bool, moveToTrash: Bool = false, progress: @escaping ProgressSink,
                           span: ClosedRange<Double> = 0...1,
                           cleanup: @escaping @Sendable (CacheEntry, SystemDataSnapshot, Bool) -> [SystemDataCleanupResult] = freeOne) async -> ActionResult {
        var entries = entries
        guard !entries.isEmpty else { return .failed(loc("Already gone")) }
        let working = loc("Freeing space")
        // The bar moves at once, and through the quitting too: an app that asks to save can take a while, and the button stood still.
        func at(_ share: Double) -> Double { span.lowerBound + (span.upperBound - span.lowerBound) * share }
        let liveApps = quitApps ? SystemDataInspector.liveRunningApps() : []
        let liveProcesses = quitApps ? (ProcessCheck.live.processes() ?? []) : []
        func isRunningNow(_ entry: CacheEntry) -> Bool {
            guard !entry.owners.isEmpty else { return false }
            return (entry.exactOwners
                ? ProcessCheck.runningApp(entry.owners, apps: liveApps, processes: liveProcesses, appPath: ProcessCheck.liveAppPath)
                : ProcessCheck.runningOwner(entry.owners, apps: liveApps, processes: liveProcesses, appPath: ProcessCheck.liveAppPath)) != nil
        }
        let quitting = quitApps ? entries.indices.filter { entries[$0].open || isRunningNow(entries[$0]) } : []
        let quitShare = quitting.isEmpty ? 0.0 : 0.3
        progress(ActionProgress(fraction: at(0.03), message: working))
        for (step, index) in quitting.enumerated() {
            if await AppQuitter.quit(entries[index].owners, exact: entries[index].exactOwners) { entries[index].open = false }
            else { entries[index].open = true }
            progress(ActionProgress(fraction: at(0.03 + (quitShare - 0.03) * Double(step + 1) / Double(quitting.count)), message: working))
        }
        let before = DataVolume.freeBytes()
        var details: [String] = []
        var finished: [String] = []
        var completed = 0
        var trashed = false
        var permanentlyRemoved = false
        var firstBlocker: String?
        let hasDownloads = entries.contains { $0.id == CachesPage.homebrewDownloads }
        for batch in cacheCleanupBatches(entries) {
            await withTaskGroup(of: (String, [SystemDataCleanupResult]).self) { group in
                for entry in batch {
                    group.addTask {
                        if entry.open { return (entry.id, [SystemDataCleanupResult(itemID: entry.id, deleted: false, detail: loc("An app is using these files. Try again later."))]) }
                        if entry.id == CachesPage.homebrewOld && hasDownloads { return (entry.id, []) }
                        let result = await Task.detached(priority: .userInitiated) { cleanup(entry, snapshot, moveToTrash && entry.supportsTrash) }.value
                        return (entry.id, result)
                    }
                }
                for await (id, results) in group {
                    details += results.map(\.summary); completed += 1
                    trashed = trashed || results.contains { $0.movedToTrash == true }
                    permanentlyRemoved = permanentlyRemoved || results.contains { $0.changed && $0.movedToTrash != true }
                    if firstBlocker == nil { firstBlocker = results.first { !$0.completed }?.detail }
                    if !results.isEmpty && results.allSatisfy(\.completed) {
                        finished.append(id)
                        if id == CachesPage.homebrewDownloads, entries.contains(where: { $0.id == CachesPage.homebrewOld }) { finished.append(CachesPage.homebrewOld) }
                    }
                    progress(ActionProgress(fraction: at(quitShare + (1 - quitShare) * Double(completed) / Double(entries.count)), message: working, finished: finished))
                }
            }
        }
        progress(ActionProgress(fraction: span.upperBound, message: working, finished: finished))
        if !trashed && !permanentlyRemoved {
            if finished.count == entries.count { return .succeeded(loc("Already gone"), details: details) }
            return ActionResult(outcome: .needsAttention, message: firstBlocker.flatMap { $0.isEmpty ? nil : $0 } ?? loc("Couldn't free it"),
                                details: details, refresh: true)
        }
        if !permanentlyRemoved { return .succeeded(loc("Moved to Trash"), details: details, freedBytes: 0) }
        let freed = measuredFreed(before, DataVolume.freeBytes())
        return .succeeded(freedMessage(freed), details: details, freedBytes: freed)
    }

    /// Frees one cache of the caches page its own way: an app cache read again first (`cleanAppCaches`), a web or system cache through
    /// the cleaner, a developer cache through `DeveloperCaches.free`, Homebrew's through its own cleanup.
    /// Two disjoint cache jobs can run together. Shared paths and Homebrew stay serial;
    /// every job retains its fresh process/open-file checks immediately before removal.
    static func cacheCleanupBatches(_ entries: [CacheEntry]) -> [[CacheEntry]] {
        func overlaps(_ a: CacheEntry, _ b: CacheEntry) -> Bool {
            a.parts.flatMap(\.paths).contains { path in
                b.parts.flatMap(\.paths).contains { other in path == other || path.hasPrefix(other + "/") || other.hasPrefix(path + "/") }
            }
        }
        var batches: [[CacheEntry]] = []
        for entry in entries {
            if entry.source != .homebrew, let last = batches.last, last.count == 1,
               last[0].source != .homebrew, !overlaps(last[0], entry) { batches[batches.count - 1].append(entry) }
            else { batches.append([entry]) }
        }
        return batches
    }

    static func freeOne(_ entry: CacheEntry, in snapshot: SystemDataSnapshot, moveToTrash: Bool) -> [SystemDataCleanupResult] {
        switch entry.source {
        case .app:
            return cleanAppCaches(entry.parts.map(\.id), in: snapshot, moveToTrash: moveToTrash).results
        case .web, .system, .appCopy:
            return clean(snapshot.report.items.filter { $0.id == entry.id }, moveToTrash: moveToTrash).results
        case .developer:
            return DeveloperCaches.free(snapshot.developerCaches.filter { $0.id == entry.id }, moveToTrash: moveToTrash)
        case .homebrew:
            guard let plan = snapshot.homebrew else { return [] }
            let result = cleanHomebrew(plan.brew, allDownloads: entry.id == CachesPage.homebrewDownloads)
            return [SystemDataCleanupResult(itemID: entry.id, deleted: result.outcome == .succeeded,
                                            detail: ([result.message] + result.details).joined(separator: "\n"))]
        }
    }

    static func clean(_ items: [SystemDataItem], moveToTrash: Bool) -> SystemDataCleanupReport {
        SystemDataCleaner().clean(items, allowedRoots: SystemDataCleaner.allowedRoots(SystemDataInspector().locations), moveToTrash: moveToTrash)
    }

    /// Deletes the chosen app caches. Each is read again first (`AppCaches.measure`): one that looks like data now stays. Then the cleaner's own checks, as for every cache: its app or tool not running, nothing open in
    /// it, renamed then deleted. A container's caches folder stays, emptied of all but macOS's own (`AppCaches.containerContents`):
    /// the cleaner may delete only inside the chosen containers' caches folders, and checks their apps by bundle identifier alone.
    static func cleanAppCaches(_ ids: [String], in snapshot: SystemDataSnapshot, now: Date = Date(),
                               home: String = FileManager.default.homeDirectoryForCurrentUser.path, cleaner: SystemDataCleaner = SystemDataCleaner(),
                               moveToTrash: Bool = false) -> SystemDataCleanupReport {
        let chosen = snapshot.report.appCaches.filter { ids.contains($0.id) }
        var skipped: [SystemDataCleanupResult] = []
        var items: [SystemDataItem] = []
        var containerItems: [SystemDataItem] = []
        var containerFolders: [String] = []
        let cleanup = SystemDataCleanup(kind: .deleteWhenNotRunning, description: "", command: nil)
        for var cache in chosen {
            guard let dates = AppCaches.measure(cache.path, now: now, skippingApple: cache.container != nil) else {
                var info = stat()
                let gone = lstat(cache.path, &info) != 0 && errno == ENOENT
                skipped.append(SystemDataCleanupResult(itemID: cache.id, deleted: false,
                    detail: gone ? loc("Already gone") : "The cache could not be read again.", alreadyGone: gone ? true : nil))
                continue
            }
            cache.lastChange = dates.lastChange
            cache.recentBytes = dates.recentBytes
            cache.dataLikeBytes = dates.dataLikeBytes
            // Read again: one that now looks like data stays. One in use may go: the user chose it, and the page said it comes back.
            guard AppCaches.outcome(cache, now: now) != .heldBack else {
                skipped.append(SystemDataCleanupResult(itemID: cache.id, deleted: false, detail: "It now holds media or documents."))
                continue
            }
            if let container = cache.container {
                // Only the caches folder of a third-party app's container, found again from its bundle identifier.
                guard let folder = AppCaches.containerCachesFolder(home: home, container: container), folder == cache.path else {
                    skipped.append(SystemDataCleanupResult(itemID: cache.id, deleted: false, detail: "Not a third-party app's caches folder."))
                    continue
                }
                let contents = AppCaches.containerContents(folder)
                guard !contents.isEmpty else {
                    skipped.append(SystemDataCleanupResult(itemID: cache.id, deleted: false, detail: "Nothing in it."))
                    continue
                }
                containerFolders.append(URL(fileURLWithPath: folder).standardizedFileURL.path)
                containerItems.append(SystemDataItem(id: cache.id, title: cache.title, kind: .appCache, paths: contents, bytes: cache.bytes, readable: true,
                                                     owners: cache.bundleIdentifiers.isEmpty ? [container] : cache.bundleIdentifiers, inUse: false,
                                                     cleanup: cleanup, notes: []))
                continue
            }
            // Its owner by folder name (a tool, a bundle identifier) and by the app's own name, so the running check finds either.
            var owners = [cache.name.hasSuffix(".ShipIt") ? String(cache.name.dropLast(".ShipIt".count)) : cache.name]
            if cache.title != owners[0] { owners.append(cache.title) }
            items.append(SystemDataItem(id: cache.id, title: cache.title, kind: .appCache, paths: [cache.path], bytes: cache.bytes, readable: true,
                                        owners: owners, inUse: false, cleanup: cleanup, notes: []))
        }
        var reports: [SystemDataCleanupReport] = []
        if !items.isEmpty {
            reports.append(cleaner.clean(items, allowedRoots: [URL(fileURLWithPath: home).appendingPathComponent("Library/Caches").standardizedFileURL.path],
                                         moveToTrash: moveToTrash))
        }
        if !containerItems.isEmpty {
            reports.append(cleaner.clean(containerItems, allowedRoots: containerFolders, ownersAreBundleIdentifiers: true, moveToTrash: moveToTrash))
        }
        return SystemDataCleanupReport(results: skipped + reports.flatMap(\.results),
                                       freeBytesBefore: reports.first?.freeBytesBefore, freeBytesAfter: reports.last?.freeBytesAfter)
    }

    /// Runs Homebrew's cleanup (`HomebrewCleanup`), unless Homebrew is busy: a cleanup then would delete what an install is unpacking.
    static func cleanHomebrew(_ brew: String, allDownloads: Bool) -> ActionResult {
        guard let processes = ProcessCheck.live.processes() else { return .failed(loc("Nothing was freed: MacSpace couldn't check which apps are open.")) }
        if HomebrewCleanup.isRunning(brew, processes: processes) { return .failed(loc("Homebrew is busy. Try again when it's done.")) }
        let before = DataVolume.freeBytes()
        let run = HomebrewCleanup.clean(brew, allDownloads: allDownloads)
        let freed = measuredFreed(before, DataVolume.freeBytes())
        var details = ["brew cleanup\(allDownloads ? " --prune=all" : "") with HOMEBREW_NO_AUTOREMOVE, HOMEBREW_NO_AUTO_UPDATE and HOMEBREW_NO_ANALYTICS."]
        if let reported = run.freed { details.append("Homebrew reported \(ByteFormat.string(reported)).") }
        guard run.succeeded else {
            if let error = run.error { details.append(error) }
            return ActionResult(outcome: .failed, message: loc("Homebrew's cleanup failed"), details: details, refresh: true)
        }
        return .succeeded(freedMessage(freed ?? run.freed), details: details, freedBytes: freed)
    }

    static func cleanReports(_ plan: CleanupPlan, moveToTrash: Bool) -> ActionResult {
        let directories = DiagnosticReportCleaner.standardDirectories(home: FileManager.default.homeDirectoryForCurrentUser)
        let result = DiagnosticReportCleaner(directories: directories).execute(plan, moveToTrash: moveToTrash)
        let details = result.failed.map { "\($0.key): \($0.value)" }
        let failed = result.deleted.isEmpty && !result.failed.isEmpty
        let message = moveToTrash && !result.deleted.isEmpty ? loc("Moved to Trash") : freedMessage(result.freedBytes)
        return ActionResult(outcome: failed ? .failed : .succeeded,
                            message: failed ? loc("Couldn't free it") : message,
                            details: details, freedBytes: result.freedBytes)
    }

    /// The helper's cleaners (`SystemDataPrivilegedOperations`): each finds its own files and takes no path. What the user got is
    /// measured on the volume immediately; the cleaner's own before and after stand in when the volume cannot be read.
    static func viaHelper<Result: HelperCleanup>(_ operation: String, _ channel: (any PrivilegedChannel)?, as _: Result.Type,
                                                 done: (Result) -> Void = { _ in }) async -> ActionResult {
        guard let channel else { return .failed(loc("Install the helper in Settings")) }
        let before = DataVolume.freeBytes()
        let result: Result
        do { result = try await channel.perform(Result.self, operation: operation) }
        catch { return .failed(loc("Couldn't free it"), details: [error.localizedDescription]) }
        guard result.executed else { return .failed(loc("Couldn't free it"), details: result.error.map { [$0] } ?? []) }
        done(result)
        let measured = measuredFreed(before, DataVolume.freeBytes())
        return ActionResult(outcome: result.error == nil ? .succeeded : .needsAttention, message: freedMessage(measured ?? result.reported),
                            details: result.summary + (result.error.map { [$0] } ?? []), freedBytes: measured)
    }

    /// The unified log, with Apple's own `log erase` (`UnifiedLogCleaner`). Scheduled erasure requires the nonrecoverable opt-in;
    /// troubleshooting history goes for good. What is left after it is no erase's to free (`SystemLogFloor`).
    static func eraseUnifiedLog(_ channel: (any PrivilegedChannel)?) async -> ActionResult {
        await viaHelper(SystemDataPrivilegedOperations.eraseUnifiedLog, channel, as: UnifiedLogResult.self) { result in
            if let after = result.bytesAfter { SystemLogFloor.save(after) }
        }
    }

    /// Empties the Trash of the home folder, as the Finder's Empty Trash does: every item in it is deleted for good. Reading the Trash
    /// needs Full Disk Access, without which the page shows no Trash row. An item the Finder locked, or one another account owns,
    /// stays, and the result says how many.
    static func emptyTrash(trash: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"),
                           fileManager: FileManager = .default) -> ActionResult {
        let root: ReviewedDirectoryRemoval.CleanupRoot
        let targets: [ReviewedDirectoryRemoval.Target]
        do { root = try .init(trash.path); targets = try root.targets() }
        catch { return .failed(loc("Couldn't free it"), details: ["The Trash could not be safely read."]) }
        guard !targets.isEmpty else { return .failed(loc("Already gone")) }
        let before = DataVolume.freeBytes()
        var removed = 0
        var kept: [String] = []
        for target in targets {
            do {
                try root.validate()
                let plan = try ReviewedDirectoryRemoval.prepareCleanup([target], within: [trash.path])
                try root.validate(); try plan.remove(at: 0); removed += 1
            } catch { kept.append("\(target.path): \(error.localizedDescription)") }
        }
        let freed = measuredFreed(before, DataVolume.freeBytes())
        var details = ["Deleted \(removed) item(s) from the Trash."]
        if !kept.isEmpty { details.append("Kept \(kept.count) item(s) that could not be deleted (locked, or another account's): " + kept.joined(separator: "; ")) }
        guard removed > 0 else { return ActionResult(outcome: .failed, message: loc("Couldn't free it"), details: details, refresh: true) }
        return ActionResult(outcome: kept.isEmpty ? .succeeded : .needsAttention, message: freedMessage(freed), details: details, freedBytes: freed)
    }

    /// macOS is asked again right before; if it keeps them, again in the background, and the page reads the Mac again once it lets
    /// them go (`PurgeRun`).
    static func purgeAssets(store: SystemDataStore) -> ActionResult {
        let outcome = PurgeRun(service: CacheDeleteService.mobileAsset).run { freed in
            // macOS let them go later, when asked again in the background.
            CleanupHistory.shared.record(moduleID: Self.moduleID, moduleName: "System Data", freedBytes: freed, trigger: .background,
                                         summary: loc("Unused system assets"))
            await store.invalidate()
        }
        return PurgeRun.result(outcome, what: "unused system assets")
    }

    static func releaseUnusedModels(store: SystemDataStore) -> ActionResult {
        let result = AssetModelCleanup.clean(.released) { freed in
            CleanupHistory.shared.record(moduleID: Self.moduleID, moduleName: "System Data", freedBytes: freed,
                                         trigger: .background, summary: loc("Unused system assets"))
            await store.reconcileAssets()
        }
        if let error = result.error {
            return ActionResult(outcome: .needsAttention, message: PurgeRun.failedMessage, details: [error] + result.owners.details)
        }
        return .succeeded(result.owners.pending ? PurgeRun.laterMessage : PurgeRun.freedMessage(result.freedBytes),
                          details: result.owners.details, freedBytes: result.freedBytes)
    }

    static func measuredFreed(_ before: UInt64?, _ after: UInt64?) -> UInt64? {
        guard let before, let after else { return nil }
        return after > before ? after - before : 0
    }

    /// Unknown free space is a completed operation, never a claim that nothing was freed.
    static func freedMessage(_ freed: UInt64?) -> String { freed.map(PurgeRun.freedMessage) ?? loc("All done") }
}

/// What the helper's cleaners answer, for `SystemDataModule.viaHelper`.
protocol HelperCleanup: Decodable {
    var executed: Bool { get }
    var error: String? { get }
    /// What the cleaner measured it removed, when the volume cannot say.
    var reported: UInt64? { get }
    /// What it did, for the result's details.
    var summary: [String] { get }
}

private func shrink(_ before: UInt64?, _ after: UInt64?) -> UInt64? {
    SystemDataModule.measuredFreed(after, before)
}

extension VersionStoreResult: HelperCleanup {
    var reported: UInt64? { shrink(bytesBefore, bytesAfter) }
    var summary: [String] {
        ["Removed \(removedEntries) item(s) from the store; it went from \(ByteFormat.string(bytesBefore ?? 0)) to \(ByteFormat.string(bytesAfter ?? 0))."]
    }
}

extension StagedUpdateResult: HelperCleanup {
    var reported: UInt64? { shrink(bytesBefore, bytesAfter) }
    var summary: [String] { [] }
}

extension WallpaperDownloadResult: HelperCleanup {
    var reported: UInt64? { removedBytes }
    var summary: [String] {
        var lines = ["Removed \(removedFiles) unfinished download(s) from \(folders) folder(s), \(ByteFormat.string(removedBytes)) on disk."]
        if keptRecentFiles > 0 { lines.append("Kept \(keptRecentFiles) download(s) newer than \(WallpaperDownloadCleaner.retentionDays) days.") }
        if refusedEntries > 0 { lines.append("Refused \(refusedEntries) item(s) that are not regular files.") }
        return lines
    }
}

extension UnifiedLogResult: HelperCleanup {
    var reported: UInt64? { shrink(bytesBefore, bytesAfter) }
    var summary: [String] {
        ["log erase --all\(prunedFormatStrings ? " and --uuidtext" : ""): the log went from \(ByteFormat.string(bytesBefore ?? 0)) to \(ByteFormat.string(bytesAfter ?? 0))."]
    }
}

extension SymbolicationCacheResult: HelperCleanup {
    var reported: UInt64? { shrink(bytesBefore, bytesAfter) }
    var summary: [String] {
        ["Removed \(removedEntries) item(s); the cache went from \(ByteFormat.string(bytesBefore ?? 0)) to \(ByteFormat.string(bytesAfter ?? 0))."]
            + (daemonStopped ? ["coresymbolicationd was stopped; macOS starts it again when it is needed."] : [])
    }
}

extension SystemDataCleanupResult {
    var summary: String {
        let label = Self.displayLabel(for: itemID)
        if movedToTrash == true { return "\(label): \(detail)" }
        return deleted ? "\(label): \(detail)" : "\(label): \(detail)"
    }

    private static func displayLabel(for id: String) -> String {
        for prefix in ["appcache:", "containercache:", "supportcache:", "usercache:", "clone:", "dev:"] where id.hasPrefix(prefix) {
            return AppNames.display(String(id.dropFirst(prefix.count)))
        }
        return AppNames.display(id)
    }
}

extension SystemDataCleanupReport {
    var actionResult: ActionResult {
        if results.contains(where: \.changed), results.filter(\.changed).allSatisfy({ $0.movedToTrash == true }) {
            return .succeeded(loc("Moved to Trash"), details: results.map(\.summary), freedBytes: 0)
        }
        let freed = SystemDataModule.measuredFreed(freeBytesBefore, freeBytesAfter)
        return ActionResult(outcome: results.contains(where: \.changed) ? .succeeded : .failed,
                            message: results.contains(where: \.changed) ? SystemDataModule.freedMessage(freed) : loc("Couldn't free it"),
                            details: results.map(\.summary), freedBytes: freed)
    }
}
