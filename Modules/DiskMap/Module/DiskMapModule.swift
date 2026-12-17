import AppKit
import Foundation
import MacSpaceDiskMapPrivileged
import MacSpacePlatform
import MacSpaceSdk

@objc(MacSpaceDiskMapEntry)
public final class DiskMapEntry: MacSpaceModuleEntry, @unchecked Sendable {
    public override func makeModule() -> any MacSpaceModule { DiskMapModule() }
}
private var moduleBundle: Bundle { Bundle(for: DiskMapEntry.self) }
func loc(_ value: String.LocalizationValue) -> String { String(localized: value, bundle: moduleBundle) }

private final class DiskRemovalBatch: @unchecked Sendable {
    private let lock = NSLock()
    private var finished: Set<String> = []
    func record(_ ids: [String]) { lock.withLock { finished.formUnion(ids) } }
    var ids: Set<String> { lock.withLock { finished } }
}

actor DiskInventory {
    private let loader: @Sendable (DiskIndex, DiskApplications?, @escaping LoadProgressSink) -> DiskApplications
    private let receiptCacheURL: URL?
    private var receiptCacheLoaded = false
    private var savedReceipts: AppReceiptCatalog?
    init(receiptCache: URL? = nil, progressiveLoader: @escaping @Sendable (DiskIndex, DiskApplications?, @escaping LoadProgressSink) -> DiskApplications = DiskApplications.read) {
        loader = progressiveLoader; receiptCacheURL = receiptCache
    }
    init(receiptCache: URL? = nil, loader: @escaping @Sendable (DiskIndex, DiskApplications?) -> DiskApplications) {
        self.loader = { index, previous, progress in
            let result = loader(index, previous); progress(1); return result
        }
        receiptCacheURL = receiptCache
    }
    private var revision: UInt64?
    private var apps: DiskApplications?
    private struct Reading { var id: UInt64; var revision: UInt64; var task: Task<DiskApplications, Never>; var progress: LoadProgressRelay }
    private var flight: Reading?
    private var generation: UInt64 = 0
    func browsing(_ index: DiskIndex, progress: LoadProgressSink? = nil, ready: @escaping @Sendable (DiskApplications) async -> Void) async -> DiskApplications {
        let result = await read(index, progress: progress)
        if active { await ready(result) }
        return result
    }
    private var active = true
    func setActive(_ value: Bool) async {
        active = value
        if !value {
            let pending = flight
            pending?.task.cancel(); flight = nil
            _ = await pending?.task.value
        }
    }
    func invalidate() { revision = nil; apps?.catalogRevision = nil }
    func passive() -> DiskApplications { apps ?? DiskApplications() }
    func navigation(_ index: DiskIndex) async -> DiskApplications {
        // Navigation uses the catalog already presented by the module, including during byte-only updates.
        // Invalidation clears revision; destructive execution below still obtains and validates fresh evidence.
        if revision != nil, let apps { return apps }
        return await read(index)
    }
    func measurements(_ value: DiskApplications, index: DiskIndex) -> DiskApplications {
        let measured = value.remeasured(index)
        if revision == index.revision, apps?.catalogReadAt == value.catalogReadAt { apps = measured }
        return measured
    }
    func read(_ index: DiskIndex, force: Bool = false, progress: LoadProgressSink? = nil) async -> DiskApplications {
        guard active else { return apps ?? DiskApplications() }
        if force, let pending = flight {
            let result = await pending.task.value
            if flight?.id == pending.id { apps = result; revision = pending.revision; flight = nil }
        }
        if !force, revision == index.revision, let apps { progress?(1); return apps }
        let pending: Reading
        if let flight { pending = flight }
        else {
            var previous = force ? nil : apps
            if !receiptCacheLoaded {
                savedReceipts = receiptCacheURL.flatMap { DiskReceiptCache.read($0) }
                receiptCacheLoaded = true
            }
            if !force, previous == nil, index.catalogRevision != nil, let savedReceipts {
                var seed = DiskApplications()
                // Historical manifests are reused only after the adapter validates current plist/BOM stamps.
                // No app signatures, classifications, ownership decisions or removal plans are cached here.
                seed.receipts = savedReceipts
                previous = seed
            }
            let loader = self.loader, previousForRead = previous
            let reports = LoadProgressRelay()
            generation += 1
            pending = Reading(id: generation, revision: index.revision,
                task: Task.detached(priority: Task.currentPriority) {
                    let result = autoreleasepool { loader(index, previousForRead, { reports.report($0) }) }
                    reports.report(1)
                    return result
                }, progress: reports)
            flight = pending
        }
        if let progress { pending.progress.attach(progress) }
        let result = await pending.task.value
        guard active, !pending.task.isCancelled else { return apps ?? result }
        if flight?.id == pending.id {
            apps = result; revision = pending.revision; flight = nil
            if result.receipts != savedReceipts, let receiptCacheURL {
                DiskReceiptCache.save(result.receipts, to: receiptCacheURL)
                savedReceipts = result.receipts
            }
        }
        if pending.revision != index.revision { return await read(index, progress: progress) }
        return result
    }
}
public struct DiskMapModule: MacSpaceModule, ModulePresentationReading {
    private var sessionObserver: MetadataSession.Observation?
    private let store: DiskStore
    private let inventory: DiskInventory
    public init() {
        let store = DiskStore()
        self.store = store; inventory = DiskInventory(receiptCache: store.receiptCacheURL)
        sessionObserver = MetadataSession.shared.onLock { Task { await store.suspendProtectedStorage() } }
    }
    init(store: DiskStore, inventory: DiskInventory? = nil) {
        self.store = store
        self.inventory = inventory ?? DiskInventory(receiptCache: store.receiptCacheURL)
    }
    private func browsing(_ index: DiskIndex, progress: @escaping LoadProgressSink = { _ in }) async -> DiskApplications {
        let apps = await inventory.browsing(index, progress: { progress(0.85 * $0) }) { [store] apps in
            await store.recordOwnership(apps)
            progress(0.95)
        }
        let measured = await inventory.measurements(apps, index: store.navigation().index)
        progress(1)
        return measured
    }
    public func setActive(_ active: Bool) async { await store.setActive(active); await inventory.setActive(active) }
    public func prepareForUninstall(context: ModuleContext) async -> ActionResult {
        await inventory.setActive(false)
        do { try await store.prepareForUninstall(); return .succeeded("") }
        catch { return .failed(error.localizedDescription) }
    }
    public func invalidate() async { await inventory.invalidate(); await store.invalidate() }
    public func invalidate(pageID: String?, context: ModuleContext) async {
        if let id = pageID, let request = DiskBrowseRequest(id: id.hasPrefix("focus:") ? String(id.dropFirst(6)) : id) {
            await store.mark([request.folder], recursive: true)
        } else if let id = pageID, id.hasPrefix("folder:") {
            await store.mark([String(id.dropFirst(7))], recursive: true)
        } else { await invalidate() }
    }
    public func tile(context: ModuleContext) async -> Tile {
        await tile(context: context, progress: { _ in })
    }
    public func tile(context: ModuleContext, progress: @escaping LoadProgressSink) async -> Tile {
        let snapshot = await store.view(progress: { progress(0.9 * $0) })
        // Home warms the same inventory that a first page needs, without building an unused screen.
        // Both callers join DiskInventory's single flight; unchanged catalog revisions reuse discovery.
        _ = await browsing(snapshot.index, progress: { progress(0.9 + 0.09 * $0) })
        await store.prepareNavigation()
        let completed = await store.navigation()
        let tile = DiskMapScreenBuilder.tile(completed.index, files: completed.files)
        progress(1)
        return tile
    }
    public func screen(context: ModuleContext) async -> Screen {
        await screen(context: context, progress: { _ in })
    }
    public func presentation(context: ModuleContext, progress: @escaping LoadProgressSink) async -> ModulePresentation {
        let snapshot = await store.view(progress: { progress(0.9 * $0) })
        let apps = await browsing(snapshot.index, progress: { progress(0.9 + 0.09 * $0) })
        await store.prepareNavigation()
        let completed = await store.navigation()
        let value = ModulePresentation(tile: DiskMapScreenBuilder.tile(completed.index, files: completed.files),
                                       screen: DiskMapScreenBuilder.screen(completed.index, apps: apps, files: completed.files))
        progress(1)
        return value
    }
    public func screen(context: ModuleContext, progress: @escaping LoadProgressSink) async -> Screen {
        let snapshot = await store.view(progress: { progress(0.9 * $0) })
        let apps = await browsing(snapshot.index, progress: { progress(0.9 + 0.09 * $0) })
        await store.prepareNavigation()
        let completed = await store.navigation()
        let screen = DiskMapScreenBuilder.screen(completed.index, apps: apps, files: completed.files)
        progress(1)
        return screen
    }
    public func status(context: ModuleContext) async -> (tile: Tile, screen: Screen)? {
        guard let snapshot = await store.statusView() else { return nil }
        let apps = await inventory.passive()
        guard apps.catalogReadAt != .distantPast else { return nil }
        return (DiskMapScreenBuilder.tile(snapshot.index, files: snapshot.files),
                DiskMapScreenBuilder.screen(snapshot.index, apps: apps, files: snapshot.files))
    }
    public func page(id: String, context: ModuleContext) async -> Screen? { await page(id: id, context: context, progress: { _ in }) }
    public func page(id: String, context: ModuleContext, progress: @escaping LoadProgressSink) async -> Screen? {
        if let request = ActionPageRequest(pageID: id) {
            if request.destination == DiskFileReview.destination {
                let page = await fileReview(parameters: request.parameters, moveToTrash: context.prefersTrash)
                progress(1)
                return page
            }
            guard request.destination == DiskUninstallBatch.reviewDestination else { return nil }
            let index = await store.navigation().index
            // Review is navigation over the already presented catalog. Destructive execution below
            // still forces a fresh inventory and validates every original app/data identity.
            let apps = await inventory.passive()
            guard let plans = DiskUninstallBatch.reviewedPlans(request.parameters),
                  let selected = DiskUninstallBatch.reviewApps(plans, apps: apps) else { return nil }
            let page = DiskMapScreenBuilder.uninstallReview(index, selected: selected, apps: apps, moveToTrash: context.prefersTrash)
            progress(1)
            return page
        }
        if let request = SelectionBulkRequest(pageID: id) {
            let bulk: SelectionBulk
            do { bulk = try await store.selection(request) }
            catch {
                var selection = DiskMapScreenBuilder.fileSelection([])
                if let token = request.token { selection.bulk = try? await store.selectionSummary(token: token) }
                if selection.bulk == nil { selection.bulk = .init(token: "", count: 0, bytes: 0, checked: []) }
                selection.bulk?.unavailableReason = error.localizedDescription
                return Screen(title: loc("Large files"), widgets: [], selection: selection)
            }
            var selection = DiskMapScreenBuilder.fileSelection([])
            selection.bulk = bulk
            return Screen(title: loc("Large files"), widgets: [], selection: selection)
        }
        if id.hasPrefix("focus:"), let request = DiskBrowseRequest(id: String(id.dropFirst(6))) {
            let snapshot = await store.navigation(folder: request.folder)
            guard snapshot.index.contains(request.folder, below: snapshot.index.root), snapshot.index.directories[request.folder] != nil else { return nil }
            let direct = await store.folderFiles(request.folder, includeSmaller: request.focusPath == nil || request.includeSmaller, focusPath: request.focusPath)
            let apps = await inventory.passive()
            var screen = DiskMapScreenBuilder.screen(snapshot.index, apps: apps, folder: request.folder, files: snapshot.files, direct: direct)
            if request.folder == snapshot.index.root, let direct { screen.widgets += DiskMapScreenBuilder.browsePage(direct).widgets }
            return screen
        }
        if let request = DiskBrowseRequest(id: id) {
            let snapshot = await store.navigation()
            guard snapshot.index.contains(request.folder, below: snapshot.index.root) else { return nil }
            guard let files = await store.browse(request, progress: progress) else { return nil }
            if request.inFolder {
                let folder = await store.navigation(folder: request.folder)
                return DiskMapScreenBuilder.screen(folder.index, apps: await inventory.passive(), folder: request.folder, files: folder.files, direct: files)
            }
            return DiskMapScreenBuilder.browsePage(files)
        }
        if id.hasPrefix("folder:") || id.hasPrefix("large:") {
            let path = String(id.dropFirst(id.hasPrefix("folder:") ? 7 : 6))
            let snapshot = await store.navigation(folder: path)
            guard snapshot.index.contains(path, below: snapshot.index.root), snapshot.index.directories[path] != nil else { return nil }
            let files = await store.folderFiles(path)
            return DiskMapScreenBuilder.screen(snapshot.index, apps: await inventory.passive(), folder: path, files: snapshot.files, direct: files)
        }
        let snapshot = await store.navigation(), index = snapshot.index
        if id == "apps" || id.hasPrefix("apps:") {
            let prefix = "apps:"
            var folder: String?
            if id.hasPrefix(prefix) {
                guard let data = Data(base64Encoded: String(id.dropFirst(prefix.count))), let path = String(data: data, encoding: .utf8),
                      FileReviewPolicy.applicationsFolder(path) else { return nil }
                folder = path
            }
            let apps = await inventory.navigation(index)
            return DiskMapScreenBuilder.appsPage(index, apps: apps, folder: folder)
        }
        if id.hasPrefix("uninstall-review:"), let data = Data(base64Encoded: String(id.dropFirst("uninstall-review:".count))), let path = String(data: data, encoding: .utf8) {
            let apps = await inventory.navigation(index)
            guard let app = apps.apps.first(where: { $0.owner.path == path && $0.classification == .installedUser && $0.removable }) else { return nil }
            return DiskMapScreenBuilder.uninstallReview(index, app: app, apps: apps, moveToTrash: context.prefersTrash)
        }
        if id.hasPrefix("app:"), let data = Data(base64Encoded: String(id.dropFirst(4))), let path = String(data: data, encoding: .utf8) {
            let apps = await browsing(index)
            guard let app = apps.apps.first(where: { $0.owner.path == path && $0.classification == .installedUser && $0.removable }) else { return nil }
            return DiskMapScreenBuilder.uninstallReview(index, app: app, apps: apps, moveToTrash: context.prefersTrash)
        }
        if id == "app-data-review" { return DiskMapScreenBuilder.leftoversPage(await inventory.navigation(index), moveToTrash: context.prefersTrash) }
        return nil
    }

