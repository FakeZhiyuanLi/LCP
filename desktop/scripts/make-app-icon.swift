// Makes LCP's app icon artwork (build 119: stacked pages with a bookmark).
//
//   xcrun swift desktop/scripts/make-app-icon.swift layers   # Icon Composer layers + icon.json
//   xcrun swift desktop/scripts/make-app-icon.swift package  # LCP.icns, sidebar marks, website copies
//
// The design is flat: two rounded sheets, one behind the other, and a peach bookmark ribbon on
// the front sheet, on a pale (light) or navy (dark) tile. Coordinates are on a 100 × 100 tile.
// `layers` draws each shape as its own layer in desktop/Resources/LCP.icon (macOS 26 and later
// add their own lighting). `package` draws the same shapes flat, in the exact colours, inside the
// tile shape Icon Composer's ictool renders, and places it on the standard macOS icon grid (an
// 824 px tile on a 1024 px canvas, scaled per size) with a soft drop shadow: LCP.icns for macOS
// 14–15, the sidebar marks and the website's copies. Colours come from website/site.css.

import AppKit
import CoreGraphics
import Foundation

let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let resources = repository.appendingPathComponent("desktop/Resources")
let document = resources.appendingPathComponent("LCP.icon")
let ictool = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func canvas(_ size: Int) -> CGContext {
    CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func write(_ context: CGContext, to url: URL) throws {
    let image = context.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    try rep.representation(using: .png, properties: [:])!.write(to: url, options: .atomic)
}

// MARK: Design (100 × 100 tile units; y grows downwards)

struct Palette { let tile: Int; let back: Int; let front: Int; let ribbon: Int }
let light = Palette(tile: 0xF6F8FF, back: 0xA9BEF4, front: 0x2F5FE3, ribbon: 0xFFBFA3)
let dark = Palette(tile: 0x13203F, back: 0x3A4B78, front: 0x4B7CF3, ribbon: 0xFFBFA3)

let backSheet = CGRect(x: 33, y: 14, width: 46, height: 58)
let frontSheet = CGRect(x: 21, y: 24, width: 46, height: 58)
let sheetRadius: CGFloat = 10
/// Hangs from the front sheet's top edge, with a V notch at the bottom. 16 units wide (the mockup's
/// 12 smeared at 16 px, where the tile is 13 px), centred on the same line x = 52.
let ribbon: [CGPoint] = [CGPoint(x: 44, y: 24), CGPoint(x: 60, y: 24), CGPoint(x: 60, y: 54), CGPoint(x: 52, y: 48), CGPoint(x: 44, y: 54)]

enum Shape { case back, front, ribbon }

/// Draws one shape in tile units scaled to `size` pixels, in a top-left-origin context.
func draw(_ shape: Shape, _ palette: Palette, in context: CGContext, size: CGFloat) {
    let unit = size / 100
    switch shape {
    case .back, .front:
        let rect = shape == .back ? backSheet : frontSheet
        let scaled = CGRect(x: rect.minX * unit, y: rect.minY * unit, width: rect.width * unit, height: rect.height * unit)
        context.setFillColor(color(shape == .back ? palette.back : palette.front))
        context.addPath(CGPath(roundedRect: scaled, cornerWidth: sheetRadius * unit, cornerHeight: sheetRadius * unit, transform: nil))
        context.fillPath()
    case .ribbon:
        context.setFillColor(color(palette.ribbon))
        context.addLines(between: ribbon.map { CGPoint(x: $0.x * unit, y: $0.y * unit) })
        context.closePath()
        context.fillPath()
    }
}

/// Draws in a top-left-origin coordinate space.
func flipped(_ size: Int, _ body: (CGContext) -> Void) -> CGContext {
    let context = canvas(size)
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: 1, y: -1)
    body(context)
    return context
}

func layer(_ shape: Shape, _ palette: Palette) -> CGContext {
    flipped(1024) { draw(shape, palette, in: $0, size: 1024) }
}

func srgb(_ hex: Int) -> String {
    String(format: "srgb:%.5f,%.5f,%.5f,1.00000", Double((hex >> 16) & 255) / 255, Double((hex >> 8) & 255) / 255, Double(hex & 255) / 255)
}

