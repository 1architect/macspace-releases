import MacSpaceSdk
import MacSpacePlatform
import SwiftUI

/// One page, in this order: General (with the look, and a row opening the permissions the active modules need), Updates, Cleanup
/// (automatic cleanup and its history), Notifications, the module switches, the options and background tasks of each module that
/// has any, and last the macOS release. Grouped rows drawn by the page, as the module pages are (`PageForm`): it keeps its look
/// whatever the palette and glass settings. Only the rows whose title is not enough have an (i) (`InfoButton`).
struct SettingsView: View {
    @ObservedObject var host: ModuleHost
    @ObservedObject var updates: UpdateController
    @Environment(\.design) private var design
    /// Bumped to redraw after an option changes or the app becomes active again (permissions may have been granted meanwhile).
    @State private var tick = 0

    private var sortedHandles: [ModuleHandle] {
        host.handles.sorted { $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending }
    }
    private var activeHandles: [ModuleHandle] { sortedHandles.filter { $0.isEnabled && $0.state != .off } }
    private var moduleOptions: [ModuleHandle] {
        activeHandles.filter { !$0.manifest.options.isEmpty || $0.manifest.backgroundTasks.contains { $0.hidden != true } }
    }

    var body: some View {
        let _ = tick
        PageForm {
            GeneralSettingsSection(host: host)
            UpdatesSettingsSection(updates: updates)
            CleanupSection(cleaner: host.autoCleaner, host: host)
            NotificationSettingsSection()
            PageSection("Modules") {
                ForEach(sortedHandles) { handle in
                    ModuleToggleRow(host: host, handle: handle)
                }
                if host.handles.isEmpty { Text("No modules were found.").foregroundStyle(.secondary) }
            }
            ForEach(moduleOptions) { handle in
                PageSection(verbatim: handle.manifest.name) {
                    ForEach(handle.manifest.options) { option in
                        optionRow(handle, option)
                    }
                    // A hidden task is the module's own decision (`BackgroundTaskDefinition.hidden`): no switch.
                    ForEach(handle.manifest.backgroundTasks.filter { $0.hidden != true }) { task in
                        let options = host.settings.optionStore(for: handle.manifest)
                        Toggle(task.title, isOn: Binding(get: { options.isBackgroundTaskEnabled(task.id) },
                                                         set: { host.setBackgroundTask($0, task.id, module: handle.id); tick += 1 }))
                    }
                }
                // A module switched on or off brings its section in or takes it away as a page's rows come and go.
                .rowCascade()
            }
            if !host.problems.isEmpty {
                PageSection("Modules that could not be used") {
                    ForEach(host.problems) { problem in
                        LabeledContent {
                            Image(systemName: "exclamationmark.triangle").foregroundStyle(DesignSettings.shared.design.action)
                        } label: {
                            InfoTitle(title: problem.bundleName, info: problem.reason)
                        }
                    }
                }
            }
            MacOSReleaseSection()
        }
        .animation(Theme.layout, value: moduleOptions.map(\.id))
        .modifier(PageScrollArea(hasFooter: false))
        .environment(\.colorScheme, design.colorScheme)
        // Settings is drawn on the slate tile's color.
        .environment(\.pageGround, design.palette(.slate).base)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // A profile approved in System Settings meanwhile shows at once.
            ConfigurationProfiles.shared.refresh()
            tick += 1
        }
        // The profile check reads in the background; the page is redrawn once it has an answer.
        .task {
            await Task.detached { ConfigurationProfiles.shared.refreshNow() }.value
            tick += 1
        }
    }

    @ViewBuilder
    private func optionRow(_ handle: ModuleHandle, _ option: OptionDefinition) -> some View {
        let options = host.settings.optionStore(for: handle.manifest)
        // An option that refines a toggle (`OptionDefinition.under`) is drawn only while that toggle is on; the manifest lists it
        // right after the toggle, so it is the row below it.
        if option.under.map(options.bool) ?? true {
            optionControl(handle, option, options).rowCascade()
        }
    }

    @ViewBuilder
    private func optionControl(_ handle: ModuleHandle, _ option: OptionDefinition, _ options: any OptionStore) -> some View {
        switch option.kind {
        case .toggle:
            // Animated: an option that refines this one comes and goes with it (`rowCascade`).
            Toggle(option.title, isOn: Binding(get: { options.bool(option.id) },
                                               set: { value in withAnimation(Theme.layout) { host.setOption(.bool(value), option.id, module: handle.id); tick += 1 } }))
        case let .choice(choices, _):
            PagePicker(verbatim: option.title, selection: Binding(get: { options.string(option.id) },
                                                                  set: { host.setOption(.string($0), option.id, module: handle.id); tick += 1 })) {
                // Only the choices whose app is installed (`OptionChoice.apps`).
                ForEach(choices.filter(SettingsStore.isOffered), id: \.id) { Text($0.title).tag($0.id) }
            }
        }
    }
}

/// The permissions the active modules need, each listed once with the modules that use it; opened from General.
struct PermissionsPage: View {
    @ObservedObject var host: ModuleHost
    @Environment(\.design) private var design
    @State private var tick = 0

    /// Permissions of the active modules, each once, with the modules that use it.
    static func permissions(_ host: ModuleHost) -> [(permission: Permission, usedBy: [String])] {
        var order: [Permission] = []
        var users: [Permission: [String]] = [:]
        for handle in host.handles where handle.isEnabled && handle.state != .off {
            for permission in handle.manifest.permissions {
                if users[permission] == nil { order.append(permission) }
                users[permission, default: []].append(handle.manifest.name)
            }
        }
        return order.map { ($0, users[$0] ?? []) }
    }

