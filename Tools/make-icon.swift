// Generates Sources/Assets.xcassets/AppIcon.appiconset.
// Usage: swift Tools/make-icon.swift [output-dir]
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let outputDir = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Sources/Assets.xcassets/AppIcon.appiconset")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// Superellipse ("squircle") path, close to the macOS app icon shape.
func squircle(in r: CGRect, exponent n: CGFloat = 5) -> CGPath {
    let path = CGMutablePath()
    let a = r.width / 2, b = r.height / 2, cx = r.midX, cy = r.midY
    let steps = 720
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = cx + a * copysign(pow(abs(c), 2 / n), c)
        let y = cy + b * copysign(pow(abs(s), 2 / n), s)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

/// Draws the icon on a 1024×1024 canvas (y up).
func drawIcon(_ ctx: CGContext) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = squircle(in: body)

    // Drop shadow under the body.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.45))
    ctx.addPath(shape)
    ctx.setFillColor(color(0x15171C))
    ctx.fillPath()
    ctx.restoreGState()

    // Body: dark graphite gradient.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let bg = CGGradient(colorsSpace: space, colors: [color(0x353943), color(0x1A1C22), color(0x0C0D10)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    // Warm radial glow behind the helix.
    let glow = CGGradient(colorsSpace: space, colors: [color(0xFF6A2B, 0.28), color(0xFF6A2B, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 500), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 500), endRadius: 420, options: [])

    // Speaker-grille dots, very subtle.
    ctx.setFillColor(color(0xFFFFFF, 0.035))
    var gy: CGFloat = 130
    while gy < 920 {
        var gx: CGFloat = 130 + (Int(gy / 34) % 2 == 0 ? 0 : 17)
        while gx < 920 {
            ctx.fillEllipse(in: CGRect(x: gx - 4, y: gy - 4, width: 8, height: 8))
            gx += 34
        }
        gy += 34
    }
    ctx.restoreGState()

    // Helix: two sine strands with alternating front/back segments.
    let x0: CGFloat = 238, x1: CGFloat = 786, cy: CGFloat = 512, amp: CGFloat = 150
    let wavelength = (x1 - x0) / 2
    func strand(phase: CGFloat, from: CGFloat, to: CGFloat) -> CGPath {
        let p = CGMutablePath()
        var x = from
        p.move(to: CGPoint(x: x, y: cy + amp * sin(2 * .pi * (x - x0) / wavelength + phase)))
        while x < to {
            x = min(x + 2, to)
            p.addLine(to: CGPoint(x: x, y: cy + amp * sin(2 * .pi * (x - x0) / wavelength + phase)))
        }
        return p
    }
    let lineWidth: CGFloat = 46

    // Rungs between the strands.
    ctx.setLineCap(.round)
    ctx.setLineWidth(12)
    ctx.setStrokeColor(color(0xFFFFFF, 0.16))
    let rungs = 16
    for i in 1..<rungs {
        let x = x0 + (x1 - x0) * CGFloat(i) / CGFloat(rungs)
        let y = amp * sin(2 * .pi * (x - x0) / wavelength)
        if abs(y) < 30 { continue }
        ctx.move(to: CGPoint(x: x, y: cy + y * 0.78))
        ctx.addLine(to: CGPoint(x: x, y: cy - y * 0.78))
        ctx.strokePath()
    }

    // Back pass: both strands, dim.
    ctx.setLineWidth(lineWidth)
    ctx.setStrokeColor(color(0x6E2C17))
    for phase in [0, CGFloat.pi] {
        ctx.addPath(strand(phase: phase, from: x0, to: x1))
        ctx.strokePath()
    }

    // Front pass: between each peak and trough the descending strand is in front (like a twisted rope).
    let bright = CGGradient(colorsSpace: space, colors: [color(0xFFC04A), color(0xFF7A2E), color(0xFF3B3B)] as CFArray,
                            locations: [0, 0.5, 1])!
    let half = wavelength / 2
    for k in -1..<4 {
        let from = max(x0, x0 + wavelength / 4 + CGFloat(k) * half)
        let to = min(x1, x0 + wavelength / 4 + CGFloat(k + 1) * half)
        guard to > from else { continue }
        let path = strand(phase: (k + 2) % 2 == 0 ? 0 : .pi, from: from, to: to)
        let stroked = path.copy(strokingWithWidth: lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)

        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 36, color: color(0xFF6A2B, 0.85))
        ctx.addPath(stroked)
        ctx.setFillColor(color(0xFF7A2E))
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(stroked)
        ctx.clip()
        ctx.drawLinearGradient(bright, start: CGPoint(x: x0, y: cy + amp), end: CGPoint(x: x1, y: cy - amp), options: [])
        // Specular highlight along the top of the tube.
        ctx.setStrokeColor(color(0xFFFFFF, 0.35))
        ctx.setLineWidth(10)
        ctx.setLineCap(.round)
        ctx.translateBy(x: 0, y: 11)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // Glassy top edge highlight.
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let sheen = CGGradient(colorsSpace: space, colors: [color(0xFFFFFF, 0.10), color(0xFFFFFF, 0)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 700), options: [])
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.setStrokeColor(color(0xFFFFFF, 0.12))
    ctx.setLineWidth(3)
    ctx.strokePath()
    ctx.restoreGState()
}

func render(size: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)
    drawIcon(ctx)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest), "failed to write \(url.path)")
}

try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = points * scale
        let file = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        writePNG(render(size: pixels), to: outputDir.appendingPathComponent(file))
        images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": file])
    }
}
let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "xcode"]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: outputDir.appendingPathComponent("Contents.json"))

let catalog = outputDir.deletingLastPathComponent().appendingPathComponent("Contents.json")
if !FileManager.default.fileExists(atPath: catalog.path) {
    try #"{"info":{"author":"xcode","version":1}}"#.data(using: .utf8)!.write(to: catalog)
}
print("Wrote \(images.count) icons to \(outputDir.path)")
