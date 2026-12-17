import Foundation
import Darwin
import XCTest
import MacSpaceSdk
import MacSpacePlatform
import MacSpaceDiskMapPrivileged
@testable import MacSpaceDiskMap

final class DiskUninstallBatchTests: DiskSecurityFixtureCase {
    private func fixture(_ work: (String, DiskApplications) throws -> Void) throws {
        let home = "/private/tmp/uninstall-batch-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        var owners: [AppOwner] = []
        for name in ["One", "Two"] {
            let path = home + "/Applications/" + name + ".app"
            try FileManager.default.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            try (["CFBundleIdentifier": "org.fixture." + name.lowercased(), "CFBundleName": name] as NSDictionary).write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
            owners.append(try XCTUnwrap(AppOwner(path: path)))
            let folder = home + "/Library/Application Support/" + name
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 4096).write(to: URL(fileURLWithPath: folder + "/data"))
        }
        let catalog = AppCatalog(owners: owners), resolver = OwnershipResolver(catalog: catalog)
        var apps = DiskApplications(); apps.catalog = catalog; apps.catalogReadAt = Date()
        apps.apps = owners.map { owner in
            DiskApplication(owner: owner, bytes: 8192, dataPaths: [], removable: true, classification: .installedUser,
                ownership: resolver.claims(for: owner, home: home, systemLibrary: home + "/SystemLibrary"),
                plan: resolver.plan(for: owner, home: home, systemLibrary: home + "/SystemLibrary"))
        }
        try work(home, apps)
    }
    private func parameters(_ apps: [DiskApplication]) throws -> [String: String] {
        let selection = DiskMapScreenBuilder.uninstallSelection(apps, folder: nil)
        return ["ids": Selection.parameter(apps.map { $0.owner.path }),
            "reviewed": String(decoding: try JSONEncoder().encode(selection.reviewed), as: UTF8.self)]
    }
    func testCheckboxSelectionOpensPerAppReviewWithAppDataSelectAllHeadings() throws {
        try fixture { home, apps in
            let first = DiskMapScreenBuilder.appsPage(DiskIndex(root: home), apps: apps)
            XCTAssertEqual(first.selection?.choices.count, 2)
            XCTAssertTrue(first.selection?.checked.isEmpty == true)
            if case let .list(list) = first.widgets[0] {
                XCTAssertTrue(list.rows.allSatisfy { $0.actions.isEmpty && $0.pageID == nil && $0.detail == nil })
            } else { XCTFail("Expected app list") }
            let plans = try XCTUnwrap(DiskUninstallBatch.reviewedPlans(parameters(apps.apps)))
            let selected = try XCTUnwrap(DiskUninstallBatch.resolve(plans, apps: apps))
            var index = DiskIndex(root: home)
            let pending = home + "/Library/Application Support/One"
            index.directories[pending] = DiskDirectory(path: pending, bytes: 0)
            let review = DiskMapScreenBuilder.uninstallReview(index, selected: selected, apps: apps, home: home)
            XCTAssertNil(review.primary)
            XCTAssertEqual(review.selection?.action.id, "uninstallSelected")
            XCTAssertEqual(review.selection?.includedBytes, 16384)
            XCTAssertEqual(review.selection?.choices.count, 2)
            XCTAssertTrue(review.selection?.checked.isEmpty == true)
            XCTAssertNil(review.selection?.action.parameters["selectApps"])
            XCTAssertTrue(review.selection?.choices.values.allSatisfy { $0 > 0 } == true, "Data outside the snapshot must be measured for the selection total")
            let encoded = try XCTUnwrap(review.selection?.action.parameters["plans"])
            XCTAssertEqual(DiskUninstallBatch.selectedPlans(plans, parameters: ["ids": ""])?.count, 2,
                           "Clearing all optional data still uninstalls both apps selected on the preceding page")
            XCTAssertEqual(try JSONDecoder().decode([AppRemovalPlan].self, from: Data(encoded.utf8)).map { $0.owner.path }, selected.map { $0.owner.path })
            let lists = review.widgets.compactMap { if case let .list(list) = $0 { return list }; return nil }
            XCTAssertEqual(lists.count, 2)
            for (n, app) in selected.enumerated() {
                XCTAssertEqual(lists[n].headingChoice, DiskUninstallReview.dataSectionID(app.owner.path))
                let allData = try XCTUnwrap(review.selection?.sections.first { $0.id == lists[n].headingChoice })
                XCTAssertEqual(allData.rows.count, 1)
                XCTAssertTrue(allData.rows.allSatisfy { review.selection?.choices[$0] != nil })
                XCTAssertEqual(lists[n].headingIconPath, app.owner.path)
                XCTAssertNil(lists[n].visibleWhenSelected)
                XCTAssertEqual(lists[n].cascadesOnAppear, true)
                XCTAssertEqual(lists[n].rows.count, 1)
                XCTAssertEqual(lists[n].rows[0].title, "Application support")
                XCTAssertNotNil(lists[n].rows[0].selectionSectionID)
                XCTAssertEqual(lists[n].rows[0].selection?.scope, review.selection?.scope)
            }
        }
    }
    func testUncheckedAppsCannotAuthorizeRemovalOrSupplyTheirData() throws {
        try fixture { home, apps in
            let plans = apps.apps.compactMap(DiskUninstallBatch.plan)
            let data = try XCTUnwrap(DiskUninstallBatch.dataCandidates([apps.apps[1]], apps: apps, home: home).first)
            let chosen = try XCTUnwrap(DiskUninstallBatch.selectedPlans(plans, parameters: ["selectApps": "1", "ids": Selection.parameter([plans[0].owner.path])]))
            XCTAssertEqual(chosen.map { $0.owner.path }, [plans[0].owner.path])
            XCTAssertNil(DiskUninstallBatch.selectedPlans(plans, parameters: ["selectApps": "1", "ids": Selection.parameter([data.id])]))
            XCTAssertNil(DiskUninstallBatch.selectedPlans(plans, parameters: ["selectApps": "1", "ids": ""]))
            let candidates = DiskUninstallBatch.dataCandidates([apps.apps[0]], apps: apps, home: home)
            XCTAssertFalse(Set(candidates.map(\.id)).contains(data.id))
        }
    }
    func testConfirmationOmitsAppNamesAndOptionalDataPaths() throws {
        try fixture { home, original in
            var apps = original
            apps.apps[0].owner.name = "100% %@ App"
            let page = DiskMapScreenBuilder.uninstallReview(DiskIndex(root: home), selected: apps.apps, apps: apps, home: home)
            let confirmation = try XCTUnwrap(page.selection?.action.confirmation)
            XCTAssertNil(page.selection?.note)
            XCTAssertEqual(confirmation.title, "Uninstall selected apps?")
            XCTAssertFalse(confirmation.message.contains("100% %@ App"))
            XCTAssertFalse(confirmation.message.contains(home))
        }
    }
    func testAppsAreSortedByDescendingSizeWithStableTies() throws {
        try fixture { home, original in
            var apps = original
            apps.apps[0].bytes = 1
            apps.apps[1].bytes = 8192
            let page = DiskMapScreenBuilder.appsPage(DiskIndex(root: home), apps: apps)
            guard case let .list(list) = page.widgets[0] else { return XCTFail("Expected app list") }
            XCTAssertEqual(list.rows.map(\.id), [apps.apps[1].owner.path, apps.apps[0].owner.path])
            XCTAssertEqual(DiskMapScreenBuilder.itemCount(1), loc("1 item"))
            XCTAssertEqual(DiskMapScreenBuilder.itemCount(0), loc("0 items"))
            XCTAssertEqual(DiskMapScreenBuilder.itemCount(2), loc("2 items"))
        }
    }
    func testStaleDuplicateAndForgedAppSelectionsRejectTheWholeBatchBeforeRemoval() throws {
        try fixture { home, apps in
            let frozen = try parameters(apps.apps)
            let plans = try XCTUnwrap(DiskUninstallBatch.reviewedPlans(frozen))
            var bad = frozen; bad["ids"] = frozen["ids"]! + "\nforged"
            XCTAssertNil(DiskUninstallBatch.reviewedPlans(bad))
            bad["ids"] = Selection.parameter([apps.apps[0].owner.path, apps.apps[0].owner.path])
            XCTAssertNil(DiskUninstallBatch.reviewedPlans(bad))
            XCTAssertThrowsError(try DiskUninstallBatch.validate(plans, apps: apps, home: home, running: [apps.apps[1].owner.identifier]))
            try Data("changed".utf8).write(to: URL(fileURLWithPath: apps.apps[1].owner.path + "/new-file"))
            XCTAssertThrowsError(try DiskUninstallBatch.validate(plans, apps: apps, home: home, running: []))
            XCTAssertEqual(DiskUninstallBatch.reviewApps(plans, apps: apps)?.map(\.owner.path), plans.map(\.owner.path),
                           "an expired execution plan can still locate the same apps for a fresh review")
            XCTAssertTrue(apps.apps.allSatisfy { FileManager.default.fileExists(atPath: $0.owner.path) })
            XCTAssertTrue(FileManager.default.fileExists(atPath: home + "/Library/Application Support/One/data"))
        }
    }
    func testUnselectedAppDataCannotBeAddedAndSharedDataRemainsExcluded() throws {
        try fixture { home, apps in
            let selected = [apps.apps[0]]
            let candidates = DiskUninstallBatch.dataCandidates(selected, apps: apps, home: home)
            let other = try XCTUnwrap(DiskUninstallBatch.dataCandidates([apps.apps[1]], apps: apps, home: home).first)
            XCTAssertThrowsError(try DiskAppDataRemoval.remove(ids: [other.id], candidates: candidates, moveToTrash: false, home: home))
            let plans = selected.compactMap(DiskUninstallBatch.plan)
            XCTAssertEqual(try DiskUninstallBatch.validate(plans, apps: apps, home: home, running: []).count, 1)
            var shared = apps
            let common = home + "/Library/Application Support/Shared"
            try FileManager.default.createDirectory(atPath: common, withIntermediateDirectories: true)
            for n in shared.apps.indices {
                shared.apps[n].ownership.append(.init(paths: [common], ownerPaths: shared.apps.map { $0.owner.path }, confidence: .shared, source: "fixture", reason: "Shared"))
            }
            XCTAssertFalse(DiskUninstallBatch.dataCandidates(shared.apps, apps: shared, home: home).contains { $0.path == common })
        }
    }
    func testSharedCoverageMatchesPairwiseOwnershipIncludingAncestorsAndUnicodeBoundaries() throws {
        try fixture { _, original in
            var apps = original
            let extra = [["/data/A", "/data/é/node", "/data/own"], ["/data/A/shared", "/data/AB", "/data/e\u{301}", "/data/雪"]]
            for n in apps.apps.indices {
                apps.apps[n].ownership.append(.init(paths: extra[n], ownerPaths: [apps.apps[n].owner.path], confidence: .unknown, source: "fixture", reason: "Coverage"))
            }
            for rootClaim in [false, true] {
                if rootClaim {
                    apps.apps[1].ownership.append(.init(paths: ["/"], ownerPaths: [apps.apps[1].owner.path], confidence: .unknown, source: "fixture", reason: "Root"))
                }
                let coverage = DiskAppDataRemoval.Coverage(apps: apps.apps)
                for app in apps.apps {
                    let foreign = apps.apps.filter { $0.owner.path != app.owner.path }.flatMap(\.ownership).flatMap(\.paths)
                    for path in ["/", "/data", "/data/A", "/data/A/leaf", "/data/AB", "/data/ABC", "/data/é", "/data/e\u{301}/node/child", "/data/雪", "/data/雪/leaf"] + apps.apps.map({ $0.owner.path }) {
                        let expected = foreign.contains { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") || $0.hasPrefix(path == "/" ? "/" : path + "/") }
                        XCTAssertEqual(coverage.blocks(path, owner: app.owner.path), expected, path)
                    }
                }
            }
        }
    }

    func testFrameworkEmbeddedAppsClassifyAsExtraCopy() throws {
        let home = "/private/tmp/framework-app-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: home) }
        let updater = home + "/Developer/Build/Sparkle.framework/Versions/B/Updater.app"
        try FileManager.default.createDirectory(atPath: updater + "/Contents", withIntermediateDirectories: true)
        try (["CFBundleIdentifier": "org.sparkle-project.Sparkle.Updater", "CFBundleName": "Updater"] as NSDictionary)
            .write(to: URL(fileURLWithPath: updater + "/Contents/Info.plist"))
        let owner = try XCTUnwrap(AppOwner(path: updater))
        let (classification, _) = AppOwnership.classification(owner, home: home, registered: [updater], candidates: [owner])
        XCTAssertEqual(classification, .extraCopy)
    }

    private final class MockUninstallHelper: PrivilegedChannel, @unchecked Sendable {
        let failingApp: String
        private let lock = NSLock()
        private var seen: [String] = []
        var calledApps: [String] { lock.withLock { seen } }
        init(failingApp: String) { self.failingApp = failingApp }
        func perform(operation: String, arguments: [String: String]) async throws -> Data {
            let app = arguments["app"] ?? ""
            lock.withLock { seen.append(app) }
            let result = app == failingApp
                ? AppRemovalResult(removed: [], failures: [app: "Simulated failure"])
                : AppRemovalResult(removed: [app], failures: [:])
            return try JSONEncoder().encode(result)
        }
    }

    private struct TestOptions: OptionStore {
        func bool(_ id: String) -> Bool { false }
        func string(_ id: String) -> String { "" }
        func isBackgroundTaskEnabled(_ id: String) -> Bool { false }
    }
    private struct TestPermissions: PermissionChecker {
        func status(of permission: Permission) -> PermissionStatus { .granted }
    }

    func testBatchUninstallReportsImmediateProgressAndContinuesPastSingleAppFailure() async throws {
        let root = "/private/tmp/uninstall-continue-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: root) }
        var owners: [AppOwner] = []
        for name in ["Alpha", "Beta"] {
            let path = root + "/" + name + ".app"
            try FileManager.default.createDirectory(atPath: path + "/Contents", withIntermediateDirectories: true)
            try (["CFBundleIdentifier": "org.fixture.batch." + name.lowercased(), "CFBundleName": name] as NSDictionary)
                .write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
            owners.append(try XCTUnwrap(AppOwner(path: path)))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let catalog = AppCatalog(owners: owners, registeredPaths: Set(owners.map(\.path)))
        let resolver = OwnershipResolver(catalog: catalog)
        var builtApps = DiskApplications(); builtApps.catalog = catalog; builtApps.catalogReadAt = Date()
        builtApps.apps = owners.map { owner in
            DiskApplication(owner: owner, bytes: 8192, dataPaths: [], removable: true, classification: .installedUser,
                ownership: resolver.claims(for: owner, home: home),
                plan: resolver.plan(for: owner, home: home))
        }
        let apps = builtApps
        let plans = apps.apps.compactMap(DiskUninstallBatch.plan)
        XCTAssertEqual(plans.count, 2)
        let encoded = String(decoding: try JSONEncoder().encode(plans), as: UTF8.self)
        let cache = URL(fileURLWithPath: root + "/cache.db")
        let store = DiskStore(root: root, cache: cache, home: home)
        let inventory = DiskInventory(loader: { _, _ in apps })
        let module = DiskMapModule(store: store, inventory: inventory)
        await module.setActive(true)
        _ = await store.snapshot()
        let helper = MockUninstallHelper(failingApp: plans[0].owner.path)
        let manifest = ModuleManifest(id: "com.macspace.disk-map", name: "Apps and files", summary: "", version: "1", symbol: "internaldrive")
        let context = ModuleContext(manifest: manifest, options: TestOptions(), permissions: TestPermissions(), privileged: helper, prefersTrash: false)
        let request = ActionRequest(actionID: "uninstallSelected", parameters: ["plans": encoded, "trash": "0", "ids": Selection.parameter([])], moveToTrash: false)
        let updates = LockedBox<[ActionProgress]>([])
        let result = await module.perform(request, context: context) { update in
            updates.withLock { $0.append(update) }
        }
        XCTAssertEqual(result.outcome, ActionResult.Outcome.needsAttention)
        XCTAssertEqual(helper.calledApps, plans.map(\.owner.path), "Second app must still run after the first app fails")
        let recorded = updates.withLock { $0 }
        let fractions = recorded.compactMap(\.fraction)
        XCTAssertGreaterThanOrEqual(fractions.count, 3, "Progress must begin immediately before helper completion")
        XCTAssertTrue((fractions.first ?? 0) > 0 && (fractions.first ?? 1) < 0.25)
        XCTAssertEqual(recorded.last?.finished, [plans[1].owner.path])
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}
