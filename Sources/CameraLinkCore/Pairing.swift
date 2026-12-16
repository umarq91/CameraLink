import Foundation
import Security

/// A Wi-Fi pairing between one Mac and one iPhone: a 32-byte pre-shared key used for TLS-PSK.
public struct PairingRecord: Codable, Equatable, Sendable {
    public var macID: String
    public var macName: String
    public var key: Data

    public init(macID: String, macName: String, key: Data) { self.macID = macID; self.macName = macName; self.key = key }

    public static func generate(macID: String, macName: String) -> PairingRecord {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return PairingRecord(macID: macID, macName: macName, key: Data(bytes))
    }

    /// `camlink://pair?id=…&name=…&key=…` — encoded into the QR code the Mac shows.
    public var url: URL {
        var c = URLComponents()
        c.scheme = "camlink"; c.host = "pair"
        c.queryItems = [
            .init(name: "v", value: "1"),
            .init(name: "id", value: macID),
            .init(name: "name", value: macName),
            .init(name: "key", value: key.base64URLEncoded()),
        ]
        return c.url!
    }

    public init?(url: URL) {
        guard url.scheme == "camlink", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func v(_ n: String) -> String? { items.first { $0.name == n }?.value }
        guard let id = v("id"), !id.isEmpty, let k = v("key"), let key = Data(base64URLEncoded: k), key.count == 32 else { return nil }
        self.init(macID: id, macName: v("name") ?? "Mac", key: key)
    }
}

public extension Data {
    func base64URLEncoded() -> String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    init?(base64URLEncoded s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}

/// Minimal Keychain storage for pairing records (generic password items).
public enum PairingStore {
    private static let service = "app.camlink.pairing"

    public static func save(_ record: PairingRecord) throws {
        let data = try JSONEncoder().encode(record)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: record.macID]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }

    public static func all() -> [PairingRecord] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let items = out as? [Data] else { return [] }
        return items.compactMap { try? JSONDecoder().decode(PairingRecord.self, from: $0) }
    }

    public static func remove(macID: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: macID]
        SecItemDelete(query as CFDictionary)
    }
}
