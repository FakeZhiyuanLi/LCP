import SwiftUI

/// Settings → Updates: the running version, the testing channel, Sparkle's automatic
/// checks and a manual check. Prompts come from Sparkle's standard user interface.
struct UpdatesSettingsTab: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var updates: AppUpdater

    var body: some View {
        let state = updates.settingsState(recording: model.holdsCaptureLease)
        VStack(spacing: 0) {
            Form {
                Section("LCP Desktop") {
                    LabeledContent("Installed", value: state.version)
                        .accessibilityIdentifier("updates-version")
                    LabeledContent("Last checked", value: state.lastCheck)
                        .accessibilityIdentifier("updates-last-check")
                    HStack {
                        Button("Check Now", systemImage: "arrow.down.circle") {
                            updates.checkNow(recording: model.holdsCaptureLease)
                        }
                        .disabled(!state.canCheckNow)
                        .accessibilityIdentifier("updates-check-now")
                        if let note = state.note {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Automatic updates") {
                    Toggle("Check automatically", isOn: Binding(get: { updates.checksAutomatically },
                                                                set: { updates.checksAutomatically = $0 }))
                        .disabled(updates.updater == nil)
                    Toggle("Receive test builds", isOn: $updates.receiveTestBuilds)
                        .disabled(updates.updater == nil)
                    Text("Automatic checks look for a new version about once a day and ask before installing. Test builds are every build from the developer's build Mac, before they reach the stable channel; turn this off to return to stable builds when the next one is released.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Recordings and local updates") {
                    Text("An update never downloads to install, installs or relaunches LCP while a recording is in progress, in LCP or in the standalone recorder. If a downloaded update is waiting when you quit during a recording, LCP stays open until the recording finishes.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("If local updates have a build of the same or a newer version ready, use Restart to Update; LCP doesn't download that version again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .onAppear { updates.updatesTabAppeared() }
    }
}
