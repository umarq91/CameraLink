import Foundation
import Testing
import Network
@testable import CameraLinkTransport

@Suite(.serialized) struct TransportTests {
    final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    func waitUntil(_ timeout: TimeInterval = 5, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if cond() { return true }; try? await Task.sleep(nanoseconds: 20_000_000) }
        return cond()
    }

    @Test func tlsPSKRoundTripAndRejectsWrongKey() async throws {
        let pairing = PairingRecord.generate(macID: "mac-test", macName: "Test Mac")
        let server = CameraServer(serviceName: "camlink-test-\(UUID().uuidString.prefix(6))", pairings: [pairing],
                                  usbPort: 48810, wifiPort: 48811)
        let received = Box<[WireMessage]>([])
        server.onConnection = { conn in
            conn.onMessage = { m in
                received.value.append(m)
                if case .ping(let seq, let t0) = m { conn.send(.pong(seq: seq, t0: t0, t1: 99)) }
            }
        }
        try server.start()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)

        // Correct key.
        let q = DispatchQueue(label: "client")
        let nw = NWConnection(host: "127.0.0.1", port: 48811, using: CameraLinkTLS.clientParameters(pairing: pairing))
        let client = FramedConnection(connection: nw, kind: .wifi, queue: q)
        let pongs = Box(0)
        client.onMessage = { if case .pong(_, _, let t1) = $0, t1 == 99 { pongs.value += 1 } }
        client.start()
        #expect(await waitUntil { client.state == .ready })
        let big = Data(repeating: 0xAB, count: 3_000_000)   // exercises chunked receive
        client.send(.videoFrame(.init(stream: 0, isKeyframe: true, ptsNanos: 1, durationNanos: 2, data: big)))
        client.send(.ping(seq: 1, t0: 5))
        #expect(await waitUntil { pongs.value == 1 })
        #expect(received.value.contains { if case .videoFrame(let f) = $0 { return f.data == big }; return false })
        client.close()

        // Wrong key must not complete the handshake.
        let bad = PairingRecord.generate(macID: "mac-test", macName: "Imposter")
        let nw2 = NWConnection(host: "127.0.0.1", port: 48811, using: CameraLinkTLS.clientParameters(pairing: bad))
        let client2 = FramedConnection(connection: nw2, kind: .wifi, queue: q)
        client2.start()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(client2.state != .ready)
        client2.close()
    }

    @Test func loopbackPlainListener() async throws {
        let server = CameraServer(serviceName: "camlink-test-plain", pairings: [], usbPort: 48820, wifiPort: 48821)
        let got = Box(false)
        server.onConnection = { conn in conn.onMessage = { if case .control(.requestKeyframe) = $0 { got.value = true } } }
        try server.start()
        defer { server.stop() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let client = FramedConnection(connection: NWConnection(host: "127.0.0.1", port: 48820, using: CameraLinkTLS.plainParameters()),
                                      kind: .direct, queue: DispatchQueue(label: "c"))
        client.start()
        #expect(await waitUntil { client.state == .ready })
        client.send(control: .requestKeyframe)
        #expect(await waitUntil { got.value })
        client.close()
    }

    /// Talks to the real usbmuxd on this Mac (present on every macOS install).
    @Test func usbmuxdListDevicesResponds() async throws {
        guard FileManager.default.fileExists(atPath: USBMuxClient.socketPath) else { return }
        let mux = USBMuxClient()
        let result = Box<Result<[[String: Any]], Error>?>(nil)
        mux.listDevices { result.value = $0 }
        #expect(await waitUntil { result.value != nil })
        if case .failure(let e) = result.value! { Issue.record("usbmuxd: \(e)") }
    }
}
