import Foundation
import Network
import Security

/// TLS 1.2 PSK parameters (Apple's recommended pattern for peer-to-peer Network.framework apps).
/// The 32-byte key comes from QR pairing, so it has full entropy (unlike a typed passcode).
public enum CameraLinkTLS {
    static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true            // latency over throughput for small control messages
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        tcp.connectionTimeout = 5
        return tcp
    }

    public static func plainParameters() -> NWParameters {
        NWParameters(tls: nil, tcp: tcpOptions())
    }

    /// Client side: one identity/key.
    public static func clientParameters(pairing: PairingRecord) -> NWParameters {
        parameters(keys: [pairing])
    }

    /// Server side: every paired Mac's key is acceptable.
    public static func serverParameters(pairings: [PairingRecord]) -> NWParameters {
        parameters(keys: pairings)
    }

    private static func parameters(keys: [PairingRecord]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        for k in keys {
            let key = k.key.withUnsafeBytes { DispatchData(bytes: $0) }
            let identity = Data(k.macID.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(sec, key as __DispatchData, identity as __DispatchData)
        }
        sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        let params = NWParameters(tls: tls, tcp: tcpOptions())
        params.includePeerToPeer = true
        return params
    }
}
