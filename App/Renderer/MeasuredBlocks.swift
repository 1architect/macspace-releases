import MacSpacePlatform
import MacSpaceSdk
import SwiftUI

/// A file map uses measured areas. Combine the tail of a dense folder into one block, retaining every item in the list below.
enum MeasuredBlockLayout {
    static let otherID = "user-data.other"
    static let gap: CGFloat = 3
    static let minimumSide: CGFloat = 12

    struct Block: Identifiable {
        let segment: UsageSegment
        let area: CGRect
        var id: String { segment.id }

        var rect: CGRect {
            area.insetBy(dx: min(area.width, MeasuredBlockLayout.gap) / 2,
                         dy: min(area.height, MeasuredBlockLayout.gap) / 2)
        }

        var isVisible: Bool { min(rect.width, rect.height) >= MeasuredBlockLayout.minimumSide }
        var fitsCaption: Bool { rect.width >= 48 && rect.height >= 26 }
    }

    static func blocks(_ segments: [UsageSegment], in size: CGSize, groupSmallBlocks: Bool) -> [Block] {
        let measured = segments.filter { $0.bytes > 0 }.sorted { $0.bytes > $1.bytes }
        guard !measured.isEmpty, size.width >= minimumSide, size.height >= minimumSide else { return [] }

        func layout(_ shown: [UsageSegment]) -> [Block] {
            let areas = Treemap.layout(shown.map { Double($0.bytes) }, in: CGRect(origin: .zero, size: size), style: .treemap)
            return zip(shown, areas).map { Block(segment: $0, area: $1) }
        }

        // An account keeps its full share. If it is too small to draw, it can still be opened from its row.
        guard groupSmallBlocks else { return layout(measured) }

        var count = min(measured.count, 10)
        if count < measured.count { count -= 1 }
        while true {
            var shown = Array(measured.prefix(count))
            if count < measured.count {
                let bytes = measured.dropFirst(count).reduce(UInt64(0)) { $0 + $1.bytes }
                shown.append(UsageSegment(id: otherID, label: String(localized: "Other files"), bytes: bytes, tone: .series(count)))
            }
            let blocks = layout(shown)
            guard let tooSmall = blocks.prefix(count).firstIndex(where: { !$0.fitsCaption }) else { return blocks }
            count = tooSmall
        }
    }
}

/// Draw and hit-test from the same rectangles. Live readings replace the layout together so blocks cannot cross during a resize.
struct MeasuredBlocks: View {
    let segments: [UsageSegment]
    let tint: TileTint
    let groupSmallBlocks: Bool
    let open: (String) -> Void
    @Binding var hovered: String?
    @Environment(\.design) private var design

    var body: some View {
        GeometryReader { proxy in
            let blocks = MeasuredBlockLayout.blocks(segments, in: proxy.size, groupSmallBlocks: groupSmallBlocks)
            ZStack(alignment: .topLeading) {
                ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                    if block.isVisible {
                        let shade = Double(index) / Double(max(blocks.count - 1, 1))
                        cell(block, shade: shade)
                            .frame(width: block.rect.width, height: block.rect.height)
                            .clipped()
                            .position(x: block.rect.midX, y: block.rect.midY)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .transaction { $0.animation = nil }
        }
    }

    @ViewBuilder
    private func cell(_ block: MeasuredBlockLayout.Block, shade: Double) -> some View {
        let segment = block.segment
        let shape = RoundedRectangle(cornerRadius: BlocksView.radius(block.rect), style: .continuous)
        let content = ZStack(alignment: .topLeading) {
            Surface(shape: shape, color: BlockColor.fill(segment, shade: shade, tint: tint, design: design),
                    highlighted: hovered == segment.id)
                .allowsHitTesting(false)
            caption(segment, height: block.rect.height)
                .foregroundStyle(BlockColor.label(segment, shade: shade, tint: tint, design: design))
                .padding(.horizontal, block.rect.width < 64 ? 4 : 7)
                .padding(.vertical, 5)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipShape(shape)
        .contentShape(shape)

        if block.id == MeasuredBlockLayout.otherID {
            content
                .help("\(segment.label) · \(ByteFormat.string(segment.bytes))")
                .accessibilityLabel(Text(verbatim: segment.label))
                .accessibilityValue(Text(verbatim: ByteFormat.string(segment.bytes)))
        } else {
            Button { open(segment.id) } label: { content }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside || hovered == segment.id { hovered = inside ? segment.id : nil }
                }
                .help(segment.label)
                .accessibilityLabel(Text(verbatim: segment.label))
                .accessibilityValue(Text(verbatim: ByteFormat.string(segment.bytes)))
        }
    }

    @ViewBuilder
    private func caption(_ segment: UsageSegment, height: CGFloat) -> some View {
        if height >= 24 {
            let name = Text(verbatim: segment.label).font(.system(size: 11, weight: .medium)).lineLimit(1).fixedSize()
            let size = Text(verbatim: ByteFormat.string(segment.bytes)).font(.system(size: 11)).lineLimit(1).fixedSize()
            ViewThatFits(in: .horizontal) {
                if height >= 40 {
                    VStack(alignment: .leading, spacing: 2) {
                        name
                        size.opacity(0.8)
                    }
                    .fixedSize()
                }
                name
                size
                Color.clear.frame(width: 0, height: 0)
            }
        }
    }
}