    var body: some View {
        let _ = tick
        let permissions = Self.permissions(host)
        PageForm {
            PageSection {
                if permissions.isEmpty { Text("No module needs a permission.").foregroundStyle(.secondary) }
                ForEach(permissions, id: \.permission) { entry in
                    PermissionRow(permission: entry.permission, status: host.permissions.status(of: entry.permission)).rowCascade()
                }
            }
        }
        .modifier(PageScrollArea(hasFooter: false))
        .environment(\.colorScheme, design.colorScheme)
        // Settings is drawn on the slate tile's color.
        .environment(\.pageGround, design.palette(.slate).base)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            ConfigurationProfiles.shared.refresh()
            tick += 1
        }
        .task {
            await Task.detached { ConfigurationProfiles.shared.refreshNow() }.value
            tick += 1
        }
    }
}

private struct ModuleToggleRow: View {
    @ObservedObject var host: ModuleHost
    @ObservedObject var handle: ModuleHandle

    var body: some View {
        let incompatible: String? = { if case let .incompatible(reason) = handle.state { return reason } else { return nil } }()
        Toggle(isOn: Binding(get: { handle.isEnabled }, set: { value in Task { await host.setEnabled(value, module: handle.id) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(handle.manifest.name)
                // Facts the user can do nothing about here: grey (only what asks something of the user is orange).
                if let incompatible { StatusFlag(text: incompatible, tone: .neutral) }
                if case let .failed(reason) = handle.state { StatusFlag(text: reason, tone: .neutral) }
            }
        }
        .disabled(incompatible != nil)
    }
}

private struct PermissionRow: View {
    let permission: Permission
    let status: PermissionStatus
    @State private var helperError: String?
    @State private var helperStatus: PermissionStatus?
    @State private var repairing = false

    var body: some View {
        HStack {
            // The flags beside the title, as on a page's rows; under it only where the row has no room for them.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    InfoTitle(title: permission.title, info: permission.detail)
                    flags
                }
                VStack(alignment: .leading, spacing: 2) {
                    InfoTitle(title: permission.title, info: permission.detail)
                    flags
                }
            }
            Spacer()
            switch (permission == .privilegedHelper ? helperStatus : nil) ?? status {
            case .granted: StatusFlag(text: String(localized: "Granted"), tone: .positive)
            case .missing:
                if permission == .fullDiskAccess {
                    Button("Open System Settings") { NSWorkspace.shared.open(LivePermissionChecker.fullDiskAccessSettingsURL) }
                        .buttonStyle(RowFlagStyle())
                } else if permission == .privilegedHelper {
                    helperButton
                } else if permission == .configurationProfile {
                    // None installed: nothing is wrong until a policy is switched off, which opens the profile to approve.
                    StatusFlag(text: String(localized: "Not installed"), tone: .neutral)
                } else {
                    StatusFlag(text: String(localized: "Needed"))
                }
            case .unknown:
                if permission == .privilegedHelper {
                    HStack(spacing: 8) {
                        // Why it is not found depends on how MacSpace was installed: a state, on the pill's hover tag (`InfoText`).
                        BadgeView(badge: Badge(String(localized: "Not found"), .action, help: PrivilegedHelperInstaller.notFoundReason()))
                        helperButton
                    }
                } else {
                    StatusFlag(text: String(localized: "Unknown"), tone: .neutral)
                }
            }
        }
    }

    @ViewBuilder
    private var flags: some View {
        if let helperError { StatusFlag(text: helperError) }
        if permission == .privilegedHelper, PrivilegedHelperInstaller.status == .enabled, ((helperStatus ?? status) == .missing) {
            StatusFlag(text: String(localized: "Not responding"))
        }
    }

    /// Installs the helper (Launch Services first, so a hand-copied app is found), then sends the user to the one switch that approves it.
    /// One macOS says is enabled but that does not answer is registered again (`PrivilegedHelperInstaller.repair`).
    @ViewBuilder private var helperButton: some View {
        if PrivilegedHelperInstaller.status == .enabled {
            Button(repairing ? String(localized: "Repairing") : String(localized: "Repair helper")) {
                helperError = nil
                repairing = true
                Task {
                    do { try await PrivilegedHelperInstaller.repair() } catch {
                        helperError = String(localized: "Could not install the helper: \(error.localizedDescription)")
                    }
                    if PrivilegedHelperInstaller.status == .requiresApproval { PrivilegedHelperInstaller.openLoginItemsSettings() }
                    repairing = false
                    helperStatus = PrivilegedHelperInstaller.permissionStatus()
                }
            }
            .buttonStyle(RowFlagStyle())
            .disabled(repairing)
        } else {
            installButton
        }
    }

    private var installButton: some View {
        Button(PrivilegedHelperInstaller.status == .requiresApproval ? String(localized: "Approve in Settings") : String(localized: "Install helper")) {
            helperError = nil
            if PrivilegedHelperInstaller.status != .requiresApproval {
                // Registering reports an error while it waits for the user's approval; that is not a failure.
                do { try PrivilegedHelperInstaller.register() } catch {
                    if PrivilegedHelperInstaller.status != .requiresApproval { helperError = String(localized: "Could not install the helper: \(error.localizedDescription)") }
                }
            }
            if PrivilegedHelperInstaller.status == .requiresApproval { PrivilegedHelperInstaller.openLoginItemsSettings() }
            helperStatus = PrivilegedHelperInstaller.permissionStatus()
        }
        .buttonStyle(RowFlagStyle())
    }
}
