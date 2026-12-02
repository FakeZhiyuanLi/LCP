import SwiftUI
import AppKit

/// The five class tabs. Former tabs moved rather than disappeared: Coursework is part of
/// Plan, Capture is the Lectures header, History is Notes, and Search Sources is the
/// class search field above the tabs.
enum CourseSection: String, CaseIterable {
    case planner = "Plan"
    case chat = "Chat"
    case materials = "Materials"
    case lectures = "Lectures"
    case notes = "Notes"

    var symbol: String {
        switch self {
        case .planner: "sparkles"
        case .chat: "bubble.left.and.bubble.right"
        case .materials: "doc.on.doc"
        case .lectures: "waveform"
        case .notes: "note.text"
        }
    }
}

struct CourseSectionPicker: View {
    @Binding var selection: CourseSection
    @FocusState private var focused: CourseSection?
    /// The ring shows only for focus that came from the keyboard (Tab or arrows),
    /// not for the initial focus at launch or a click.
    @State private var keyboardFocus = false

    var body: some View {
        HStack {
            ViewThatFits(in: .horizontal) {
                row(showsSymbols: true)
                row(showsSymbols: false)
                Picker("Class section", selection: $selection) {
                    ForEach(CourseSection.allCases, id: \.self) { section in
                        Label(section.rawValue, systemImage: section.symbol).tag(section)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .focusEffectDisabled()
        .onChange(of: focused) { _, value in
            keyboardFocus = value != nil && NSApp.currentEvent?.type == .keyDown
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Class sections")
    }

    private func row(showsSymbols: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(CourseSection.allCases, id: \.self) { section in
                Button {
                    selection = section
                } label: {
                    HStack(spacing: 5) {
                        if showsSymbols { Image(systemName: section.symbol).accessibilityHidden(true) }
                        Text(section.rawValue)
                    }
                    .font(.system(size: 12, weight: section == selection ? .semibold : .regular))
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .foregroundStyle(section == selection ? WorkspacePalette.accent : WorkspacePalette.ink)
                    .background(section == selection ? WorkspacePalette.tintSurface : .clear, in: Capsule())
                    .overlay {
                        if focused == section && keyboardFocus {
                            RoundedRectangle(cornerRadius: 40, style: .circular).strokeBorder(WorkspacePalette.accent, lineWidth: 1.5).allowsHitTesting(false)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .focusable(true, interactions: .edit)
                .focused($focused, equals: section)
                .focusEffectDisabled()
                .accessibilityAddTraits(section == selection ? .isSelected : [])
                .onKeyPress(.leftArrow) { move(from: section, by: -1) }
                .onKeyPress(.rightArrow) { move(from: section, by: 1) }
            }
        }
        .fixedSize().padding(3)
        .background(WorkspacePalette.surface, in: Capsule())
        // A pill drawn as a large-radius rounded rectangle: a stroked Capsule rendered a
        // straight sliver just past each end.
        .overlay { RoundedRectangle(cornerRadius: 40, style: .circular).strokeBorder(WorkspacePalette.line).allowsHitTesting(false) }
    }

    private func move(from section: CourseSection, by offset: Int) -> KeyPress.Result {
        let choices = CourseSection.allCases
        guard let index = choices.firstIndex(of: section) else { return .ignored }
        let next = choices[(index + offset + choices.count) % choices.count]
        selection = next
        focused = next
        keyboardFocus = true
        return .handled
    }
}
