import SwiftUI
import LCPContextCore
import LCPContextServices

/// The global Planner's width rule, read the way Home reads its grid width.
enum PlannerLayout {
    /// The context column (classes and coursework), the width of Chat's history panel.
    static let contextWidth: CGFloat = 290
    /// Two columns from this much content width.
    static let twoColumnMinimum: CGFloat = 800
    static let columnSpacing: CGFloat = 20
    /// Prose lines stay about this long.
    static let proseWidth: CGFloat = 600
    /// Coming-up rows shown before "Show All".
    static let collapsedRows = 4
    /// More active classes than this go inside a disclosure.
    static let chipLimit = 12

    enum Section: CaseIterable { case classes, request, plan, comingUp }

    /// One column: the class chips, the request, the plan, then coming-up coursework (as on the
    /// class page's Plan tab, where coursework is also below the plan).
    static let oneColumnOrder: [Section] = [.classes, .request, .plan, .comingUp]

    /// VoiceOver reads the request first in both layouts: higher values are read earlier.
    static func voiceOverPriority(_ section: Section) -> Double {
        switch section {
        case .request: 3
        case .plan: 2
        case .classes: 1
        case .comingUp: 0
        }
    }

    static func contentWidth(viewportWidth: CGFloat) -> CGFloat {
        min(viewportWidth, WorkspaceLayout.pageWidth) - 2 * WorkspaceLayout.pageInset
    }

    static func usesTwoColumns(viewportWidth: CGFloat) -> Bool {
        contentWidth(viewportWidth: viewportWidth) >= twoColumnMinimum
    }
}

/// Elapsed time as "m:ss", shared by Chat's status capsule and the Planner's progress row.
enum AgentElapsed {
    static func label(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.down)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Chat's provider menu: a borderless menu with a sparkles label. Chat shows the name and model
/// in the label; the Planner shows the name, keeps the model in the menu and tooltip, and adds
/// "Manage AI Services…".
struct AgentProviderMenu: View {
    let profiles: [AgentProviderProfile]
    @Binding var selection: UUID?
    var showsModelInLabel = true
    var addTitle = "Add BYOK Provider…"
    let addProvider: () -> Void
    var manageServices: (() -> Void)? = nil

    private var selected: AgentProviderProfile? { profiles.first { $0.id == selection } }

    var body: some View {
        Menu {
            if profiles.isEmpty {
                Button(addTitle, systemImage: "key") { addProvider() }
            } else {
                Picker("Agent provider", selection: $selection) {
                    ForEach(profiles) { profile in
                        Text("\(profile.name) · \(profile.model)").tag(Optional(profile.id))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            if let manageServices {
                Divider()
                Button("Manage AI Services…") { manageServices() }
            }
        } label: {
            Label(selected.map { showsModelInLabel ? "\($0.name) · \($0.model)" : $0.name } ?? "Choose an agent",
                  systemImage: "sparkles")
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 280, alignment: .leading)
        .accessibilityLabel("Agent provider")
    }
}

/// Places subviews in rows, wrapping to the next row when one is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if !row.indices.isEmpty && needed > width {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

/// A class toggle chip: a checkmark and label. Selected chips use the tinted surface with an
/// accent outline; unselected ones use the surface with a line stroke and muted text.
struct ClassChipToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(configuration.isOn ? WorkspacePalette.accent : WorkspacePalette.muted)
                configuration.label
                    .foregroundStyle(configuration.isOn ? WorkspacePalette.ink : WorkspacePalette.muted)
                    .lineLimit(1)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(configuration.isOn ? WorkspacePalette.tintSurface : WorkspacePalette.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(configuration.isOn ? WorkspacePalette.accent : WorkspacePalette.line) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Suggestion chips under the request editor.
struct PlannerSuggestion: Identifiable {
    let title: String
    let request: String
    var id: String { title }

    static let all = [
        PlannerSuggestion(title: "Plan this week", request: "Plan my study time for the next 7 days."),
        PlannerSuggestion(title: "Prepare for the next exam", request: "Help me prepare for my next exam."),
        PlannerSuggestion(title: "Catch up on lectures", request: "Catch me up on lectures I missed."),
    ]
}

/// One coming-up row: the class and title, a short due date with a warning icon when past due,
/// status only when it adds information, and a small open-source button. One VoiceOver element.
struct PlannerCourseworkRow: View {
    let item: PlannerSource
    var showsClass = true
    let open: (SourceCitation) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                if showsClass {
                    Text(verbatim: item.classLabel).font(.caption.weight(.medium)).foregroundStyle(WorkspacePalette.muted)
                }
                Text(verbatim: item.title).font(.callout.weight(.semibold)).foregroundStyle(WorkspacePalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    if item.isPastDue {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text("Past due").fontWeight(.semibold)
                    }
                    Text(verbatim: detail)
                }
                .font(.caption)
                .foregroundStyle(WorkspacePalette.muted)
            }
            Spacer(minLength: 4)
            if let citation = item.citation {
                Button { open(citation) } label: {
                    Image(systemName: "arrow.up.forward.square")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(WorkspacePalette.muted)
                .help("View source")
                .accessibilityLabel("View source for \(item.title)")
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showsClass ? "\(item.classLabel), \(item.title)" : item.title)
        .accessibilityValue(spokenDetail)
        .accessibilityAction(named: "View source for \(item.title)") { if let citation = item.citation { open(citation) } }
    }

    private var detail: String {
        [item.dueLabel.map { (item.isPastDue ? "" : "Due ") + $0 } ?? "No due date", item.statusNote].compactMap { $0 }
            .joined(separator: " · ")
    }

    private var spokenDetail: String {
        ([item.isPastDue ? "Past due" : nil, item.dueLabel.map { (item.isPastDue ? "" : "Due ") + $0 } ?? "No due date", item.statusNote])
            .compactMap { $0 }.joined(separator: ", ")
    }
}
