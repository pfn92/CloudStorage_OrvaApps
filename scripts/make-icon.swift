// Draws the CloudDrive app icon and writes every size macOS needs.
//   swift scripts/make-icon.swift
// Edit the colours or shapes below and re-run to change the icon.
import AppKit

let canvas: CGFloat = 1024
let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "App/Assets.xcassets/AppIcon.appiconset")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

func drawIcon(in ctx: CGContext) {
    // 1. Background tile: macOS-style rounded square with a sky-blue gradient.
    let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)

    ctx.saveGState()
    let tileShadow = NSShadow()
    tileShadow.shadowColor = color(0x000000, 0.28)
    tileShadow.shadowBlurRadius = 24
    tileShadow.shadowOffset = NSSize(width: 0, height: -10)
    tileShadow.set()
    color(0x3B6FE0).setFill()
    tilePath.fill()
    ctx.restoreGState()

    NSGradient(colors: [color(0x6FD3FF), color(0x3D8BFF), color(0x3554D1)],
               atLocations: [0, 0.55, 1], colorSpace: .sRGB)!
        .draw(in: tilePath, angle: -60)

    // Soft highlight across the top of the tile.
    ctx.saveGState()
    tilePath.addClip()
    NSGradient(starting: color(0xFFFFFF, 0.22), ending: color(0xFFFFFF, 0))!
        .draw(in: NSRect(x: 100, y: 560, width: 824, height: 364), angle: -90)
    ctx.restoreGState()

    // 2. White cloud, drawn as one shape with a single soft shadow.
    let cloud = NSBezierPath()
    cloud.append(NSBezierPath(roundedRect: NSRect(x: 252, y: 360, width: 520, height: 180), xRadius: 90, yRadius: 90))
    cloud.append(NSBezierPath(ovalIn: NSRect(x: 252, y: 420, width: 240, height: 240)))   // left puff
    cloud.append(NSBezierPath(ovalIn: NSRect(x: 360, y: 440, width: 340, height: 340)))   // top puff
    cloud.append(NSBezierPath(ovalIn: NSRect(x: 560, y: 400, width: 220, height: 220)))   // right puff
    cloud.windingRule = .nonZero

    ctx.saveGState()
    let cloudShadow = NSShadow()
    cloudShadow.shadowColor = color(0x0B2A7A, 0.35)
    cloudShadow.shadowBlurRadius = 36
    cloudShadow.shadowOffset = NSSize(width: 0, height: -18)
    cloudShadow.set()
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    color(0xFFFFFF).setFill()
    cloud.fill()
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    // Subtle shading on the cloud's underside.
    ctx.saveGState()
    cloud.addClip()
    NSGradient(starting: color(0xDCE9FF, 0), ending: color(0xC9DBF7, 0.9))!
        .draw(in: NSRect(x: 252, y: 360, width: 528, height: 200), angle: -90)
    ctx.restoreGState()

    // 3. A drive inside the cloud: the cloud *is* your drive.
    let drive = NSRect(x: 372, y: 405, width: 280, height: 92)
    let drivePath = NSBezierPath(roundedRect: drive, xRadius: 26, yRadius: 26)
    NSGradient(starting: color(0x5B7DB8), ending: color(0x2E4E8F))!.draw(in: drivePath, angle: -90)

    // Drive slot.
    let slot = NSBezierPath()
    slot.move(to: NSPoint(x: 408, y: 451))
    slot.line(to: NSPoint(x: 540, y: 451))
    slot.lineWidth = 14
    slot.lineCapStyle = .round
    color(0xFFFFFF, 0.55).setStroke()
    slot.stroke()

    // Status light: green = in sync.
    ctx.saveGState()
    let glow = NSShadow()
    glow.shadowColor = color(0x4CFF8A, 0.9)
    glow.shadowBlurRadius = 14
    glow.set()
    color(0x3DDC84).setFill()
    NSBezierPath(ovalIn: NSRect(x: 590, y: 436, width: 30, height: 30)).fill()
    ctx.restoreGState()
}

// Render the master image.
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas), pixelsHigh: Int(canvas),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
let gc = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = gc
gc.imageInterpolation = .high
drawIcon(in: gc.cgContext)
NSGraphicsContext.restoreGraphicsState()

let master = NSImage(size: NSSize(width: canvas, height: canvas))
master.addRepresentation(rep)

// Write each size the asset catalog needs.
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let sizes: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in sizes {
    let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let c = NSGraphicsContext(bitmapImageRep: out)!
    NSGraphicsContext.current = c
    c.imageInterpolation = .high
    master.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    try out.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent("\(name).png"))
}

let images = sizes.map { entry -> String in
    let base = entry.name.replacingOccurrences(of: "@2x", with: "")
    let points = base.split(separator: "_")[1]           // "16x16"
    let scale = entry.name.hasSuffix("@2x") ? "2x" : "1x"
    return #"    { "idiom" : "mac", "size" : "\#(points)", "scale" : "\#(scale)", "filename" : "\#(entry.name).png" }"#
}
let contents = "{\n  \"images\" : [\n" + images.joined(separator: ",\n") + "\n  ],\n  \"info\" : { \"version\" : 1, \"author\" : \"xcode\" }\n}\n"
try contents.write(to: outDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
print("Wrote \(sizes.count) icon sizes to \(outDir.path)")
