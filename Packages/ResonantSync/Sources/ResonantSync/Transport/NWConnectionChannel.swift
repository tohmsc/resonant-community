import Foundation
import Network

extension NWParameters {
    /// Creates TCP parameters configured for local Wi-Fi + AWDL/Bluetooth P2P sync.
    public static func makeResonantSyncParameters() -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        tcpOptions.keepaliveInterval = 5
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = true
        params.allowLocalEndpointReuse = true
        return params
    }
}

/// Async/await length-prefixed frame transport backed by `NWConnection`.
/// Enforces task cancellation (cancelling the underlying connection immediately) and per-frame read deadlines.
final class NWConnectionChannel: SyncFrameTransport, @unchecked Sendable {
    let connection: NWConnection
    private let queue: DispatchQueue
    private let ioTimeoutSeconds: TimeInterval

    init(
        connection: NWConnection,
        queue: DispatchQueue = DispatchQueue(label: "com.resonance.resonant.sync.conn", qos: .userInitiated),
        ioTimeoutSeconds: TimeInterval = 30
    ) {
        self.connection = connection
        self.queue = queue
        self.ioTimeoutSeconds = ioTimeoutSeconds
    }

    func startAndWaitUntilReady(timeoutSeconds: TimeInterval = 15) async throws {
        let cancelState = PendingOperationCancelState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let stateBox = ContinuationStateBox<Void>(continuation: continuation)

                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    timer.cancel()
                    self?.connection.stateUpdateHandler = nil
                    self?.connection.cancel()
                    stateBox.resume(with: .failure(SyncTransferError.connectionTimeout))
                }
                timer.resume()

                let cancelledEarly = cancelState.register { [weak self] in
                    timer.cancel()
                    self?.close()
                    stateBox.resume(with: .failure(CancellationError()))
                }
                if cancelledEarly {
                    return
                }

