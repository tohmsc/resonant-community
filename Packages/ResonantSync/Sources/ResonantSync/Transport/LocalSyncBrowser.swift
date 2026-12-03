import Foundation
import Network

/// A Resonant Mac discovered on local Wi-Fi or AWDL/Bluetooth via Bonjour `_resonant-sync._tcp`.
public struct DiscoveredSyncPeer: Sendable, Identifiable, Equatable {
    public let id: String
    public let serviceName: String
    public let domain: String
    public let endpoint: NWEndpoint

    public init(serviceName: String, domain: String, endpoint: NWEndpoint) {
        self.id = "\(serviceName).\(domain)"
        self.serviceName = serviceName
        self.domain = domain
        self.endpoint = endpoint
    }

    public static func == (lhs: DiscoveredSyncPeer, rhs: DiscoveredSyncPeer) -> Bool {
        lhs.id == rhs.id && lhs.serviceName == rhs.serviceName && lhs.domain == rhs.domain
    }
}

/// Discovers Resonant Macs advertising `_resonant-sync._tcp` over local Wi-Fi and AWDL/Bluetooth.
public final class LocalSyncBrowser: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.resonance.resonant.sync.browser", qos: .userInitiated)
    private var browser: NWBrowser?
    private var currentPeers: [DiscoveredSyncPeer] = []

    public var onPeersChanged: (@Sendable ([DiscoveredSyncPeer]) -> Void)?
    public var onError: (@Sendable (String) -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public var discoveredPeers: [DiscoveredSyncPeer] {
        lock.lock()
        defer { lock.unlock() }
        return currentPeers
    }

    public func start() {
        lock.lock()
        if browser != nil {
            lock.unlock()
            return
        }
        let descriptor = NWBrowser.Descriptor.bonjour(
            type: SyncPairingPayload.bonjourServiceType,
            domain: nil
        )
        let nwBrowser = NWBrowser(for: descriptor, using: .makeResonantSyncParameters())
        self.browser = nwBrowser
        lock.unlock()

        nwBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            let peers: [DiscoveredSyncPeer] = results.compactMap { result in
                guard case let .service(name, _, domain, _) = result.endpoint else {
                    return nil
                }
                return DiscoveredSyncPeer(
                    serviceName: name,
                    domain: domain,
                    endpoint: result.endpoint
                )
            }
            .sorted { $0.serviceName.localizedCaseInsensitiveCompare($1.serviceName) == .orderedAscending }

            self.lock.lock()
            self.currentPeers = peers
            self.lock.unlock()
            self.onPeersChanged?(peers)
        }

        nwBrowser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.onError?(error.localizedDescription)
            }
        }

        nwBrowser.start(queue: queue)
    }

    public func stop() {
        lock.lock()
        let active = browser
        browser = nil
        currentPeers = []
        lock.unlock()

        active?.browseResultsChangedHandler = nil
        active?.stateUpdateHandler = nil
        active?.cancel()
    }

    /// Finds the discovered Bonjour endpoint corresponding to a paired Mac (if reachable nearby).
    public func matchingEndpoint(for peer: PairedPeerRecord) -> DiscoveredSyncPeer? {
        let peers = discoveredPeers
        if let serviceName = peer.serviceName,
           let exact = peers.first(where: { $0.serviceName == serviceName }) {
            return exact
        }
        let shortPrefix = "(\(peer.deviceID.prefix(8)))"
        if let byID = peers.first(where: { $0.serviceName.contains(shortPrefix) }) {
            return byID
        }
        return peers.first(where: { $0.serviceName.localizedCaseInsensitiveContains(peer.deviceName) })
    }
}
