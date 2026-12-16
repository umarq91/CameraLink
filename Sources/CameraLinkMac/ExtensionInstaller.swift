import Foundation
import SystemExtensions
import Observation

/// Activates the embedded camera extension (Contents/Library/SystemExtensions). Requires the app to run from
/// /Applications and to be signed with the system-extension entitlement; the user then approves it once in
/// System Settings → General → Login Items & Extensions → Camera Extensions.
@MainActor @Observable
final class ExtensionInstaller: NSObject {
    enum State: Equatable { case unknown, working, needsApproval, installed, failed(String) }
    private(set) var state: State = .unknown

    static var extensionID: String { (Bundle.main.bundleIdentifier ?? "app.camlink.studio.mac") + ".camera-extension" }

    var isEmbedded: Bool {
        let dir = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions")
        return ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasSuffix(".systemextension") }
    }

    func install() {
        guard isEmbedded else {
            state = .failed("This build has no camera extension embedded. Build CameraLink with Xcode (see docs/SETUP.md).")
            return
        }
        guard Bundle.main.bundleURL.path.hasPrefix("/Applications/") else {
            state = .failed("Move CameraLink.app to /Applications first — macOS only installs system extensions from there.")
            return
        }
        state = .working
        let req = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func uninstall() {
        let req = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main)
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }
}

extension ExtensionInstaller: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in self.state = .needsApproval }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in self.state = result == .completed ? .installed : .needsApproval }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in self.state = .failed(error.localizedDescription) }
    }
}
