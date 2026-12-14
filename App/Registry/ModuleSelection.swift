import Foundation
import MacSpacePlatform
import MacSpaceSdk

/// Page and session selection management for `ModuleHandle`: durable cleanup choices, session scopes, and bulk selection tokens.
@MainActor
extension ModuleHandle {
    static func allRows(in widgets: [ScreenWidget]) -> [Row] {
        widgets.flatMap { widget -> [Row] in
            if case let .list(list) = widget { return list.rows }
            if case let .section(section) = widget { return allRows(in: section.widgets) }
            return []
        }
    }

    func invalidatePendingSelections() {
        selectionGeneration += 1
        selectingSections.removeAll()
        pendingFileToggles.removeAll()
    }

    func resetAllSelections() {
        sessionScopes = []; sessionGroup = nil; scopedReviewed = [:]; scopedOrigins = [:]
        sessionSections = [:]; sessionSectionPages = [:]
        sessionBulk = [:]; bulkVisible = [:]; bulkSections = [:]; bulkEdit = nil
        chosen = [:]; chosenAll = [:]; scopedChoices = [:]; ephemeralScopes = []
        transientCleanupChoices = [:]
    }

    func pruneSelectionsForGroupPath() {
        let scopes = [screen?.selection?.scope].compactMap { $0 } + groupPath.compactMap { id in
            pages[id]?.selection?.scope ?? navigationRow(id)?.selection?.scope
        }
        let retained = Set(groupPath + scopes).union(sessionScopes).union(chosen.keys.filter { id in
            screen.flatMap { ScreenView.row(id, in: $0) }?.selection?.save != nil
        })
        chosen = chosen.filter { retained.contains($0.key) }
        chosenAll = chosenAll.filter { retained.contains($0.key) }
        scopedChoices = scopedChoices.filter { retained.contains($0.key) }
        scopedReviewed = scopedReviewed.filter { retained.contains($0.key) }
        scopedOrigins = scopedOrigins.filter { retained.contains($0.key) }
        ephemeralScopes.formIntersection(retained)
    }

    /// A page-wide selection and a legacy choosing group share one renderer and action dock.
    public func pageSelection(_ page: Screen, id: String) -> Row? {
        guard var selection = page.selection ?? cleanupSelection(page.cleanupTargets) else { return nil }
        func addHeaders(_ widgets: [ScreenWidget]) {
            for widget in widgets {
                if case let .list(list) = widget, list.title != nil,
                   !selection.sections.contains(where: { $0.id == list.id }),
                   list.rows.contains(where: { selection.choices[$0.id] != nil }) {
                    selection.sections.append(.init(id: list.id, title: list.title ?? page.title, rows: list.rows.map(\.id)))
                }
                if case let .section(section) = widget { addHeaders(section.widgets) }
            }
        }
        addHeaders(page.widgets)
        return selectionGroup(Row(id: id, title: page.title, children: Self.allRows(in: page.widgets), selection: selection))
    }

    public func selectionGroup(_ group: Row) -> Row {
        var group = group
        if group.selection == nil { group.selection = cleanupSelection(cleanupTargets(in: group.children)) }
        guard var selection = group.selection else { return group }
        if let key = selection.persistenceKey {
            selection.scope = selection.scope ?? "persistent:" + id + ":" + key
            group.selection = selection
        }
        if selection.save != nil || selection.persistenceKey != nil { durableChoiceScopes.insert(selection.scope ?? group.id) }
        guard let scope = selection.scope else { return group }
        group.id = scope
        if selection.partial || selection.session {
            let visible = Set(group.children.map(\.id))
            let retained = (scopedChoices[scope] ?? [:]).filter { !visible.contains($0.key) || selection.choices[$0.key] != nil }
            let session = selection.session
            selection.choices.merge(retained) { current, original in session ? original : current }
            selection.reviewed.merge(scopedReviewed[scope] ?? [:]) { _, original in original }
            selection.origins.merge(scopedOrigins[scope] ?? [:]) { _, original in original }
        }
        if let bulk = sessionBulk[scope] { selection.bulk = bulk }
        if let pending = pendingFileToggles[scope], !pending.isEmpty {
            let explicit = chosen[scope] ?? []
            var display = selection.bulk ?? SelectionBulk(token: "", count: UInt64(explicit.count),
                bytes: explicit.compactMap { selection.choices[$0] }.reduce(0, +), checked: Array(explicit))
            var checked = Set(display.checked)
            for edit in pending {
                if checked.remove(edit.id) != nil {
                    display.count -= min(display.count, 1); display.bytes -= min(display.bytes, edit.bytes)
                } else {
                    checked.insert(edit.id); display.count += 1; display.bytes += edit.bytes
                }
            }
            display.checked = checked.sorted(); display.all = []
            selection.bulk = display
        }
        group.selection = selection
        return group
    }