                self.connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        timer.cancel()
                        cancelState.clear()
                        self?.connection.stateUpdateHandler = nil
                        stateBox.resume(with: .success(()))
                    case .failed(let error):
                        timer.cancel()
                        cancelState.clear()
                        self?.connection.stateUpdateHandler = nil
                        stateBox.resume(with: .failure(SyncTransferError.connectionFailed(error.localizedDescription)))
                    case .cancelled:
                        timer.cancel()
                        cancelState.clear()
                        self?.connection.stateUpdateHandler = nil
                        stateBox.resume(with: .failure(SyncTransferError.connectionFailed("Connection cancelled.")))
                    case .waiting(let error):
                        if case .posix(let code) = error,
                           code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH || code == .EHOSTDOWN || code == .ENETDOWN || code == .EADDRNOTAVAIL {
                            timer.cancel()
                            cancelState.clear()
                            self?.connection.stateUpdateHandler = nil
                            self?.connection.cancel()
                            stateBox.resume(with: .failure(SyncTransferError.connectionFailed(error.localizedDescription)))
                        }
                    default:
                        break
                    }
                }

                self.connection.start(queue: self.queue)
            }
        } onCancel: {
            cancelState.cancel()
        }
    }

    /// Races multiple candidate endpoints in parallel (Happy Eyeballs style: direct LAN IP + Bonjour/AWDL)
    /// and returns the first channel that becomes ready along with the winning endpoint, cancelling
    /// all losing attempts immediately.
    static func connectFirstReady(
        endpoints: [NWEndpoint],
        timeoutSeconds: TimeInterval = 15
    ) async throws -> (channel: NWConnectionChannel, endpoint: NWEndpoint) {
        guard !endpoints.isEmpty else {
            throw SyncTransferError.connectionFailed("No sync endpoints available.")
        }
        if endpoints.count == 1, let only = endpoints.first {
            let connection = NWConnection(to: only, using: .makeResonantSyncParameters())
            let channel = NWConnectionChannel(connection: connection)
            do {
                try await channel.startAndWaitUntilReady(timeoutSeconds: timeoutSeconds)
                return (channel, only)
            } catch {
                channel.close()
                throw error
            }
        }

        return try await withThrowingTaskGroup(of: Result<(NWConnectionChannel, NWEndpoint), Error>.self) { group in
            for endpoint in endpoints {
                group.addTask {
                    let connection = NWConnection(to: endpoint, using: .makeResonantSyncParameters())
                    let channel = NWConnectionChannel(connection: connection)
                    do {
                        try await channel.startAndWaitUntilReady(timeoutSeconds: timeoutSeconds)
                        return .success((channel, endpoint))
                    } catch {
                        channel.close()
                        return .failure(error)
                    }
                }
            }

            var firstError: Error?
            var winner: (NWConnectionChannel, NWEndpoint)?

            while let outcome = try await group.next() {
                switch outcome {
                case .success(let connected):
                    if winner == nil {
                        winner = connected
                        group.cancelAll()
                    } else {
                        connected.0.close()
                    }
                case .failure(let error):
                    if firstError == nil {
                        firstError = error
                    }
                }
            }

            if let winner {
                return winner
            }
            throw firstError ?? SyncTransferError.connectionTimeout
        }
    }

    /// Best-effort extraction of the resolved remote host and port for fast direct reconnects.
    /// Skips link-local IPv6 addresses (e.g. `fe80::%awdl0`) that cannot be reused across interfaces.
    func resolvedRemoteHostPort() -> (host: String, port: UInt16)? {
        let candidate = connection.currentPath?.remoteEndpoint ?? connection.endpoint
        guard case let .hostPort(host, port) = candidate, port.rawValue > 0 else {
            return nil
        }
        switch host {
        case .ipv4(let addr):
            let raw = addr.debugDescription
            let cleaned = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
            return cleaned.isEmpty ? nil : (cleaned, port.rawValue)
        case .ipv6(let addr):
            let raw = addr.debugDescription
            if raw.lowercased().hasPrefix("fe80:") || raw.contains("%") {
                return nil
            }
            return raw.isEmpty ? nil : (raw, port.rawValue)
        case .name(let name, _):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : (trimmed, port.rawValue)
        @unknown default:
            return nil
        }
    }

    func readFrame() async throws -> Data {
        let header = try await readExact(byteCount: SyncWireFraming.headerSize)
        let length = try SyncWireFraming.decodeLengthHeader(header)
        if length == 0 {
            return Data()
        }
        return try await readExact(byteCount: length)
    }

    func writeFrame(_ payload: Data) async throws {
        var packet = try SyncWireFraming.encodeLengthHeader(payload.count)
        packet.append(payload)
        try await sendAll(packet)
    }

    func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func readExact(byteCount: Int) async throws -> Data {
        var buffer = Data()
        buffer.reserveCapacity(byteCount)
        while buffer.count < byteCount {
            try Task.checkCancellation()
            let remaining = byteCount - buffer.count
            let chunk = try await receiveChunk(minimum: 1, maximum: remaining)
            if chunk.isEmpty {
                throw SyncCryptoError.unexpectedEOF
            }
            buffer.append(chunk)
        }
        return buffer
    }

    private func receiveChunk(minimum: Int, maximum: Int) async throws -> Data {
        let cancelState = PendingOperationCancelState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let box = ContinuationStateBox<Data>(continuation: continuation)
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + self.ioTimeoutSeconds)
                timer.setEventHandler { [weak self] in
                    timer.cancel()
                    cancelState.clear()
                    self?.close()
                    box.resume(with: .failure(SyncTransferError.connectionTimeout))
                }
                timer.resume()

                if cancelState.register({ [weak self] in
                    timer.cancel()
                    self?.close()
                    box.resume(with: .failure(CancellationError()))
                }) {
                    return
                }

                self.connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { content, _, isComplete, error in
                    timer.cancel()
                    cancelState.clear()
                    if let error {
                        box.resume(with: .failure(error))
                        return
                    }
                    if let content, !content.isEmpty {
                        box.resume(with: .success(content))
                        return
                    }
                    if isComplete {
                        box.resume(with: .success(Data()))
                        return
                    }
                    box.resume(with: .failure(SyncCryptoError.unexpectedEOF))
                }
            }
        } onCancel: {
            cancelState.cancel()
        }
    }

    private func sendAll(_ data: Data) async throws {
        let cancelState = PendingOperationCancelState()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let box = ContinuationStateBox<Void>(continuation: continuation)
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + self.ioTimeoutSeconds)
                timer.setEventHandler { [weak self] in
                    timer.cancel()
                    cancelState.clear()
                    self?.close()
                    box.resume(with: .failure(SyncTransferError.connectionTimeout))
                }
                timer.resume()

                if cancelState.register({ [weak self] in
                    timer.cancel()
                    self?.close()
                    box.resume(with: .failure(CancellationError()))
                }) {
                    return
                }

                self.connection.send(content: data, completion: .contentProcessed { error in
                    timer.cancel()
                    cancelState.clear()
                    if let error {
                        box.resume(with: .failure(error))
                    } else {
                        box.resume(with: .success(()))
                    }
                })
            }
        } onCancel: {
            cancelState.cancel()
        }
    }
}

final class PendingOperationCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var isCancelled = false
    private var handler: (@Sendable () -> Void)?

    /// Registers a cancellation handler. Returns `true` and immediately invokes `handler`
    /// if cancellation already occurred before registration.
    func register(_ handler: @escaping @Sendable () -> Void) -> Bool {
        let runNow: Bool = lock.withLock {
            if isCancelled {
                return true
            }
            self.handler = handler
            return false
        }
        if runNow {
            handler()
            return true
        }
        return false
    }

    func cancel() {
        let toRun: (@Sendable () -> Void)? = lock.withLock {
            isCancelled = true
            let current = handler
            handler = nil
            return current
        }
        toRun?()
    }

    func clear() {
        lock.withLock {
            handler = nil
        }
    }
}

final class ContinuationStateBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<Value, Error>) {
        let taken: CheckedContinuation<Value, Error>? = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        taken?.resume(with: result)
    }
}