    private func fileReview(parameters: [String: String], moveToTrash: Bool) async -> Screen {
        do {
            if let id = parameters["id"], let reviewed = parameters["reviewed"] {
                let index = await store.navigation().index
                guard let files = await store.selectedFiles([id], folder: index.root, reviewed: [id: reviewed],
                    origins: parameters["origin"].map { [id: $0] } ?? [:]), let file = files.first, files.count == 1 else {
                    return DiskFileReview.unavailable(loc("Selected files changed or are unavailable. Review your selection again."))
                }
                return DiskFileReview.single(file, parameters: parameters.merging(["trash": moveToTrash ? "1" : "0"]) { _, updated in updated })
            }
            let token: String
            if let existing = parameters["selectionToken"] { token = existing }
            else {
                let ids = Selection.ids(parameters["ids"])
                guard !ids.isEmpty,
                      let encoded = parameters["reviewed"],
                      let reviewed = try? JSONDecoder().decode([String: String].self, from: Data(encoded.utf8)) else {
                    return DiskFileReview.unavailable(loc("No files are selected."))
                }
                let origins = parameters["origins"].flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
                token = try await store.selection(.init(ids: ids, reviewed: reviewed, origins: origins)).token
            }
            try await store.retainSelectionReview(token: token)
            let files = try await store.selectionFiles(token: token, after: parameters["after"] ?? "")
            let bulk = try await store.selection(.init(token: token, operation: "membership", visible: files.map { DiskFileRemoval.id($0.path) }))
            var next: String?
            if let last = files.last, try await !store.selectionFiles(token: token, after: last.path, limit: 1).isEmpty {
                next = ActionPageRequest(destination: DiskFileReview.destination,
                    parameters: ["selectionToken": token, "after": last.path]).pageID
            }
            return DiskFileReview.screen(files: files, bulk: bulk, next: next, moveToTrash: moveToTrash)
        } catch { return DiskFileReview.unavailable(error.localizedDescription) }
    }
    /// Fresh metadata establishes eligibility; every removal keeps the frozen selection's original identity and proof.
    static func reviewedSelection(_ current: [DiskFile], original: [DiskFile]) -> [DiskFile]? {
        guard !original.isEmpty, current.count == original.count else { return nil }
        let live = Dictionary(current.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let paths = Set(original.map(\.path))
        guard live.count == original.count, paths.count == original.count else { return nil }
        for file in original {
            guard let now = live[file.path], DiskMapScreenBuilder.selectable(now),
                  let identity = file.identity, now.identity == identity else { return nil }
            if let proof = file.duplicateVerification {
                guard proof.path == file.path, proof.identity == identity else { return nil }
            }
        }
        return original
    }

    private func removeSelection(token: String, index: DiskIndex, moveToTrash: Bool,
                                 progress: @escaping ProgressSink) async -> (ActionResult, SelectionBulk?) {
        var remaining: SelectionBulk?
        var removed: UInt64 = 0, removedBytes: UInt64 = 0, failures: UInt64 = 0
        var details: [String] = []
        var pendingRemoved: [String] = []
        var result: ActionResult
        do {
            try await store.pinSelection(token: token)
            let snapshot = try await store.selectionSummary(token: token)
            remaining = snapshot
            guard snapshot.count > 0 else { throw DiskDatabase.Failure(message: loc("No files are selected.")) }
            var after = "", reviewed: UInt64 = 0
            // Validate the complete immutable inventory before the first mutation, without retaining it in memory.
            while true {
                try Task.checkCancellation()
                let files = try await store.selectionFiles(token: token, after: after)
                guard let last = files.last else { break }
                let ids = Set(files.map { DiskFileRemoval.id($0.path) })
                guard last.path > after, let current = await store.selectedFiles(ids, folder: index.root),
                      let original = Self.reviewedSelection(current, original: files) else {
                    throw DiskDatabase.Failure(message: loc("Files changed. Reopen the list and review your selection again."))
                }
                let verified = try await store.resolveSelection(original, token: token)
                guard try await Task.detached(priority: .utility, operation: {
                    guard original.allSatisfy({ DiskFileRemoval.canDelete($0.path) }),
                          OpenFileUse.inspect(Set(original.map(\.path))).isEmpty else { return false }
                    for proof in verified.compactMap(\.duplicateVerification) { if try !proof.verify() { return false } }
                    return true
                }).value else { throw DiskDatabase.Failure(message: loc("Selected files changed or are open. Review them again.")) }
                try await store.recordPreflight(verified, token: token)
                reviewed += UInt64(files.count); after = last.path
                progress(.init(fraction: 0.5 * Double(reviewed) / Double(snapshot.count), message: loc("Reviewing selected files")))
            }
            guard reviewed == snapshot.count else { throw DiskDatabase.Failure(message: loc("The selection changed. Review the files again.")) }
            after = ""
            var processed: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let files = try await store.selectionFiles(token: token, after: after)
                guard let last = files.last else { break }
                let completed = DiskRemovalBatch(), offset = processed
                let ids = Set(files.map { DiskFileRemoval.id($0.path) })
                guard let current = await store.selectedFiles(ids, folder: index.root),
                      let original = Self.reviewedSelection(current, original: files) else { throw DiskDatabase.Failure(message: loc("Selected files changed or are unavailable. Review your selection again.")) }
                let resolved = try await store.executionFiles(original, token: token)
                guard let removal = DiskFileRemoval.execute(ids: ids, folder: index.root,
                    index: index, files: resolved, confirmedMoveToTrash: moveToTrash, progress: { update in
                        completed.record(update.finished)
                        progress(.init(fraction: 0.5 + 0.5 * (Double(offset) + (update.fraction ?? 0) * Double(files.count)) / Double(snapshot.count),
                            message: update.message, finished: update.finished))
                    }) else { throw DiskDatabase.Failure(message: loc("This file cannot be deleted here.")) }
                let finished = completed.ids
                let paths = files.filter { finished.contains(DiskFileRemoval.id($0.path)) }.map(\.path)
                removed += UInt64(paths.count); removedBytes += removal.removedBytes; failures += UInt64(files.count - paths.count)
                details += removal.failures.prefix(max(0, 20 - details.count))
                await store.mark(removal.targets)
                if !paths.isEmpty {
                    pendingRemoved = paths
                    try await store.recordSelectionRemoved(token: token, paths: paths)
                    pendingRemoved = []
                }
                processed += UInt64(files.count); after = last.path
            }
            if failures > UInt64(details.count) { details.append(failures == 1 ? loc("1 file could not be removed.") : loc("\(Int(clamping: failures)) files could not be removed.")) }
            result = ActionResult(outcome: failures == 0 ? .succeeded : .needsAttention,
                message: failures == 0 ? loc("Freed selected files") : loc("Some files could not be removed"), details: details)
        } catch {
            result = ActionResult(outcome: removed == 0 ? .failed : .needsAttention,
                message: removed == 0 ? loc("Couldn’t remove the selected files") : loc("Some files could not be removed"),
                details: details + [error.localizedDescription])
        }
        // Record batches cheaply; derive the remaining immutable snapshot once, including on cancellation or partial failure.
        if removed > 0 {
            do { remaining = try await store.selectionAfterRemoving(token: token, paths: pendingRemoved) }
            catch {
                remaining = nil
                result.outcome = .needsAttention
                result.details.append(error.localizedDescription)
            }
        }
        result.removedBytes = removedBytes
        await store.unpinSelection(token: token)
        return (result, remaining)
    }