func makeLayers() throws {
    let assets = document.appendingPathComponent("Assets")
    try? FileManager.default.removeItem(at: assets)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    try write(layer(.back, light), to: assets.appendingPathComponent("back-light.png"))
    try write(layer(.back, dark), to: assets.appendingPathComponent("back-dark.png"))
    try write(layer(.front, light), to: assets.appendingPathComponent("front-light.png"))
    try write(layer(.front, dark), to: assets.appendingPathComponent("front-dark.png"))
    try write(layer(.ribbon, light), to: assets.appendingPathComponent("ribbon.png")) // the same peach in both
    func entry(_ name: String, light: String, dark: String) -> [String: Any] {
        ["name": name, "image-name-specializations": [["value": light], ["appearance": "dark", "value": dark]]]
    }
    let json: [String: Any] = [
        "fill-specializations": [
            ["value": ["solid": srgb(light.tile)]],
            ["appearance": "dark", "value": ["solid": srgb(dark.tile)]],
        ],
        "groups": [[
            // The first layer is drawn on top.
            "layers": [entry("ribbon", light: "ribbon.png", dark: "ribbon.png"),
                       entry("front", light: "front-light.png", dark: "front-dark.png"),
                       entry("back", light: "back-light.png", dark: "back-dark.png")],
            "shadow": ["kind": "neutral", "opacity": 0.5],
            "translucency": ["enabled": false, "value": 0.5],
        ]],
        "supported-platforms": ["squares": ["macOS"]],
    ]
    try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: document.appendingPathComponent("icon.json"))
}

// MARK: Packaging

func render(_ rendition: String, size: Int, to url: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: ictool)
    process.arguments = [document.path, "--export-image", "--output-file", url.path, "--platform", "macOS", "--rendition", rendition,
                         "--width", "\(size)", "--height", "\(size)", "--scale", "1"]
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

/// The flat icon on the macOS icon grid: the tile at 824/1024 of the canvas, centred, in the
/// tile shape ictool renders (its alpha), with a soft drop shadow.
func gridIcon(_ rendition: String, size: Int, scratch: URL) throws -> CGContext {
    let palette = rendition == "Dark" ? dark : light
    let tile = max(1, Int((Double(size) * 824 / 1024).rounded()))
    let rendered = scratch.appendingPathComponent("\(rendition)-\(tile).png")
    if !FileManager.default.fileExists(atPath: rendered.path) { try render(rendition, size: tile, to: rendered) }
    let shape = NSBitmapImageRep(data: try Data(contentsOf: rendered))!
    // The tile's shape as a grey mask.
    let mask = CGContext(data: nil, width: tile, height: tile, bitsPerComponent: 8, bytesPerRow: 0,
                         space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    let pixels = mask.data!.bindMemory(to: UInt8.self, capacity: mask.bytesPerRow * tile)
    for y in 0..<tile {
        for x in 0..<tile {
            pixels[y * mask.bytesPerRow + x] = UInt8((shape.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255)
        }
    }
    let flat = flipped(tile) { context in
        context.setFillColor(color(palette.tile))
        context.fill(CGRect(x: 0, y: 0, width: tile, height: tile))
        for part in [Shape.back, .front, .ribbon] { draw(part, palette, in: context, size: CGFloat(tile)) }
    }
    let masked = canvas(tile)
    // The mask image is top-down like the rendering; flip it into CoreGraphics' bottom-up space.
    masked.translateBy(x: 0, y: CGFloat(tile)); masked.scaleBy(x: 1, y: -1)
    masked.clip(to: CGRect(x: 0, y: 0, width: tile, height: tile), mask: mask.makeImage()!)
    masked.translateBy(x: 0, y: CGFloat(tile)); masked.scaleBy(x: 1, y: -1)
    masked.draw(flat.makeImage()!, in: CGRect(x: 0, y: 0, width: tile, height: tile))
    let context = canvas(size)
    let unit = CGFloat(size) / 1024
    context.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 24 * unit, color: color(0x000000, 0.28))
    let origin = CGFloat(size - tile) / 2
    context.draw(masked.makeImage()!, in: CGRect(x: origin, y: origin, width: CGFloat(tile), height: CGFloat(tile)))
    return context
}

func package() throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-icon-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratch) }
    let iconset = scratch.appendingPathComponent("LCP.iconset")
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for factor in [1, 2] {
            let name = "icon_\(size)x\(size)\(factor == 2 ? "@2x" : "").png"
            try write(gridIcon("Default", size: size * factor, scratch: scratch), to: iconset.appendingPathComponent(name))
        }
    }
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["--convert", "icns", "--output", resources.appendingPathComponent("LCP.icns").path, iconset.path]
    try iconutil.run(); iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    try write(gridIcon("Default", size: 256, scratch: scratch), to: resources.appendingPathComponent("LCPMark-Light.png"))
    try write(gridIcon("Dark", size: 256, scratch: scratch), to: resources.appendingPathComponent("LCPMark-Dark.png"))
    let website = repository.appendingPathComponent("website/assets")
    try write(gridIcon("Default", size: 192, scratch: scratch), to: website.appendingPathComponent("lcp-icon.png"))
    try write(gridIcon("Dark", size: 192, scratch: scratch), to: website.appendingPathComponent("lcp-icon-dark.png"))
    try write(gridIcon("Default", size: 64, scratch: scratch), to: website.appendingPathComponent("lcp-mark.png"))
}

switch CommandLine.arguments.dropFirst().first {
case "layers": try makeLayers()
case "package": try package()
default:
    FileHandle.standardError.write(Data("usage: make-app-icon.swift layers|package\n".utf8))
    exit(2)
}
