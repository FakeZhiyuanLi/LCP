// Makes LCP's app icon artwork (build 114: "Paper" light, "Navy" dark).
//
//   xcrun swift desktop/scripts/make-app-icon.swift layers   # Icon Composer layers + icon.json
//   xcrun swift desktop/scripts/make-app-icon.swift package  # LCP.icns, sidebar marks, website copies
//
// `layers` draws the open book (two curved pages over a page-edge layer) with CoreGraphics into
// desktop/Resources/LCP.icon. `package` renders that document with Icon Composer's ictool and
// places each rendering on the standard macOS icon grid (an 824 px tile on a 1024 px canvas,
// scaled per size) with a soft drop shadow, for macOS 14–15 (LCP.icns), the sidebar marks and the
// website's copies. Colors come from website/site.css.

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

// MARK: Book geometry (1024 px canvas = the Icon Composer tile; y grows downwards)

/// The original silhouette (build 108's book-light.png), scaled to 78% of the tile's width and
/// optically centred (its box sits a little above the tile's centre, since the page curves
/// carry visual weight at the bottom).
let original = (center: CGPoint(x: 511.5, y: 561.5), width: 662.0)
let scale = 0.78 * 1024 / original.width
let center = CGPoint(x: 512, y: 515)

func point(_ x: Double, _ y: Double) -> CGPoint {
    CGPoint(x: center.x + (x - original.center.x) * scale, y: center.y + (y - original.center.y) * scale)
}

/// One page: curved top and bottom edges, straight outer and spine edges. `mirror` gives the right page.
func page(mirror: Bool, offset: CGPoint = .zero) -> CGPath {
    func p(_ x: Double, _ y: Double) -> CGPoint {
        let mirrored = mirror ? 2 * original.center.x - x : x
        let q = point(mirrored, y)
        return CGPoint(x: q.x + (mirror ? -offset.x : offset.x) * scale, y: q.y + offset.y * scale)
    }
    let path = CGMutablePath()
    path.move(to: p(196, 338))
    path.addQuadCurve(to: p(503, 378), control: p(380, 346))
    path.addLine(to: p(503, 765))
    path.addQuadCurve(to: p(196, 716), control: p(380, 720))
    path.closeSubpath()
    return path
}

/// Draws in a top-left-origin coordinate space.
func flipped(_ size: Int, _ draw: (CGContext) -> Void) -> CGContext {
    let context = canvas(size)
    context.translateBy(x: 0, y: CGFloat(size))
    context.scaleBy(x: 1, y: -1)
    draw(context)
    return context
}

func pagesLayer(gradient: (top: Int, bottom: Int)) -> CGContext {
    flipped(1024) { context in
        context.addPath(page(mirror: false)); context.addPath(page(mirror: true))
        context.clip()
        let top = point(0, 338).y, bottom = point(0, 765).y
        let colors = [color(gradient.top), color(gradient.bottom)] as CFArray
        let fill = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!
        context.drawLinearGradient(fill, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
}

func edgesLayer(_ hex: Int) -> CGContext {
    flipped(1024) { context in
        context.setFillColor(color(hex))
        context.addPath(page(mirror: false, offset: CGPoint(x: -15, y: 19)))
        context.addPath(page(mirror: true, offset: CGPoint(x: -15, y: 19)))
        context.fillPath()
    }
}

/// Mint dot near the top-right of the tile, about 12% of its width (Navy only).
func dotLayer(_ hex: Int?) -> CGContext {
    flipped(1024) { context in
        guard let hex else { return }
        let diameter = 0.12 * 1024
        context.setFillColor(color(hex))
        context.fillEllipse(in: CGRect(x: 848 - diameter / 2, y: 150 - diameter / 2, width: diameter, height: diameter))
    }
}

func srgb(_ hex: Int) -> String {
    String(format: "srgb:%.5f,%.5f,%.5f,1.00000", Double((hex >> 16) & 255) / 255, Double((hex >> 8) & 255) / 255, Double(hex & 255) / 255)
}

func makeLayers() throws {
    let assets = document.appendingPathComponent("Assets")
    try? FileManager.default.removeItem(at: assets)
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    try write(pagesLayer(gradient: (0x3D6CE8, 0x2448C2)), to: assets.appendingPathComponent("pages-light.png"))
    try write(pagesLayer(gradient: (0xDBE7FB, 0xDBE7FB)), to: assets.appendingPathComponent("pages-dark.png"))
    try write(edgesLayer(0xFFC7B0), to: assets.appendingPathComponent("edges-light.png"))
    try write(edgesLayer(0x2F5FE3), to: assets.appendingPathComponent("edges-dark.png"))
    try write(dotLayer(nil), to: assets.appendingPathComponent("dot-light.png"))
    try write(dotLayer(0x9FF0C7), to: assets.appendingPathComponent("dot-dark.png"))
    func layer(_ name: String) -> [String: Any] {
        ["name": name, "image-name-specializations": [["value": "\(name)-light.png"], ["appearance": "dark", "value": "\(name)-dark.png"]]]
    }
    let json: [String: Any] = [
        "fill-specializations": [
            ["value": ["linear-gradient": [srgb(0xFFFFFF), srgb(0xE3EBFF)]]],
            ["appearance": "dark", "value": ["linear-gradient": [srgb(0x1D2D57), srgb(0x0D1424)]]],
        ],
        "groups": [[
            // The first layer is drawn on top.
            "layers": [layer("dot"), layer("pages"), layer("edges")],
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

/// The rendition on the macOS icon grid: the tile at 824/1024 of the canvas, centred, with a
/// soft drop shadow.
func gridIcon(_ rendition: String, size: Int, scratch: URL) throws -> CGContext {
    let tile = max(1, Int((Double(size) * 824 / 1024).rounded()))
    let rendered = scratch.appendingPathComponent("\(rendition)-\(tile).png")
    if !FileManager.default.fileExists(atPath: rendered.path) { try render(rendition, size: tile, to: rendered) }
    let image = NSBitmapImageRep(data: try Data(contentsOf: rendered))!.cgImage!
    let context = canvas(size)
    let unit = CGFloat(size) / 1024
    context.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 24 * unit, color: color(0x000000, 0.28))
    let origin = CGFloat(size - tile) / 2
    context.draw(image, in: CGRect(x: origin, y: origin, width: CGFloat(tile), height: CGFloat(tile)))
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