    public var activeSelection: Row? {
        if let id = groupPath.last {
            if let page = pages[id], let selection = pageSelection(page, id: id) { return selection }
            if let group = navigationRow(id), group.selection != nil || !cleanupTargets(in: group.children).isEmpty { return selectionGroup(group) }
        } else if let screen, let selection = pageSelection(screen, id: "screen:root") { return selection }
        return sessionGroup.map { group in
            var group = group
            group.children = []
            group.selection?.choices = scopedChoices[group.id] ?? [:]
            group.selection?.reviewed = scopedReviewed[group.id] ?? [:]
            group.selection?.origins = scopedOrigins[group.id] ?? [:]
            return selectionGroup(group)
        }
    }

    public func clearPageSelections() {
        transientCleanupChoices.removeAll()
        for scope in ephemeralScopes where !sessionScopes.contains(scope) {
            chosen.removeValue(forKey: scope); chosenAll.removeValue(forKey: scope); scopedChoices.removeValue(forKey: scope)
        }
        ephemeralScopes.removeAll()
        for page in ([screen].compactMap { $0 } + Array(pages.values)) {
            if let selection = page.selection, selection.save == nil, !selection.session, let scope = selection.scope {
                chosen.removeValue(forKey: scope); chosenAll.removeValue(forKey: scope)
                scopedChoices.removeValue(forKey: scope)
            }
        }
    }

    /// The rows checked on a group's page: the user's choice, or the module's suggestion, among the rows that can still be chosen.
    public func checked(_ group: Row) -> Set<String> {
        guard let selection = group.selection else { return [] }
        if let key = selection.persistenceKey {
            let preferences = settings.cleanupChoices(module: id)
            if key == "cleanup" {
                return Set(currentCleanupTargets.filter { selection.choices[$0.id] != nil && cleanupIsSelected($0, preferences: preferences) }.map(\.id))
            }
            return Set(selection.choices.keys.filter { preferences[CleanupTarget.preferenceKey(scope: key, id: $0)] ?? selection.checked.contains($0) })
        }
        if let bulk = selection.bulk { return Set(bulk.checked).intersection(selection.choices.keys) }
        return selection.effectiveIDs(storedChecked(group))
    }

    private func storedChecked(_ group: Row) -> Set<String> {
        guard let selection = group.selection else { return [] }
        if selection.persistenceKey != nil { return checked(group) }
        return (chosen[group.id] ?? (selection.session ? [] : Set(selection.checked))).intersection(selection.choices.keys)
    }

    /// The sections of a group's page whose header box is on.
    public func allChecked(_ group: Row) -> Set<String> {
        guard let selection = group.selection else { return [] }
        if let bulk = selection.bulk {
            return Set(selection.sections.filter { $0.pageID.map(Set(bulk.all).contains) == true }.map(\.id))
        }
        guard selection.session else {
            let all = chosenAll[group.id] ?? Set(selection.sections.filter(\.all).map(\.id))
            guard !selection.parents.isEmpty else { return all }
            let checked = checked(group)
            return Set(selection.sections.filter { all.contains($0.id) && Set($0.rows).intersection(selection.choices.keys).isSubset(of: checked) }.map(\.id))
        }
        let ids = checked(group)
        return Set(selection.sections.compactMap { section in
            guard let pageID = section.pageID,
                  sessionSectionPages[group.id]?[section.id] == pageID,
                  let rows = sessionSections[group.id]?[section.id], !rows.isEmpty,
                  rows.isSubset(of: ids) else { return nil }
            return section.id
        })
    }

