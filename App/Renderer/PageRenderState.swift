import CoreGraphics
import MacSpaceSdk
import SwiftUI

/// Releases a covered page's chart drawing tree after the page transition completes; Back remounts it immediately.
@MainActor
final class CoveredGraphLifetime: ObservableObject {
    @Published private(set) var draws: Bool
    private var covered: Bool
    private var generation = 0

    init(covered: Bool) { self.covered = covered; draws = !covered }
    func token(for covered: Bool) -> Int { self.covered == covered ? generation : generation + 1 }

    func update(covered: Bool) {
        generation = token(for: covered); self.covered = covered
        if !covered { draws = true }
    }

    func finishCover(_ token: Int) {
        guard covered, token == generation else { return }
        draws = false
    }
}

/// Reuses the chart's loading-finish spring, then releases the row reveal cascade.
@MainActor
final class WideGraphLoadingState: ObservableObject {
    enum Phase { case expanded, resizing, ready }
    @Published private(set) var phase: Phase = .ready
    private(set) var configured = false
    private var generation = 0

    func update(expand: Bool, active: Bool, reduceMotion: Bool) {
        generation += 1
        let token = generation, initial = !configured
        configured = true
        if !active || initial || reduceMotion {
            var transaction = Transaction(); transaction.disablesAnimations = true
            withTransaction(transaction) { phase = active && expand ? .expanded : .ready }
        } else if expand {
            withAnimation(ChartMotion.finishAnimation) { phase = .expanded }
        } else if phase == .expanded || phase == .resizing {
            withAnimation(ChartMotion.finishAnimation, completionCriteria: .logicallyComplete) {
                phase = .resizing
            } completion: { [weak self] in
                guard let self, self.generation == token else { return }
                self.phase = .ready
            }
        }
    }

    func cancel() { generation += 1; configured = false; phase = .ready }
}

/// Session-only scroll and section state, not a retained SwiftUI/AppKit drawing tree.
@MainActor
final class ModulePageViewState {
    var scrollY: CGFloat = 0
    var flippedSections: Set<String> = []
}

struct ModulePageScrollState: ViewModifier {
    let state: ModulePageViewState?
    @State private var position = ScrollPosition()
    @State private var appeared = false
    @State private var restoring = false

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onAppear {
                guard let state else { return }
                restoring = state.scrollY > 0
                var transaction = Transaction(); transaction.disablesAnimations = true
                withTransaction(transaction) { position.scrollTo(y: state.scrollY) }
                appeared = true
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in
                guard appeared, y.isFinite else { return }
                if restoring, y == 0, !position.isPositionedByUser { return }
                restoring = false
                state?.scrollY = max(0, y)
            }
            .onDisappear { appeared = false }
    }
}

/// Coordinates per-row reveal and height collapse timing for conditional/mounted lists.
@MainActor
final class ListVisibility: ObservableObject {
    @Published private(set) var visible = false
    @Published private(set) var expanded = false
    private var configured = false
    private var requested = false
    private var pending: Task<Void, Never>?

    func update(shown: Bool, rowCount: Int, reduceMotion: Bool = false) {
        let initial = !configured
        if configured, requested == shown, shown, visible { return }
        configured = true; requested = shown
        pending?.cancel(); pending = nil
        if shown {
            withAnimation(initial || reduceMotion ? nil : Theme.layout) { expanded = true }
            if initial && !reduceMotion {
                pending = Task { [weak self] in
                    await Task.yield()
                    guard !Task.isCancelled, let self, self.requested else { return }
                    self.visible = true
                }
            } else { visible = true }
        } else {
            let wasVisible = visible
            visible = false
            guard !initial, !reduceMotion, expanded, wasVisible else { expanded = false; return }
            pending = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(PageCascade.listSpan(rowCount: rowCount))) } catch { return }
                guard let self, !self.requested else { return }
                withAnimation(Theme.layout) { self.expanded = false }
            }
        }
    }

    func cancel() { pending?.cancel(); pending = nil; visible = requested; expanded = requested }
}

/// Measures children at full height while collapsing only their occupied height.
struct ListHeightLayout: Layout {
    var fraction: Double
    var animatableData: Double { get { fraction } set { fraction = newValue } }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(.init(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: size.width, height: size.height * min(1, max(0, fraction)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: nil))
    }
}

/// Caches one treemap arrangement per chart so pointer movement reuses its geometry.
final class BlockGeometryCache {
    struct Value {
        var blocks: [(segment: UsageSegment, weight: Double)]
        var rects: [CGRect]
        var shades: [Double]
    }
    private var segments: [UsageSegment] = []
    private var size: CGSize = .zero
    private var order: CGSize = .zero
    private var look: ChartLook?
    private var cached: Value?
    private(set) var computations = 0

    func value(segments: [UsageSegment], size: CGSize, order: CGSize? = nil, look: ChartLook = .page) -> Value {
        let order = order ?? size
        if self.size == size, self.order == order, self.look == look, self.segments == segments, let cached { return cached }
        let blocks = BlockLayout.blocks(segments, limit: look.limit)
        let result = Value(blocks: blocks,
            rects: Treemap.arranged(blocks.map(\.weight), in: CGRect(origin: .zero, size: size), orderIn: CGRect(origin: .zero, size: order), style: look.style),
            shades: BlockLayout.shades(in: blocks))
        self.segments = segments; self.size = size; self.order = order; self.look = look; cached = result; computations += 1
        return result
    }
}

/// Reuses the widget content projection across progress, hover, and footer updates.
@MainActor
final class WidgetPresentationCache {
    struct Fitting: Equatable {
        var height: CGFloat
        var rowTops: [String: CGFloat]
        var scrollTop: CGFloat
        var bottomRoom: CGFloat
    }
    private struct Input: Equatable {
        var widgets: [ScreenWidget]
        var checked: Set<String>
        var width: Double
        var expandsGroups: Bool
        var fitting: Fitting
    }
    struct Value {
        var items: [ModulePagePresentation.Item]
        var ids: [String]
        var positions: [String: Int]
    }
    private var input: Input?
    private var cached: Value?
    private(set) var computations = 0

    func value(widgets: [ScreenWidget], checked: Set<String>, width: Double, expandsGroups: Bool,
               fitting: Fitting, fit: (ScreenWidget) -> ScreenWidget) -> Value {
        let next = Input(widgets: widgets, checked: checked, width: width, expandsGroups: expandsGroups, fitting: fitting)
        if input == next, let cached { return cached }
        let visible = ModulePagePresentation.visibleWidgets(widgets, checked: checked)
        let items = ModulePagePresentation.items(visible, width: width, expandsGroups: expandsGroups)
        let ids = WidgetForm<EmptyView>.itemIDs(items.flatMap(\.widgets).map(fit))
        let value = Value(items: items, ids: ids, positions: Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first }))
        input = next; cached = value; computations += 1
        return value
    }
}
