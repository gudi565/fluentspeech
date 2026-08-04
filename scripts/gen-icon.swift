import AppKit
import Foundation

// Generates a 1024×1024 app icon (deep indigo→teal rounded square + white speech-waveform bars)
// and an AppIcon.iconset with all required sizes. Run via: swift scripts/gen-icon.swift
// Then: iconutil -c icns Distribution/AppIcon.iconset  →  AppIcon.icns (see scripts/build-icon.sh).
//
// The mark is intentionally minimal and swap-friendly — drop a designed 1024 PNG at
// Distribution/icon-master.png to override this programmatic art.

let outDir = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "Distribution/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

// MARK: - Draw the 1024 master

let S: CGFloat = 1024
let master = NSImage(size: NSSize(width: S, height: S))
master.lockFocus()

// Rounded-square background with a diagonal gradient.
let rect = NSRect(x: 0, y: 0, width: S, height: S)
let bgPath = NSBezierPath(roundedRect: rect.insetBy(dx: 0, dy: 0), xRadius: S * 0.223, yRadius: S * 0.223)
let gradient = NSGradient(
    colors: [
        NSColor(red: 0.16, green: 0.22, blue: 0.50, alpha: 1),  // deep indigo
        NSColor(red: 0.08, green: 0.52, blue: 0.60, alpha: 1),  // teal
    ]
)!
gradient.draw(in: bgPath, angle: -60)

// A soft white "glow" disc behind the waveform for depth.
let glow = NSBezierPath(ovalIn: NSRect(x: S * 0.20, y: S * 0.20, width: S * 0.60, height: S * 0.60))
NSColor.white.withAlphaComponent(0.10).setFill()
glow.fill()

// Speech waveform: 5 rounded vertical bars, ascending to the center (like an equalizer / voice).
let barCount = 5
let barW = S * 0.085
let gap = S * 0.052
let totalW = CGFloat(barCount) * barW + CGFloat(barCount - 1) * gap
var x = (S - totalW) / 2
let heights: [CGFloat] = [0.30, 0.55, 0.72, 0.50, 0.36]
for h in heights {
    let bh = S * h
    let barRect = NSRect(x: x, y: (S - bh) / 2, width: barW, height: bh)
    let bar = NSBezierPath(roundedRect: barRect, xRadius: barW / 2, yRadius: barW / 2)
    NSColor.white.setFill()
    bar.fill()
    x += barW + gap
}

master.unlockFocus()

// MARK: - Export the iconset sizes

let sizes: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

func writePNG(_ image: NSImage, pixels px: Int, to path: String) throws {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    )!
    rep.size = NSSize(width: px, height: px)
    let prev = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.clear.set()
    NSRect(x: 0, y: 0, width: px, height: px).fill()
    image.draw(in: NSRect(x: 0, y: 0, width: px, height: px),
               from: .zero, operation: .sourceOver, fraction: 1.0)
    NSGraphicsContext.current = prev
    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "icon", code: 1)
    }
    try png.write(to: URL(fileURLWithPath: path))
}

for (name, px) in sizes {
    try writePNG(master, pixels: px, to: "\(outDir)/\(name).png")
}

// Also drop a 1024 master PNG for easy preview / override source.
try writePNG(master, pixels: 1024, to: "Distribution/icon-master.png")

print("✔ iconset 写入 \(outDir)（\(sizes.count) 个尺寸）")
print("  下一步: iconutil -c icns \"\(outDir)\" -o Distribution/AppIcon.icns")
