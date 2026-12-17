import SwiftUI
import CameraLinkCore

/// Rect of an aspect-fit image of `content` size inside `container`.
func aspectFitRect(content: CGSize, in container: CGSize) -> CGRect {
    guard content.width > 0, content.height > 0 else { return CGRect(origin: .zero, size: container) }
    let s = min(container.width / content.width, container.height / content.height)
    let size = CGSize(width: content.width * s, height: content.height * s)
    return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2, width: size.width, height: size.height)
}

/// Guides drawn over the preview only — never burned into the recording or the virtual camera.
struct PreviewOverlay: View {
    let frameSize: CGSize
    let guide: FramingGuide
    let showGrid: Bool
    let showCenter: Bool
    let face: CGRect?
    let showFace: Bool

    var body: some View {
        GeometryReader { geo in
            let r = aspectFitRect(content: frameSize, in: geo.size)
            Canvas { ctx, _ in
                let line = Color.white.opacity(0.35)
                if showGrid || guide == .thirds {
                    var p = Path()
                    for i in 1...2 {
                        let x = r.minX + r.width * CGFloat(i) / 3, y = r.minY + r.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: r.minY)); p.addLine(to: CGPoint(x: x, y: r.maxY))
                        p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: r.maxX, y: y))
                    }
                    ctx.stroke(p, with: .color(line), lineWidth: 0.75)
                }
                if showCenter || guide == .center {
                    var p = Path()
                    p.move(to: CGPoint(x: r.midX - 14, y: r.midY)); p.addLine(to: CGPoint(x: r.midX + 14, y: r.midY))
                    p.move(to: CGPoint(x: r.midX, y: r.midY - 14)); p.addLine(to: CGPoint(x: r.midX, y: r.midY + 14))
                    ctx.stroke(p, with: .color(.white.opacity(0.8)), lineWidth: 1)
                }
                if let ins = guide.insets, !guide.verticalOnly || frameSize.height > frameSize.width {
                    let safe = CGRect(x: r.minX + r.width * ins.left, y: r.minY + r.height * ins.top,
                                      width: r.width * (1 - ins.left - ins.right), height: r.height * (1 - ins.top - ins.bottom))
                    // Shade the areas covered by platform UI.
                    var shade = Path(r)
                    shade.addRect(safe)
                    ctx.fill(shade, with: .color(.black.opacity(0.35)), style: FillStyle(eoFill: true))
                    ctx.stroke(Path(safe), with: .color(.yellow.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                }
                if showFace, let f = face {
                    let fr = CGRect(x: r.minX + f.minX * r.width, y: r.minY + f.minY * r.height, width: f.width * r.width, height: f.height * r.height)
                    let headroom = f.minY
                    // Talking-head rule of thumb: eyes near the top third → face top ~8–20 % from the top.
                    let good = headroom > 0.05 && headroom < 0.25 && abs(f.midX - 0.5) < 0.12
                    ctx.stroke(Path(roundedRect: fr, cornerRadius: 6), with: .color(good ? .green.opacity(0.8) : .orange.opacity(0.9)), lineWidth: 1.5)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

struct FramingHint: View {
    let face: CGRect?
    var body: some View {
        if let f = face {
            let hints: [String] = [
                f.minY < 0.05 ? "Too little headroom" : nil,
                f.minY > 0.28 ? "Too much headroom — tilt down or raise the phone" : nil,
                f.midX < 0.38 ? "Move right / pan left" : nil,
                f.midX > 0.62 ? "Move left / pan right" : nil,
                f.width < 0.18 ? "Move closer" : nil,
            ].compactMap { $0 }
            if let h = hints.first {
                Label(h, systemImage: "person.crop.rectangle")
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.6), in: Capsule())
            }
        }
    }
}
