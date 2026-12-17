import SwiftUI
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

struct PairingSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 16) {
            Text("Pair iPhone for Wi-Fi").font(.title2.weight(.semibold))
            Text("In CameraLink on your iPhone, tap **Pair** and scan this code.\nUSB needs no pairing — just plug in and tap “Trust”.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let img = qrImage(model.connection.pairing.url.absoluteString) {
                Image(nsImage: img).interpolation(.none).resizable().frame(width: 240, height: 240)
                    .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 10))
            }
            Text("The code holds a private 256-bit key. Don't share screenshots of it. Wi-Fi traffic is encrypted with TLS using this key.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            HStack {
                Button("Copy link for test sender") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.connection.pairing.url.absoluteString, forType: .string)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(28).frame(width: 460)
    }

    private func qrImage(_ s: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)) else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}

struct OBSWizard: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var setCanvas = true
    @State private var working = false
    @State private var error: String?
    @State private var done = false

    var body: some View {
        @Bindable var obs = model.obs
        VStack(alignment: .leading, spacing: 14) {
            Text("OBS Setup").font(.title2.weight(.semibold))
            step(1, "OBS Studio installed", ok: model.obs.obsInstalledURL != nil,
                 detail: model.obs.obsInstalledURL?.path ?? "Install OBS Studio from obsproject.com")
            step(2, "CameraLink camera extension", ok: nil,
                 detail: "Installed with the signed CameraLink.app (System Settings → General → Login Items & Extensions → Camera Extensions). Without it OBS can't see the camera.")
            let local = OBSClient.readLocalConfig()
            step(3, "WebSocket server enabled", ok: local?.enabled,
                 detail: local?.enabled == true ? "Found OBS's WebSocket settings (port \(local!.port))." : "In OBS: Tools → WebSocket Server Settings → Enable WebSocket server.")
            HStack {
                TextField("Host", text: $obs.host).frame(width: 110)
                TextField("Port", value: $obs.port, format: .number.grouping(.never)).frame(width: 70)
                SecureField("Password", text: $obs.password)
            }
            HStack {
                Button(model.obs.obsRunning ? "OBS is running" : "Launch OBS") { model.obs.launchOBS() }.disabled(model.obs.obsRunning || model.obs.obsInstalledURL == nil)
                Button("Connect") { Task { await connect() } }
                if case .connected(let v) = model.obs.phase { Label("OBS \(v)", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            Divider()
            Toggle("Set OBS canvas to \(model.config.canvas.width)×\(model.config.canvas.height) (\(orientationWord))", isOn: $setCanvas)
            Text("Creates the scene “\(sceneName)” with the iPhone camera filling the canvas. Change the canvas in CameraLink first if you want a different shape.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(model.obs.log, id: \.self) { Label($0, systemImage: "checkmark").font(.caption) }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }
                Button(done ? "Done ✓" : "Create \(orientationWord) scene") { Task { await setUp() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(working || { if case .connected = model.obs.phase { return false }; return true }())
            }
        }
        .padding(24).frame(width: 520)
        .onAppear {
            if let c = OBSClient.readLocalConfig() {
                model.obs.port = c.port
                if c.authRequired && model.obs.password.isEmpty { model.obs.password = c.password }
            }
        }
    }

    private func step(_ n: Int, _ title: String, ok: Bool?, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok == true ? "checkmark.circle.fill" : (ok == false ? "exclamationmark.circle" : "\(n).circle"))
                .foregroundStyle(ok == true ? .green : (ok == false ? .orange : .secondary))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var orientationWord: String {
        let c = model.config.canvas
        return c.width == c.height ? "square" : (c.isPortrait ? "vertical" : "horizontal")
    }
    private var sceneName: String { "CameraLink \(orientationWord.capitalized)" }

    private func connect() async {
        error = nil
        do { try await model.obs.connect() } catch { self.error = error.localizedDescription }
    }

    private func setUp() async {
        working = true; error = nil
        defer { working = false }
        let c = model.config.canvas
        do {
            try await model.obs.setUpScene(sceneName: sceneName, width: c.width, height: c.height, fps: model.effectiveConfig.fps, setCanvas: setCanvas)
            done = true
        } catch { self.error = error.localizedDescription }
    }
}
