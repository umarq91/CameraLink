import Foundation
import AppKit
import CryptoKit
import Observation
import CameraLinkCore

/// obs-websocket v5 client (built into OBS 28+). Used for the setup wizard and record control —
/// video itself reaches OBS through the CameraLink virtual camera, not this socket.
@MainActor @Observable
final class OBSClient {
    enum Phase: Equatable { case disconnected, connecting, connected(version: String), failed(String) }

    private(set) var phase: Phase = .disconnected
    private(set) var isRecording = false
    private(set) var log: [String] = []
    var host = "127.0.0.1"
    var port = 4455
    var password = ""

    private var task: URLSessionWebSocketTask?
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var identified: CheckedContinuation<Void, Error>?

    struct OBSError: LocalizedError { let message: String; var errorDescription: String? { message } }

    // MARK: Install detection

    static let bundleID = "com.obsproject.obs-studio"
    var obsInstalledURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) }
    var obsRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty }

    struct LocalConfig { var enabled: Bool; var port: Int; var authRequired: Bool; var password: String }

    /// Reads OBS's own obs-websocket settings so the user doesn't have to copy the password by hand.
    /// Stays on this Mac; used only to connect to the local OBS.
    static func readLocalConfig() -> LocalConfig? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obs-studio/plugin_config/obs-websocket/config.json")
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return LocalConfig(enabled: json["server_enabled"] as? Bool ?? false, port: json["server_port"] as? Int ?? 4455,
                           authRequired: json["auth_required"] as? Bool ?? true, password: json["server_password"] as? String ?? "")
    }

    // MARK: Connection

    func connect() async throws {
        disconnect()
        phase = .connecting
        guard let url = URL(string: "ws://\(host):\(port)") else { throw OBSError(message: "bad address") }
        let t = URLSession.shared.webSocketTask(with: url)
        task = t
        t.resume()
        receiveLoop(t)
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                identified = c
                Task { try? await Task.sleep(nanoseconds: 5_000_000_000); self.failIdentify(OBSError(message: "OBS did not answer on \(self.host):\(self.port). Is the WebSocket server enabled (Tools → WebSocket Server Settings)?")) }
            }
            let v = try await request("GetVersion")
            phase = .connected(version: v["obsVersion"] as? String ?? "?")
            let status = try await request("GetRecordStatus")
            isRecording = status["outputActive"] as? Bool ?? false
        } catch {
            phase = .failed(error.localizedDescription)
            disconnect(keepPhase: true)
            throw error
        }
    }

    func disconnect(keepPhase: Bool = false) {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        for (_, c) in pending { c.resume(throwing: OBSError(message: "disconnected")) }
        pending = [:]
        if !keepPhase { phase = .disconnected }
    }

    private func failIdentify(_ e: Error) {
        identified?.resume(throwing: e)
        identified = nil
    }

    private func receiveLoop(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.task === t else { return }
                switch result {
                case .failure(let e):
                    self.failIdentify(e)
                    if case .connected = self.phase { self.phase = .failed("Connection to OBS lost: \(e.localizedDescription)") }
                    self.disconnect(keepPhase: true)
                case .success(let msg):
                    if case .string(let s) = msg, let data = s.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        self.handle(json)
                    }
                    self.receiveLoop(t)
                }
            }
        }
    }

    private func handle(_ json: [String: Any]) {
        guard let op = json["op"] as? Int, let d = json["d"] as? [String: Any] else { return }
        switch op {
        case 0: // Hello
            var identify: [String: Any] = ["rpcVersion": 1, "eventSubscriptions": 64]  // Outputs events
            if let auth = d["authentication"] as? [String: Any], let challenge = auth["challenge"] as? String, let salt = auth["salt"] as? String {
                identify["authentication"] = Self.authString(password: password, salt: salt, challenge: challenge)
            }
            send(op: 1, d: identify)
        case 2: // Identified
            identified?.resume(); identified = nil
        case 5: // Event
            if d["eventType"] as? String == "RecordStateChanged", let data = d["eventData"] as? [String: Any] {
                isRecording = data["outputActive"] as? Bool ?? false
            }
        case 7: // RequestResponse
            guard let id = d["requestId"] as? String, let c = pending.removeValue(forKey: id) else { return }
            let status = d["requestStatus"] as? [String: Any] ?? [:]
            if status["result"] as? Bool == true {
                c.resume(returning: d["responseData"] as? [String: Any] ?? [:])
            } else {
                c.resume(throwing: OBSError(message: "\(d["requestType"] ?? "request"): \(status["comment"] as? String ?? "code \(status["code"] ?? "?")")"))
            }
        default: break
        }
    }

    /// obs-websocket v5 auth: base64(sha256(base64(sha256(password + salt)) + challenge)).
    static func authString(password: String, salt: String, challenge: String) -> String {
        let secret = Data(SHA256.hash(data: Data((password + salt).utf8))).base64EncodedString()
        return Data(SHA256.hash(data: Data((secret + challenge).utf8))).base64EncodedString()
    }

    private func send(op: Int, d: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["op": op, "d": d]), let s = String(data: data, encoding: .utf8) else { return }
        task?.send(.string(s)) { err in if let err { Log.obs.error("send failed: \(err.localizedDescription)") } }
    }

    @discardableResult
    func request(_ type: String, _ data: [String: Any] = [:]) async throws -> [String: Any] {
        guard task != nil else { throw OBSError(message: "Not connected to OBS") }
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { c in
            pending[id] = c
            send(op: 6, d: ["requestType": type, "requestId": id, "requestData": data])
        }
    }

    // MARK: Setup wizard

    /// Creates a scene (sized to the CameraLink canvas — vertical, horizontal or custom) with the CameraLink virtual
    /// camera as a full-canvas source.
    /// `setCanvas` changes OBS's base/output resolution (OBS refuses while streaming/recording).
    func setUpScene(sceneName: String = "CameraLink Vertical", width: Int = 1080, height: Int = 1920,
                            fps: Int = 30, setCanvas: Bool, deviceNameContains: String = "CameraLink") async throws {
        log = []
        func note(_ s: String) { log.append(s); Log.obs.info("\(s)") }

        if setCanvas {
            try await request("SetVideoSettings", ["baseWidth": width, "baseHeight": height, "outputWidth": width, "outputHeight": height,
                                                   "fpsNumerator": fps, "fpsDenominator": 1])
            note("Canvas set to \(width)×\(height) @ \(fps) fps")
        }
        let scenes = try await request("GetSceneList")["scenes"] as? [[String: Any]] ?? []
        if !scenes.contains(where: { $0["sceneName"] as? String == sceneName }) {
            try await request("CreateScene", ["sceneName": sceneName])
            note("Created scene “\(sceneName)”")
        }
        try await request("SetCurrentProgramScene", ["sceneName": sceneName])

        // Input kind names differ across OBS versions; ask OBS instead of guessing.
        let kinds = try await request("GetInputKindList", ["unversioned": false])["inputKinds"] as? [String] ?? []
        let preferred = ["macos-avcapture", "av_capture_input_v2", "av_capture_input"]
        guard let kind = preferred.first(where: kinds.contains) ?? kinds.first(where: { $0.contains("avcapture") || $0.contains("av_capture") }) else {
            throw OBSError(message: "OBS has no video capture device source (kinds: \(kinds.joined(separator: ", ")))")
        }
        let inputName = "CameraLink iPhone"
        let inputs = try await request("GetInputList")["inputs"] as? [[String: Any]] ?? []
        if !inputs.contains(where: { $0["inputName"] as? String == inputName }) {
            try await request("CreateInput", ["sceneName": sceneName, "inputName": inputName, "inputKind": kind, "inputSettings": [:] as [String: Any]])
            note("Added source “\(inputName)” (\(kind))")
        } else {
            let items = try await request("GetSceneItemList", ["sceneName": sceneName])["sceneItems"] as? [[String: Any]] ?? []
            if !items.contains(where: { $0["sourceName"] as? String == inputName }) {
                try await request("CreateSceneItem", ["sceneName": sceneName, "sourceName": inputName])
            }
        }
        // Pick our device from the source's own device list.
        let list = try await request("GetInputPropertiesListPropertyItems", ["inputName": inputName, "propertyName": "device"])
        let items = list["propertyItems"] as? [[String: Any]] ?? []
        guard let ours = items.first(where: { ($0["itemName"] as? String ?? "").localizedCaseInsensitiveContains(deviceNameContains) }) else {
            let names = items.compactMap { $0["itemName"] as? String }.joined(separator: ", ")
            throw OBSError(message: "The CameraLink virtual camera is not visible to OBS yet. Install/approve the camera extension, then retry. Devices OBS sees: \(names.isEmpty ? "none" : names)")
        }
        try await request("SetInputSettings", ["inputName": inputName, "inputSettings": ["device": ours["itemValue"] ?? "", "use_preset": false] as [String: Any], "overlay": true])
        note("Source uses device “\(ours["itemName"] as? String ?? "")”")

        let itemID = try await request("GetSceneItemId", ["sceneName": sceneName, "sourceName": inputName])["sceneItemId"] as? Int ?? 0
        try await request("SetSceneItemTransform", ["sceneName": sceneName, "sceneItemId": itemID, "sceneItemTransform": [
            "boundsType": "OBS_BOUNDS_SCALE_INNER", "boundsWidth": Double(width), "boundsHeight": Double(height),
            "boundsAlignment": 0, "alignment": 5, "positionX": 0.0, "positionY": 0.0,
        ] as [String: Any]])
        note("Source fitted to the full canvas")
    }

    func startRecording() async throws { try await request("StartRecord") }
    func stopRecording() async throws { try await request("StopRecord") }
    func pauseRecording() async throws { try await request("PauseRecord") }
    func resumeRecording() async throws { try await request("ResumeRecord") }

    func launchOBS() {
        guard let url = obsInstalledURL else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}
