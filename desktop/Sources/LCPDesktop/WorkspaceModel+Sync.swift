import Foundation
import LCPContextServices

extension WorkspaceModel {
    /// Creates the LCP Sync controller for the open library. It touches the Keychain and the
    /// network only once this library has signed in to LCP Sync.
    func configureSync() {
        sync?.close()
        guard repository != nil else { sync = nil; return }
        let controller = SyncController(root: rootURL, isDemoProfile: isDemoProfile)
        sync = controller
        controller.attach(to: self)
    }

    /// Automatic backup waits while a restore, a capture or another transfer is running.
    var syncBackupAllowed: Bool {
        guard repository != nil, libraryTransfer == nil, !captureIsRecording else { return false }
        switch capture?.state {
        case .requestingPermission, .recording, .finalizing: return false
        default: return true
        }
    }
}
