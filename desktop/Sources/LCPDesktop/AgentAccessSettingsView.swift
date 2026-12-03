import AppKit
import SwiftUI
import LCPContextCore
import LCPContextServices

/// Settings → Agents: share chosen classes with a remote agent through LCP Sync.
struct AgentAccessSettingsView: View {
    @ObservedObject var agent: AgentAccessController
    @ObservedObject var sync: SyncController
    let classes: [ClassEnrollment]
    var openLocalAgents: () -> Void = {}
    var openSyncSignIn: () -> Void = {}
    @State private var prompt: PasswordAction?
    @State private var revoking: AgentGrantView?

    enum PasswordAction: Identifiable {
        case rotate(AgentGrantView), takeOver(AgentGrantView)
        var id: String {
            switch self { case .rotate(let g): "rotate-" + g.id; case .takeOver(let g): "take-" + g.id }
        }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("Local agent apps (MCP grants and BYOK providers) are on the Connections page.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Connections", action: openLocalAgents)
                }
            }
            if sync.isDemoProfile {
                Section { Label("The demo profile never shares classes.", systemImage: "nosign") }
            } else if !sync.isSignedIn {
                Section(SettingsSection.agentSharing.title) {
                    Text("Sign in to LCP Sync in \(SettingsSection.lcpSync.path) to share classes with an agent such as Grok Bot, Hermes or Claude Code.")
                        .foregroundStyle(.secondary)
                    Button("Open LCP Sync", action: openSyncSignIn)
                }
            } else {
                AgentDisclosureSection(agent: agent)
                if agent.disclosureAccepted {
                    AgentCreateGrantSection(agent: agent, classes: classes)
                }
                grantList
            }
            if let activity = agent.activity, !activity.isEmpty { ProgressView(activity).controlSize(.small) }
            if let error = agent.errorMessage {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.orange).textSelection(.enabled)
            } else if let notice = agent.notice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { agent.refresh(); sync.refreshAccount() }
        .sheet(item: $agent.tokenToShow) { presentation in
            AgentTokenSheet(presentation: presentation) { agent.dismissToken() }
        }
        .sheet(item: $prompt) { action in
            switch action {
            case .rotate(let grant):
                SyncPasswordPrompt(title: "Rotate the token for \(grant.summary.name)?",
                                   message: "The agent's current token stops working. LCP shows the new token once.",
                                   action: "Rotate") { agent.rotate(grant, password: $0) }
            case .takeOver(let grant):
                SyncPasswordPrompt(title: "Publish \(grant.summary.name) from this library?",
                                   message: "This Mac becomes the only device that updates this share, and its next publish replaces the share on the server.",
                                   action: "Take Over") { agent.takeOver(grant, password: $0) }
            }
        }
        .confirmationDialog("Revoke \(revoking?.summary.name ?? "this grant")?", isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
            Button("Revoke", role: .destructive) { if let grant = revoking { agent.revoke(grant) }; revoking = nil }
        } message: {
            Text("The agent loses access at once and the server deletes everything shared with it. The agent's provider may keep whatever the agent already read.")
        }
    }

    @ViewBuilder private var grantList: some View {
        Section("Grants") {
            if agent.grants.isEmpty {
                Text("No agent has access to your classes.").foregroundStyle(.secondary)
            }
            ForEach(agent.grants) { grant in
                AgentGrantRow(grant: grant, agent: agent, classes: classes, devices: sync.devices, thisDevice: sync.thisDeviceID,
                              rotate: { prompt = .rotate(grant) }, takeOver: { prompt = .takeOver(grant) }, revoke: { revoking = grant })
            }
            if agent.grants.contains(where: \.createdHere) {
                Button(agent.publishing ? "Publishing…" : "Publish All Now", systemImage: "arrow.up.circle") { agent.publishNow() }
                    .disabled(agent.publishing || !sync.sharePublishingAllowed)
            }
        }
    }
}

struct AgentDisclosureSection: View {
    @ObservedObject var agent: AgentAccessController

    var body: some View {
        Section("Before you share") {
            Text("Your backups are encrypted so the server cannot read them. A class you share with an agent is different: the server can read it.")
            Text("Who can read a shared class: the server's operator, other services on the same server, and the agent's provider, whose servers receive the results of the agent's tool calls.")
            Text("LCP shares each class's course code, title, term, section and instructor's name, and each lecture's filename, capture time and time zone, duration and current transcript. Retired lectures are not shared. LCP never shares audio, materials, chats, notes or your other classes.")
            if agent.disclosureAccepted {
                Label("You accepted this before your first share.", systemImage: "checkmark.seal").foregroundStyle(.secondary)
            } else {
                Button("I Understand") { agent.acceptDisclosure() }.buttonStyle(.accentProminent)
            }
        }
        .font(.callout)
    }
}

struct AgentCreateGrantSection: View {
    @ObservedObject var agent: AgentAccessController
    let classes: [ClassEnrollment]
    @State private var name = ""
    @State private var selected: Set<UUID> = []
    @State private var limitStart = false
    @State private var startDate = Date()
    @State private var password = ""

