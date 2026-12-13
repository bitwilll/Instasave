// Draws Savebox's 1024 px app icon. Usage: swift Scripts/make-icon.swift <output.png>
import AppKit

let output = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon-1024.png")
let size = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// macOS icon grid: an 824 pt rounded square centred on the 1024 canvas.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: tile, xRadius: 186, yRadius: 186)

NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
shadow.shadowBlurRadius = 28
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.set()
NSColor(calibratedRed: 0.10, green: 0.16, blue: 0.36, alpha: 1).setFill()
shape.fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.saveGraphicsState()
shape.addClip()
NSGradient(colors: [
    NSColor(calibratedRed: 0.07, green: 0.47, blue: 0.62, alpha: 1),
    NSColor(calibratedRed: 0.13, green: 0.30, blue: 0.78, alpha: 1),
    NSColor(calibratedRed: 0.33, green: 0.20, blue: 0.74, alpha: 1),
])!.draw(in: tile, angle: -60)
// A soft highlight across the top.
NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: tile.minX, y: tile.midY, width: tile.width, height: tile.height / 2), angle: -90)
NSGraphicsContext.restoreGraphicsState()

// The glyph: a box with a bookmark ribbon, drawn as two SF Symbols.
func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
}

let box = symbol("archivebox.fill", pointSize: 430, weight: .regular)
let boxRect = NSRect(x: (CGFloat(size) - box.size.width) / 2, y: 250, width: box.size.width, height: box.size.height)
NSGraphicsContext.saveGraphicsState()
let glyphShadow = NSShadow()
glyphShadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
glyphShadow.shadowBlurRadius = 18
glyphShadow.shadowOffset = NSSize(width: 0, height: -8)
glyphShadow.set()
box.draw(in: boxRect)
NSGraphicsContext.restoreGraphicsState()

let ribbon = symbol("bookmark.fill", pointSize: 170, weight: .semibold)
let ribbonTinted = NSImage(size: ribbon.size, flipped: false) { rect in
    ribbon.draw(in: rect)
    NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.30, alpha: 1).set()
    rect.fill(using: .sourceAtop)
    return true
}
ribbonTinted.draw(in: NSRect(x: boxRect.maxX - ribbon.size.width - 40, y: boxRect.maxY - ribbon.size.height * 0.62,
                             width: ribbon.size.width, height: ribbon.size.height))

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: output)
print(output.path)
