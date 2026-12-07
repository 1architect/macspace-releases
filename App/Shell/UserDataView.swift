import AppKit
import MacSpacePlatform
import MacSpaceSdk
import SwiftUI

/// One scan per location. The overview and any open folder use the same live results.
@MainActor @Observable
final class UserDataBrowser {
    private(set) var path: [UserDataLocation] = []
    private(set) var locations: [UserDataLocation] = []
    private(set) var scans: [String: UserDataScan] = [:]
    private(set) var finished: Set<String> = []
    private(set) var allowed = false
    private(set) var failed = false
    private var overview: Task<Void, Never>?
    private var jobs: [String: Task<Void, Never>] = [:]

    var current: UserDataLocation? { path.last }
    var isScanning: Bool {
        if let current { return !finished.contains(current.id) }
        return overview != nil
    }

    func updatePermission(_ permissions: any PermissionChecker) {
        allowed = permissions.status(of: .fullDiskAccess) == .granted
        if !allowed { stop() }
        else if locations.isEmpty, overview == nil, !failed { startOverview() }
    }

    func resetPath() { path = [] }

    func goBack() -> Bool {
        guard let current else { return false }
        if !locations.contains(current) { jobs.removeValue(forKey: current.id)?.cancel() }
        path.removeLast()
        return true
    }

    func open(_ item: UserDataItem) {
        guard item.isDirectory && !item.isPackage else {
            RevealTarget.show([URL(fileURLWithPath: item.path)])
            return
        }
        let location = UserDataLocation(name: item.name, path: item.path)
        path.append(location)
        if !finished.contains(location.id) { startScan(location) }
    }

    func refresh() {
        guard allowed, !isScanning else { return }
        if let current { startScan(current) }
        else { startOverview() }
    }

    func stop() {
        overview?.cancel()
        overview = nil
        for task in jobs.values { task.cancel() }
        jobs = [:]
        scans = [:]
        finished = []
        locations = []
        failed = false
    }

    private func startOverview() {
        failed = false
        overview = Task {
            let discovery = Task.detached(priority: .utility, operation: UserDataScanner.locations)
            do {
                let discovered = try await discovery.value
                guard !Task.isCancelled else { return }
                locations = discovered
                finished.subtract(discovered.map(\.id))
                if let current, !finished.contains(current.id) { startScan(current) }

                // Read Shared first so its result can appear while the larger homes are still scanning.
                for location in discovered.reversed() {
                    guard !Task.isCancelled else { return }
                    await startScan(location).value
                }
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            overview = nil
        }
    }

    @discardableResult
    private func startScan(_ location: UserDataLocation) -> Task<Void, Never> {
        let id = location.id
        if let job = jobs[id] { return job }
        finished.remove(id)
        let job = Task {
            do {
                for try await snapshot in UserDataScanner.updates(for: id) {
                    guard !Task.isCancelled else { return }
                    scans[id] = snapshot
                }
            } catch {
                guard !Task.isCancelled else { return }
                let partial = scans[id]
                scans[id] = UserDataScan(path: id, items: partial?.items ?? [], unreadable: (partial?.unreadable ?? 0) + 1,
                                         cloudFolders: partial?.cloudFolders ?? 0)
            }
            guard !Task.isCancelled else { return }
            finished.insert(id)
            jobs[id] = nil
        }
        jobs[id] = job
        return job
    }
}

/// Uses the same hero, rows, and scroll treatment as the storage modules.
struct UserDataView: View {
    let browser: UserDataBrowser
    let permissions: any PermissionChecker
    let tint: TileTint
    @Environment(\.design) private var design
    @State private var hovered: String?

    var body: some View {
        page
            .id(browser.current?.id)
            .transition(.opacity)
            .modifier(PageScrollArea(hasFooter: false))
            .environment(\.colorScheme, design.colorScheme)
            .environment(\.pageGround, design.palette(tint).base)
            .onAppear { browser.updatePermission(permissions) }
            .onDisappear { browser.stop() }
            .onChange(of: browser.current?.id) { hovered = nil }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                browser.updatePermission(permissions)
            }
    }

    private var items: [UserDataItem] {
        if let current = browser.current { return browser.scans[current.id]?.items ?? [] }
        return browser.locations.map { location in
            UserDataItem(name: location.name, path: location.path, bytes: browser.scans[location.id]?.bytes ?? 0,
                         isDirectory: true, isPackage: false)
        }.sorted { lhs, rhs in lhs.bytes == rhs.bytes ? lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending : lhs.bytes > rhs.bytes }
    }

