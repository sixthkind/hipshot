import AppKit

/// The menu bar glyph ("HipShot bang"), drawn as a vector so it stays sharp at
/// any scale. The outline is the Regular weight of `Resources/hipshot.symbol.svg`
/// (an SF Symbols template). A template image: macOS tints it for light, dark
/// and highlighted menu bars from its alpha alone.
enum MenuBarIcon {
    private static let outline: [(CGFloat, CGFloat)] = [
        (42.991, 70.433), (43.325, 70.460), (43.659, 70.353), (43.926, 70.153),
        (44.113, 69.859), (44.166, 69.512), (44.099, 69.179), (43.926, 68.898),
        (32.634, 56.619), (63.132, 46.929), (63.453, 46.755), (63.680, 46.475),
        (63.786, 46.128), (63.746, 45.768), (63.586, 45.461), (63.319, 45.220),
        (62.972, 45.114), (39.948, 42.124), (73.316, 1.508), (73.490, 1.175),
        (73.517, 0.801), (73.396, 0.440), (73.143, 0.174), (72.809, 0.013),
        (72.422, 0.000), (72.075, 0.147), (27.162, 30.045), (26.414, 6.901),
        (26.334, 6.540), (26.121, 6.247), (25.827, 6.060), (25.467, 5.993),
        (25.119, 6.073), (24.812, 6.273), (24.612, 6.567), (12.493, 35.530),
        (1.602, 23.771), (1.335, 23.571), (1.001, 23.478), (0.667, 23.518),
        (0.360, 23.665), (0.133, 23.918), (0.000, 24.239), (0.000, 24.572),
        (6.273, 60.076), (6.367, 60.329), (5.779, 36.451), (10.331, 47.209),
        (17.431, 30.245), (17.885, 44.139), (43.819, 26.881), (24.532, 50.346),
        (38.360, 52.148), (23.131, 56.485), (30.205, 62.852), (18.232, 63.826)
    ]
    private static let glyphSize = CGSize(width: 73.517, height: 70.460)

    static func make(height: CGFloat = 18) -> NSImage {
        let size = NSSize(width: height, height: height)
        let image = NSImage(size: size, flipped: true) { rect in
            // Fit the glyph in the square with a point of margin, centred.
            let inner = rect.insetBy(dx: 1, dy: 1)
            let scale = min(inner.width / glyphSize.width, inner.height / glyphSize.height)
            let origin = CGPoint(
                x: rect.midX - glyphSize.width * scale / 2,
                y: rect.midY - glyphSize.height * scale / 2
            )
            let path = NSBezierPath()
            for (index, point) in outline.enumerated() {
                let p = CGPoint(x: origin.x + point.0 * scale, y: origin.y + point.1 * scale)
                index == 0 ? path.move(to: p) : path.line(to: p)
            }
            path.close()
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "HipShot"
        return image
    }
}
