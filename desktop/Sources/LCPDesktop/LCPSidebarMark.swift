import AppKit
import SwiftUI

/// The sidebar logo. `NSApp.applicationIconImage` is a single light snapshot of
/// the app icon that ignores the effective appearance, so the sidebar draws
/// bundled light and dark renditions of the same mark instead.
enum LCPSidebarMark {
    static func resourceName(for colorScheme: ColorScheme) -> String {
        colorScheme == .dark ? "LCPMark-Dark" : "LCPMark-Light"
    }

    static func image(for colorScheme: ColorScheme, in bundle: Bundle = .main) -> NSImage? {
        guard let url = bundle.url(forResource: resourceName(for: colorScheme), withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }

    private static let bundled: [ColorScheme: NSImage] = [ColorScheme.light, .dark].reduce(into: [:]) { images, scheme in
        images[scheme] = image(for: scheme)
    }

    /// Falls back to the app icon when the marks are not bundled (e.g. `swift run`).
    static func cachedImage(for colorScheme: ColorScheme) -> NSImage {
        bundled[colorScheme] ?? NSApp.applicationIconImage
    }
}
