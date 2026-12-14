import MacSpaceSdk
import SwiftUI

/// Dashboard context menu over a module tile.
struct DashboardContextMenu: ViewModifier {
    let handle: ModuleHandle?
    var refreshStorage: (@MainActor () async -> Void)?

    func body(content: Content) -> some View {
        if let handle {
            content.contextMenu { DashboardMenu(handle: handle, refreshStorage: refreshStorage) }
        } else { content }
    }
}

private struct DashboardMenu: View {
    @ObservedObject var handle: ModuleHandle
    let refreshStorage: (@MainActor () async -> Void)?

    var body: some View {
        Button {
            Task { await handle.refresh(reload: true); await refreshStorage?() }
        } label: { Label(String(localized: "Refresh"), systemImage: "arrow.clockwise") }
        .disabled(handle.isReloading || handle.isCleaning)
    }
}

/// Supplies refresh and action execution to every graph, including dashboard graphs and lazy pages.
@MainActor
struct GraphInteraction {
    let handle: ModuleHandle
    var busy: Bool { handle.isReloading || handle.isCleaning }
    func refresh() async { await handle.refresh(reload: true) }
    func delete(_ action: Action) async { _ = await handle.perform(action) }
}

extension EnvironmentValues {
    @Entry var graphInteraction: GraphInteraction?
    @Entry var graphContextMenusEnabled = true
}

enum GraphMenuPolicy {
    static func deletion(_ action: Action?) -> Action? {
        guard var action else { return nil }
        action.title = String(localized: "Delete")
        action.role = .destructive
        if action.pageID == nil, action.confirmation == nil {
            action.confirmation = Confirmation(title: String(localized: "Delete this item?"), confirmTitle: String(localized: "Delete"))
        }
        return action
    }
}

private struct GraphContextMenu: ViewModifier {
    let actions: GraphContextActions?
    var enabled = true
    @Environment(\.graphContextMenusEnabled) private var graphMenusEnabled
    @Environment(\.graphInteraction) private var interaction

    func body(content: Content) -> some View {
        if enabled && graphMenusEnabled, let interaction {
            content.contextMenu {
                let paths = (actions?.paths ?? []).filter { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) }
                if !paths.isEmpty {
                    Button {
                        RevealTarget.show(paths.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) })
                    } label: { Label(String(localized: "Open in Finder"), systemImage: "folder") }
                }
                if let action = GraphMenuPolicy.deletion(actions?.delete) {
                    Button(role: .destructive) {
                        Task { await interaction.delete(action) }
                    } label: { Label(String(localized: "Delete"), systemImage: "trash") }
                    .disabled(interaction.busy)
                }
                Button {
                    Task { await interaction.refresh() }
                } label: { Label(String(localized: "Refresh"), systemImage: "arrow.clockwise") }
                .disabled(interaction.busy)
            }
        } else { content }
    }
}

extension View {
    func graphContextMenu(actions: GraphContextActions? = nil, enabled: Bool = true) -> some View {
        modifier(GraphContextMenu(actions: actions, enabled: enabled))
    }
}
