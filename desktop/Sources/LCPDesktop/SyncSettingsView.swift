import SwiftUI
import LCPContextServices

/// Settings > Sync: encrypted backup to the student's own LCP Sync server.
struct SyncSettingsView: View {
    @ObservedObject var sync: SyncController
    @State private var mode = SignedOutMode.signIn
    @State private var showingRestore = false
    @State private var revoking: SyncDevice?
    @State private var confirmingOverride = false

    enum SignedOutMode: String, CaseIterable, Identifiable {
        case signIn = "Sign In", signUp = "Sign Up", reset = "Reset Password"
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            Section("LCP Sync") {
                Text("LCP encrypts your classes and transcripts on this Mac before they leave it, so the server stores your backups only as encrypted data. Classes you share in \(SettingsSection.agentSharing.path) are the exception: the server can read those. If you lose both your password and your recovery secret, your backup cannot be recovered.")
                    .font(.callout).foregroundStyle(.secondary)
                if sync.isDemoProfile {
                    Label("The demo profile never syncs.", systemImage: "nosign")
                } else {
                    TextField("Server", text: $sync.serverText, prompt: Text("https://your-server.example"))
                        .textFieldStyle(.roundedBorder)
                        .disabled(sync.serverLocked || sync.activity != nil)
                        .accessibilityLabel("LCP Sync server address")
                    if let binding = sync.binding, !sync.isSignedIn {
                        Text("This library backs up to \(binding.username). Sign in to that account to continue.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !sync.isDemoProfile {
                if sync.isSignedIn { signedIn } else { signedOut }
            }
            if let activity = sync.activity, !activity.isEmpty {
                ProgressView(activity).controlSize(.small)
            }
            if let error = sync.errorMessage {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange).textSelection(.enabled)
            } else if let notice = sync.notice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary).textSelection(.enabled)
            }
            if !sync.unavailableAfterRestore.isEmpty {
                Section("Unavailable after restore") {
                    Text("These transcripts were missing or damaged on the server and were left out. The rest of the library was restored.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(sync.unavailableAfterRestore) { item in Text(item.filename) }
                }
            }
        }
        .formStyle(.grouped)
        .task { sync.refreshAccount() }
        .sheet(isPresented: Binding(get: { sync.recoverySecretToShow != nil }, set: { _ in })) {
            if let secret = sync.recoverySecretToShow {
                SyncRecoverySecretSheet(secret: secret, confirm: { sync.confirmRecoverySecretSaved() }, cancel: { sync.cancelSignUp() })
            }
        }
        .confirmationDialog("Make this Mac's copy the newest backup?", isPresented: $confirmingOverride) {
            Button("Back Up Anyway", role: .destructive) { sync.backUpAnyway() }
        } message: {
            Text("Another Mac backed up this library since this Mac did. Its backups stay on the server, but this Mac's copy becomes the newest one and later backups continue from it.")
        }
        .sheet(isPresented: $showingRestore) { SyncRestoreSheet(sync: sync) }
        .sheet(item: $revoking) { device in
            SyncPasswordPrompt(title: "Revoke \(device.name)?",
                               message: "That Mac is signed out of LCP Sync. Enter your password to confirm.",
                               action: "Revoke") { password in sync.revokeDevice(device, password: password) }
        }
        .confirmationDialog("The restored library would exceed the 64 MB library limit.",
                            isPresented: Binding(get: { sync.pendingRestoreChoice != nil }, set: { if !$0 { sync.resolveRestoreChoice(currentRevisionsOnly: false) } }),
                            titleVisibility: .visible) {
            Button("Restore Current Transcripts Only") { sync.resolveRestoreChoice(currentRevisionsOnly: true) }
            Button("Cancel", role: .cancel) { sync.resolveRestoreChoice(currentRevisionsOnly: false) }
        } message: {
            Text("LCP can restore only the current transcript of each lecture, leaving out earlier revisions.")
        }
    }

    @ViewBuilder private var signedOut: some View {
        Section {
            Picker("Account", selection: $mode) {
                ForEach(SignedOutMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch mode {
            case .signIn: SyncSignInForm(sync: sync)
            case .signUp: SyncSignUpForm(sync: sync)
            case .reset: SyncResetForm(sync: sync)
            }
        }
        .disabled(sync.activity != nil)
    }

    @ViewBuilder private var signedIn: some View {
        Section("Backup") {
            if let binding = sync.binding {
                LabeledContent("Account", value: binding.username)
            }
            if let account = sync.accountInfo {
                LabeledContent("Storage used") {
                    Text("\(ByteCountFormatter.string(fromByteCount: Int64(account.bytesUsed), countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: Int64(account.quotaBytes), countStyle: .file))")
                }
            }
            LabeledContent("Last backup", value: sync.lastBackupAt?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet")
            if let status = sync.lastStatus {
                LabeledContent("Status") { Text(status).multilineTextAlignment(.trailing) }
            }
            if sync.backupConflict {
                Label(SyncError.backupConflict(latestSeq: 0).localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                Button("Back Up Anyway…") { confirmingOverride = true }.disabled(sync.backupRunning)
            }
            HStack {
                Button(sync.backupRunning ? "Backing Up…" : "Back Up Now", systemImage: "arrow.up.circle") { sync.backUpNow() }
                    .disabled(sync.backupRunning || sync.restoreRunning)
                Button("Restore into a New Library…") { sync.loadRestoreLibraries(); showingRestore = true }
                    .disabled(sync.restoreRunning || sync.activity != nil)
                Spacer()
                Button("Sign Out") { sync.signOut() }.disabled(sync.activity != nil)
            }
            Text("Backups run automatically after changes and every 30 minutes. They include terms, classes, lecture details and transcripts — not audio, materials, chats, coursework or connections.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Devices") {
            ForEach(sync.devices) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name + (device.current ? " (this Mac)" : ""))
                        if let used = device.lastUsedAt {
                            Text("Last used \(Date(timeIntervalSince1970: TimeInterval(used)).formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !device.current {
                        Button("Revoke…", role: .destructive) { revoking = device }.disabled(sync.activity != nil)
                    }
                }
            }
            if sync.devices.isEmpty { Text("Loading devices…").foregroundStyle(.secondary) }
        }
        SyncChangePasswordSection(sync: sync)
        SyncDeleteAccountSection(sync: sync)
    }
}
