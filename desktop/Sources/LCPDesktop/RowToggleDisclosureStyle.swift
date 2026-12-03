import AppKit
import SwiftUI

/// Disclosures whose whole label row toggles (build 126): the chevron, the label text and the
/// empty space to its right. On macOS the system style toggles only from its chevron. A button
/// inside a label still handles its own clicks.
struct RowToggleDisclosureStyle: DisclosureGroupStyle {
    static func toggle(_ isExpanded: Binding<Bool>) {
        withAnimation(.easeInOut(duration: 0.18)) { isExpanded.wrappedValue.toggle() }
    }

    static func accessibilityValue(expanded: Bool) -> String { expanded ? "Expanded" : "Collapsed" }

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { Self.toggle(configuration.$isExpanded) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .frame(width: 12)
                        .accessibilityHidden(true)
                    configuration.label
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background {
                // Synthetic previews only: where the first disclosure's label text is, for a real click.
                if PreviewDisclosureClick.isRequested { PreviewDisclosureFrame() }
            }
            .onHover { inside in
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            .accessibilityValue(Self.accessibilityValue(expanded: configuration.isExpanded))
            .accessibilityHint(configuration.isExpanded ? "Collapses this section" : "Expands this section")
            if configuration.isExpanded {
                configuration.content
                    .padding(.leading, 18)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
    }
}

extension DisclosureGroupStyle where Self == RowToggleDisclosureStyle {
    static var rowToggle: RowToggleDisclosureStyle { RowToggleDisclosureStyle() }
}

/// Synthetic previews only (`--demo` with `--preview-click-disclosure`): clicks the label text of the
/// first disclosure in the captured window, the way a person would, to show the row toggling.
enum PreviewDisclosureClick {
    /// Each disclosure row's latest frame, in the order the rows first appeared.
    @MainActor static var order: [UUID] = []
    @MainActor static var frames: [UUID: CGRect] = [:]

    static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("--preview-click-disclosure") }

    @MainActor static func record(_ frame: CGRect, for id: UUID) {
        if frames[id] == nil { order.append(id) }
        frames[id] = frame
    }

    /// Clicks 40 pt in from the row's leading edge: on the label text, past the chevron.
    @MainActor static func click(in window: NSWindow) {
        guard let id = order.first, let frame = frames[id], let root = window.contentView else { return }
        let x = frame.minX + 40, y = root.isFlipped ? frame.midY : root.bounds.height - frame.midY
        let point = root.convert(NSPoint(x: x, y: y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                window.sendEvent(event)
            }
        }
    }
}

/// Synthetic previews only: keeps one disclosure row's frame current as the page lays out or scrolls.
private struct PreviewDisclosureFrame: View {
    @State private var id = UUID()

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { PreviewDisclosureClick.record(proxy.frame(in: .global), for: id) }
                .onChange(of: proxy.frame(in: .global)) { _, frame in PreviewDisclosureClick.record(frame, for: id) }
        }
    }
}