    private var incomplete: Bool {
        if let current = browser.current { return browser.scans[current.id]?.incomplete == true }
        return browser.locations.contains { browser.scans[$0.id]?.incomplete == true }
    }

    private var page: some View {
        let items = items
        let isOverview = browser.current == nil
        let reading = browser.isScanning
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let segments = Self.segments(items)
        return PageForm(lazySections: false) {
            if !browser.allowed {
                PageSection {
                    HStack {
                        Text("Allow Full Disk Access to map user files.")
                        Spacer()
                        Button("Open System Settings") { NSWorkspace.shared.open(LivePermissionChecker.fullDiskAccessSettingsURL) }
                    }
                }
            } else if browser.failed {
                PageSection {
                    HStack {
                        Text("Could not read the users on this Mac.")
                        Spacer()
                        Button("Try again") { browser.refresh() }
                    }
                }
            } else {
                if !segments.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        MeasuredBlocks(segments: segments, tint: tint, groupSmallBlocks: !isOverview, open: { id in
                            if let item = byID[id] { browser.open(item) }
                        }, hovered: $hovered)
                        .frame(height: 150)
                        .padding(.horizontal, -HeroBlocks.gap / 2)
                        summary(segments, reading: reading, incomplete: incomplete)
                    }
                } else if reading {
                    BlocksView(segments: LoadingWave.placeholderBlocks, tint: tint, labels: false, loading: true)
                        .frame(height: 150)
                        .padding(.horizontal, -HeroBlocks.gap / 2)
                        .accessibilityHidden(true)
                }

                if segments.isEmpty && (reading || incomplete || items.isEmpty) {
                    HStack(spacing: 8) {
                        if reading {
                            LoadingDots().accessibilityHidden(true)
                            Text("Reading user files")
                        } else if items.isEmpty {
                            Text("No readable files found.")
                        }
                        if incomplete {
                            if reading || items.isEmpty {
                                InfoButton(text: String(localized: "Some folders could not be read or are only in the cloud. Sizes are incomplete."))
                            } else {
                                Text("Some folders could not be read or are only in the cloud. Sizes are incomplete.")
                            }
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(design.palette(tint).soft)
                    .padding(.horizontal, PageInsets.formHeaderIndent)
                }

                if !items.isEmpty {
                    PageSection {
                        ForEach(items) { item in
                            let scanned = browser.scans[item.id]
                            let pending = isOverview && !browser.finished.contains(item.id)
                            let badge = pending ? Badge(String(localized: "Loading"), .info)
                                : isOverview && scanned?.incomplete == true ? Badge(String(localized: "Partial"), .info) : nil
                            let showSize = item.bytes > 0 || (!pending && scanned?.incomplete != true)
                            RowView(row: Row(id: item.id, title: item.name,
                                             trailing: showSize ? ByteFormat.string(item.bytes) : nil,
                                             badge: badge, paths: [item.path]),
                                    opensGroup: item.isDirectory && !item.isPackage,
                                    handler: { _, _, _, _ in nil })
                        }
                    }
                }
            }
        }
        .environment(\.openGroup, GroupOpener(module: "user-data:\(browser.current?.id ?? "")") { id in
            // Read the live data here instead of capturing a momentary lookup in an equatable environment value.
            if let item = self.items.first(where: { $0.id == id }) { browser.open(item) }
        })
    }

    private func summary(_ segments: [UsageSegment], reading: Bool, incomplete: Bool) -> some View {
        let total = ByteFormat.string(segments.reduce(UInt64(0)) { $0 + $1.bytes })
        let item = hovered.flatMap { id in segments.first { $0.id == id } }
        return HStack(spacing: 6) {
            if let item {
                Text(verbatim: item.label).lineLimit(1)
                Text(verbatim: ByteFormat.string(item.bytes)).fixedSize()
            } else {
                Text(reading ? total : String(localized: "\(total) in total")).monospacedDigit()
                InfoButton(text: String(localized: "Sizes include shared and purgeable space, so totals may exceed disk use."))
            }
            Spacer(minLength: 6)
            if reading { Text("Reading user files").lineLimit(1) }
            if incomplete {
                Text("Partial").lineLimit(1)
                InfoButton(text: String(localized: "Some folders could not be read or are only in the cloud. Sizes are incomplete."))
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(design.palette(tint).soft)
        .padding(.horizontal, PageInsets.formHeaderIndent)
    }

    static func segments(_ items: [UserDataItem]) -> [UsageSegment] {
        items.filter { $0.bytes > 0 }.enumerated().map { index, item in
            UsageSegment(id: item.id, label: item.name, bytes: item.bytes, tone: .series(index))
        }
    }
}
