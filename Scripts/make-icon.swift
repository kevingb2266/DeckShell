// Draws the DeckShell app icon (1024 px PNG) with CoreGraphics.
// Usage: swift Scripts/make-icon.swift <output.png>
import AppKit

let side = 1024.0
let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png")

let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(side), pixelsHigh: Int(side), bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor {
    NSColor(calibratedRed: r, green: g, blue: b, alpha: a)
}

// The macOS icon shape: a squircle covering the full canvas.
let plate = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: side, height: side), xRadius: 234, yRadius: 234)
NSGradient(colors: [color(0.09, 0.55, 0.60), color(0.05, 0.34, 0.42)])!
    .draw(in: plate, angle: -65)

// A darker screen with a light title bar: the "deck" of the workbench.
let screen = NSRect(x: 164, y: 196, width: 696, height: 556)
let screenPath = NSBezierPath(roundedRect: screen, xRadius: 34, yRadius: 34)
NSGraphicsContext.current?.saveGraphicsState()
screenPath.addClip()
color(0.07, 0.10, 0.15).setFill()
screen.fill()
let bar = NSRect(x: screen.minX, y: screen.maxY - 92, width: screen.width, height: 92)
NSGradient(colors: [color(0.13, 0.19, 0.27), color(0.10, 0.15, 0.21)])!.draw(in: NSBezierPath(rect: bar), angle: 90)
for (index, tint) in [color(1.0, 0.42, 0.39), color(1.0, 0.76, 0.30), color(0.36, 0.86, 0.56)].enumerated() {
    tint.setFill()
    NSBezierPath(ovalIn: NSRect(x: screen.minX + 34 + CGFloat(index) * 44, y: bar.midY - 13, width: 26, height: 26)).fill()
}
NSGraphicsContext.current?.restoreGraphicsState()

// The prompt: ">_"
let prompt = NSAttributedString(string: ">_", attributes: [
    .font: NSFont.monospacedSystemFont(ofSize: 300, weight: .bold),
    .foregroundColor: color(0.62, 0.94, 0.88),
])
let promptSize = prompt.size()
prompt.draw(at: NSPoint(x: screen.minX + 64, y: screen.minY + 96))

// A short teal "command line" after the cursor.
color(0.62, 0.94, 0.88, 0.55).setFill()
NSBezierPath(roundedRect: NSRect(x: screen.minX + 64 + promptSize.width + 44, y: screen.minY + 118, width: 190, height: 26), xRadius: 13, yRadius: 13).fill()

NSGraphicsContext.restoreGraphicsState()

let png = bitmap.representation(using: .png, properties: [:])!
try! png.write(to: output)
print("wrote \(output.path)")
