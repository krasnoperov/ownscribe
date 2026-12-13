// Renders the 1024×1024 app icon "Mist": one thin line — a voice wave that fades
// into a line of text and runs into a cursor. Usage: swift make_icon.swift out.png
import AppKit

let out = CommandLine.arguments[1]
let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r / 255, g / 255, b / 255, a])!
}

// macOS squircle body with a soft drop shadow (Big Sur+ grid: 824pt body, centred).
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: rgb(40, 50, 60, 0.22))
ctx.addPath(shape); ctx.setFillColor(rgb(250, 249, 246)); ctx.fillPath()
ctx.restoreGState()

// Background: pale sage mist.
ctx.saveGState()
ctx.addPath(shape); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [rgb(246, 250, 247), rgb(223, 234, 228)] as CFArray, locations: nil)!
ctx.drawLinearGradient(bg, start: CGPoint(x: 200, y: 924), end: CGPoint(x: 820, y: 100), options: [])

// The wave: rises, fades, flattens into a line.
let mid: CGFloat = 512, x0: CGFloat = 196, x1: CGFloat = 700
let wave = CGMutablePath()
wave.move(to: CGPoint(x: x0, y: mid))
for i in 0...400 {
    let t = CGFloat(i) / 400
    let envelope = sin(.pi * min(1, t * 1.15)) * (1 - t * 0.85)
    wave.addLine(to: CGPoint(x: x0 + (x1 - x0) * t, y: mid + 210 * envelope * sin(t * 2 * .pi * 5.5)))
}
wave.addLine(to: CGPoint(x: 760, y: mid))
ctx.setLineCap(.round); ctx.setLineJoin(.round)
ctx.addPath(wave); ctx.setStrokeColor(rgb(38, 70, 62)); ctx.setLineWidth(15); ctx.strokePath()

// The cursor: a thin coral I-beam.
let cx: CGFloat = 796, h: CGFloat = 360, serif: CGFloat = 64
ctx.setStrokeColor(rgb(240, 108, 88)); ctx.setLineWidth(14)
ctx.move(to: CGPoint(x: cx, y: mid - h / 2)); ctx.addLine(to: CGPoint(x: cx, y: mid + h / 2))
for y in [mid - h / 2, mid + h / 2] {
    ctx.move(to: CGPoint(x: cx - serif / 2, y: y)); ctx.addLine(to: CGPoint(x: cx + serif / 2, y: y))
}
ctx.strokePath()
ctx.restoreGState()

// Faint hairline edge so the light icon holds its shape on light backgrounds.
ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 1, dy: 1), cornerWidth: 184, cornerHeight: 184, transform: nil))
ctx.setStrokeColor(rgb(0, 0, 0, 0.06)); ctx.setLineWidth(2); ctx.strokePath()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
