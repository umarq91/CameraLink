import Foundation
import Network
import Observation
import CameraLinkTransport

struct DeviceEntry: Identifiable, Hashable {
    enum Route: Hashable {
        case usb(deviceID: Int, serial: String)
        case wifi(NWEndpoint)
        case direct(host: String, port: UInt16)
    }
    var id: String
    var name: String
    var route: Route
    var kind: LinkKind {
        switch route { case .usb: .usb; case .wifi: .wifi; case .direct: .direct }
    }
}

/// Discovers phones (USB via usbmuxd, Wi-Fi via Bonjour, plus a direct localhost entry for the test sender),
/// connects, and reconnects with backoff after unexpected drops. USB is preferred when both are available.
@MainActor @Observable
final class ConnectionManager {
    enum Phase: Equatable { case idle, connecting(String), connected, reconnecting(String, attempt: Int), failed(String) }

    private(set) var usbDevices: [DeviceEntry] = []
    private(set) var wifiDevices: [DeviceEntry] = []
    let directDevice = DeviceEntry(id: "direct-localhost", name: "Test sender (this Mac)", route: .direct(host: "127.0.0.1", port: Wire.usbPort))
    private(set) var phase: Phase = .idle
    private(set) var current: DeviceEntry?
    private(set) var session: ReceiverSession?
    private(set) var pairing: PairingRecord

    /// Set by AppModel: wires a new session into preview/recording.
    var onSession: ((ReceiverSession) -> Void)?
    var onSessionEnded: ((String?) -> Void)?

    private let mux = USBMuxClient()
    private let browser = BonjourBrowser()
    private var userInitiatedClose = false
    private var reconnectTask: Task<Void, Never>?
    private let sessionQueue = DispatchQueue(label: "camlink.session", qos: .userInteractive)

    var allDevices: [DeviceEntry] { usbDevices + wifiDevices + [directDevice] }

    init() {
        let macID = UserDefaults.standard.string(forKey: "macID") ?? {
            let id = UUID().uuidString
            UserDefaults.standard.set(id, forKey: "macID")
            return id
        }()
        if let existing = PairingStore.all().first(where: { $0.macID == macID }) {
            pairing = existing
        } else {
            let rec = PairingRecord.generate(macID: macID, macName: Host.current().localizedName ?? "Mac")
            do { try PairingStore.save(rec) } catch { Log.app.error("keychain save failed: \(String(describing: error))") }
            pairing = rec
        }
    }

    func start() {
        mux.onDevicesChanged = { [weak self] devs in
            Task { @MainActor in self?.updateUSB(devs) }
        }
        mux.startMonitoring()
        browser.onChange = { [weak self] services in
            Task { @MainActor in
                self?.wifiDevices = services.map { DeviceEntry(id: "wifi-\($0.name)", name: $0.name, route: .wifi($0.endpoint)) }
                self?.autoConnectIfIdle()
            }
        }
        browser.start()
    }

    private func updateUSB(_ devs: [USBMuxClient.Device]) {
        usbDevices = devs.sorted { $0.id < $1.id }.map {
            DeviceEntry(id: "usb-\($0.serial)", name: "iPhone (USB)", route: .usb(deviceID: $0.id, serial: $0.serial))
        }
        // Prefer the cable, without ever interrupting something that works or that the user picked:
        // - nothing going on → connect over USB (it keeps waiting quietly if the app isn't open yet);
        // - a Wi-Fi session → switch only once the USB tunnel actually opens (tryUpgrade);
        // - the developer test sender, or any connection still being set up → leave it alone.
        if let usb = usbDevices.first, current?.kind != .usb {
            switch phase {
            case .idle, .failed: connect(to: usb)
            default: if current?.kind == .wifi { tryUpgrade(to: usb) }
            }
        }
        if case .usb(let id, _) = current?.route, !devs.contains(where: { $0.id == id }) {
            // Cable pulled: fall back to Wi-Fi if available.
            if let wifi = wifiDevices.first { connect(to: wifi) }
        }
    }

    private var upgradeInFlight = false