    public func perform(_ request: ActionRequest, context: ModuleContext, progress: @escaping ProgressSink) async -> ActionResult {
        do { try MetadataKeys.requireAvailable(); _ = try MetadataKeys.key(.inventory, create: false) }
        catch { await store.suspendProtectedStorage(); return .failed(error.localizedDescription) }
        await store.resumeProtectedStorageIfAvailable()

        do { for key in ["ids", "all"] { _ = try Selection.decodeIDs(request.parameters[key]) } }
        catch { return .failed(loc("Selected cleanup items changed. Review your selection again.")) }

        let moveToTrash = request.moveToTrash ?? context.prefersTrash
        let fileRemoval = ["freeFiles", "freeDuplicates", "deleteGraphFile", "deleteFolder", "freeUnmatchedData"].contains(request.actionID)
        if fileRemoval || ["uninstall", "uninstallSelected"].contains(request.actionID),
           (request.parameters["trash"] != (moveToTrash ? "1" : "0") || moveToTrash != context.prefersTrash) {
            return .init(outcome: .needsAttention, message: loc("Selected cleanup items changed. Review your selection again."), refresh: true)
        }
        let index = await store.snapshot()
        let before = DataVolume.freeBytes()
        var result: ActionResult
        var remainingSelection: SelectionBulk?
        switch request.actionID {
        case "deleteFolder":
            guard let path = request.parameters["path"], index.contains(path, below: index.root),
                  let encoded = request.parameters["reviewed"],
                  let expected = try? JSONDecoder().decode(ReviewedDirectoryRemoval.Identity.self, from: Data(encoded.utf8)) else {
                return .failed(loc("Reopen the list and review your selection again."))
            }
            let apps = await inventory.read(index, force: true)
            await store.recordOwnership(apps)
            guard await store.canRemoveDirectory(path) else { return .failed(loc("This folder cannot be deleted here.")) }
            do {
                progress(.init(message: loc("Freeing space")))
                let removed = try DiskDirectoryRemoval.remove(path, expected: expected, moveToTrash: moveToTrash)
                await store.mark([path], recursive: true)
                progress(.init(fraction: 1, message: loc("Freeing space"), finished: [DiskMapScreenBuilder.folderID(path), path]))
                result = ActionResult(outcome: .succeeded, message: loc("Deleted folder"), removedBytes: removed)
            } catch {
                await store.mark([path], recursive: true)
                result = ActionResult(outcome: .needsAttention, message: loc("Couldn’t delete the folder"), details: [error.localizedDescription])
            }
        case "deleteGraphFile":
            guard let id = request.parameters["id"], let reviewed = request.parameters["reviewed"] else {
                return .failed(loc("Reopen the list and review your selection again."))
            }
            // A graph deletes one reviewed target, independently of the page's retained batch selection.
            guard let files = await store.selectedFiles([id], folder: index.root, reviewed: [id: reviewed],
                origins: request.parameters["origin"].map { [id: $0] } ?? [:]), files.count == 1 else {
                return .failed(loc("Selected files changed or are unavailable. Review your selection again."))
            }
            do {
                if let proof = files.first?.duplicateVerification, try !proof.verify() {
                    return .failed(loc("Selected files changed or are unavailable. Review your selection again."))
                }
            } catch { return .failed(error.localizedDescription) }
            guard let removal = DiskFileRemoval.execute(ids: [id], folder: index.root, index: index, files: files,
                confirmedMoveToTrash: moveToTrash, progress: progress) else {
                return .failed(loc("This file cannot be deleted here."))
            }
            await store.mark(removal.targets)
            result = ActionResult(outcome: removal.failures.isEmpty ? .succeeded : .needsAttention,
                message: removal.failures.isEmpty ? loc("Freed selected files") : loc("Some files could not be removed"),
                details: removal.failures, removedBytes: removal.removedBytes)
        case "freeFiles", "freeDuplicates":
            guard let token = request.parameters["selectionToken"] else { return .failed(loc("Reopen the list and review your selection again.")) }
            (result, remainingSelection) = await removeSelection(token: token, index: index, moveToTrash: moveToTrash, progress: progress)
        case "freeUnmatchedData":
            let apps = await inventory.read(index, force: true)
            guard let ids = try? Selection.decodeIDs(request.parameters["ids"]),
                  let removal = DiskUnmatchedRemoval.execute(ids: Set(ids), candidates: apps.reviewableLeftovers, moveToTrash: moveToTrash, progress: progress) else {
                return .init(outcome: .needsAttention, message: loc("Selected cleanup items changed. Review your selection again."), refresh: true)
            }
            await store.mark(removal.targets.map { DiskApplications.measuredPath($0, index: index) }, recursive: true)
            result = ActionResult(outcome: removal.failures.isEmpty ? .succeeded : .needsAttention,
                                  message: removal.failures.isEmpty ? loc("Freed selected files") : loc("Some app data could not be removed"),
                                  details: removal.failures, removedBytes: removal.removedBytes)
        case "uninstall", "uninstallSelected":
            progress(.init(fraction: 0.02, message: loc("Uninstalling")))
            let apps = await inventory.read(index, force: true, progress: { fraction in
                progress(.init(fraction: 0.02 + 0.18 * fraction, message: loc("Uninstalling")))
            })
            let reviewedPlans: [AppRemovalPlan]
            if request.actionID == "uninstall", let text = request.parameters["plan"], text.utf8.count <= 1_048_576,
               let plan = try? JSONDecoder().decode(AppRemovalPlan.self, from: Data(text.utf8)),
               plan.owner.path == request.parameters["app"], plan.owner.identifier == request.parameters["identifier"] { reviewedPlans = [plan] }
            else if request.actionID == "uninstallSelected", let text = request.parameters["plans"], text.utf8.count <= 1_048_576,
                    let selected = try? JSONDecoder().decode([AppRemovalPlan].self, from: Data(text.utf8)) { reviewedPlans = selected }
            else { return .failed(loc("App ownership changed. Reopen the app list and review it again.")) }
            guard let plans = DiskUninstallBatch.selectedPlans(reviewedPlans, parameters: request.parameters) else {
                return .failed(loc("Select an app to uninstall."))
            }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let selectedApps: [DiskApplication]
            do {
                selectedApps = try await Task.detached(priority: .userInitiated) {
                    try DiskUninstallBatch.validate(plans, apps: apps, home: home, running: [], progress: { fraction in
                        progress(.init(fraction: 0.20 + 0.15 * fraction, message: loc("Uninstalling")))
                    })
                }.value
            }
            catch {
                return .init(outcome: .needsAttention, message: loc("Selected cleanup items changed. Review your selection again."), refresh: true)
            }
            guard let helper = context.privileged else { return .failed(loc("Install the helper in Settings")) }
            var selected = Set(Selection.ids(request.parameters["ids"]))
            if request.parameters["selectApps"] == "1" { selected.subtract(reviewedPlans.map { $0.owner.path }) }
            guard selected.count <= 32 else { return .failed(DiskAppDataRemoval.Failure.tooMany.localizedDescription) }
            let dataStart = 0.35
            let dataEnd = selected.isEmpty ? dataStart : 0.60
            let candidates = DiskUninstallBatch.dataCandidates(selectedApps, apps: apps)
            let original: [DiskAppDataRemoval.Target]
            do { original = try DiskAppDataRemoval.resolveReviewedIDs(selected, candidates: candidates) }
            catch {
                return .init(outcome: .needsAttention, message: loc("Some app data could not be removed"),
                             details: [error.localizedDescription], refresh: true)
            }
            let quit = await DiskAppLifecycle.quitReporting(selectedApps.map { $0.owner.path })
            guard quit.ok else {
                return .failed(loc("The selected apps are still in use. Finish saving or close them, then try again."))
            }
            if quit.terminatedAny {
                // Quitting can run an updater or rewrite startup metadata. Recheck the frozen
                // bundle/lifecycle plans before any optional user data is touched.
                do {
                    _ = try await Task.detached(priority: .userInitiated) {
                        try DiskUninstallBatch.validate(plans, apps: apps, home: home, running: [])
                    }.value
                } catch {
                    return .init(outcome: .needsAttention, message: loc("Selected cleanup items changed. Review your selection again."), refresh: true)
                }
            }
            let dataRemoval: DiskAppDataRemoval.Result
            do {
                let current = try DiskAppDataRemoval.refreshedAfterQuitting(original, home: home)
                dataRemoval = try DiskAppDataRemoval.remove(ids: Set(current.map(\.id)), candidates: current, moveToTrash: moveToTrash,
                    progress: { update in
                        var mapped = update
                        mapped.fraction = dataStart + (dataEnd - dataStart) * (update.fraction ?? 0)
                        progress(mapped)
                    })
            } catch {
                return .init(outcome: .needsAttention, message: loc("Some app data could not be removed"),
                             details: [error.localizedDescription], refresh: true)
            }
            await store.mark(dataRemoval.removed.map { DiskApplications.measuredPath($0, index: index) }, recursive: true)
            if !dataRemoval.failures.isEmpty {
                result = ActionResult(outcome: .needsAttention, message: loc("Some app data could not be removed"), details: dataRemoval.failures)
                break
            }
            var failures: [String] = [], finished = original.map(\.id)
            let appSpan = 0.98 - dataEnd
            for (offset, plan) in plans.enumerated() {
                let stepStart = dataEnd + appSpan * Double(offset) / Double(plans.count)
                let stepEnd = dataEnd + appSpan * Double(offset + 1) / Double(plans.count)
                progress(.init(fraction: stepStart, message: loc("Uninstalling"), finished: finished))
                do {
                    try await DiskLoginItems.remove(for: plan.owner)
                    // Every app was preflighted before data removal; the helper revalidates each frozen bundle again.
                    let removal = try await helper.perform(AppRemovalResult.self, operation: DiskMapPrivilegedOperations.uninstall,
                        arguments: ["app": plan.owner.path, "identifier": plan.owner.identifier, "plan": try plan.encoded()])
                    await store.mark((removal.removed + Array(removal.failures.keys)).map { DiskApplications.measuredPath($0, index: index) }, recursive: true)
                    let appFailures = removal.failures.sorted { $0.key < $1.key }.map { $0.key + ": " + $0.value }
                    if appFailures.isEmpty { finished.append(plan.owner.path) }
                    else { failures += appFailures }
                } catch {
                    failures.append(plan.owner.path + ": " + error.localizedDescription)
                }
                progress(.init(fraction: stepEnd, message: loc("Uninstalling"), finished: finished))
            }
            result = ActionResult(outcome: failures.isEmpty ? .succeeded : .needsAttention,
                message: failures.isEmpty ? loc("Uninstalled") : loc("Some apps could not be uninstalled"), details: failures)
        default: return .failed(loc("Unknown action"))
        }
        if moveToTrash && fileRemoval {
            result.freedBytes = 0
            if result.outcome == .succeeded { result.message = loc("Moved to Trash") }
        } else if let before, let after = DataVolume.freeBytes() { result.freedBytes = after > before ? after - before : 0 }
        let updated = await store.view()
        let apps = await inventory.read(updated.index)
        await store.recordOwnership(apps)
        var screen = DiskMapScreenBuilder.screen(updated.index, apps: apps, files: updated.files)
        screen.selection?.bulk = remainingSelection
        result.presentation = ModulePresentation(tile: DiskMapScreenBuilder.tile(updated.index, files: updated.files), screen: screen)
        return result
    }
}
