import SwiftUI
import LCPContextServices

struct SyncSignInForm: View {
    @ObservedObject var sync: SyncController
    @State private var username = ""
    @State private var password = ""
    @State private var recoverySecret = ""

    var body: some View {
        TextField("Username", text: $username).textContentType(.username)
        SecureField("Password", text: $password).textContentType(.password)
        if sync.needsRecoverySecretToSignIn {
            TextField("Recovery secret", text: $recoverySecret, prompt: Text("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX"))
                .font(.body.monospaced())
        }
        Button("Sign In") {
            sync.signIn(username: username, password: password, recoverySecret: recoverySecret.isEmpty ? nil : recoverySecret)
            password = ""
        }
        .buttonStyle(.borderedProminent)
        .disabled(username.isEmpty || password.isEmpty || sync.effectiveServerText.isEmpty)
    }
}

struct SyncSignUpForm: View {
    @ObservedObject var sync: SyncController
    @State private var invite = ""
    @State private var username = ""
    @State private var password = ""
    @State private var confirmation = ""

    var body: some View {
        TextField("Invite code", text: $invite)
        TextField("Username", text: $username).textContentType(.username)
        SecureField("Password (at least 12 characters)", text: $password).textContentType(.newPassword)
        SecureField("Confirm password", text: $confirmation).textContentType(.newPassword)
        if !confirmation.isEmpty && confirmation != password {
            Text("The passwords do not match.").font(.caption).foregroundStyle(.orange)
        }
        Button("Create Account") {
            sync.signUp(inviteCode: invite, username: username, password: password)
            password = ""; confirmation = ""
        }
        .buttonStyle(.borderedProminent)
        .disabled(invite.isEmpty || username.isEmpty || password.isEmpty || password != confirmation || sync.effectiveServerText.isEmpty)
        Text("Your password never leaves this Mac. LCP then shows a recovery secret once, and creates the account only after you confirm you saved it.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct SyncResetForm: View {
    @ObservedObject var sync: SyncController
    @State private var code = ""
    @State private var recoverySecret = ""
    @State private var password = ""
    @State private var confirmation = ""

    var body: some View {
        Text("An operator reset restores your sign-in only. Your encrypted data also needs your recovery secret, unless this Mac is still signed in to the account.")
            .font(.caption).foregroundStyle(.secondary)
        TextField("Reset code from the operator", text: $code)
        TextField("Recovery secret", text: $recoverySecret, prompt: Text("XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX"))
            .font(.body.monospaced())
        SecureField("New password (at least 12 characters)", text: $password).textContentType(.newPassword)
        SecureField("Confirm new password", text: $confirmation).textContentType(.newPassword)
        Button("Reset Password") {
            sync.completeReset(code: code, recoverySecret: recoverySecret, newPassword: password)
            password = ""; confirmation = ""
        }
        .buttonStyle(.borderedProminent)
        .disabled(code.isEmpty || password.isEmpty || password != confirmation || sync.effectiveServerText.isEmpty)
    }
}

struct SyncChangePasswordSection: View {
    @ObservedObject var sync: SyncController
    @State private var current = ""
    @State private var new = ""
    @State private var confirmation = ""

    var body: some View {
        Section("Change password") {
            SecureField("Current password", text: $current).textContentType(.password)
            SecureField("New password (at least 12 characters)", text: $new).textContentType(.newPassword)
            SecureField("Confirm new password", text: $confirmation).textContentType(.newPassword)
            Button("Change Password") {
                sync.changePassword(current: current, new: new)
                current = ""; new = ""; confirmation = ""
            }
            .disabled(current.isEmpty || new.isEmpty || new != confirmation || sync.activity != nil)
            Text("Other Macs are signed out and need the new password. Every agent token stops working: rotate each grant in \(SettingsSection.agentSharing.path) and give the agent its new token. This Mac keeps publishing its shares. Your recovery secret stays the same.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct SyncDeleteAccountSection: View {
    @ObservedObject var sync: SyncController
    @State private var username = ""
    @State private var password = ""
    @State private var confirming = false

    var body: some View {
        Section("Delete account") {
            Text("The server holds the account for 7 days, during which its operator can cancel the deletion; then the account and all its backups are deleted. Every Mac is signed out now. This library stays on this Mac.")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Username", text: $username)
            SecureField("Password", text: $password).textContentType(.password)
            Button("Delete Account…", role: .destructive) { confirming = true }
                .disabled(username.isEmpty || password.isEmpty || sync.activity != nil)
        }
        .confirmationDialog("Delete your LCP Sync account?", isPresented: $confirming) {
            Button("Delete Account", role: .destructive) {
                sync.deleteAccount(username: username, password: password)
                password = ""
            }
        } message: {
            Text("All backups of every library on this account will be deleted after 7 days.")
        }
    }
}
