import SwiftUI
import LCPContextCore

extension WorkspaceModel {
    /// Each class's colour: its stored choice, or the default for its term (computed, not saved).
    var classColors: [UUID: ClassColor] { ClassColor.assignments(for: state.classes) }

    func classColor(for classID: UUID?) -> ClassColor? {
        guard let classID else { return nil }
        return classColors[classID]
    }
}

/// A class's colour dot and short label. The label is always shown in ink, never in the colour,
/// so colour is never the only signal; the full title is the tooltip.
struct ClassBadge: View {
    let shortLabel: String
    var title: String?
    var color: ClassColor?
    var font: Font = .caption.weight(.medium)

    init(shortLabel: String, title: String? = nil, color: ClassColor?, font: Font = .caption.weight(.medium)) {
        self.shortLabel = shortLabel; self.title = title; self.color = color; self.font = font
    }

    init(_ enrollment: ClassEnrollment, color: ClassColor?, font: Font = .caption.weight(.medium)) {
        self.init(shortLabel: enrollment.shortLabel, title: enrollment.title, color: color, font: font)
    }

    static func accessibilityLabel(shortLabel: String, title: String?) -> String {
        guard let title, !title.isEmpty, title.caseInsensitiveCompare(shortLabel) != .orderedSame else { return shortLabel }
        return "\(shortLabel), \(title)"
    }

    var body: some View {
        HStack(spacing: 5) {
            if let color {
                Circle()
                    .fill(WorkspacePalette.classDot(color))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            }
            Text(verbatim: shortLabel)
                .font(font)
                .foregroundStyle(WorkspacePalette.ink)
                .lineLimit(1)
        }
        .help(title.map { $0.caseInsensitiveCompare(shortLabel) == .orderedSame ? $0 : "\(shortLabel): \($0)" } ?? shortLabel)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(shortLabel: shortLabel, title: title))
    }
}

/// Synthetic previews only (`--demo`): every class colour as a cover with white text and as a
/// dot on the surface and the canvas, in the current appearance.
struct ClassPaletteSheet: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Class colours").font(.title2.weight(.semibold))
                Spacer()
                Text((colorScheme == .dark ? "Dark" : "Light") + (WorkspacePalette.highContrastOverride == true ? " · Increase Contrast" : ""))
                    .font(.callout).foregroundStyle(WorkspacePalette.muted)
                Button("Done") { dismiss() }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                ForEach(ClassColor.allCases, id: \.self) { colour in
                    VStack(alignment: .leading, spacing: 0) {
                        Text("FICT \(ClassColor.allCases.firstIndex(of: colour)! + 1)01 · \(colour.name)")
                            .font(.system(.headline, design: .monospaced, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .background(WorkspacePalette.classCover(colour))
                        HStack(spacing: 0) {
                            sample(colour, on: WorkspacePalette.surface, label: "Surface")
                            sample(colour, on: WorkspacePalette.canvas, label: "Canvas")
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(WorkspacePalette.line) }
                }
            }
        }
        .padding(24)
        .frame(width: 860)
        .background(WorkspacePalette.canvas)
    }

    private func sample(_ colour: ClassColor, on background: Color, label: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(WorkspacePalette.classDot(colour)).frame(width: 10, height: 10)
            Rectangle().fill(WorkspacePalette.classDot(colour)).frame(width: 4, height: 16)
            Text(label).font(.caption).foregroundStyle(WorkspacePalette.ink)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background)
    }
}