    public func toggle(_ id: String, in group: Row) {
        guard group.selection?.choices[id] != nil else { return }
        if group.selection?.bulkResolver != nil {
            queueBulkChange("toggle", in: group, toggledID: id)
            return
        }
        var ids = storedChecked(group), all = allChecked(group)
        if ids.remove(id) != nil {
            for section in group.selection?.sections ?? [] where section.rows.contains(id) { all.remove(section.id) }
        } else {
            ids.insert(id)
        }
        choose(ids, all: all, in: group)
    }

    /// The header box of a section: checks every row of it that can be chosen, or clears them.
    public func toggleAll(_ sectionID: String, in group: Row) {
        guard let selection = group.selection, let section = selection.sections.first(where: { $0.id == sectionID }),
              section.unavailableReason == nil else { return }
        if selection.bulkResolver != nil {
            queueBulkChange("toggleAll", in: group, scopePageID: section.pageID, ids: section.pageID == nil ? section.rows : [])
            return
        }
        if let pageID = section.pageID {
            let key = group.id + ":" + sectionID, cancel = selectingSections.contains(key)
            invalidatePendingSelections()
            guard !cancel else { return }
            selectingSections.insert(key)
            let generation = selectionGeneration
            Task { [weak self] in
                guard let self else { return }
                defer { if self.selectionGeneration == generation { self.selectingSections.remove(key) } }
                guard let page = await self.module?.page(id: pageID, context: self.context()),
                      let inventory = page.selection, inventory.scope == selection.scope else {
                    if self.state == .ready, self.selectionGeneration == generation {
                        self.lastResult = .failed(String(localized: "This selection is unavailable. Refresh and try again."))
                    }
                    return
                }
                guard self.state == .ready, self.screenIsVisible, self.selectionGeneration == generation else { return }
                var resolved = selection
                resolved.choices = inventory.choices; resolved.reviewed = inventory.reviewed; resolved.origins = inventory.origins
                resolved.sections = [.init(id: sectionID, title: section.title, rows: Array(inventory.choices.keys))]
                self.sessionSections[group.id, default: [:]][sectionID] = Set(inventory.choices.keys)
                self.sessionSectionPages[group.id, default: [:]][sectionID] = pageID
                var complete = group; complete.children = []; complete.selection = resolved
                self.toggleAll(sectionID, in: self.selectionGroup(complete))
            }
            return
        }
        var ids = storedChecked(group), all = allChecked(group)
        let rows = Set(section.rows).intersection(selection.choices.keys), previous = ids
        if (!selection.session && all.contains(sectionID)) || (!rows.isEmpty && rows.isSubset(of: ids)) {
            ids.subtract(rows); all.remove(sectionID)
        } else {
            ids.formUnion(rows); all.insert(sectionID)
        }
        let removed = previous.subtracting(ids)
        if !removed.isEmpty {
            for section in selection.sections where !Set(section.rows).isDisjoint(with: removed) { all.remove(section.id) }
        }
        choose(ids, all: all, in: group)
    }

    public func choosableIDs(_ group: Row) -> Set<String> { Set((group.selection?.choices ?? [:]).keys) }

    public var bulkMembershipKey: [String] {
        guard !performing, !isCleaning, !isEditingSelection,
              let group = activeSelection, let bulk = group.selection?.bulk else { return [] }
        return [bulk.token, String(bulkMembershipRevision)] + groupPath + (group.selection?.choices.keys.sorted() ?? [])
    }

