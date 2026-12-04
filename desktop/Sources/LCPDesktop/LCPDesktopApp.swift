import SwiftUI
import LCPClient
import LCPContextCore
import LCPContextServices
import AppKit
import CryptoKit
import AVFoundation
import ScreenCaptureKit

@main
struct LCPDesktopApp: App {
    /// Held, not observed (build 127): the scenes don't depend on the library, so a change such as a
    /// class reorder doesn't rebuild every scene and the menu bar item. The windows, the commands
    /// that change state and the menu bar label observe what they show themselves.
    @State private var workspace: WorkspaceModel
    @NSApplicationDelegateAdaptor(DesktopAppDelegate.self) private var appDelegate

    init() {
        syntheticLifecycle("app-init")
        let model = WorkspaceModel()
        _workspace = State(initialValue: model)
        DesktopAppDelegate.launchWorkspace = model
        syntheticLifecycle("model-initialized")
    }

    var body: some Scene {
        WindowGroup("LCP", id: "workspace") {
            ScopedWorkspaceView(model: workspace)
                .disclosureGroupStyle(.rowToggle)
                .frame(minWidth: 980, minHeight: 660)
                .preferredColorScheme(workspace.previewColorScheme)
                .onOpenURL { url in
                    if DesktopAppDelegate.active == nil {
                        appDelegate.application(NSApp, open: [url])
                    } else {
                        workspace.openCitationURL(url, delivery: "swiftui-onOpenURL") {
                            appDelegate.prepareWindowAndPreview()
                        }
                    }
                }
                .onAppear {
                    appDelegate.workspace = workspace
                    appDelegate.prepareWindowAndPreview()
                }
        }
        .defaultSize(width: 1260, height: 820)
        .commands {
            CommandGroup(after: .appInfo) { WorkspaceUpdateCommands(model: workspace) }
            CommandGroup(after: .newItem) { WorkspaceNewItemCommands(model: workspace) }
            CommandGroup(after: .sidebar) { WorkspaceViewCommands(model: workspace) }
            CommandGroup(after: .saveItem) { WorkspaceSaveCommands(model: workspace) }
        }
        Settings { DesktopSettingsView(model: workspace).disclosureGroupStyle(.rowToggle).preferredColorScheme(workspace.previewColorScheme) }
        MenuBarExtra {
            DesktopMenuBarView(model: workspace)
        } label: {
            MenuBarStatusLabel(model: workspace)
        }
    }
}

// MARK: Commands (build 127: views that observe the model, so the App's scenes don't)

struct WorkspaceUpdateCommands: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject private var localUpdates = LocalUpdateMonitor.shared
    @ObservedObject private var appUpdates = AppUpdater.shared

    var body: some View {
        Button("Restart to Update…") { model.restartToUpdate() }
            .disabled(localUpdates.ready == nil || model.holdsCaptureLease)
        Button("Check for Updates…") { appUpdates.checkNow(recording: model.holdsCaptureLease) }
            .disabled(!appUpdates.canCheckNow(recording: model.holdsCaptureLease))
    }
}

struct WorkspaceNewItemCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Button("New Class…", systemImage: "plus") { model.inWorkspace("New Class") { model.presentedEditor = .newClass } }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        Button("New Term…", systemImage: "calendar.badge.plus") { model.inWorkspace("New Term") { model.presentedEditor = .newTerm } }
        Button("New Note…", systemImage: "square.and.pencil") {
            model.inWorkspace("New Note") { if let classID = model.selectedClassID { model.newNote(for: classID) } }
        }
            .keyboardShortcut("j", modifiers: .command)
            .disabled(model.selectedClassID == nil)
        Button("Import Material…", systemImage: "square.and.arrow.down") { model.importMaterials() }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(model.selectedClassID == nil)
    }
}