    var body: some View {
        Section("Share classes with an agent") {
            TextField("Agent name", text: $name, prompt: Text("Grok Bot"))
            ForEach(classes) { item in
                Toggle(item.displayLabel, isOn: Binding(get: { selected.contains(item.id) },
                                                        set: { if $0 { selected.insert(item.id) } else { selected.remove(item.id) } }))
            }
            if classes.isEmpty { Text("Add a class first.").foregroundStyle(.secondary) }
            Toggle("Only lectures from a start date", isOn: $limitStart)
            if limitStart {
                DatePicker("Start date", selection: $startDate, displayedComponents: .date)
                Text("Lectures before this day, or without a capture time, are not shared.").font(.caption).foregroundStyle(.secondary)
            }
            SecureField("LCP Sync password", text: $password).textContentType(.password)
            Button("Create Grant") {
                agent.create(name: name, classIDs: classes.map(\.id).filter(selected.contains),
                             startDate: limitStart ? startDate : nil, password: password)
                password = ""
            }
            .buttonStyle(.accentProminent)
            .disabled(selected.isEmpty || password.isEmpty || agent.activity != nil)
        }
    }
}

struct AgentGrantRow: View {
    let grant: AgentGrantView
    @ObservedObject var agent: AgentAccessController
    let classes: [ClassEnrollment]
    let devices: [SyncDevice]
    let thisDevice: String?
    let rotate: () -> Void
    let takeOver: () -> Void
    let revoke: () -> Void

    private var summary: AgentGrantSummary { grant.summary }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(summary.name).font(.headline)
                Text(statusLabel).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if summary.status != .revoked {
                    Button("Rotate…", action: rotate).disabled(agent.activity != nil)
                    Button("Revoke…", role: .destructive, action: revoke).disabled(agent.activity != nil)
                }
            }
            Text("Classes: " + classNames).font(.caption)
            Text("Created \(date(summary.createdAt))" + (summary.startDate.map { " · lectures from \($0.prefix(10))" } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
            if summary.status != .revoked {
                Label("Token expires \(grant.expiresAt.formatted(date: .abbreviated, time: .omitted))",
                      systemImage: grant.expiresSoon() ? "exclamationmark.triangle" : "clock")
                    .font(.caption).foregroundStyle(grant.expiresSoon() ? .orange : .secondary)
            }
            if summary.status == .rotationRequired {
                Text("This agent's token stopped working after a password change, an operator reset or a restored server snapshot. Rotate to give the agent a new token.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("Last used: " + (summary.lastUsedAt.map(date) ?? "never")).font(.caption).foregroundStyle(.secondary)
            if let calls = agent.usage[grant.id]?.calls, !calls.isEmpty {
                ForEach(Array(calls.prefix(5).enumerated()), id: \.offset) { _, call in
                    Text("\(call.tool) · \(call.outcome) · \(date(call.at))").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            } else if summary.lastUsedAt != nil {
                Button("Show Recent Tool Calls") { agent.loadUsage(grant) }.buttonStyle(.link).font(.caption)
            }
            Text("Last publish: " + (summary.publishedAt.map(date) ?? "not yet") + publisherLabel).font(.caption).foregroundStyle(.secondary)
            if let local = grant.local {
                if let status = local.lastStatus { Text(status).font(.caption) }
                if let alert = local.alert {
                    Label(alert.message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    Button("Take Over Publishing…", action: takeOver).disabled(agent.activity != nil)
                } else if summary.status != .revoked {
                    Button("Publish Now") { agent.publishNow(grant) }.disabled(agent.publishing)
                }
            } else if summary.status != .revoked {
                Text("Created on another Mac or library; this library does not publish to it.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private var statusLabel: String {
        switch summary.status {
        case .active: return "Active"
        case .expired: return "Token expired"
        case .revoked: return "Revoked"
        case .rotationRequired: return "Needs a new token"
        }
    }

    private var classNames: String {
        let names = summary.classIDs.map { id in classes.first { $0.id == id }?.displayLabel ?? "a class not in this library" }
        return names.joined(separator: ", ")
    }

    private var publisherLabel: String {
        let device = summary.publishedByDeviceID ?? summary.publisherDeviceID
        if device == thisDevice { return " · from this Mac" }
        return " · from " + (devices.first { $0.deviceID == device }?.name ?? "another device")
    }

    private func date(_ seconds: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(seconds)).formatted(date: .abbreviated, time: .shortened)
    }
}

/// Shows a new agent token once, with what the agent needs to connect.
struct AgentTokenSheet: View {
    let presentation: AgentAccessController.TokenPresentation
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Connect \(presentation.grantName)", systemImage: "key").font(.title2.weight(.semibold))
            Text("LCP shows this token only now. Add it to the agent as a remote MCP server; LCP does not keep a copy.")
            field("MCP server URL", presentation.details.mcpURL.absoluteString)
            field("Header", presentation.details.authorizationHeader)
            field("Token", presentation.token.reveal)
            Text("In the agent's settings, add a remote (HTTP) MCP server with this URL and the Authorization header. Revoke the grant here to end its access.")
                .font(.caption).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Done", action: done).keyboardShortcut(.defaultAction).buttonStyle(.accentProminent) }
        }
        .padding(24)
        .frame(width: 560)
        .interactiveDismissDisabled()
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack {
                Text(value).font(.body.monospaced()).textSelection(.enabled).lineLimit(2)
                Spacer()
                Button("Copy") { SensitivePasteboard.copy(value) }
            }
            .padding(8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
    }
}
