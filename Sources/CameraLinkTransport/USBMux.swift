import Foundation
import Network

/// Client for macOS `usbmuxd` (/var/run/usbmuxd): the daemon that tunnels TCP over the USB cable to iOS
/// devices (used by Xcode, iproxy, peertalk). Protocol: 16-byte little-endian header
/// (length incl. header, version=1, type=8 "plist", tag) + XML plist payload.
///
/// - `startMonitoring` keeps a "Listen" connection open and reports USB attach/detach.
/// - `connect(deviceID:port:)` opens a new socket, sends "Connect"; on Result 0 the same socket becomes a
///   raw byte tunnel to `port` on the device.
/// The device must be trusted ("Trust This Computer"), otherwise Connect fails.
public final class USBMuxClient: @unchecked Sendable {
    public struct Device: Hashable, Sendable, Identifiable {
        public var id: Int          // usbmux DeviceID (changes per attach)
        public var serial: String   // UDID
        public var productID: Int
    }

    public enum MuxError: Error, CustomStringConvertible {
        case daemonUnavailable(String), refused(Int), protocolError(String)
        public var description: String {
            switch self {
            case .daemonUnavailable(let s): "usbmuxd unavailable: \(s)"
            case .refused(let n): n == 3 ? "connection refused by device (is the CameraLink app open on the iPhone?)" : "usbmuxd error \(n) (is the device trusted?)"
            case .protocolError(let s): "usbmux protocol error: \(s)"
            }
        }
    }

    public static let socketPath = "/var/run/usbmuxd"
    public let queue = DispatchQueue(label: "camlink.usbmux")
    public var onDevicesChanged: (([Device]) -> Void)?
    public private(set) var devices: [Int: Device] = [:]
    private var listenConn: NWConnection?
    private var tag: UInt32 = 1

    public init() {}

    private static func parameters() -> NWParameters {
        let p = NWParameters.tcp
        return p
    }

    // MARK: Monitoring

    public func startMonitoring() {
        queue.async { [self] in
            listenConn?.cancel()
            let c = NWConnection(to: .unix(path: Self.socketPath), using: Self.parameters())
            listenConn = c
            c.stateUpdateHandler = { [weak self] s in
                guard let self else { return }
                switch s {
                case .ready:
                    self.send(["MessageType": "Listen"], on: c)
                    self.readMessages(on: c)
                case .failed, .waiting:
                    // usbmuxd restarts occasionally; retry.
                    c.cancel()
                    self.queue.asyncAfter(deadline: .now() + 2) { self.startMonitoring() }
                default: break
                }
            }
            c.start(queue: queue)
        }
    }

    public func stopMonitoring() { queue.async { self.listenConn?.cancel(); self.listenConn = nil } }

    private func readMessages(on c: NWConnection) {
        Self.readOne(on: c) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                return   // state handler reconnects
            case .success(let plist):
                self.handleEvent(plist)
                self.readMessages(on: c)
            }
        }
    }

    private func handleEvent(_ plist: [String: Any]) {
        switch plist["MessageType"] as? String {
        case "Attached":
            guard let id = plist["DeviceID"] as? Int, let props = plist["Properties"] as? [String: Any] else { return }
            // usbmuxd also reports Wi-Fi-synced devices ("Network"); we only want the cable.
            guard (props["ConnectionType"] as? String) == "USB" else { return }
            devices[id] = Device(id: id, serial: props["SerialNumber"] as? String ?? "?", productID: props["ProductID"] as? Int ?? 0)
            onDevicesChanged?(Array(devices.values))
        case "Detached":
            guard let id = plist["DeviceID"] as? Int else { return }
            devices[id] = nil
            onDevicesChanged?(Array(devices.values))
        case "Result":
            if let n = plist["Number"] as? Int, n != 0 { Log.transport.error("usbmux Listen result \(n)") }
        default: break
        }
    }

    // MARK: Tunnel

    /// Opens a tunnel to `port` on the device. The returned NWConnection is ready and carries raw bytes.
    public func connect(deviceID: Int, port: UInt16, completion: @escaping (Result<NWConnection, Error>) -> Void) {
        let c = NWConnection(to: .unix(path: Self.socketPath), using: Self.parameters())
        var finished = false
        func finish(_ r: Result<NWConnection, Error>) {
            guard !finished else { return }
            finished = true
            if case .failure = r { c.cancel() }
            completion(r)
        }
        c.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            switch s {
            case .ready:
                // usbmux expects the port in network byte order inside a host-order integer.
                let swapped = Int((port & 0xFF) << 8 | (port >> 8))
                self.send(["MessageType": "Connect", "DeviceID": deviceID, "PortNumber": swapped], on: c)
                Self.readOne(on: c) { r in
                    switch r {
                    case .failure(let e): finish(.failure(e))
                    case .success(let plist):
                        let n = plist["Number"] as? Int ?? -1
                        if n == 0 { c.stateUpdateHandler = nil; finish(.success(c)) } else { finish(.failure(MuxError.refused(n))) }
                    }
                }
            case .failed(let e): finish(.failure(MuxError.daemonUnavailable(e.debugDescription)))
            case .waiting(let e): finish(.failure(MuxError.daemonUnavailable(e.debugDescription)))
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { finish(.failure(MuxError.protocolError("timeout"))) }
    }

    /// One-shot device list (used by diagnostics / tests).
    public func listDevices(completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
        let c = NWConnection(to: .unix(path: Self.socketPath), using: Self.parameters())
        c.stateUpdateHandler = { [weak self] s in
            switch s {
            case .ready:
                self?.send(["MessageType": "ListDevices"], on: c)
                Self.readOne(on: c) { r in
                    c.cancel()
                    completion(r.map { $0["DeviceList"] as? [[String: Any]] ?? [] })
                }
            case .failed(let e), .waiting(let e):
                c.cancel(); completion(.failure(MuxError.daemonUnavailable(e.debugDescription)))
            default: break
            }
        }
        c.start(queue: queue)
    }

    // MARK: Wire

    private func send(_ fields: [String: Any], on c: NWConnection) {
        var dict = fields
        dict["ClientVersionString"] = "camlink-1"
        dict["ProgName"] = "CameraLink"
        dict["kLibUSBMuxVersion"] = 3
        guard let payload = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else { return }
        var header = Data()
        func le(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { header.append(contentsOf: $0) } }
        le(UInt32(16 + payload.count)); le(1); le(8); le(tag)
        tag &+= 1
        c.send(content: header + payload, completion: .idempotent)
    }

    private static func readOne(on c: NWConnection, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        c.receive(minimumIncompleteLength: 16, maximumLength: 16) { header, _, _, err in
            guard let header, header.count == 16 else {
                completion(.failure(err ?? MuxError.protocolError("short header"))); return
            }
            let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self))) }
            guard length >= 16, length < 1 << 20 else { completion(.failure(MuxError.protocolError("bad length \(length)"))); return }
            if length == 16 { completion(.success([:])); return }
            c.receive(minimumIncompleteLength: length - 16, maximumLength: length - 16) { body, _, _, err in
                guard let body, let plist = (try? PropertyListSerialization.propertyList(from: body, format: nil)) as? [String: Any] else {
                    completion(.failure(err ?? MuxError.protocolError("bad plist"))); return
                }
                completion(.success(plist))
            }
        }
    }
}