    public func refreshBulkMembership() async {
        guard !performing, !isCleaning, !isEditingSelection,
              let group = activeSelection, let selection = group.selection,
              let bulk = selection.bulk, let prefix = selection.bulkResolver else { return }
        let visible = Set(selection.choices.keys), sections = Set(selection.sections.compactMap(\.pageID))
        guard !visible.isSubset(of: bulkVisible[group.id] ?? []) || !sections.isSubset(of: bulkSections[group.id] ?? []) else { return }
        let generation = selectionGeneration
        let request = SelectionBulkRequest(token: bulk.token, visible: visible.sorted(), sections: sections.sorted())
        guard let page = await module?.page(id: requestPageID(request, prefix: prefix), context: context()),
              let snapshot = page.selection?.bulk else {
            if selectionGeneration == generation, state == .ready {
                lastResult = .failed(String(localized: "This selection is unavailable. Refresh and try again."))
            }
            return
        }
        guard snapshot.token == bulk.token, selectionGeneration == generation,
              sessionBulk[group.id]?.token == bulk.token, state == .ready, !performing, !isCleaning else { return }
        bulkVisible[group.id] = visible; bulkSections[group.id] = sections; sessionBulk[group.id] = snapshot
    }

    func requestPageID(_ request: SelectionBulkRequest, prefix: String) -> String {
        prefix + String(request.pageID.dropFirst("selection:".count))
    }

    private func queueBulkChange(_ operation: String, in group: Row, scopePageID: String? = nil,
                                 toggledID: String? = nil, ids: [String] = []) {
        guard let selection = group.selection, let prefix = selection.bulkResolver else { return }
        let key = group.id + ":" + (scopePageID ?? toggledID ?? ids.joined(separator: "\n"))
        if operation == "toggleAll" {
            let cancel = selectingSections.contains(key)
            invalidatePendingSelections()
            guard !cancel else { return }
            selectingSections.insert(key)
        } else if !selectingSections.isEmpty { invalidatePendingSelections() }
        let pendingKey = UUID()
        if operation == "toggle", let id = toggledID, let bytes = selection.choices[id] {
            pendingFileToggles[group.id, default: []].append(.init(key: pendingKey, id: id, bytes: bytes))
        }
        let generation = selectionGeneration, previous = bulkEdit
        bulkEdit = Task { [weak self] in
            await previous?.value
            guard let self, self.selectionGeneration == generation, self.state == .ready else { return }
            defer {
                if self.selectionGeneration == generation { self.selectingSections.remove(key) }
                self.pendingFileToggles[group.id]?.removeAll { $0.key == pendingKey }
            }
            let current = self.sessionBulk[group.id]
            let explicit = current == nil ? Array(self.chosen[group.id] ?? []).sorted() : ids
            let request = SelectionBulkRequest(token: current?.token, operation: operation, scopePageID: scopePageID,
                toggledID: toggledID, ids: explicit.isEmpty ? ids : explicit,
                reviewed: selection.reviewed, origins: selection.origins,
                visible: selection.choices.keys.sorted(), sections: selection.sections.compactMap(\.pageID))
            guard let page = await self.module?.page(id: self.requestPageID(request, prefix: prefix), context: self.context()),
                  let snapshot = page.selection?.bulk, page.selection?.scope == selection.scope else {
                if self.selectionGeneration == generation, self.state == .ready {
                    self.lastResult = .failed(String(localized: "This selection is unavailable. Refresh and try again."))
                }
                return
            }
            guard self.selectionGeneration == generation, self.state == .ready, self.screenIsVisible else { return }
            self.sessionScopes.insert(group.id)
            var template = group; template.children = []
            template.selection?.choices = [:]; template.selection?.reviewed = [:]; template.selection?.origins = [:]
            template.selection?.sections = []; template.selection?.bulk = snapshot
            self.sessionGroup = template
            self.chosen[group.id] = []; self.scopedChoices[group.id] = [:]
            self.scopedReviewed[group.id] = [:]; self.scopedOrigins[group.id] = [:]
            self.bulkVisible[group.id] = Set(request.visible); self.bulkSections[group.id] = Set(request.sections)
            self.sessionBulk[group.id] = snapshot
        }
    }

