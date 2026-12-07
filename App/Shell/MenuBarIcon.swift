import AppKit

/// The app icon's dashboard layout, drawn as a template so it takes the menu bar's color.
/// During a cleanup the tiles breathe in sequence using the same loading wave as the charts.
enum MenuBarIcon {
    static let frameRate: Double = 30
    static let pointSize = NSSize(width: 18, height: 18)

    /// Equal bottom tiles and a centered System Data grid. The background panel drops
    /// out of the template so all four inner squares read on a one-color menu bar.
    static let tiles: [CGRect] = {
        let inset: CGFloat = 1
        let gutter: CGFloat = 0.875
        let tileSide: CGFloat = 4.75
        let innerSide: CGFloat = 4.5

        let middle = inset + tileSide + gutter
        let trailing = middle + tileSide + gutter
        let upperSide = 2 * tileSide + gutter
        let innerInset = (upperSide - (2 * innerSide + gutter)) / 2
        let innerLeading = middle + innerInset
        let innerTrailing = innerLeading + innerSide + gutter
        let innerTop = inset + innerInset
        let innerBottom = innerTop + innerSide + gutter

        return [
            CGRect(x: inset, y: inset, width: tileSide, height: upperSide),
            CGRect(x: innerLeading, y: innerTop, width: innerSide, height: innerSide),
            CGRect(x: innerTrailing, y: innerTop, width: innerSide, height: innerSide),
            CGRect(x: innerTrailing, y: innerBottom, width: innerSide, height: innerSide),
            CGRect(x: trailing, y: trailing, width: tileSide, height: tileSide),
            CGRect(x: middle, y: trailing, width: tileSide, height: tileSide),
            CGRect(x: innerLeading, y: innerBottom, width: innerSide, height: innerSide),
            CGRect(x: inset, y: trailing, width: tileSide, height: tileSide),
        ]
    }()

    /// The loading wave passes through the tiles in drawing order. At rest every tile is fully visible.
    static func visibility(rank: Int, at date: Date?) -> Double {
        guard let date else { return 1 }
        return LoadingWave.opacity(date, index: rank, count: tiles.count, loading: true, reduceMotion: false)
    }

    static func image(at date: Date?) -> NSImage {
        let image = NSImage(size: pointSize, flipped: true) { bounds in
            let unit = min(bounds.width, bounds.height) / pointSize.width
            let origin = CGPoint(x: bounds.midX - pointSize.width * unit / 2,
                                 y: bounds.midY - pointSize.height * unit / 2)
            for (rank, tile) in tiles.enumerated() {
                let shown = visibility(rank: rank, at: date)
                let shrink = 0.25 * (1 - shown)
                let shape = tile.insetBy(dx: tile.width * shrink / 2, dy: tile.height * shrink / 2)
                let rect = CGRect(x: origin.x + shape.minX * unit, y: origin.y + shape.minY * unit,
                                  width: shape.width * unit, height: shape.height * unit)
                let radius = 0.85 * unit
                NSColor.black.withAlphaComponent(shown).setFill()
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
