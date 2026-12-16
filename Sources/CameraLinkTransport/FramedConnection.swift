import Foundation
import Network
@_exported import CameraLinkCore

public enum LinkKind: String, Sendable, Codable { case usb = "USB", wifi = "Wi-Fi", direct = "Direct TCP" }

/// A CameraLink protocol session over any NWConnection (TCP, TLS, or a usbmux tunnel).
/// All callbacks run on `queue`.
public final class FramedConnection: @unchecked Sendable {
    public enum State: Equatable { case connecting, ready, closed(String?) }

    public let connection: NWConnection
    public let kind: LinkKind
    public let queue: DispatchQueue
    public var onMessage: ((WireMessage) -> Void)?
    public var onState: ((State) -> Void)?
    public private(set) var state: State = .connecting
    /// Bytes handed to the network stack that have not completed sending yet (backpressure signal).
    public private(set) var pendingBytes = 0
    public private(set) var bytesReceived: UInt64 = 0
    public private(set) var bytesSent: UInt64 = 0
    public private(set) var lastReceive = Date()

    private var decoder = WireStreamDecoder()

    public init(connection: NWConnection, kind: LinkKind, queue: DispatchQueue) {
        self.connection = connection
        self.kind = kind
        self.queue = queue
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] s in self?.handle(s) }
        if connection.state == .setup {
            connection.start(queue: queue)
        } else {
            // Already-established connection (usbmux tunnel after the Connect handshake).
            queue.async { self.handle(self.connection.state) }
        }
    }

    private func handle(_ s: NWConnection.State) {
        switch s {
        case .ready:
            guard state != .ready else { return }
            setState(.ready)
            receive()
        case .failed(let e):
            close(reason: e.debugDescription)
        case .waiting(let e):
            // TLS/TCP refused — for our use case waiting is a failure, the caller reconnects.
            close(reason: e.debugDescription)
        case .cancelled:
            close(reason: nil)
        default: break
        }
    }

    private func setState(_ s: State) {
        state = s
        onState?(s)
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.bytesReceived += UInt64(data.count)
                self.lastReceive = Date()
                self.decoder.append(data)
                do {
                    while let msg = try self.decoder.next() { self.onMessage?(msg) }
                } catch {
                    Log.transport.error("protocol error: \(String(describing: error))")
                    self.close(reason: "protocol error: \(error)")
                    return
                }
            }
            if let error { self.close(reason: error.debugDescription); return }
            if complete { self.close(reason: "peer closed"); return }
            if self.state == .ready { self.receive() }
        }
    }

    /// Thread-safe; may be called from any queue.
    public func send(_ message: WireMessage) {
        let data: Data
        do { data = try Wire.encode(message) } catch {
            Log.transport.error("encode failed: \(String(describing: error))"); return
        }
        queue.async { [self] in
            guard state == .ready else { return }
            pendingBytes += data.count
            connection.send(content: data, completion: .contentProcessed { [weak self] err in
                guard let self else { return }
                self.pendingBytes -= data.count
                self.bytesSent += UInt64(data.count)
                if let err { self.close(reason: err.debugDescription) }
            })
        }
    }

    public func send(control: ControlMessage) { send(.control(control)) }

    public func close(reason: String? = nil) {
        if case .closed = state { return }
        setState(.closed(reason))
        connection.cancel()
    }
}