    private func choose(_ ids: Set<String>, all: Set<String>, in group: Row) {
        invalidatePendingSelections()
        if let selection = group.selection, let key = selection.persistenceKey {
            var visible = Set(selection.choices.keys)
            if key == "cleanup" {
                for target in currentCleanupTargets where visible.contains(target.id) && !target.remembersSelection {
                    transientCleanupChoices[target.id] = (ids.contains(target.id), target.defaultSelected)
                    visible.remove(target.id)
                }
            }
            settings.saveCleanupChoices(module: id, scope: key, visible: visible, selected: ids)
            settings.saveCleanupChoices(module: id, scope: key + ":sections", visible: Set(selection.sections.map(\.id)), selected: all)
            durableChoiceScopes.insert(group.id)
            chosen[group.id] = ids; chosenAll[group.id] = all
            if selection.save == nil { return }
        }
        if let selection = group.selection, selection.scope != nil, selection.save == nil {
            if selection.session {
                sessionScopes.insert(group.id)
                var template = group; template.children = []
                template.selection?.choices = [:]; template.selection?.reviewed = [:]; template.selection?.origins = [:]
                template.selection?.sections = []
                sessionGroup = template
            } else { ephemeralScopes.insert(group.id) }
            if selection.partial || selection.session {
                scopedChoices[group.id] = selection.choices.filter { ids.contains($0.key) }
                scopedReviewed[group.id] = selection.reviewed.filter { ids.contains($0.key) }
                scopedOrigins[group.id] = selection.origins.filter { ids.contains($0.key) }
            }
        }
        chosen[group.id] = ids
        chosenAll[group.id] = group.selection?.session == true ? [] : all
        guard let save = group.selection?.save else { return }
        let parameters = ["ids": Selection.parameter(ids.sorted()), "all": Selection.parameter(all.sorted())]
        Task { await perform(save, extraParameters: parameters, quiet: true) }
    }

    func reconcileSelection(_ page: Screen) {
        if let selection = page.selection, let scope = selection.scope, let bulk = selection.bulk {
            sessionBulk[scope] = bulk
            bulkVisible[scope] = Set(selection.choices.keys)
            bulkSections[scope] = Set(selection.sections.compactMap(\.pageID))
        }
        func reconcile(_ selection: Selection?, rows: [Row]) {
            guard let selection, selection.session, let scope = selection.scope else { return }
            let invalid = Set(rows.map(\.id)).subtracting(selection.choices.keys)
            guard !invalid.isEmpty else { return }
            scopedChoices[scope] = scopedChoices[scope]?.filter { !invalid.contains($0.key) }
            scopedReviewed[scope] = scopedReviewed[scope]?.filter { !invalid.contains($0.key) }
            scopedOrigins[scope] = scopedOrigins[scope]?.filter { !invalid.contains($0.key) }
            chosen[scope]?.subtract(invalid)
        }
        reconcile(page.selection, rows: Self.allRows(in: page.widgets))
        for segment in page.hero?.segments ?? [] { reconcile(segment.selection, rows: segment.items) }
    }

    func forgetFinishedChoices(_ ids: Set<String>) {
        for target in currentCleanupTargets where ids.contains(target.id) && !target.remembersSelection {
            transientCleanupChoices[target.id] = (target.defaultSelected, target.defaultSelected)
        }
        if !ids.isEmpty {
            bulkMembershipRevision += 1
            for scope in sessionBulk.keys { bulkVisible[scope] = []; bulkSections[scope] = [] }
        }
        for scope in Array(scopedChoices.keys) { scopedChoices[scope] = scopedChoices[scope]?.filter { !ids.contains($0.key) } }
        for scope in Array(chosen.keys) where !durableChoiceScopes.contains(scope) { chosen[scope]?.subtract(ids) }
        for scope in Array(scopedReviewed.keys) { scopedReviewed[scope] = scopedReviewed[scope]?.filter { !ids.contains($0.key) } }
        for scope in Array(scopedOrigins.keys) { scopedOrigins[scope] = scopedOrigins[scope]?.filter { !ids.contains($0.key) } }
    }
}