struct WorkspaceViewCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Divider()
        // Former items merged: Class Library → Home, University Chat and Chat History → Chat,
        // Study Planner → Planner, Agent Connections and Review Proposals → Connections.
        ForEach(WorkspaceViewMenuItem.allCases, id: \.self) { item in
            Button(item.title, systemImage: item.symbol) { model.openViewMenuItem(item) }
        }
        if let course = model.selectedClass {
            Divider()
            Button("Class Planner", systemImage: "sparkles") { model.openPlanner(for: course.id) }
            Button("Move Class Up", systemImage: "arrow.up") { model.moveClass(course.id, by: -1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                .disabled(!model.canMoveClass(course.id, by: -1))
            Button("Move Class Down", systemImage: "arrow.down") { model.moveClass(course.id, by: 1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                .disabled(!model.canMoveClass(course.id, by: 1))
        }
    }
}

struct WorkspaceSaveCommands: View {
    @ObservedObject var model: WorkspaceModel

    var body: some View {
        Button("Export Note as PDF…") { model.exportCurrentNotePDF() }
            .disabled(model.selectedClassID.flatMap { model.notes.current[$0] } == nil)
        Button("Back Up Library…") { model.exportBackup() }
        Button("Export Class Context…") { model.exportContextBundle() }
            .disabled(model.selectedClassID == nil)
    }
}

/// The menu bar item's icon: the LCP mark, or a record symbol while recording. It follows only
/// the recording state, so other changes don't redraw the menu bar item.
struct MenuBarStatusLabel: View {
    let model: WorkspaceModel
    @State private var recording = false

    var body: some View {
        let icon = recording ? Image(systemName: "record.circle.fill") : Image(nsImage: LCPMenuBarIcon.image)
        icon.renderingMode(.template)
            .accessibilityLabel(recording ? "LCP Desktop, recording" : "LCP Desktop")
            .onReceive(model.$captureIsRecording.removeDuplicates()) { recording = $0 }
    }
}

@MainActor
final class DesktopAppDelegate: NSObject, NSApplicationDelegate {
    static var launchWorkspace: WorkspaceModel?
    static weak var active: DesktopAppDelegate?
    var workspace: WorkspaceModel?
    private var fallbackWindow: NSWindow?
    private var previewScheduled = false
    private var pendingURLs: [URL] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        syntheticLifecycle("did-finish-launching")
        NSApp.setActivationPolicy(.regular)
        Self.active = self
        workspace = workspace ?? Self.launchWorkspace
        Self.launchWorkspace = nil
        if let workspace {
            workspace.previewOwnsAppearance = workspace.previewColorScheme != nil
            let arguments = ProcessInfo.processInfo.arguments
            if workspace.allowsSyntheticDiagnostics, let index = arguments.firstIndex(of: "--preview-appearance"),
               arguments.indices.contains(index + 1), let forced = AppAppearance(rawValue: arguments[index + 1]) {
                workspace.appearancePreference = forced
            }
            workspace.applyAppearance()
        }
        LocalUpdateMonitor.shared.start()
        AppUpdater.shared.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let workspace = self.workspace else { return }
            self.showWorkspace()
            // Ask about recordings an earlier session stopped but never confirmed. Demo and
            // synthetic libraries never adopt the real capture folder's pending recordings.
            if !workspace.isDemoProfile && !workspace.allowsSyntheticDiagnostics {
                workspace.recoverPendingCaptures()
            }
            workspace.presentSyntheticCaptureConfirmationIfRequested()
            workspace.applySyntheticPreviewPage()
            self.writeReadyReceipt()
            let queuedURLs = self.pendingURLs
            self.pendingURLs.removeAll()
            if !queuedURLs.isEmpty { self.application(NSApp, open: queuedURLs) }
            self.prepareWindowAndPreview()
        }
    }
    func showWorkspace() {
        guard let workspace else { syntheticLifecycle("workspace-missing"); return }
        syntheticLifecycle("show-workspace")
        if let existing = fallbackWindow ?? NSApp.windows.first(where: { $0.contentView != nil && $0.frame.width >= 900 }) {
            configureSyntheticWindow(existing, workspace: workspace)
            existing.makeKeyAndOrderFront(nil)
            fallbackWindow = existing
        } else {
            // Keep an explicit native window for menu-bar-scene launch routes.
            let controller = NSHostingController(rootView: ScopedWorkspaceView(model: workspace).disclosureGroupStyle(.rowToggle).frame(minWidth: 980, minHeight: 660).preferredColorScheme(workspace.previewColorScheme))
            let window = NSWindow(contentViewController: controller)
            window.title = "LCP"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 1260, height: 820))
            window.isReleasedWhenClosed = false
            configureSyntheticWindow(window, workspace: workspace)
            let args = ProcessInfo.processInfo.arguments
            if !args.contains("--demo") && !args.contains("--profile-root") {
                window.setFrameAutosaveName("LCPDesktopWorkspace")
                if !window.setFrameUsingName("LCPDesktopWorkspace") { window.center() }
            } else { window.center() }
            window.makeKeyAndOrderFront(nil)
            fallbackWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
    }
    private func configureSyntheticWindow(_ window: NSWindow, workspace: WorkspaceModel) {
        guard let scheme = workspace.previewColorScheme else { return }
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.backgroundColor = scheme == .dark ? .windowBackgroundColor : .white
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--render-preview") {
            var size = arguments.contains("--preview-compact")
                ? NSSize(width: 980, height: 660)
                : NSSize(width: 1260, height: 820)
            // `--preview-size WxH`, for example 1130x720.
            if let index = arguments.firstIndex(of: "--preview-size"), arguments.indices.contains(index + 1) {
                let parts = arguments[index + 1].split(separator: "x").compactMap { Double($0) }
                if parts.count == 2, parts[0] >= 980, parts[1] >= 660 { size = NSSize(width: parts[0], height: parts[1]) }
            }
            window.setContentSize(size)
        }
    }
    private func writeReadyReceipt() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let workspace, workspace.allowsSyntheticDiagnostics,
              let index = arguments.firstIndex(of: "--ready-receipt"), arguments.indices.contains(index + 1) else { return }
        struct Receipt: Encodable { let schemaVersion = 1; let pid: Int32; let profileRoot: String; let bundleIdentifier: String?; let libraryReady: Bool; let windowVisible: Bool; let readyAt = Date() }
        do {
            let receipt = Receipt(pid: ProcessInfo.processInfo.processIdentifier, profileRoot: workspace.rootURL.path, bundleIdentifier: Bundle.main.bundleIdentifier, libraryReady: workspace.isReady, windowVisible: fallbackWindow?.isVisible ?? NSApp.windows.contains { $0.isVisible && $0.frame.width >= 900 })
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            let destination = URL(fileURLWithPath: arguments[index + 1])
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(receipt).write(to: destination, options: .atomic)
            syntheticLifecycle("window-ready-receipt")
        } catch { FileHandle.standardError.write(Data("LCP synthetic ready receipt failed: \(error.localizedDescription)\n".utf8)) }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showWorkspace() }
        return true
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        guard workspace != nil, Self.active != nil else {
            pendingURLs.append(contentsOf: urls.prefix(max(0, 32 - pendingURLs.count)))
            syntheticLifecycle("queued-cold-start-urls")
            return
        }
        showWorkspace()
        for url in urls {
            workspace?.openCitationURL(url, delivery: "native-application-open") { [weak self] in
                self?.prepareWindowAndPreview()
            }
        }
        prepareWindowAndPreview()
    }
    func prepareWindowAndPreview() {
        guard !previewScheduled else { return }
        let arguments = ProcessInfo.processInfo.arguments
        guard let workspace, workspace.allowsSyntheticDiagnostics,
              let index = arguments.firstIndex(of: "--render-preview"), arguments.indices.contains(index + 1) else { return }
        if arguments.contains("--wait-for-citation") && workspace.presentedCitation == nil { return }
        previewScheduled = true
        let output = URL(fileURLWithPath: arguments[index + 1])
        // `--preview-click-record`: one injected click on the toolbar's Record button (build 128 fix check).
        if workspace.allowsSyntheticDiagnostics, arguments.contains("--preview-click-record") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let main = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 }),
                      let frame = main.contentView?.superview?.bounds else { return }
                // The Record button sits at the right end of the window's toolbar.
                let point = NSPoint(x: frame.width - 62, y: frame.height - 26)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: main.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                      pressure: type == .leftMouseDown ? 1 : 0) {
                        main.sendEvent(event)
                    }
                }
            }
        }
        if arguments.contains("--preview-compositor"), #available(macOS 14.4, *) {
            // Synthetic previews only: capture this app's own workspace window through the window
            // server, so system materials such as toolbar glass appear as on screen. Uses the
            // current-process content, which needs no screen-recording permission.
            // `--preview-wait N` gives slow synthetic content (such as measuring audio) time to finish.
            let wait = arguments.firstIndex(of: "--preview-wait").flatMap { arguments.indices.contains($0 + 1) ? Double(arguments[$0 + 1]) : nil } ?? 0
            if PreviewDisclosureClick.isRequested {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8 + min(max(wait, 0), 30)) {
                    if let main = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 }) {
                        PreviewDisclosureClick.click(in: main)
                    }
                }
            }
            // `--preview-block-menu blockmenu|turninto|language` (build 130): a note's block menu.
            if let menuIndex = arguments.firstIndex(of: "--preview-block-menu"), arguments.indices.contains(menuIndex + 1) {
                let which = arguments[menuIndex + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + min(max(wait, 0), 30)) {
                    Self.captureMenuInBackground(output: output) { self.finishSyntheticPreview() }
                    WorkspaceModel.openSyntheticBlockMenu(which)
                }
                return
            }
            // `--preview-click-at X,Y` (window points from the top left), then capture any menu it opens.
            if let clickIndex = arguments.firstIndex(of: "--preview-click-at"), arguments.indices.contains(clickIndex + 1) {
                let parts = arguments[clickIndex + 1].split(separator: ",").compactMap { Double($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + min(max(wait, 0), 30)) {
                    Self.captureMenuInBackground(output: output) { self.finishSyntheticPreview() }
                    guard parts.count == 2, let main = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 }),
                          let frame = main.contentView?.superview?.bounds else { return }
                    let point = NSPoint(x: parts[0], y: frame.height - parts[1])
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: main.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                          pressure: type == .leftMouseDown ? 1 : 0) { main.sendEvent(event) }
                    }
                }
                return
            }
            // `--preview-context-menu "FICT 101"`: right-clicks that sidebar class row (through LCP's own
            // accessibility tree, in this window only) so the capture shows its context menu.
            if let menuIndex = arguments.firstIndex(of: "--preview-context-menu"), arguments.indices.contains(menuIndex + 1) {
                let label = arguments[menuIndex + 1]
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + min(max(wait, 0), 30)) {
                    // The menu's tracking loop holds the main thread, so this capture runs on its own queue.
                    Self.captureMenuInBackground(output: output) { self.finishSyntheticPreview() }
                    Self.syntheticRightClick(rowLabelPrefix: label)
                }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5 + min(max(wait, 0), 30)) {
                Task { @MainActor in
                    do {
                        let content = try await SCShareableContent.currentProcess
                        let main = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 })
                        guard let main, let window = content.windows.first(where: { CGWindowID(main.windowNumber) == $0.windowID }) else {
                            throw DesktopUIError.message("The workspace window was not available for capture.")
                        }
                        // Include this app's sheet and popover windows over the workspace window, and
                        // with `--preview-context-menu`, its open menu windows.
                        var ours = Set(NSApp.windows.filter { $0.isVisible && ($0 === main || $0.sheetParent === main || $0.parent === main
                            || String(describing: type(of: $0)).contains("Popover")) }.map { CGWindowID($0.windowNumber) })
                        if arguments.contains("--preview-context-menu") {
                            ours.formUnion(content.windows.filter { $0.windowLayer >= Int(CGWindowLevelForKey(.popUpMenuWindow)) && $0.isOnScreen }.map(\.windowID))
                        }
                        let filter: SCContentFilter
                        let configuration = SCStreamConfiguration()
                        var area = window.frame
                        if let display = content.displays.first(where: { $0.frame.intersects(window.frame) }) {
                            let included = content.windows.filter { ours.contains($0.windowID) }
                            // The workspace window plus a popover that may hang past its edge.
                            area = included.reduce(window.frame) { $0.union($1.frame) }.intersection(display.frame)
                            filter = SCContentFilter(display: display, including: included)
                            configuration.sourceRect = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                        } else {
                            filter = SCContentFilter(desktopIndependentWindow: window)
                        }
                        configuration.width = Int(area.width * 2)
                        configuration.height = Int(area.height * 2)
                        configuration.showsCursor = false
                        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                            throw DesktopUIError.message("Could not encode the preview.")
                        }
                        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try png.write(to: output, options: .atomic)
                        FileHandle.standardOutput.write(Data("LCP synthetic compositor preview: \(output.path) (windows: \(ours.count))\n".utf8))
                    } catch {
                        FileHandle.standardError.write(Data("LCP compositor preview failed: \(error.localizedDescription)\n".utf8))
                    }
                    self.finishSyntheticPreview()
                }
            }
            return
        }
        if workspace.allowsSyntheticDiagnostics, PreviewDisclosureClick.isRequested {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                let settings = NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.contains("Settings") == true }
                let main = NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 }
                if let window = arguments.contains("--preview-settings") ? settings : main { PreviewDisclosureClick.click(in: window) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            do {
                let popover = arguments.contains("--preview-record-popover")
                    ? NSApp.windows.first(where: { $0.isVisible && String(describing: type(of: $0)).contains("Popover") })
                    : arguments.contains("--preview-settings")
                    ? NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.identifier?.rawValue.contains("Settings") == true })
                    : nil
                guard let window = popover ?? NSApp.windows.first(where: { $0.contentView != nil && $0.isVisible && $0.attachedSheet != nil }).flatMap({ $0.attachedSheet }) ?? NSApp.windows.first(where: { $0.contentView != nil && $0.isVisible && $0.frame.width >= 900 }),
                      let content = window.contentView else { throw DesktopUIError.message("The native workspace window was not available for preview.") }
                // `--preview-window-frame` includes the titlebar and toolbar.
                let view = arguments.contains("--preview-window-frame") && !arguments.contains("--preview-record-popover") ? (content.superview ?? content) : content
                view.layoutSubtreeIfNeeded()
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw DesktopUIError.message("Could not allocate a preview bitmap.") }
                let appearance = NSAppearance(named: workspace.previewColorScheme == .dark ? .darkAqua : .aqua) ?? window.effectiveAppearance
                window.appearance = appearance
                view.appearance = appearance
                appearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: bitmap) }
                guard let sourceImage = bitmap.cgImage,
                      let context = CGContext(data: nil, width: sourceImage.width, height: sourceImage.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw DesktopUIError.message("Could not create an opaque preview canvas.") }
                let rectangle = CGRect(x: 0, y: 0, width: sourceImage.width, height: sourceImage.height)
                context.setFillColor(workspace.previewColorScheme == .dark ? NSColor.black.cgColor : NSColor.white.cgColor)
                context.fill(rectangle)
                context.draw(sourceImage, in: rectangle)
                guard let image = context.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw DesktopUIError.message("Could not encode the preview.") }
                try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                try png.write(to: output, options: .atomic)
                FileHandle.standardOutput.write(Data("LCP synthetic native preview: \(output.path)\n".utf8))
                self.finishSyntheticPreview()
            } catch {
                FileHandle.standardError.write(Data("LCP preview failed: \(error.localizedDescription)\n".utf8))
                self.finishSyntheticPreview()
            }
        }
    }
    /// Synthetic previews only: after the menu opens, captures the workspace window and this app's menu
    /// windows from a background queue, closes the menu, then finishes on the main thread.
    @available(macOS 14.4, *)
    private static func captureMenuInBackground(output: URL, finish: @escaping @MainActor () -> Void) {
        guard let main = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 }) else { return }
        let mainID = CGWindowID(main.windowNumber)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.6) {
            SCShareableContent.getCurrentProcessShareableContent { content, error in
                func done(_ message: String) {
                    FileHandle.standardOutput.write(Data(message.utf8))
                    DispatchQueue.main.async { trackedMenu?.cancelTracking() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { finish() } }
                }
                guard let content, let window = content.windows.first(where: { $0.windowID == mainID }),
                      let display = content.displays.first(where: { $0.frame.intersects(window.frame) }) else {
                    return done("LCP compositor preview failed: \(error?.localizedDescription ?? "no window")\n")
                }
                let menus = content.windows.filter { $0.windowLayer >= Int(CGWindowLevelForKey(.popUpMenuWindow)) && $0.isOnScreen }
                let included = [window] + menus
                let area = included.reduce(window.frame) { $0.union($1.frame) }.intersection(display.frame)
                let configuration = SCStreamConfiguration()
                configuration.sourceRect = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                configuration.width = Int(area.width * 2)
                configuration.height = Int(area.height * 2)
                configuration.showsCursor = false
                SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: included), configuration: configuration) { image, error in
                    guard let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                        return done("LCP compositor preview failed: \(error?.localizedDescription ?? "no image")\n")
                    }
                    try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? png.write(to: output, options: .atomic)
                    done("LCP synthetic compositor preview: \(output.path) (windows: \(included.count))\n")
                }
            }
        }
    }

    nonisolated(unsafe) private static var trackedMenu: NSMenu?

    /// Synthetic previews only: sends a right click to the first element in the workspace window whose
    /// accessibility label starts with `rowLabelPrefix`. Runs the menu's tracking loop until the capture ends.
    private static func syntheticRightClick(rowLabelPrefix: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width >= 900 }),
              let root = window.contentView else { return }
        guard let frame = DesktopAppDelegate.active?.workspace?.previewRowFrames[rowLabelPrefix] else {
            FileHandle.standardError.write(Data("LCP preview: no row labelled \(rowLabelPrefix)\n".utf8))
            return
        }
        // SwiftUI's global frame is top-left in the content view; events use bottom-left window points.
        let height = root.bounds.height
        let point = root.convert(NSPoint(x: frame.midX, y: root.isFlipped ? frame.midY : height - frame.midY), to: nil)
        guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return }
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { note in
            if trackedMenu == nil { trackedMenu = note.object as? NSMenu }
        }
        window.sendEvent(event)
    }

    private func finishSyntheticPreview() {
        // Dismiss this fixture's source sheet before requesting normal native
        // termination; an attached modal sheet can otherwise defer Quit.
        workspace?.presentedCitation = nil
        workspace?.presentedEditor = nil
        workspace?.presentedContextExportClassID = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { NSApp.terminate(nil) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A sidebar reorder saves a frame after it shows; save any still waiting before quitting.
        workspace?.flushPendingClassOrders()
        // Open notes commit their edits (build 128); a conflict keeps its draft for next launch.
        workspace?.notes.commitAll()
        // A recording in progress or awaiting its decision asks first; quit resumes after it.
        if workspace?.interceptQuitForPendingRecording() == true { return .terminateCancel }
        // Sparkle installs a prepared update once LCP exits. LCP finalizes its own
        // recording before exiting; another recorder's recording keeps LCP open.
        if workspace?.holdsCaptureLease != true, !AppUpdater.shared.mayQuitNow() { return .terminateCancel }
        return workspace?.prepareToTerminate() == true ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Any path that skipped `applicationShouldTerminate` still saves pending reorders and notes.
        workspace?.flushPendingClassOrders()
        workspace?.notes.commitAll()
    }
}


