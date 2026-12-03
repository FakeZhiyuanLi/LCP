import AppKit
import SwiftUI
import LCPContextServices

/// Shown once during sign-up. The account is created only after the student confirms saving it.
struct SyncRecoverySecretSheet: View {
    let secret: String
    let confirm: () -> Void
    let cancel: () -> Void
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Save your recovery secret", systemImage: "key").font(.title2.weight(.semibold))
            Text("If you forget your password, this secret and a reset code from the operator restore access to your encrypted backups. LCP shows it only now and cannot show it again. Your account is created when you confirm; if you cancel, nothing is created and this secret is discarded.")
            Text(secret)
                .font(.system(.title3, design: .monospaced))
                .textSelection(.enabled)
                .padding()
                .frame(maxWidth: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Recovery secret")
            Button("Copy") { SensitivePasteboard.copy(secret) }
            Text("A copied secret is marked concealed for clipboard managers and cleared after 60 seconds.").font(.caption).foregroundStyle(.secondary)
            Toggle("I saved my recovery secret somewhere safe", isOn: $saved)
            HStack {
                Button("Cancel Sign-Up", action: cancel)
                Spacer()
                Button("Create Account", action: confirm).keyboardShortcut(.defaultAction).buttonStyle(.accentProminent).disabled(!saved)
            }
        }
        .padding(24)
        .frame(width: 520)
        .interactiveDismissDisabled()
    }
}

struct SyncRestoreSheet: View {
    @ObservedObject var sync: SyncController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restore into a New Library").font(.title2.weight(.semibold))
            Text("LCP downloads the latest backup of the library you choose, verifies every transcript and opens it as a new library. This library is not changed.")
                .font(.callout).foregroundStyle(.secondary)
            if sync.restoreLibraries.isEmpty {
                Text(sync.activity != nil ? "Loading backups…" : "No backups on this account yet.").foregroundStyle(.secondary)
            }
            List(sync.restoreLibraries) { library in
                HStack {
                    VStack(alignment: .leading) {
                        Text(library.libraryID == sync.binding?.libraryID ? "This library" : "Library \(library.libraryID.prefix(8))")
                        Text(detail(library)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Restore…") {
                        dismiss()
                        sync.restore(libraryID: library.libraryID)
                    }
                    .disabled(sync.restoreRunning)
                }
            }
            .frame(minHeight: 160)
            HStack { Spacer(); Button("Close") { dismiss() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20)
        .frame(width: 520, height: 380)
    }

    private func detail(_ library: SyncLibrarySummary) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(library.bytes), countStyle: .file)
        let when = library.latestGenerationAt.map { Date(timeIntervalSince1970: TimeInterval($0)).formatted(date: .abbreviated, time: .shortened) } ?? "never"
        return "Last backup \(when) · \(library.generationCount) backup\(library.generationCount == 1 ? "" : "s") · \(size)"
    }
}

struct SyncPasswordPrompt: View {
    let title: String
    let message: String
    let action: String
    let confirm: (String) -> Void
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary)
            SecureField("Password", text: $password).textContentType(.password)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(action, role: .destructive) {
                    confirm(password)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.accentProminent)
                .disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}