    private func tryUpgrade(to usb: DeviceEntry) {
        guard case .usb(let id, _) = usb.route, !upgradeInFlight else { return }
        upgradeInFlight = true
        mux.connect(deviceID: id, port: Wire.usbPort) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.upgradeInFlight = false
                // Only replace a live Wi-Fi session; if the user switched to something else meanwhile, stop.
                guard self.current?.kind == .wifi else {
                    if case .success(let nw) = result { nw.cancel() }
                    return
                }
                switch result {
                case .success(let nw):
                    Log.app.info("switching to USB")
                    self.reconnectTask?.cancel()
                    self.userInitiatedClose = true
                    self.session?.close()
                    self.userInitiatedClose = false
                    self.current = usb
                    self.phase = .connecting(usb.name)
                    self.begin(FramedConnection(connection: nw, kind: .usb, queue: self.sessionQueue), device: usb)
                case .failure:
                    // App not open on the phone yet; try again shortly while USB stays attached.
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if self.usbDevices.contains(usb), self.current?.kind == .wifi { self.tryUpgrade(to: usb) }
                }
            }
        }
    }

    /// iPhones this Mac has streamed from over Wi-Fi (so they reconnect on their own when they reappear).
    private var knownWifiNames: Set<String> {
        get {
            var names = Set(UserDefaults.standard.stringArray(forKey: "knownWifiDevices") ?? [])
            if let last = UserDefaults.standard.string(forKey: "lastDeviceName") { names.insert(last) }
            return names
        }
        set { UserDefaults.standard.set(Array(newValue), forKey: "knownWifiDevices") }
    }

    /// Reconnect to a known iPhone as soon as it shows up on the network — no re-pairing, no clicking.
    private func autoConnectIfIdle() {
        let busy: Bool
        switch phase {
        case .idle, .failed: busy = false
        case .reconnecting: busy = current?.kind != .wifi   // a Wi-Fi retry can be replaced by the fresh Bonjour entry
        default: busy = true
        }
        guard !busy else { return }
        let known = knownWifiNames
        let last = UserDefaults.standard.string(forKey: "lastDeviceName")
        let match = wifiDevices.first(where: { $0.name == last }) ?? wifiDevices.first(where: { known.contains($0.name) })
        if let match { connect(to: match) }
    }

    func connect(to device: DeviceEntry) {
        reconnectTask?.cancel()
        userInitiatedClose = true
        session?.close()
        userInitiatedClose = false
        current = device
        phase = .connecting(device.name)
        open(device, attempt: 0)
    }

    func disconnect() {
        reconnectTask?.cancel()
        userInitiatedClose = true
        session?.close()
        session = nil
        current = nil
        phase = .idle
    }

    private func open(_ device: DeviceEntry, attempt: Int) {
        switch device.route {
        case .usb(let id, _):
            mux.connect(deviceID: id, port: Wire.usbPort) { [weak self] result in
                Task { @MainActor in
                    guard let self else { return }
                    // The tunnel opens asynchronously: if another device was picked meanwhile, drop this late result
                    // instead of replacing the user's choice (and leaking that connection).
                    guard self.current?.id == device.id else {
                        if case .success(let nw) = result { nw.cancel() }
                        return
                    }
                    switch result {
                    case .success(let nw): self.begin(FramedConnection(connection: nw, kind: .usb, queue: self.sessionQueue), device: device)
                    case .failure(let e): self.handleFailure(device, attempt: attempt, reason: String(describing: e))
                    }
                }
            }
        case .wifi(let endpoint):
            let nw = NWConnection(to: endpoint, using: CameraLinkTLS.clientParameters(pairing: pairing))
            begin(FramedConnection(connection: nw, kind: .wifi, queue: sessionQueue), device: device)
        case .direct(let host, let port):
            let nw = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: CameraLinkTLS.plainParameters())
            begin(FramedConnection(connection: nw, kind: .direct, queue: sessionQueue), device: device)
        }
    }

    private func begin(_ conn: FramedConnection, device: DeviceEntry) {
        let s = ReceiverSession(connection: conn)
        var becameReady = false
        s.onHello = { [weak self, weak s] hello in
            Task { @MainActor in
                guard let self else { return }
                becameReady = true
                self.phase = .connected
                if device.kind == .wifi {
                    UserDefaults.standard.set(device.name, forKey: "lastDeviceName")
                    self.knownWifiNames.insert(device.name)
                }
                if device.kind == .usb {
                    // Plugged in = trusted: hand the phone this Mac's Wi-Fi key so Wi-Fi works later with no QR scan,
                    // and remember the phone so it reconnects on its own over Wi-Fi.
                    s?.send(.pairOverUSB(self.pairing))
                    self.knownWifiNames.insert(hello.deviceName)
                    UserDefaults.standard.set(hello.deviceName, forKey: "lastDeviceName")
                }
                Log.app.info("connected to \(hello.deviceName) over \(device.kind.rawValue)")
            }
        }
        s.onClosed = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.session === s else { return }
                self.session = nil
                self.onSessionEnded?(reason)
                if self.userInitiatedClose { return }
                self.handleFailure(device, attempt: becameReady ? 0 : 1, reason: reason ?? "connection closed")
            }
        }
        session = s
        onSession?(s)
        s.start()
    }

    private func handleFailure(_ device: DeviceEntry, attempt: Int, reason: String) {
        guard current == device, !userInitiatedClose else { return }
        // A cabled phone whose app isn't open yet: keep polling quietly instead of giving up.
        let waitingForApp = device.kind == .usb && reason.contains("refused by device")
        // A Wi-Fi phone that's still advertising (e.g. its app just came back to the foreground): keep trying.
        let stillAdvertised = device.kind == .wifi && wifiDevices.contains(where: { $0.name == device.name })
        if attempt >= 8 && !waitingForApp && !stillAdvertised {
            phase = .failed(reason)
            return
        }
        phase = .reconnecting(reason, attempt: attempt + 1)
        let delay = waitingForApp ? 2.0 : min(4.0, 0.5 * pow(2, Double(min(attempt, 4))))
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
            guard !Task.isCancelled, let self else { return }
            // The USB device ID may have changed after re-plug; refresh the route.
            var target = device
            if case .wifi = device.route, let fresh = self.wifiDevices.first(where: { $0.name == device.name }) {
                target = fresh
            } else if case .usb(_, let serial) = device.route, let fresh = self.usbDevices.first(where: { if case .usb(_, serial) = $0.route { return true }; return false }) {
                target = fresh
            } else if case .usb = device.route, self.usbDevices.isEmpty {
                self.handleFailure(device, attempt: attempt + 1, reason: "USB device not attached")
                return
            }
            self.current = target
            self.open(target, attempt: attempt + 1)
        }
    }
}
