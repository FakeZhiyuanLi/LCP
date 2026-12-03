import SwiftUI

enum WorkspaceLayout {
    static let pageInset: CGFloat = 28
    static let pageWidth: CGFloat = 1_030
    /// The one corner radius for panels and fields (continuous corners).
    static let cornerRadius: CGFloat = 12
}

extension View {
    func workspacePage() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(WorkspaceLayout.pageInset)
            .frame(maxWidth: WorkspaceLayout.pageWidth, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
    }

    func workspacePageTitle() -> some View {
        font(.system(size: 34, weight: .semibold))
            .tracking(-0.9)
            .foregroundStyle(WorkspacePalette.ink)
            .accessibilityAddTraits(.isHeader)
    }

    func workspacePanel() -> some View {
        let shape = RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous)
        return background(WorkspacePalette.surface, in: shape)
            .overlay { shape.strokeBorder(WorkspacePalette.line).allowsHitTesting(false) }
    }

    /// The panel geometry with an accent outline: agent output waiting for your review.
    func workspacePanel(highlighted: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: WorkspaceLayout.cornerRadius, style: .continuous)
        return background(WorkspacePalette.surface, in: shape)
            .overlay {
                shape.strokeBorder(highlighted ? WorkspacePalette.accent : WorkspacePalette.line, lineWidth: highlighted ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
    }

    func workspaceListRow() -> some View {
        padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .workspacePanel()
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 3, leading: 0, bottom: 3, trailing: 0))
    }
}

/// Keeps the hit area and VoiceOver name on the native menu control.
struct MoreActionsMenu<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        Menu { content } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(title)
    }
}
