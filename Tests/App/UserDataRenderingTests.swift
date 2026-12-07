import SwiftUI
import XCTest
import MacSpaceSdk
@testable import MacSpaceApp

@MainActor
final class UserDataRenderingTests: XCTestCase {
    func testDashboardFitsTheExtraTileAtTheDefaultSize() {
        let sizes = [Bento.Size(width: 1, height: 1), Bento.Size(width: 2, height: 2)]
            + Array(repeating: Bento.Size(width: 1, height: 1), count: 5)
        let size = CGSize(width: Theme.defaultSize.width - 2 * Theme.frame, height: Theme.defaultSize.height - 2 * Theme.frame)
        XCTAssertFalse(HomeView.arrangement(for: size, sizes: sizes).scrolls)
    }

    private var denseFolder: [UsageSegment] {
        let sizes: [UInt64] = [411_000, 222_000, 184_000, 85_450, 27_830, 21_090, 18_000, 10_000, 7_000, 6_000, 4_000, 3_000]
        let names = ["Archive", "Library", "Coding", "Movies", "Downloads", ".codex", "Pictures", ".local", "Temporary",
                     ".platformio", "Applications", "A very long unbroken filename"]
        return (sizes + (0..<160).map { UInt64(350 - $0 * 2) }).enumerated().map { index, size in
            UsageSegment(id: "/folder/\(index)", label: index < names.count ? names[index] : "Small folder \(index)",
                         bytes: size * 1_000_000, tone: .series(index))
        }
    }

    func testDenseMapKeepsEveryByteWithoutOverlapping() throws {
        let segments = denseFolder
        let total = segments.reduce(UInt64(0)) { $0 + $1.bytes }
        for width in [460.0, 620.0, 940.0] {
            let size = CGSize(width: width, height: 150)
            let blocks = MeasuredBlockLayout.blocks(segments, in: size, groupSmallBlocks: true)
            XCTAssertLessThanOrEqual(blocks.count, 10)
            XCTAssertEqual(blocks.reduce(UInt64(0)) { $0 + $1.segment.bytes }, total)
            let packed = try XCTUnwrap(blocks.last)
            XCTAssertEqual(packed.id, MeasuredBlockLayout.otherID)
            XCTAssertTrue(packed.isVisible)
            let bounds = CGRect(origin: .zero, size: size)
            for (index, block) in blocks.enumerated() where block.isVisible {
                XCTAssertTrue(bounds.contains(block.rect))
                XCTAssertEqual(block.area.width * block.area.height / (size.width * size.height),
                               Double(block.segment.bytes) / Double(total), accuracy: 0.0001)
                for other in blocks.dropFirst(index + 1) where other.isVisible {
                    XCTAssertFalse(block.rect.intersects(other.rect), "Visible blocks overlap at width \(width)")
                }
            }
        }
    }

    func testAccountBlocksKeepMeasuredProportions() {
        let accounts = [
            UsageSegment(id: "/large", label: "Large", bytes: 99_000, tone: .series(0)),
            UsageSegment(id: "/small", label: "Small", bytes: 1_000, tone: .series(1)),
            UsageSegment(id: "/waiting", label: "Waiting", bytes: 0, tone: .series(2)),
        ]
        let size = CGSize(width: 600, height: 150)
        let blocks = MeasuredBlockLayout.blocks(accounts, in: size, groupSmallBlocks: false)
        XCTAssertEqual(blocks.map(\.id), ["/large", "/small"])
        XCTAssertEqual(blocks[1].area.width * blocks[1].area.height / (size.width * size.height), 0.01, accuracy: 0.0001)
    }

    func testDenseMapRendersAtBothWindowWidthsInLightAndDark() throws {
        for (name, scheme) in [("dark", PaletteScheme.deep), ("light", PaletteScheme.paper)] {
            for width in [460.0, 620.0] {
                let view = MeasuredBlocks(segments: denseFolder, tint: .teal, groupSmallBlocks: true,
                                          open: { _ in }, hovered: .constant(nil))
                    .frame(width: width, height: 150)
                    .padding(20).background(TileBackdrop(tint: .teal))
                    .environment(\.design, Design(scheme: scheme))
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let image = try XCTUnwrap(renderer.cgImage)
                if let directory = ProcessInfo.processInfo.environment["MACSPACE_SNAPSHOT_DIR"] {
                    try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                        .write(to: URL(fileURLWithPath: directory).appendingPathComponent("user-data-\(name)-\(Int(width)).png"))
                }
            }
        }
    }
}
