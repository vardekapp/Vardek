// generate-dmg-background.swift — draws the DMG installer-window background.
// Usage: swift generate-dmg-background.swift <out.png> <width> <height> <version>
// Requires only CLT (CoreGraphics / CoreText / ImageIO — no AppKit).
//
// Layout matches make-release.sh's create-dmg geometry: a 660×400 window with
// the app icon centered at (165,200) and the Applications drop-link at (495,200)
// (top-left origin, window points). This art fills that window; render it at 2×
// (1320×800) for retina. It draws the title, a → arrow between the two icon
// slots, and a drag hint — the icons themselves are placed by Finder, not here.
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 5, let width = Int(args[2]), let height = Int(args[3]),
      width > 0, height > 0 else {
    fputs("usage: swift generate-dmg-background.swift <out.png> <width> <height> <version>\n", stderr)
    exit(1)
}
let version = args[4]
let url = URL(fileURLWithPath: args[1])

// The create-dmg window is 660×400 points; positions below are in that space and
// scaled up to the pixel size so the same numbers match Finder's icon coords.
let winW: CGFloat = 660, winH: CGFloat = 400
let factor = CGFloat(width) / winW

guard let ctx = CGContext(
    data: nil, width: width, height: height,
    bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("generate-dmg-background: failed to create CGContext\n", stderr)
    exit(1)
}

func hex(_ v: Int, alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((v >> 16) & 0xFF) / 255,
            green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
}
// Map a window point (top-left origin) to CGContext coords (bottom-left origin).
func P(_ wx: CGFloat, _ wyTop: CGFloat) -> CGPoint {
    CGPoint(x: wx * factor, y: CGFloat(height) - wyTop * factor)
}

// MARK: — background: vertical dark-glass gradient (admin/icon palette)
let gradient = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [hex(0x1B2033), hex(0x12151F), hex(0x0D0F16)] as CFArray,
    locations: [0, 0.6, 1]
)!
ctx.drawLinearGradient(
    gradient,
    start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: 0, y: 0),
    options: []
)

// MARK: — light name-plate chips behind the Finder icon labels.
// Finder renders the icon labels ("Vardek.app" / "Applications") in dark text
// and its color is NOT settable via a DMG, so on the dark background they're
// unreadable. Back each label with a light rounded chip → the dark text reads.
func chip(cx: CGFloat, cy: CGFloat, w: CGFloat, h: CGFloat) {
    let rect = CGRect(x: (cx - w / 2) * factor, y: CGFloat(height) - (cy + h / 2) * factor,
                      width: w * factor, height: h * factor)
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: h / 2 * factor, cornerHeight: h / 2 * factor, transform: nil))
    ctx.setFillColor(hex(0xE8ECF5, alpha: 0.92))
    ctx.fillPath()
}
chip(cx: 165, cy: 286, w: 150, h: 30)   // under Vardek.app
chip(cx: 495, cy: 286, w: 150, h: 30)   // under Applications

// MARK: — arrow between the icon slots (app right edge ~229, Apps left ~431)
let accent = hex(0x7AA2F7)     // dashboard widget accent
let ay = 200.0                  // icon-row center (window y, top origin)
let ax0 = 250.0, ax1 = 405.0    // shaft start/end (window x)
let headLen = 26.0, headHalf = 15.0
ctx.setStrokeColor(accent)
ctx.setLineWidth(6 * factor)
ctx.setLineCap(.round)
ctx.move(to: P(ax0, ay))
ctx.addLine(to: P(ax1 - headLen * 0.6, ay))
ctx.strokePath()
// arrowhead (filled triangle)
ctx.setFillColor(accent)
ctx.move(to: P(ax1, ay))
ctx.addLine(to: P(ax1 - headLen, ay - headHalf))
ctx.addLine(to: P(ax1 - headLen, ay + headHalf))
ctx.closePath()
ctx.fillPath()

// MARK: — text (CoreText, no AppKit)
func drawCentered(_ string: String, fontName: String, size: CGFloat,
                  color: CGColor, centerX: CGFloat, topY: CGFloat) {
    let font = CTFontCreateWithName(fontName as CFString, size * factor, nil)
    // CoreText attribute keys (no AppKit — .font/.foregroundColor need it).
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
    let bounds = CTLineGetBoundsWithOptions(line, [.useOpticalBounds])
    let origin = P(centerX, topY)
    ctx.textPosition = CGPoint(x: origin.x - bounds.width / 2, y: origin.y - bounds.height)
    CTLineDraw(line, ctx)
}

drawCentered("Vardek \(version)", fontName: "HelveticaNeue-Bold", size: 30,
             color: hex(0xFFFFFF), centerX: 330, topY: 44)
drawCentered("Drag Vardek to the Applications folder to install",
             fontName: "HelveticaNeue", size: 13,
             color: hex(0xFFFFFF, alpha: 0.85), centerX: 330, topY: 340)

// MARK: — write PNG
guard let image = ctx.makeImage() else {
    fputs("generate-dmg-background: failed to create CGImage\n", stderr)
    exit(1)
}
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("generate-dmg-background: failed to create image destination\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else {
    fputs("generate-dmg-background: failed to write \(url.path)\n", stderr)
    exit(1)
}
