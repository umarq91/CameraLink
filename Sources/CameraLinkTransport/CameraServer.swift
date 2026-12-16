import Foundation
import Network

/// Phone side (also used by the `camlink-sim` test sender). Two listeners:
/// - USB: plain TCP bound to loopback:47810. usbmuxd delivers cable connections to the device's loopback,
///   and binding to loopback keeps the unauthenticated port unreachable from the LAN.
/// - Wi-Fi: TLS-PSK on :47811, advertised over Bonjour. Only Macs that paired (QR) can complete the handshake.
/// One client at a time: a new connection replaces the previous one (e.g. switching Wi-Fi → USB).
public final class CameraServer: @unchecked Sendable {
    public let queue = DispatchQueue(label: "camlink.server")
    public var onConnection: ((FramedConnection) -> Void)?
    /// Called only when a listener keeps failing after automatic restarts.
    public var onListenerError: ((String) -> Void)?
    /// Called when listeners are healthy again (to clear an error shown earlier).
    public var onListenersReady: (() -> Void)?
    public private(set) var active: FramedConnection?

    private var usbListener: NWListener?
    private var wifiListener: NWListener?
    private let serviceName: String
    private var pairings: [PairingRecord]
    private let usbPort: UInt16
    private let wifiPort: UInt16
    private var failures: [LinkKind: Int] = [:]
    private var restartPending: Set<LinkKind> = []
    private var running = false

    public init(serviceName: String, pairings: [PairingRecord], usbPort: UInt16 = Wire.usbPort, wifiPort: UInt16 = Wire.wifiPort) {
        self.serviceName = serviceName
        self.pairings = pairings
        self.usbPort = usbPort
        self.wifiPort = wifiPort
    }

    public func start() throws {
        try queue.sync { running = true; try startUSB(); try startWifi() }
    }

    private func startUSB() throws {
        let usbParams = CameraLinkTLS.plainParameters()
        usbParams.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: usbPort)!)
        usbParams.allowLocalEndpointReuse = true
        let usb = try NWListener(using: usbParams)
        configure(usb, kind: .usb)
        usbListener = usb
    }

    private func startWifi() throws {
        let params = CameraLinkTLS.serverParameters(pairings: pairings)
        params.allowLocalEndpointReuse = true
        let wifi = try NWListener(using: params, on: NWEndpoint.Port(rawValue: wifiPort)!)
        wifi.service = NWListener.Service(name: serviceName, type: Wire.bonjourType)
        configure(wifi, kind: .wifi)
        wifiListener = wifi
    }

    /// Call after a new QR pairing so the TLS listener accepts the new key.
    public func updatePairings(_ p: [PairingRecord]) {
        queue.async { [self] in
            pairings = p
            restart(.wifi, after: 0)
        }
    }

    /// Re-create both listeners — call when the app returns to the foreground. iOS tears down listeners and
    /// Bonjour registrations of suspended apps (NWError -65569 "DefunctConnection"), so they must be rebuilt.
    public func restartListeners() {
        queue.async { [self] in
            guard running else { return }
            failures = [:]
            if usbListener?.state != .ready { restart(.usb, after: 0) }
            if wifiListener?.state != .ready { restart(.wifi, after: 0) }
        }
    }

    /// Cancel and rebuild one listener, with backoff. Runs on `queue`.
    private func restart(_ kind: LinkKind, after delay: Double) {
        guard running, !restartPending.contains(kind) else { return }
        restartPending.insert(kind)
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            restartPending.remove(kind)
            guard running else { return }
            if kind == .usb { usbListener?.stateUpdateHandler = nil; usbListener?.cancel(); usbListener = nil }
            else { wifiListener?.stateUpdateHandler = nil; wifiListener?.cancel(); wifiListener = nil }
            do {
                if kind == .usb { try startUSB() } else { try startWifi() }
            } catch {
                listenerFailed(kind, error.localizedDescription)
            }
        }
    }

    private func listenerFailed(_ kind: LinkKind, _ message: String) {
        let n = (failures[kind] ?? 0) + 1
        failures[kind] = n
        Log.transport.error("\(kind.rawValue) listener failed (\(n)): \(message)")
        // Quietly retry; only tell the user if it keeps failing.
        if n >= 4 { onListenerError?("\(kind == .usb ? "USB" : "Wi-Fi") connection unavailable — retrying (\(message))") }
        restart(kind, after: min(10, pow(2, Double(min(n, 4)) - 1)))
    }

    private func configure(_ l: NWListener, kind: LinkKind) {
        l.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .failed(let e):
                self.listenerFailed(kind, e.localizedDescription)
            case .waiting(let e):
                // e.g. no network yet; NWListener doesn't recover from every waiting state on its own.
                Log.transport.info("\(kind.rawValue) listener waiting: \(e.debugDescription)")
                self.restart(kind, after: 3)
            case .ready:
                Log.transport.info("\(kind.rawValue) listener ready on \(l.port?.rawValue ?? 0)")
                let hadFailures = (self.failures[kind] ?? 0) > 0
                self.failures[kind] = 0
                if hadFailures { self.onListenersReady?() }
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] nw in
            guard let self else { return }
            let conn = FramedConnection(connection: nw, kind: kind, queue: self.queue)
            self.active?.close(reason: "replaced by new \(kind.rawValue) connection")
            self.active = conn
            self.onConnection?(conn)
            conn.start()
        }
        l.start(queue: queue)
    }

    public func stop() {
        queue.sync { running = false }
        usbListener?.cancel(); wifiListener?.cancel()
        active?.close(reason: "server stopped")
        active = nil
    }
}
