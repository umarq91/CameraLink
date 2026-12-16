import Foundation
import Network

/// Mac side: Bonjour browsing for phones advertising `_camlink._tcp`.
public final class BonjourBrowser: @unchecked Sendable {
    public struct Service: Hashable, Identifiable, Sendable {
        public var id: String { name }
        public var name: String
        public var endpoint: NWEndpoint
    }

    public var onChange: (([Service]) -> Void)?
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "camlink.bonjour")

    public init() {}

    public func start() {
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: Wire.bonjourType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let services = results.compactMap { r -> Service? in
                if case let .service(name, _, _, _) = r.endpoint { return Service(name: name, endpoint: r.endpoint) }
                return nil
            }
            self?.onChange?(services.sorted { $0.name < $1.name })
        }
        b.stateUpdateHandler = { s in
            if case .failed(let e) = s { Log.transport.error("bonjour browse failed: \(e.debugDescription)") }
        }
        b.start(queue: queue)
        browser = b
    }

    public func stop() { browser?.cancel(); browser = nil }
}
