// generate-icon.swift — draws the Vardek icon with CoreGraphics and writes a PNG.
// Usage: swift generate-icon.swift <out.png> <size>
// Requires only CLT (CoreGraphics / ImageIO / UniformTypeIdentifiers — no AppKit).
//
// Design: macOS squircle, dark-glass radial background (admin palette),
// a stylized ultrawide panel face holding a grid of accent-colored widget
// tiles. Tile count drops at small sizes so 16 px stays legible.
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3, let size = Int(args[2]), size > 0 else {
    fputs("usage: swift generate-icon.swift <out.png> <size>\n", stderr)
    exit(1)
}
let s = CGFloat(size)
let url = URL(fileURLWithPath: args[1])

guard let ctx = CGContext(
    data: nil, width: size, height: size,
    bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("generate-icon: failed to create CGContext\n", stderr)
    exit(1)
}

func hex(_ v: Int, alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((v >> 16) & 0xFF) / 255,
            green: CGFloat((v >> 8) & 0xFF) / 255,
            blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
}

// MARK: — squircle background with dark-glass radial gradient (#2B3555 → #101321)
let corner = s * 0.2237   // macOS Big Sur+ icon corner ratio
let squircle = CGPath(roundedRect: CGRect(x: 0, y: 0, width: s, height: s),
                      cornerWidth: corner, cornerHeight: corner, transform: nil)
ctx.addPath(squircle)
ctx.clip()

let gradient = CGGradient(
    colorsSpace: CGColorSpaceCreateDeviceRGB(),
    colors: [hex(0x2B3555), hex(0x171B2C), hex(0x101321)] as CFArray,
    locations: [0, 0.55, 1]
)!
ctx.drawRadialGradient(
    gradient,
    startCenter: CGPoint(x: s * 0.25, y: s * 0.95), startRadius: 0,
    endCenter: CGPoint(x: s * 0.5, y: s * 0.5), endRadius: s * 0.95,
    options: [.drawsAfterEndLocation]
)

// MARK: — ultrawide panel face (32:9-ish), centered
let panelW = s * 0.76
let panelH = panelW * 0.36          // wide, but tall enough to read tiles
let panelX = (s - panelW) / 2
let panelY = (s - panelH) / 2
let panelR = s * 0.045

// soft glow behind the panel
ctx.saveGState()
ctx.setShadow(offset: .zero, blur: s * 0.06, color: hex(0x0A84FF, alpha: 0.55))
ctx.setFillColor(hex(0x0D1120))
ctx.addPath(CGPath(roundedRect: CGRect(x: panelX, y: panelY, width: panelW, height: panelH),
                   cornerWidth: panelR, cornerHeight: panelR, transform: nil))
ctx.fillPath()
ctx.restoreGState()

// thin bezel highlight
ctx.setStrokeColor(hex(0xFFFFFF, alpha: 0.14))
ctx.setLineWidth(max(1, s * 0.008))
ctx.addPath(CGPath(roundedRect: CGRect(x: panelX, y: panelY, width: panelW, height: panelH),
                   cornerWidth: panelR, cornerHeight: panelR, transform: nil))
ctx.strokePath()

// MARK: — widget tiles inside the panel
// 4×2 at full size; 3×2 under 64 px; 2×1 at 16 px so tiles never smear.
let cols = size >= 64 ? 4 : (size >= 32 ? 3 : 2)
let rows = size >= 32 ? 2 : 1
let inset = panelW * 0.04
let gutter = panelW * 0.025
let gridW = panelW - inset * 2
let gridH = panelH - inset * 2
let tileW = (gridW - gutter * CGFloat(cols - 1)) / CGFloat(cols)
let tileH = (gridH - gutter * CGFloat(rows - 1)) / CGFloat(rows)
let tileR = min(tileW, tileH) * 0.22

// accent palette: cyan, blue, purple + dim glass tiles (admin UI colors)
let accents: [Int: CGColor] = [   // [index: color] — rest are dim glass
    0: hex(0x64D2FF), 3: hex(0xBF5AF2), 5: hex(0x0A84FF), 6: hex(0x64D2FF),
]
let glass = hex(0xFFFFFF, alpha: 0.13)

for row in 0..<rows {
    for col in 0..<cols {
        let index = row * cols + col
        let x = panelX + inset + CGFloat(col) * (tileW + gutter)
        let y = panelY + inset + CGFloat(row) * (tileH + gutter)
        let color = accents[index] ?? glass
        ctx.setFillColor(color)
        if accents[index] != nil {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: tileH * 0.35, color: color.copy(alpha: 0.6))
        }
        ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: tileW, height: tileH),
                           cornerWidth: tileR, cornerHeight: tileR, transform: nil))
        ctx.fillPath()
        if accents[index] != nil { ctx.restoreGState() }
    }
}

// MARK: — write PNG
guard let image = ctx.makeImage() else {
    fputs("failed to create CGImage\n", stderr)
    exit(1)
}
guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("generate-icon: failed to create image destination\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else {
    fputs("failed to write \(url.path)\n", stderr)
    exit(1)
}