extension WorkspaceModel {
    /// Synthetic previews only (`--preview-page home|chat|connections|record`): opens a page
    /// with fictional content seeded into the temporary demo library.
    /// Demo classes with CS 201, LIT 109 and PHIL 104 first, so fixtures keep their fictional subjects.
    static func fixtureOrder(_ classes: [ClassEnrollment]) -> [ClassEnrollment] {
        let preferred = ["CS 201", "LIT 109", "PHIL 104"]
        return classes.sorted { (preferred.firstIndex(of: $0.courseCode) ?? 99) < (preferred.firstIndex(of: $1.courseCode) ?? 99) }
    }

    func applySyntheticPreviewPage() {
        let arguments = ProcessInfo.processInfo.arguments
        guard allowsSyntheticDiagnostics, let index = arguments.firstIndex(of: "--preview-page"),
              arguments.indices.contains(index + 1) else { return }
        let classes = Self.fixtureOrder(activeClasses)
        let syntheticCapture: @MainActor () throws -> CaptureCoordinator = { [self] in
            try CaptureCoordinator.syntheticPreview(root: rootURL.appendingPathComponent("Synthetic Capture", isDirectory: true),
                                                    catalogClasses: classes.map(\.shortLabel), elapsed: 754)
        }
        if arguments.contains("--preview-synthetic-capture") { initializeCapture(makeCoordinator: syntheticCapture) }
        // `--preview-sidebar-order`: a fictional reorder of the demo's first term (build 123).
        if arguments.contains("--preview-sidebar-order") {
            let code = { (code: String) in self.state.classes.first { $0.courseCode == code }?.id }
            if let mus = code("MUS 30"), let phil = code("PHIL 104"), let bio = code("BIO 140") {
                moveClass(mus, by: -4)
                moveClass(phil, by: -2)
                moveClass(bio, by: 3)
            }
        }
        // `--preview-collapse-term first|first-selected`: collapse the demo's first term, optionally
        // with one of its classes selected.
        if let collapseIndex = arguments.firstIndex(of: "--preview-collapse-term"), arguments.indices.contains(collapseIndex + 1),
           let term = state.terms.first {
            setTermCollapsed(term.id, true)
            if arguments[collapseIndex + 1] == "first-selected",
               let course = Self.fixtureOrder(activeClasses).first(where: { $0.termID == term.id }) {
                showClassSection(.materials, for: course.id)
            } else {
                showHome()
            }
        }
        // `--preview-plain-term`: a fictional term whose six classes have no course code, so their rows
        // have no subtitle (build 124).
        if arguments.contains("--preview-plain-term"), !state.terms.contains(where: { $0.name == "Fictional Spring Term" }) {
            let spring = AcademicTerm(name: "Fictional Spring Term", timeZoneID: "America/Los_Angeles")
            let titles = ["Algebra", "Biology", "Ceramics", "Drama", "Economics", "French"]
            mutate { state in
                state.terms.insert(spring, at: 0)
                state.classes.append(contentsOf: titles.map { ClassEnrollment(termID: spring.id, title: $0) })
            }
        }
        // `--preview-drop-gap top|middle|bottom`: the insertion line for a fictional drag in the first term.
        if let gapIndex = arguments.firstIndex(of: "--preview-drop-gap"), arguments.indices.contains(gapIndex + 1),
           let term = state.terms.first {
            let count = activeClasses.filter { $0.termID == term.id }.count
            let gap = switch arguments[gapIndex + 1] { case "top": 0; case "bottom": count; default: count / 2 }
            previewDropGap = ClassDropGap(termKey: Self.termKey(term.id), gap: gap)
        }
        // `--preview-high-contrast`: render the Increase Contrast palette.
        if arguments.contains("--preview-high-contrast") { WorkspacePalette.highContrastOverride = true }
        // `--preview-quiet-recording`: a fictional recording whose level stays very low.
        if arguments.contains("--preview-quiet-recording") { previewQuietRecording = true }
        if arguments.contains("--preview-quiet-recording"), !arguments.contains("--preview-recording-options"),
           let course = classes.first {
            initializeCapture(makeCoordinator: syntheticCapture)
            showClassSection(.lectures, for: course.id)
            Task { @MainActor in try? await startLectureCapture(for: course.id, route: .local) }
            return
        }
        if let optionsIndex = arguments.firstIndex(of: "--preview-recording-options"), arguments.indices.contains(optionsIndex + 1),
           let course = classes.first {
            initializeCapture(makeCoordinator: syntheticCapture)
            showClassSection(.lectures, for: course.id)
            if arguments[optionsIndex + 1] == "recording" {
                Task { @MainActor in
                    try? await startLectureCapture(for: course.id, route: .local)
                    showRecordingOptions()
                }
            } else {
                showRecordingOptions(classID: course.id)
            }
            return
        }
        if let stateIndex = arguments.firstIndex(of: "--preview-toolbar-state"), arguments.indices.contains(stateIndex + 1) {
            previewToolbarPhase = switch arguments[stateIndex + 1] {
            case "recording": .recording
            case "pending": .pendingDecision
            case "blocked": .blocked
            default: .idle
            }
            initializeCapture()
        }
        if let tabIndex = arguments.firstIndex(of: "--preview-settings"), arguments.indices.contains(tabIndex + 1),
           let tab = SettingsTab(rawValue: arguments[tabIndex + 1]) {
            settingsTab = tab
            showSettingsWindow()
        }
        // `--preview-materials N`: N more fictional materials in the first demo class (build 127).
        if let countIndex = arguments.firstIndex(of: "--preview-materials"), arguments.indices.contains(countIndex + 1),
           let count = Int(arguments[countIndex + 1]), let course = classes.first {
            seedSyntheticMaterials(count, for: course)
        }
        // `--preview-reorder-timing N`: N fictional drops, timed (build 127).
        if let roundsIndex = arguments.firstIndex(of: "--preview-reorder-timing"), arguments.indices.contains(roundsIndex + 1),
           let rounds = Int(arguments[roundsIndex + 1]) {
            let page = arguments[index + 1]
            Task { @MainActor in await runSyntheticReorderTiming(rounds: rounds, page: page) }
        }
        switch arguments[index + 1] {
        case "home":
            showHome()
        case "lectures":
            guard let course = classes.first else { break }
            if arguments.contains("--preview-elevenlabs-connected") { previewElevenLabsConnected = true; elevenLabsConnected = true }
            let seeded = (try? seedSyntheticLectures(for: course)) ?? []
            showClassSection(.lectures, for: course.id)
            // `--preview-long-recording`: the newest lecture stands in for a recorder left running
            // 5 h 9 min whose sound runs right to the end, in a class with no meeting time
            // (add `--preview-class-schedule` for one that meets "TuTh 3:30–4:50 PM").
            if arguments.contains("--preview-long-recording"), let long = seeded.first {
                if arguments.contains("--preview-class-schedule"),
                   let index = state.classes.firstIndex(where: { $0.id == course.id }), state.classes[index].sessionDetails == nil {
                    mutate { $0.classes[index].sessionDetails = "TuTh 3:30–4:50 PM" }
                }
                transcriptionPlans[long] = TrailingSilenceAnalysis(duration: 18_540, soundEnd: 18_538, backgroundDBFS: -55,
                                                                   thresholdDBFS: -38, soundLevelDBFS: -24)
            }
            // `--preview-failed-row`: a fake ElevenLabs that times out on the second lecture.
            if arguments.contains("--preview-failed-row"), seeded.count > 1 {
                let failing = seeded[1]
                lectureTranscriber = { id, _ in
                    try await Task.sleep(for: .milliseconds(300))
                    if id == failing { throw ElevenLabsTranscriptionError.timedOut }
                }
                let ids = lecturesMissingTranscripts(classID: course.id).map(\.id)
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    startTranscribeMissing(ids)
                }
            }
            // `--preview-transcript sections|approximate`: a fictional transcribed lecture, opened.
            if let index = arguments.firstIndex(of: "--preview-transcript"), arguments.indices.contains(index + 1) {
                previewSelectedRecordingID = try? seedSyntheticTranscript(for: course, approximate: arguments[index + 1] == "approximate")
                previewScrollToTranscript = true
            }
            // `--preview-refine`: two fictional whole-recording transcripts with synthetic audio, and the sheet.
            if arguments.contains("--preview-refine") {
                for days in [9, 16] { _ = try? seedSyntheticTranscript(for: course, approximate: false, wholeRecording: true, daysAgo: days) }
                transcriptRefineScope = .all
            }
            if arguments.contains("--preview-transcribe-missing") { transcribeMissingClassID = course.id }
            if arguments.contains("--preview-remove-recording"), let target = seeded.dropFirst().first { previewRemoveRecordingID = target }
            // `--preview-remove-inbox-recording`: a 12-second clip in a synthetic inbox folder inside
            // this temporary profile (never the real ~/Lectures/Incoming).
            if arguments.contains("--preview-remove-inbox-recording") {
                let synthetic = rootURL.appendingPathComponent("Synthetic Lectures", isDirectory: true)
                captureConfiguration = CaptureConfiguration(stagingDirectory: synthetic.appendingPathComponent("Incoming", isDirectory: true),
                    catalogURL: synthetic.appendingPathComponent("classes.json"), leaseURL: synthetic.appendingPathComponent("capture.lock"),
                    legacyBundleURLs: [])
                if let clip = try? seedSyntheticInboxClip(for: course) { previewRemoveRecordingID = clip }
            }
        case "chat":
            if (state.chatThreads ?? []).isEmpty {
                let now = Date()
                func thread(_ classID: UUID?, _ title: String, ago: TimeInterval, _ question: String, _ answer: String) -> ChatThread {
                    let at = now.addingTimeInterval(-ago), scope = classID.map { [$0] } ?? []
                    return ChatThread(classID: classID, title: title, createdAt: at, updatedAt: at, messages: [
                        ChatMessage(role: .user, content: question, createdAt: at, contextClassIDs: scope),
                        ChatMessage(role: .assistant, content: answer, createdAt: at, agentIdentity: "Fictional tutor", contextClassIDs: scope)])
                }
                // Fictional citations to the demo handouts, so a reply shows its sources.
                let cited: [SourceCitation] = state.materials.prefix(2).compactMap { material in
                    guard let revision = state.materialRevisions.first(where: { $0.id == material.currentRevisionID }) else { return nil }
                    return SourceCitation(classID: material.classID, sourceKind: "material", sourceID: material.id, revisionID: revision.id,
                                          payloadSHA256: revision.text?.sha256 ?? revision.original.sha256, label: material.title)
                }
                let mathAnswer = "Start with the load factor $\\alpha = \\frac{n}{m}$. Under uniform hashing a failed lookup probes about\n\n$$E = \\frac{1}{1 - \\alpha}$$\n\nslots, so at $\\alpha = 0.75$ expect about **4 probes**. Rehash before $\\alpha$ passes that."
                var first = thread(nil, "Plan for the hash table quiz", ago: 3_600,
                                   "What should I review before the fictional hash table quiz?",
                                   arguments.contains("--preview-math") ? mathAnswer : "Start with load factors and collision handling.")
                if !cited.isEmpty {
                    let scope = Array(Set(cited.map(\.classID)))
                    first.messages[0].contextClassIDs = scope
                    first.messages[1].contextClassIDs = scope
                    first.messages[1].citations = cited
                }
                mutate { $0.chatThreads = [
                    first,
                    thread(classes.first?.id, "Load factor question", ago: 86_400,
                           "Why rehash at a load factor of 0.75?", "The fictional handout recommends it to keep lookups fast."),
                    thread(classes.dropFirst().first?.id, "Responsibility reading", ago: 172_800,
                           "Summarize intended outcomes versus foreseeable consequences.", "The sample reading separates what was meant from what could be predicted."),
                ] }
            }
            // `--preview-chat-state error|setup`: a fictional failed request, or a new class chat with no AI service.
            let chatStateIndex = arguments.firstIndex(of: "--preview-chat-state")
            let chatState = chatStateIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            if chatState == "setup", let course = classes.first {
                _ = startNewChat(classID: course.id)
                showClassSection(.chat, for: course.id)
                break
            }
            if chatState == "error" {
                chatSession(for: nil).status = "Couldn't reach the fictional AI service. Check your connection and try again."
                chatSession(for: nil).errorDetails = "Fictional diagnostics: stage generation, HTTP 503."
            }
            showChat(savedChats: true)
        case "connections":
            if let course = classes.first, !state.proposals.contains(where: { $0.state == "pending" }) {
                let proposal = AgentProposal(classID: course.id, agentIdentity: "Fictional study agent", idempotencyKey: "fictional-preview",
                                             title: "Review checklist for hash tables",
                                             body: "- Compare chaining and open addressing\n- Recompute the load factor after each insert")
                mutate { $0.proposals.append(proposal) }
            }
            showConnections(.proposals)
        case "record":
            if let course = classes.first { showClassSection(.materials, for: course.id) }
            previewShowsRecordPopover = true
        case "materials":
            if let course = classes.first { showClassSection(.materials, for: course.id) }
        case "notes":
            // `--preview-note-state list|slash|equation|mention|history`, `--preview-note-pdf out.pdf`.
            guard let course = classes.first, let mathNote = seedSyntheticMathNote(for: course) else { break }
            let stateIndex = arguments.firstIndex(of: "--preview-note-state")
            let noteState = stateIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? "list"
            // Build 130's states use a fictional note with the block tools' syntax.
            let blockStates = ["handle", "drag", "blockmenu", "turninto", "toolbar", "colours", "headings", "toc", "code", "language",
                               "table", "tableedit", "pagemenu", "trash", "untitled", "find"]
            // Build 132: `--preview-note-ai ask|streaming|done|explain|flashcards|latex-before|latex-after|lecture` and
            // `--preview-block-menu ai-toolbar|ai-block` use a fictional note and the fictional AI service.
            let aiState = arguments.firstIndex(of: "--preview-note-ai").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            let aiMenu = arguments.firstIndex(of: "--preview-block-menu").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            if aiState != nil || aiMenu?.hasPrefix("ai-") == true {
                installFictionalNoteAI()
                guard let note = seedSyntheticAINote(for: course) else { break }
                showClassSection(.notes, for: course.id)
                notes.open(note)
                if let aiState { DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { Self.driveSyntheticNoteAI(aiState) } }
                break
            }
            // Build 131: `--preview-media image|pdf|players|lecture|bookmark|picker` (and `--preview-note-pdf`) use a fictional media note.
            if let mediaIndex = arguments.firstIndex(of: "--preview-media"), arguments.indices.contains(mediaIndex + 1) {
                let mediaState = arguments[mediaIndex + 1]
                showClassSection(.notes, for: course.id)
                Task { @MainActor in
                    guard let note = await self.seedSyntheticMediaNote(for: course) else { return }
                    self.notes.open(note)
                    if let pdfIndex = arguments.firstIndex(of: "--preview-note-pdf"), arguments.indices.contains(pdfIndex + 1),
                       let document = self.notes.current[course.id] {
                        let url = URL(fileURLWithPath: arguments[pdfIndex + 1])
                        try? NotePDF.data(for: document, in: self).write(to: url, options: .atomic)
                        FileHandle.standardOutput.write(Data("LCP synthetic note PDF: \(url.path)\n".utf8))
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { Self.driveSyntheticMediaEditor(mediaState) }
                }
                break
            }
            let note = blockStates.contains(noteState) ? (seedSyntheticBlockNote(for: course) ?? mathNote) : mathNote
            showClassSection(.notes, for: course.id)
            notes.open(note)
            if noteState == "trash" { previewShowsNoteTrash = true }
            if noteState == "untitled" { notes.newNote(classID: course.id) }
            if noteState == "history" { previewShowsNoteHistory = true }
            if let pdfIndex = arguments.firstIndex(of: "--preview-note-pdf"), arguments.indices.contains(pdfIndex + 1),
               let document = notes.current[course.id] {
                let url = URL(fileURLWithPath: arguments[pdfIndex + 1])
                try? NotePDF.data(for: document, in: self).write(to: url, options: .atomic)
                FileHandle.standardOutput.write(Data("LCP synthetic note PDF: \(url.path)\n".utf8))
            }
            if ["slash", "equation", "mention", "handle", "drag", "toolbar", "toc", "code", "table", "tableedit", "find", "colours", "headings"].contains(noteState) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { Self.driveSyntheticNoteEditor(noteState) }
            }
        case "palette":
            showHome()
            presentedEditor = .classPalettePreview
        case "classeditor":
            if let course = classes.first { showClassSection(.materials, for: course.id); presentedEditor = .editClass(course.id) }
        case "planner":
            // `--preview-planner-state idle|generating|regenerating|error|unsaved|saved|outofdate|local|text`
            // and `--preview-planner-class` for the class Plan tab.
            let stateIndex = arguments.firstIndex(of: "--preview-planner-state")
            let state = stateIndex.flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil } ?? "idle"
            applySyntheticPlannerPreview(state: state, classScope: arguments.contains("--preview-planner-class"))
            // `--preview-planner-scroll plan|end`: show the plan card's top or its footer.
            if let scrollIndex = arguments.firstIndex(of: "--preview-planner-scroll"), arguments.indices.contains(scrollIndex + 1) {
                previewPlannerScroll = arguments[scrollIndex + 1]
            }
        case "search":
            // A fictional material that matches only by filename (no extracted text) and a
            // fictional transcribed lecture whose text matches.
            guard let course = classes.first else { break }
            try? seedSyntheticSearchSources(for: course)
            showClassSection(.materials, for: course.id)
            searchText = "heaps"
        default:
            break
        }
    }

    /// Synthetic previews only: a fictional review note with math, to-dos, a callout, a toggle, a
    /// table, code and a mention, saved twice (so History has two revisions), and two short notes.
    func seedSyntheticMathNote(for course: ClassEnrollment) -> ActivityEntry? {
        guard allowsSyntheticDiagnostics else { return nil }
        if let existing = state.activities.first(where: { $0.classID == course.id && $0.title == "Fictional Exam Review" }) { return existing }
        let mention = NoteSourceCatalog.items(in: self, classID: course.id, query: "").first.map { NoteCitations.link(for: $0.citation, label: $0.title) } ?? "the handout"
        let body = """
        Quadratic roots: $x = \\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}$ when $a \\neq 0$. See \(mention).

        $$\\int_0^1 x^2\\,dx = \\frac{1}{3}$$

        $$A = \\begin{pmatrix} 1 & 2 \\\\ 3 & 4 \\end{pmatrix}$$

        $$\\operatorname*{argmax}_{\\theta} \\; \\underbrace{\\prod_{i=1}^{n} p(x_i \\mid \\theta)}_{\\text{likelihood}} \\quad A = \\begin{bmatrix} 1 & 0 \\\\ 0 & \\lambda \\end{bmatrix}, \\; \\mathcal{O}(n \\log n), \\; \\binom{n}{k}, \\; \\boxed{E = mc^2}$$

        $$
        \\begin{aligned} (x+1)^2 &= x^2 + 2x + 1 \\\\ &= x(x+2) + 1 \\end{aligned}
        $$

        ## To-do
        - [x] Re-read the fictional handout
        - [ ] Practise two load-factor problems

        > [!TIP] Exam hint
        > Check units before simplifying.

        > [!TOGGLE]- Worked example
        > With $n = 6$ keys in $m = 8$ buckets, $\\alpha = 0.75$.

        | Structure | Lookup |
        | --- | --- |
        | Hash table | $O(1)$ expected |
        | Balanced tree | $O(\\log n)$ |

        ```python
        def load_factor(n, m):
            return n / m
        ```
        """
        let now = Date()
        mutate { state in
            state.activities.append(ActivityEntry(classID: course.id, kind: "study_log", title: "Fictional collision notes",
                                                  body: "Compared chaining and open addressing.", eventAt: now.addingTimeInterval(-86_400 * 3),
                                                  recordedAt: now.addingTimeInterval(-86_400 * 3)))
            state.activities.append(ActivityEntry(classID: course.id, kind: "question", title: "Why 0.75?",
                                                  body: "Ask in section why the fictional handout rehashes at 0.75.",
                                                  eventAt: now.addingTimeInterval(-86_400), recordedAt: now.addingTimeInterval(-86_400)))
            state.activities.append(ActivityEntry(classID: course.id, title: "Fictional Exam Review",
                                                  body: "Quadratic roots and a first integral.", eventAt: now.addingTimeInterval(-3_600),
                                                  recordedAt: now.addingTimeInterval(-3_600)))
        }
        guard let first = state.activities.first(where: { $0.title == "Fictional Exam Review" }) else { return nil }
        let document = NoteDocument(entry: first)
        document.sessions = notes
        document.body = body
        guard case .saved(let id) = document.commit(in: self) else { return nil }
        return state.activities.first { $0.id == id }
    }

    /// Synthetic previews only: a fictional note using the block tools' syntax (build 130), plus a
    /// note in Trash.
    func seedSyntheticBlockNote(for course: ClassEnrollment) -> ActivityEntry? {
        guard allowsSyntheticDiagnostics else { return nil }
        if let existing = state.activities.first(where: { $0.classID == course.id && $0.title == "🌊 Fictional Wave Notes" }) { return existing }
        let body = """
        [TOC]

        # Waves
        A wave carries <span data-color="blue">energy</span>, not matter. Key idea: ==speed = frequency × wavelength==, and <u>units matter</u>.
        <span data-bg="yellow">Review this before the fictional quiz.</span>

        > [!TOGGLE]- ## Worked example
        > A fictional string vibrates at $f = 440$ Hz with $\\lambda = 0.78$ m, so $v = f\\lambda \\approx 343$ m/s.

        #### Units
        - Frequency in hertz
        - Wavelength in metres
            - Nanometres for light

        ```python
        def wave_speed(frequency, wavelength):  # metres per second
            return frequency * wavelength
        ```

        | Wave | Speed (m/s) | Depends on |
        | :--- | ----------: | :--- |
        | Sound in air | 343 | *temperature* $T$ |
        | Light | 299792458 | **nothing**: it's $c$ |

        ## Practice
        - [ ] Two fictional problems on standing waves
        """
        let now = Date()
        let note = ActivityEntry(classID: course.id, title: "🌊 Fictional Wave Notes", body: body, eventAt: now, recordedAt: now)
        let trashed = ActivityEntry(classID: course.id, title: "Old fictional draft", body: "Superseded.", eventAt: now.addingTimeInterval(-86_400 * 5),
                                    recordedAt: now.addingTimeInterval(-86_400 * 5))
        mutate { state in
            state.activities.append(contentsOf: [note, trashed])
            state.trashedActivityIDs = [trashed.id]
        }
        return state.activities.first { $0.id == note.id }
    }

    /// Synthetic previews only: opens a block menu (or the language picker) while a background capture runs.
    static func openSyntheticBlockMenu(_ which: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 900 }), let content = window.contentView,
              let editor = findEditor(in: content) else { return }
        let blocks = editor.blocks
        let frames = editor.blockFrames(blocks)
        if which.hasPrefix("ai-") { openSyntheticAIMenu(which); return }
        switch which {
        case "language":
            if let (fence, rect) = editor.codeLanguageLabels().first {
                _ = fence
                let event = NSEvent.mouseEvent(with: .leftMouseDown, location: editor.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: [],
                                               timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                if let event { editor.mouseDown(with: event) }
            }
        default:
            guard let index = blocks.firstIndex(where: { $0.kind == .toggle }) ?? blocks.indices.first else { return }
            editor.showHandle(at: NSPoint(x: 60, y: frames[index].midY))
            let menu = editor.blockMenu(for: blocks[index], index: index)
            if which == "turninto", let turn = menu.items.first?.submenu {
                // The submenu, shown where it opens beside the block menu.
                turn.popUp(positioning: nil, at: NSPoint(x: 40, y: frames[index].minY), in: editor)
            } else {
                menu.popUp(positioning: nil, at: NSPoint(x: 6, y: frames[index].minY + 22), in: editor)
            }
        }
    }

    static func findEditor(in view: NSView) -> NoteTextView? {
        if let text = view as? NoteTextView, text.isEditable { return text }
        return view.subviews.lazy.compactMap { findEditor(in: $0) }.first
    }

    /// Synthetic previews only: types into the open note's editor to show a menu or an equation being edited.
    static func driveSyntheticNoteEditor(_ noteState: String) {
        func find(_ view: NSView) -> NoteTextView? {
            if let text = view as? NoteTextView, text.isEditable { return text }
            return view.subviews.lazy.compactMap(find).first
        }
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 900 }), let content = window.contentView,
              let editor = find(content) else { return }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(editor)
        let text = editor.string as NSString
        let blocks = editor.blocks
        let frames = editor.blockFrames(blocks)
        func block(_ kind: NoteBlock.Kind) -> Int? { blocks.firstIndex { $0.kind == kind } }
        switch noteState {
        case "handle":
            if let index = block(.toggle) { editor.showHandle(at: NSPoint(x: 80, y: frames[index].midY)) }
            return
        case "drag":
            if let index = block(.toggle) {
                editor.showHandle(at: NSPoint(x: 80, y: frames[index].midY))
                editor.draggingBlock = index
                editor.dropGap = blocks.firstIndex { $0.kind == .code }
                editor.needsDisplay = true
            }
            return
        case "toolbar", "colours":
            let word = text.range(of: "energy")
            editor.setSelectedRange(noteState == "toolbar" ? word : NSRange(location: 0, length: 0))
            if noteState == "colours" { window.makeFirstResponder(nil) }
            return
        case "headings", "toc":
            window.makeFirstResponder(nil)
            return
        case "code":
            let code = text.range(of: "return frequency")
            editor.setSelectedRange(NSRange(location: code.location, length: 0))
            return
        case "table", "tableedit":
            // The grid with its hover controls; "tableedit" also has a cell open in the grid's editor.
            window.makeFirstResponder(nil)
            editor.restyle(force: true)
            guard let start = editor.gridTableStarts.first, let (_, frame) = editor.gridFrame(start) else { return }
            editor.scrollToVisible(frame.insetBy(dx: 0, dy: -260))
            editor.hoveredTable = start
            if noteState == "tableedit" {
                editor.beginCellEdit(NoteTableCell(table: start, row: 1, column: 1))
                editor.cellEditor?.field.stringValue = "299 792 458"
                editor.cellEditor?.field.currentEditor()?.selectedRange = NSRange(location: 11, length: 0)
            }
            editor.needsDisplay = true
            return
        case "find":
            editor.setSelectedRange(text.range(of: "wave"))
            editor.findAction(.showReplaceInterface)
            return
        case "equation":
            // The integral selected and open in the equation popover (build 129).
            let integral = text.range(of: "\\int_0")
            if let span = NoteMath.spans(in: editor.string).first(where: { NSLocationInRange(integral.location, $0.range) }) {
                editor.setSelectedRange(span.range)
                editor.restyle(force: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { editor.openEquationEditor(.existing(span)) }
            }
        default:
            let end = NSMaxRange(text.lineRange(for: NSRange(location: 0, length: 0))) - 1
            editor.setSelectedRange(NSRange(location: end, length: 0))
            editor.insertText("\n", replacementRange: editor.selectedRange())
            editor.insertText(noteState == "slash" ? "/" : "@", replacementRange: editor.selectedRange())
        }
        editor.restyle(force: true)
    }

    /// Synthetic previews only: `count` short fictional handouts in one demo class.
    func seedSyntheticMaterials(_ count: Int, for course: ClassEnrollment) {
        guard allowsSyntheticDiagnostics, let repository, count > 0 else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LCP-Demo-Many-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        performSave {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let service = MaterialService(repository: repository)
            for index in 1...count {
                let file = folder.appendingPathComponent(String(format: "Fictional-Handout-%03d.md", index))
                try Data("# Fictional handout \(index)\n\nSample notes on topic \(index) for a fictional class.".utf8).write(to: file)
                _ = try service.importMaterial(from: file, classID: course.id)
            }
        }
    }

    /// Synthetic previews only (`--preview-reorder-timing N`): N fictional drops in the demo's first
    /// term, through the same path as a real drop (recorded, then shown after the session ends),
    /// printing how long each order change took to draw and to save.
    func runSyntheticReorderTiming(rounds: Int, page: String) async {
        guard allowsSyntheticDiagnostics, let term = state.terms.first else { return }
        try? await Task.sleep(for: .seconds(2.5))
        var renders: [Double] = [], cpu: [Double] = [], saves: [Double] = []
        for round in 0..<rounds {
            let rows = activeClasses.filter { $0.termID == term.id && !isTermCollapsed(term.id) }
            guard rows.count > 2 else { break }
            let (id, gap) = round % 2 == 0 ? (rows[rows.count - 1].id, 0) : (rows[0].id, rows.count)
            lastOrderRenderMilliseconds = nil
            lastOrderSaveMilliseconds = nil
            guard queueClassDrop(id, toGap: gap, termID: term.id) else { continue }
            classDragSessionEnded(.move)
            while lastOrderRenderMilliseconds == nil || lastOrderSaveMilliseconds == nil {
                try? await Task.sleep(for: .milliseconds(5))
            }
            renders.append(lastOrderRenderMilliseconds ?? 0)
            cpu.append(lastOrderRenderCPUMilliseconds ?? 0)
            saves.append(lastOrderSaveMilliseconds ?? 0)
            try? await Task.sleep(for: .milliseconds(200))
        }
        func summary(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "none" }
            let sorted = values.sorted()
            return String(format: "median %.1f ms (min %.1f, max %.1f)", sorted[sorted.count / 2], sorted[0], sorted[sorted.count - 1])
        }
        let materials = state.materials.filter { $0.classID == selectedClassID }.count
        FileHandle.standardOutput.write(Data(("LCP reorder timing: page \(page), \(materials) materials on the open class, \(renders.count) drops\n" +
            "LCP reorder timing: order change drawn: \(summary(renders))\n" +
            "LCP reorder timing: main thread cpu for it: \(summary(cpu))\n" +
            "LCP reorder timing: save on the main actor: \(summary(saves))\n").utf8))
    }

    /// Synthetic previews only (`--demo` in a temporary library): fictional coursework, a fictional
    /// AI service that never sends a request, and a Planner state built from LCP's own library plan.
    func applySyntheticPlannerPreview(state previewState: String, classScope: Bool) {
        guard allowsSyntheticDiagnostics, let repository, activeClasses.first != nil else { return }
        // The fixture's coursework belongs to the demo's CS, literature and ethics classes.
        let classes = Self.fixtureOrder(activeClasses)
        guard let first = classes.first else { return }
        if !state.materials.contains(where: { $0.kind == "uci-canvas" }) {
            // Fictional Canvas snapshots, stored locally and never fetched (fictional course IDs), so rows
            // carry a Canvas status and an exact source.
            let now = Date()
            func at(days: Double, hour: Int, minute: Int) -> Date {
                let day = now.addingTimeInterval(days * 86_400)
                return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
            }
            let second = classes.dropFirst().first ?? first, third = classes.dropFirst(2).first ?? first
            let listings: [(ClassEnrollment, Int, String, Date?, CanvasSubmissionState?)] = [
                (first, 1, "Lab 4: Heaps", at(days: 2, hour: 23, minute: 50), .unsubmitted),
                (second, 2, "Case study discussion post", at(days: 1, hour: 9, minute: 30), .unsubmitted),
                (second, 3, "Response paper 2", at(days: 5, hour: 17, minute: 0), .unsubmitted),
                (first, 4, "Problem set 3", at(days: -6, hour: 23, minute: 59), .unsubmitted),
                (third, 5, "Reading journal 6", at(days: 12, hour: 12, minute: 0), .unsubmitted),
                (third, 6, "Short story outline", at(days: -2, hour: 8, minute: 0), .missing),
                (first, 7, "Optional heap visualizer exercise", nil, nil),
            ]
            for (course, number, title, due, status) in listings {
                let url = URL(string: "https://canvas.eee.uci.edu/courses/9\(course.courseCode.filter(\.isNumber))/assignments/\(number)")!
                let facts = ImportedCourseworkContext(title: title, kind: "assignment", dueAt: due, submissionState: status)
                let document = UniversityDocument(filename: title + ".txt",
                                                  data: Data("\(title)\n\(url.absoluteString)\n\nFictional instructions for \(title).".utf8),
                                                  sourceURL: url, courseworkContext: facts)
                _ = try? MaterialService(repository: repository).importUniversityDocument(document, classID: course.id, provider: "uci-canvas",
                                                                                         remoteID: "fictional/\(number)", title: title)
            }
            adoptRepositoryState()
        }
        let profile = AgentProviderProfile(name: "Fictional AI service", baseURL: "https://fictional-ai.example.invalid/v1", model: "fictional-model-1")
        agentProviders = AgentProviders(profiles: { _ in [profile] },
                                        apiKey: { _, _ in throw DesktopUIError.message("Synthetic previews never contact an AI service.") })
        let session = plannerSession(for: classScope ? first.id : nil)
        session.announce = { _ in }
        session.selectedProfileID = profile.id
        if classScope { showClassSection(.planner, for: first.id) } else { selection = .planner }

        let ids = classScope ? [first.id] : classes.map(\.id)
        let objective = ClassPlannerService.defaultObjective(acrossClasses: !classScope)
        /// A fictional model reply for the fixture: the first deadline, a past-due step with a
        /// supporting reading, a step without an estimate, and an undated step.
        func fixtureReply(_ context: ClassPlannerContext) -> String? {
            let sources = context.planningSources
            func ref(_ source: PlannerSource?) -> String? { source.flatMap { s in sources.firstIndex { $0.id == s.id }.map { "S\($0 + 1)" } } }
            func evidence(_ source: PlannerSource) -> String {
                let words = source.excerpt.split(whereSeparator: \.isWhitespace).prefix(4).joined(separator: " ")
                return words.split(separator: " ").count >= 3 ? words : source.title
            }
            guard let first = sources.first else { return nil }
            let past = sources.first { $0.isPastDue && $0.citation != nil }
            let reading = sources.first { !$0.isCoursework && $0.citation != nil }
            let undated = sources.first { $0.isCoursework && $0.dueDate == nil && $0.id != first.id }
            let soon = sources.first { $0.isCoursework && $0.dueDate != nil && !$0.isPastDue && $0.id != first.id }
            var steps: [[String: Any]] = [[
                "source": "S1", "action": ProcessInfo.processInfo.arguments.contains("--preview-math")
                    ? "Derive $x = \\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}$ for problem 2, then check the discriminant $b^2 - 4ac$ before posting."
                    : "Write a first answer to the prompt and one reply to a classmate.",
                "why": "It is the next deadline.", "doneWhen": "both posts are drafted and you have checked them against the prompt.",
                "evidence": evidence(first), "minutes": 25]]
            if let past, let id = ref(past) {
                var step: [String: Any] = ["source": id, "action": "Finish the two remaining problems and submit what you have.",
                    "why": "It is past due but Canvas still accepts it.", "doneWhen": "every problem has a written answer.",
                    "evidence": evidence(past), "minutes": 40]
                if let ref = ref(reading) { step["supportingSource"] = ref }
                steps.append(step)
            }
            if let soon, let id = ref(soon) {
                steps.append(["source": id, "action": "Sketch the heap after each insert in the starter file.",
                              "why": "The lab builds on this week's lecture.", "doneWhen": "the sketch matches the starter file's expected output.",
                              "evidence": evidence(soon)])
            }
            if let undated, let id = ref(undated) {
                steps.append(["source": id, "action": "Try the visualizer with the sample array.",
                              "why": "Optional practice that makes the lab easier.", "doneWhen": "you can predict the next swap before it happens.",
                              "evidence": evidence(undated), "minutes": 15])
            }
            guard let data = try? JSONSerialization.data(withJSONObject: ["steps": steps]) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
        /// `steps`: the fictional model plan; `local`: LCP's own plan; `text`: a plan without steps.
        func plan(saved: Bool, kind: String = "steps") -> PlannerSession.Plan? {
            guard let context = try? ClassPlannerService(repository: repository).makeContext(classIDs: ids, objective: objective) else { return nil }
            let result: ClassPlanResult
            switch kind {
            case "local":
                result = ClassPlannerService.libraryPlanResult(context: context, objective: objective)
            case "text":
                let local = ClassPlannerService.libraryPlanResult(context: context, objective: objective)
                result = ClassPlanResult(response: local.response, context: context, isLocalReply: true, steps: nil)
            default:
                guard let reply = fixtureReply(context),
                      let rendered = ClassPlannerService.renderedPlan(reply: reply, context: context, objective: objective) else { return nil }
                result = rendered
            }
            var plan = PlannerSession.Plan(result: result, objective: objective, profile: profile, generatedAt: Date().addingTimeInterval(-240))
            if saved { plan.savedAt = Date() }
            return plan
        }
        switch previewState {
        case "generating":
            session.applyPreview(plan: nil, notice: nil, generating: .waiting, startedAt: Date().addingTimeInterval(-14), selection: nil,
                                 objective: "Plan my study time for the next 7 days.")
        case "regenerating":
            session.applyPreview(plan: plan(saved: false), notice: nil, generating: .gathering, startedAt: Date().addingTimeInterval(-3),
                                 selection: nil, objective: "Help me prepare for my next exam.")
        case "error":
            session.applyPreview(plan: nil, notice: .error("Couldn't make the plan. Fictional AI service didn't accept the API key.",
                                                           details: "Fictional diagnostics: stage generation, HTTP 401."),
                                 generating: nil, startedAt: nil, selection: nil, objective: "Plan my study time for the next 7 days.")
        case "unsaved", "saved":
            session.applyPreview(plan: plan(saved: previewState == "saved"), notice: nil, generating: nil, startedAt: nil, selection: nil, objective: "")
        case "local", "text":
            session.applyPreview(plan: plan(saved: false, kind: previewState), notice: nil, generating: nil, startedAt: nil, selection: nil, objective: "")
        case "outofdate":
            session.applyPreview(plan: plan(saved: false), notice: nil, generating: nil, startedAt: nil,
                                 selection: classScope ? nil : [first.id], objective: "")
        default:
            break
        }
    }

    /// Synthetic previews only: fictional lectures with synthetic audio (tones and near-silence,
    /// never a microphone) in this temporary library. Returns their IDs, newest first.
    func seedSyntheticLectures(for course: ClassEnrollment) throws -> [UUID] {
        guard allowsSyntheticDiagnostics, state.recordings.filter({ $0.classID == course.id }).isEmpty else { return [] }
        let folder = rootURL.appendingPathComponent("Recordings/\(course.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        // (days ago, hour, minute, minutes of sound, minutes of trailing silence, transcribed)
        let plan: [(Int, Int, Int, Double, Double, Bool)] = [(1, 15, 39, 6, 34, false), (3, 10, 5, 12, 1, false), (6, 15, 40, 3, 0, true)]
        var ids: [UUID] = []
        for (daysAgo, hour, minute, sound, silence, transcribed) in plan {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: now) ?? now
            let start = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day) ?? day
            let name = "\(course.shortLabel.replacingOccurrences(of: " ", with: "-"))_\(Self.previewStamp(start))_\(UUID().uuidString).caf"
            let url = folder.appendingPathComponent(name)
            try Self.writeSyntheticLecture(to: url, soundMinutes: sound, silenceMinutes: silence)
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            var status = LectureStatusFacts(finalizedLocally: "yes")
            if transcribed { status.transcriptAvailable = "available" }
            let recording = LectureRecording(classID: course.id, filename: name, sizeBytes: UInt64(data.count), sha256: digest,
                                             capturedAt: start, timeZoneID: TimeZone.current.identifier, status: status,
                                             localAudioPath: url.path)
            if transcribed { lectureDurations[recording.id] = 75 * 60 }
            mutate { $0.recordings.append(recording) }
            ids.append(recording.id)
        }
        return ids
    }

    /// Synthetic previews only: a fictional transcribed lecture. Sentence sections (word timing or
    /// approximate) or one whole-recording passage over synthetic audio (for Refine).
    func seedSyntheticTranscript(for course: ClassEnrollment, approximate: Bool, wholeRecording: Bool = false, daysAgo: Int = 2) throws -> UUID {
        guard allowsSyntheticDiagnostics, let repository else { throw DesktopUIError.message("Synthetic previews only.") }
        let sentences = [
            "Good afternoon, everyone, and welcome back.",
            "Today we finish binary heaps and start priority queues.",
            "Remember that a heap is a complete binary tree stored in an array.",
            "Every parent is no larger than its children, so the smallest key sits at the root.",
            "Is the midterm going to cover heapify?",
            "Yes, building a heap bottom-up is on the midterm, and it takes linear time.",
            "To insert, we place the new key in the next free slot and sift it up.",
            "To remove the minimum, we move the last leaf to the root and sift it down.",
            "Both operations take logarithmic time because the tree stays balanced.",
            "Next week we use a heap to schedule the fictional print jobs from lab three.",
        ]
        let start = Calendar(identifier: .gregorian).date(byAdding: .day, value: -daysAgo, to: Date()) ?? Date()
        let folder = rootURL.appendingPathComponent("Recordings/\(course.id.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "\(course.shortLabel.replacingOccurrences(of: " ", with: "-"))_\(Self.previewStamp(start))_\(UUID().uuidString).caf"
        let url = folder.appendingPathComponent(name)
        try Self.writeSyntheticLecture(to: url, soundMinutes: 2, silenceMinutes: 0)
        let data = try Data(contentsOf: url)
        let duration = 4_920.0
        var recording = LectureRecording(classID: course.id, filename: name, sizeBytes: UInt64(data.count),
                                         sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), capturedAt: start,
                                         timeZoneID: TimeZone.current.identifier, acceptedJobID: "local-elevenlabs-fictional-\(daysAgo)",
                                         status: LectureStatusFacts(finalizedLocally: "yes", transcriptAvailable: "available"),
                                         localAudioPath: url.path)
        var cues: [TranscriptCue] = []
        if wholeRecording {
            cues = [TranscriptCue(start: 0, end: 120, text: sentences.joined(separator: " "))]
        } else {
            var time = 3.0
            for (index, sentence) in sentences.enumerated() {
                let length = Double(sentence.split(separator: " ").count) * (approximate ? 0.5 : 0.42)
                cues.append(TranscriptCue(start: time, end: time + length, text: sentence,
                                          speaker: approximate ? nil : (index == 4 ? "speaker_1" : "speaker_0")))
                time += length + (index == 3 ? 2.4 : 0.6)
            }
        }
        let timing = wholeRecording ? "recording" : (approximate ? "approximate" : "words")
        let raw: [String: Any] = ["schema_version": 1, "filename": name, "size_bytes": data.count, "sha256": recording.sha256,
                                  "accepted_job_id": recording.acceptedJobID ?? "", "timing_source": timing,
                                  "uses_recording_timing": wholeRecording, "audio_events": [] as [Any],
                                  "cues": cues.map { cue -> [String: Any] in
                                      var item: [String: Any] = ["start": cue.start, "end": cue.end, "text": cue.text]
                                      if let speaker = cue.speaker { item["speaker"] = speaker }
                                      return item }]
        let payload = try repository.storePayload(JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]), mediaType: "application/vnd.lcp.transcript+json")
        let revision = TranscriptRevision(recordingID: recording.id, acceptedJobID: recording.acceptedJobID ?? "", content: payload, cues: cues,
                                          duration: wholeRecording ? 120 : duration, usesRecordingTiming: wholeRecording, timingSource: timing)
        recording.currentTranscriptRevisionID = revision.id
        let final = recording
        try repository.update { $0.recordings.append(final); $0.transcriptRevisions.append(revision) }
        adoptRepositoryState()
        lectureDurations[recording.id] = wholeRecording ? 120 : duration
        return recording.id
    }

    /// Synthetic previews only: sources for a class search that finds "heaps".
    func seedSyntheticSearchSources(for course: ClassEnrollment) throws {
        guard allowsSyntheticDiagnostics, let repository else { return }
        let original = try repository.storePayload(Data("%PDF-1.4 fictional scanned handout".utf8), mediaType: "application/pdf")
        var material = SourceMaterial(classID: course.id, title: "Week 6 Handout", kind: "document", origin: "imported")
        let revision = MaterialRevision(materialID: material.id, original: original, extractionState: "unsupported",
                                        originalFilename: "Fictional_Heaps_Handout_scan.pdf")
        material.currentRevisionID = revision.id
        let start = Calendar(identifier: .gregorian).date(byAdding: .day, value: -8, to: Date()) ?? Date()
        let stamp = Self.previewStamp(start)
        var recording = LectureRecording(classID: course.id, filename: "\(course.shortLabel.replacingOccurrences(of: " ", with: "-"))_\(stamp)_\(UUID().uuidString).m4a",
                                         sizeBytes: 123, sha256: String(repeating: "b", count: 64), capturedAt: start,
                                         timeZoneID: TimeZone.current.identifier, acceptedJobID: "local-elevenlabs-fictional",
                                         status: LectureStatusFacts(transcriptAvailable: "available"))
        let cues = [TranscriptCue(start: 754, end: 768, text: "So a binary heap keeps the smallest key at the root, and every parent is no larger than its children. That's why heaps make a good priority queue for the fictional scheduling example we started last week."),
                    TranscriptCue(start: 1_810, end: 1_822, text: "For the quiz, practise building heaps bottom-up: it takes linear time, not n log n.")]
        let raw: [String: Any] = ["schema_version": 1, "filename": recording.filename, "size_bytes": 123, "sha256": recording.sha256,
                                  "accepted_job_id": "local-elevenlabs-fictional",
                                  "cues": cues.map { ["start": $0.start, "end": $0.end, "text": $0.text] }]
        let payload = try repository.storePayload(JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys]), mediaType: "application/json")
        let transcript = TranscriptRevision(recordingID: recording.id, acceptedJobID: "local-elevenlabs-fictional", content: payload,
                                            cues: cues, duration: 4_800)
        recording.currentTranscriptRevisionID = transcript.id
        let final = recording, finalMaterial = material
        try repository.update {
            $0.materials.append(finalMaterial); $0.materialRevisions.append(revision)
            $0.recordings.append(final); $0.transcriptRevisions.append(transcript)
        }
        adoptRepositoryState()
    }

    /// Synthetic previews only: a short fictional clip with its ready marker in the (synthetic) inbox folder.
    func seedSyntheticInboxClip(for course: ClassEnrollment) throws -> UUID {
        let folder = captureConfiguration.stagingDirectory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let start = Calendar(identifier: .gregorian).date(byAdding: .day, value: -60, to: Date()) ?? Date()
        let name = "\(course.shortLabel.replacingOccurrences(of: " ", with: "-"))_\(Self.previewStamp(start)).caf"
        let url = folder.appendingPathComponent(name)
        try Self.writeSyntheticLecture(to: url, soundMinutes: 0.2, silenceMinutes: 0)
        try Data("{}".utf8).write(to: url.appendingPathExtension("ready.json"))
        let data = try Data(contentsOf: url)
        let recording = LectureRecording(classID: course.id, filename: name, sizeBytes: UInt64(data.count),
                                         sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                                         capturedAt: start, timeZoneID: TimeZone.current.identifier,
                                         status: LectureStatusFacts(finalizedLocally: "yes"), localAudioPath: url.path)
        mutate { $0.recordings.append(recording) }
        return recording.id
    }

    private static func previewStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd_HHmm"
        return formatter.string(from: date)
    }

    private static func writeSyntheticLecture(to url: URL, soundMinutes: Double, silenceMinutes: Double) throws {
        let rate = 8_000.0
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
                                       AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        var time = 0.0
        for (minutes, sound) in [(soundMinutes, true), (silenceMinutes, false)] {
            var remaining = Int(minutes * 60 * rate)
            while remaining > 0 {
                let count = min(remaining, Int(rate) * 10)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
                buffer.frameLength = AVAudioFrameCount(count)
                let samples = buffer.floatChannelData![0]
                for index in 0..<count {
                    let t = time + Double(index) / rate
                    let on = sound && t.truncatingRemainder(dividingBy: 0.37) < 0.25
                    samples[index] = (on ? 0.3 * Float(sin(2 * .pi * 220 * t)) : 0) + Float.random(in: -1...1) * (sound ? 0.01 : 0.0005)
                }
                try file.write(from: buffer)
                time += Double(count) / rate
                remaining -= count
            }
        }
    }

    /// Synthetic previews only: shows the stop confirmation for a fictional recording with
    /// no audio file, coordinator or lease (`--preview-pending-capture normal|short|quiet`).
    func presentSyntheticCaptureConfirmationIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        guard allowsSyntheticDiagnostics, let index = arguments.firstIndex(of: "--preview-pending-capture"),
              arguments.indices.contains(index + 1), let course = activeClasses.first else { return }
        if arguments.contains("--preview-elevenlabs-connected") { previewElevenLabsConnected = true; elevenLabsConnected = true }
        let short = arguments[index + 1] == "short"
        let quiet = arguments[index + 1] == "quiet"
        let session = CaptureSession(id: UUID(), academicClassID: course.id,
                                     destination: CaptureDestination(name: course.shortLabel, courseCode: course.shortLabel, driveFolderID: nil),
                                     startedAt: Date().addingTimeInterval(short ? -40 : -4_000), timeZoneIdentifier: TimeZone.current.identifier)
        selection = .classDetail(course.id)
        selectedClassSection = .lectures
        captureConfirmation = PendingCapture(session: session, filename: "\(course.shortLabel)_fictional.m4a", sizeBytes: 1,
            sha256: String(repeating: "0", count: 64), audioURL: rootURL.appendingPathComponent("Recordings/fictional.m4a"),
            duration: short ? 23 : 3_172, peakLevelDBFS: short ? -61 : quiet ? -24 : -8,
            averageLevelDBFS: quiet ? -44 : short ? nil : -27, finalizedAt: Date())
    }
}

private extension WorkspaceModel {
    var previewColorScheme: ColorScheme? {
        guard allowsSyntheticDiagnostics else { return nil }
        let arguments = ProcessInfo.processInfo.arguments
        // `--preview-appearance light|dark`: exercise the Appearance setting instead of a fixed scheme.
        if arguments.contains("--preview-appearance") { return nil }
        return arguments.contains("--render-preview") && arguments.contains("--preview-dark") ? .dark : .light
    }
}

private func syntheticLifecycle(_ phase: String) {
    let arguments = ProcessInfo.processInfo.arguments
    guard arguments.contains("--profile-root"), arguments.contains("--demo") || arguments.contains("--synthetic-fixture") else { return }
    FileHandle.standardError.write(Data("LCP synthetic lifecycle: \(phase)\n".utf8))
}
