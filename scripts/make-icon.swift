// Renders the CameraLink app icon (1024×1024 PNG) with CoreGraphics — no design-tool dependency.
//   swift scripts/make-icon.swift <out.png> [mac|ios]
// mac: Big Sur-style rounded square inset on a transparent canvas, with drop shadow.
// ios: full-bleed square (iOS applies its own mask).
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
let out = URL(fileURLWithPath: args.count > 1 ? args[1] : "icon.png")
let mac = (args.count > 2 ? args[2] : "mac") == "mac"
let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: cs, components: [r, g, b, a])! }
func gradient(_ colors: [CGColor], _ locs: [CGFloat]) -> CGGradient { CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs)! }

// Canvas / tile
let tile: CGRect = mac ? CGRect(x: 100, y: 100, width: 824, height: 824) : CGRect(x: 0, y: 0, width: S, height: S)
let radius: CGFloat = mac ? 185 : 0
let tilePath = CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil)

if mac {
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: c(0, 0, 0, 0.45))
    ctx.addPath(tilePath); ctx.setFillColor(c(0.07, 0.07, 0.08)); ctx.fillPath()
    ctx.restoreGState()
}
ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()
// Graphite background, lit from the top.
ctx.drawLinearGradient(gradient([c(0.20, 0.20, 0.22), c(0.06, 0.06, 0.07)], [0, 1]),
                       start: CGPoint(x: S / 2, y: tile.maxY), end: CGPoint(x: S / 2, y: tile.minY), options: [])

let u = tile.width / 824   // scale unit so both variants share proportions
let cx = tile.midX, cy = tile.midY

// Portrait 9:16 viewfinder corner brackets — the product's point: vertical video.
let fh = 560 * u, fw = fh * 9 / 16
let frame = CGRect(x: cx - fw / 2, y: cy - fh / 2, width: fw, height: fh)
let arm = 78 * u
ctx.setStrokeColor(c(1, 1, 1, 0.92)); ctx.setLineWidth(22 * u); ctx.setLineCap(.round); ctx.setLineJoin(.round)
for (p, dx, dy) in [(CGPoint(x: frame.minX, y: frame.maxY), 1.0, -1.0), (CGPoint(x: frame.maxX, y: frame.maxY), -1.0, -1.0),
                    (CGPoint(x: frame.minX, y: frame.minY), 1.0, 1.0), (CGPoint(x: frame.maxX, y: frame.minY), -1.0, 1.0)] {
    ctx.move(to: CGPoint(x: p.x, y: p.y + CGFloat(dy) * arm)); ctx.addLine(to: p); ctx.addLine(to: CGPoint(x: p.x + CGFloat(dx) * arm, y: p.y))
}
ctx.strokePath()

// Lens: brushed outer barrel, dark ring, deep-blue glass with highlights.
let lr = 150 * u
func circle(_ r: CGFloat) -> CGRect { CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r) }
ctx.saveGState()
ctx.addEllipse(in: circle(lr)); ctx.clip()
ctx.drawLinearGradient(gradient([c(0.78, 0.79, 0.82), c(0.36, 0.37, 0.40)], [0, 1]),
                       start: CGPoint(x: cx, y: cy + lr), end: CGPoint(x: cx, y: cy - lr), options: [])
ctx.restoreGState()
ctx.setFillColor(c(0.05, 0.05, 0.06)); ctx.fillEllipse(in: circle(lr * 0.84))
ctx.saveGState()
ctx.addEllipse(in: circle(lr * 0.66)); ctx.clip()
ctx.drawRadialGradient(gradient([c(0.16, 0.36, 0.78), c(0.06, 0.10, 0.30), c(0.01, 0.01, 0.05)], [0, 0.55, 1]),
                       startCenter: CGPoint(x: cx - lr * 0.15, y: cy + lr * 0.15), startRadius: 0,
                       endCenter: CGPoint(x: cx, y: cy), endRadius: lr * 0.66, options: [])
ctx.restoreGState()
ctx.setFillColor(c(1, 1, 1, 0.55)); ctx.fillEllipse(in: CGRect(x: cx - lr * 0.36, y: cy + lr * 0.14, width: lr * 0.22, height: lr * 0.22))
ctx.setFillColor(c(1, 1, 1, 0.22)); ctx.fillEllipse(in: CGRect(x: cx + lr * 0.12, y: cy - lr * 0.32, width: lr * 0.11, height: lr * 0.11))

// Recording dot, top-right inside the frame.
let dot = 30 * u
ctx.setShadow(offset: .zero, blur: 18 * u, color: c(1, 0.2, 0.15, 0.8))
ctx.setFillColor(c(1.0, 0.23, 0.19)); ctx.fillEllipse(in: CGRect(x: frame.maxX - 60 * u - dot, y: frame.maxY - 60 * u - dot, width: 2 * dot, height: 2 * dot))
ctx.restoreGState()

// Subtle top edge highlight on the tile (mac only — iOS adds its own).
if mac {
    ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 1, dy: 1), cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.setStrokeColor(c(1, 1, 1, 0.10)); ctx.setLineWidth(2); ctx.strokePath()
}

let img = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, img, nil)
guard CGImageDestinationFinalize(dest) else { fatalError("write failed") }
print("wrote \(out.path)")
