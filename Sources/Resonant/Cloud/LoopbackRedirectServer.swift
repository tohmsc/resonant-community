import Foundation
import Network

/// The socket listener behind a `LoopbackRedirectServer`. The server owns
/// its state on the main actor; tests supply a fake to drive state changes
/// without a real socket.
@MainActor
protocol LoopbackListener: AnyObject, Sendable {
    /// The bound port, once the listener is ready.
    var port: UInt16? { get }
    /// Starts listening. The handlers may be called on any queue.
    func start(
        stateUpdateHandler: @escaping @Sendable (NWListener.State) -> Void,
        newConnectionHandler: @escaping @Sendable (NWConnection) -> Void
    )
    /// Stops listening and drops the handlers; no further state updates.
    func cancel()
}

/// A TCP listener on 127.0.0.1, any free port.
@MainActor
final class NetworkLoopbackListener: LoopbackListener {
    private let listener: NWListener
    private let queue: DispatchQueue

    init(queue: DispatchQueue) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.queue = queue
    }

    var port: UInt16? { listener.port?.rawValue }

    func start(
        stateUpdateHandler: @escaping @Sendable (NWListener.State) -> Void,
        newConnectionHandler: @escaping @Sendable (NWConnection) -> Void
    ) {
        listener.stateUpdateHandler = stateUpdateHandler
        listener.newConnectionHandler = newConnectionHandler
        listener.start(queue: queue)
    }

    func cancel() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
    }
}

@MainActor
final class LoopbackRedirectServer {

    enum ServerError: LocalizedError {
        case listenerFailed(String)
        case invalidCallbackRequest
        case missingAuthorizationCode(String?)
        case timedOut
        case cancelled

        var errorDescription: String? {
            switch self {
            case .listenerFailed(let message):
                return message
            case .invalidCallbackRequest:
                return "The browser returned an invalid auth callback."
            case .missingAuthorizationCode(let message):
                return message ?? "The auth callback did not include an authorization code."
            case .timedOut:
                return "Timed out waiting for the browser to finish signing in."
            case .cancelled:
                return "The sign-in callback listener was cancelled."
            }
        }
    }

    typealias ListenerFactory = @MainActor (DispatchQueue) throws -> any LoopbackListener

    private let callbackPath = "/auth/callback"
    private let queue = DispatchQueue(label: "com.resonance.resonant.auth-loopback")
    private let makeListener: ListenerFactory

    private var listener: (any LoopbackListener)?
    private var callbackOriginURL: URL?
    private var expectedState: String?
    private var receivedCallbackURL: URL?
    /// The pending `start` call; resumed at most once (`finishStart`).
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var waitContinuation: CheckedContinuation<URL, Error>?
    /// Identifies the pending `waitForCallback`, so a late cancellation of
    /// an older wait never ends a newer one.
    private var waitID: UUID?
    /// How the listener ended after `start` returned but before anyone
    /// waited (it failed, was cancelled, or got a bad callback). The next
    /// `waitForCallback` throws it at once instead of waiting for nothing.
    private var terminalWaitError: Error?
    private var timeoutTask: Task<Void, Never>?

    /// - Parameter makeListener: makes the listener for each `start`; tests
    ///   supply a fake.
    init(makeListener: @escaping ListenerFactory = { try NetworkLoopbackListener(queue: $0) }) {
        self.makeListener = makeListener
    }

    /// Starts listening and returns the callback URL once the listener is
    /// ready. Ends any earlier listener and its waits. Throws
    /// `CancellationError` if the task is cancelled, or `cancel()` is called,
    /// before the listener is ready.
    func start(expectedState: String) async throws -> URL {
        // End the previous listener and its waiters, then start clean: the
        // old listener's outcome must not poison this one.
        invalidateCurrentListener(resumePendingWaiter: true)
        terminalWaitError = nil
        receivedCallbackURL = nil
        self.expectedState = expectedState

        let listener = try makeListener(queue)
        self.listener = listener

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                startContinuation = continuation
                // Cancelled before (or as) it started: the cancellation
                // handler may have run before there was anything to resume.
                guard !Task.isCancelled else {
                    stopListener(listener)
                    return
                }

                listener.start(
                    stateUpdateHandler: { [weak self] state in
                        Task { @MainActor [weak self] in
                            self?.handleListenerStateUpdate(state, from: listener, expectedState: expectedState)
                        }
                    },
                    newConnectionHandler: { [weak self] connection in
                        Task { @MainActor [weak self] in
                            self?.handleConnection(connection, from: listener)
                        }
                    }
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stopListener(listener)
            }
        }
    }

    /// Applies a listener state change on the main actor. Updates from a
    /// listener that is no longer current (cancelled or replaced) are ignored.
    private func handleListenerStateUpdate(
        _ state: NWListener.State,
        from sourceListener: any LoopbackListener,
        expectedState: String
    ) {
        guard let listener, listener === sourceListener else { return }

        switch state {
        case .ready:
            guard let port = listener.port else {
                let serverError = ServerError.listenerFailed("The local auth callback listener did not bind to a port.")
                finishStart(with: .failure(serverError))
                invalidateCurrentListener(resumePendingWaiter: true, terminalError: serverError)
                return
            }

            let originURL = URL(string: "http://127.0.0.1:\(port)")!
            callbackOriginURL = originURL
            finishStart(with: .success(Self.callbackURL(
                originURL: originURL,
                path: callbackPath,
                state: expectedState
            )))
        case .failed(let error):
            let serverError = ServerError.listenerFailed(error.localizedDescription)
            if startContinuation != nil {
                finishStart(with: .failure(serverError))
                invalidateCurrentListener(resumePendingWaiter: true, terminalError: serverError)
            } else if waitContinuation != nil {
                completeWaiting(with: .failure(serverError))
            } else {
                // Ready, but nobody is waiting yet: the next wait fails now.
                terminalWaitError = serverError
                stopCurrentListenerOnly()
            }
        case .cancelled:
            if startContinuation != nil {
                finishStart(with: .failure(CancellationError()))
                stopCurrentListenerOnly()
            } else if waitContinuation != nil {
                completeWaiting(with: .failure(ServerError.cancelled))
            } else {
                if receivedCallbackURL == nil, terminalWaitError == nil {
                    terminalWaitError = ServerError.cancelled
                }
                stopCurrentListenerOnly()
            }
        default:
            break
        }
    }

    /// Resumes the pending `start`, if any, and forgets it: at most once.
    private func finishStart(with result: Result<URL, Error>) {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume(with: result)
    }

    /// Ends `listener` if it is still the current one (a cancelled `start`
    /// never stops a newer listener).
    private func stopListener(_ listener: any LoopbackListener) {
        guard self.listener === listener else { return }
        cancel()
    }

    nonisolated static func callbackURL(originURL: URL, path: String, state: String) -> URL {
        var components = URLComponents(
            url: originURL.appending(path: path),
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [URLQueryItem(name: "state", value: state)]
        return components.url!
    }

    nonisolated static func callbackStateIsValid(_ url: URL, expectedState: String?) -> Bool {
        guard let expectedState,
              !expectedState.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let state = components.queryItems?
                .first(where: { $0.name == "state" })?
                .value?
                .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }

        return state == expectedState
    }

    /// Waits for the browser's callback. Returns at once if it already
    /// came, and throws at once if the listener already ended (failed,
    /// cancelled, or a bad callback) or was never started. Throws
    /// `CancellationError` if the task is cancelled while waiting.
    func waitForCallback(timeout: TimeInterval = 180) async throws -> URL {
        if let receivedCallbackURL {
            return receivedCallbackURL
        }
        if let terminalWaitError {
            throw terminalWaitError
        }
        guard listener != nil else {
            throw ServerError.cancelled
        }
        try Task.checkCancellation()

        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // One waiter at a time: an older one ends rather than hangs.
                if let previous = waitContinuation {
                    waitContinuation = nil
                    previous.resume(throwing: ServerError.cancelled)
                }
                waitContinuation = continuation
                waitID = id
                guard !Task.isCancelled else {
                    endWait(id, throwing: CancellationError())
                    return
                }
                timeoutTask?.cancel()
                timeoutTask = Task { @MainActor [weak self] in
                    let duration = max(timeout, 1)
                    try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
                    guard !Task.isCancelled, let self, self.waitID == id else { return }
                    self.completeWaiting(with: .failure(ServerError.timedOut))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.endWait(id, throwing: CancellationError())
            }
        }
    }

    /// Ends the wait `id` with `error` if it is still the pending one. The
    /// listener keeps running.
    private func endWait(_ id: UUID, throwing error: Error) {
        guard waitID == id, let continuation = waitContinuation else { return }
        waitContinuation = nil
        waitID = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        continuation.resume(throwing: error)
    }

    func cancel() {
        invalidateCurrentListener(resumePendingWaiter: true)
    }

    private func handleConnection(_ connection: NWConnection, from sourceListener: any LoopbackListener) {
        guard let listener, listener === sourceListener else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receiveRequest(on: connection, from: sourceListener, accumulated: Data())
    }

    private nonisolated func receiveRequest(
        on connection: NWConnection,
        from sourceListener: any LoopbackListener,
        accumulated: Data
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            var buffer = accumulated
            if let data {
                buffer.append(data)
            }

            if let error {
                Self.respond(
                    on: connection,
                    statusLine: "HTTP/1.1 500 Internal Server Error",
                    body: "<html><body><h1>Resonant sign-in failed</h1><p>\(Self.htmlEscape(error.localizedDescription))</p></body></html>"
                )
                return
            }

            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete {
                Task { @MainActor [weak self] in
                    self?.processRequest(buffer, on: connection, from: sourceListener)
                }
                return
            }

            guard buffer.count < 16_384 else {
                Self.respond(
                    on: connection,
                    statusLine: "HTTP/1.1 413 Payload Too Large",
                    body: "<html><body><h1>Resonant sign-in failed</h1><p>The callback request was too large.</p></body></html>"
                )
                return
            }

            self.receiveRequest(on: connection, from: sourceListener, accumulated: buffer)
        }
    }

    private func processRequest(_ data: Data, on connection: NWConnection, from sourceListener: any LoopbackListener) {
        // A connection accepted by a listener that has since stopped (or
        // been replaced) is not this sign-in's.
        guard let listener, listener === sourceListener else {
            connection.cancel()
            return
        }
        processCallbackData(data, from: sourceListener) { statusLine, body in
            Self.respond(on: connection, statusLine: statusLine, body: body)
        }
    }

    /// Handles one callback request received by `sourceListener`: answers
    /// the browser through `respond` and delivers the outcome to the wait,
    /// in the same main-actor turn. Requests from a listener that is no
    /// longer current are ignored. Internal so tests can deliver requests
    /// without a socket.
    func processCallbackData(
        _ data: Data,
        from sourceListener: any LoopbackListener,
        respond: (_ statusLine: String, _ body: String) -> Void
    ) {
        guard let listener, listener === sourceListener else { return }
        guard let callbackOriginURL,
              let request = String(data: data, encoding: .utf8),
              let requestLine = request.components(separatedBy: "\r\n").first else {
            respond(
                "HTTP/1.1 400 Bad Request",
                "<html><body><h1>Resonant sign-in failed</h1><p>The callback request was invalid.</p></body></html>"
            )
            completeWaiting(with: .failure(ServerError.invalidCallbackRequest))
            return
        }

        let components = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard components.count >= 2,
              components[0] == "GET",
              let callbackURL = URL(string: String(components[1]), relativeTo: callbackOriginURL)?.absoluteURL,
              callbackURL.path == callbackPath else {
            respond(
                "HTTP/1.1 404 Not Found",
                "<html><body><h1>Resonant sign-in failed</h1><p>The callback path was not recognized.</p></body></html>"
            )
            return
        }

        guard Self.callbackStateIsValid(callbackURL, expectedState: expectedState) else {
            respond(
                "HTTP/1.1 400 Bad Request",
                "<html><body><h1>Resonant sign-in failed</h1><p>The callback state was invalid.</p></body></html>"
            )
            completeWaiting(with: .failure(ServerError.invalidCallbackRequest))
            return
        }

        let urlComponents = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)
        // Providers may deny with only an `error` code and no description —
        // surface whichever they sent instead of the generic missing-code text.
        let errorCode = urlComponents?.queryItems?
            .first(where: { $0.name == "error" })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let errorDescription = urlComponents?.queryItems?
            .first(where: { $0.name == "error_description" })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            ?? errorCode
        let authorizationCode = urlComponents?.queryItems?
            .first(where: { $0.name == "code" })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let authorizationCode, !authorizationCode.isEmpty {
            respond(
                "HTTP/1.1 200 OK",
                Self.successHandoffPage()
            )
            receivedCallbackURL = callbackURL
            completeWaiting(with: .success(callbackURL))
            return
        }

        respond(
            "HTTP/1.1 400 Bad Request",
            "<html><body><h1>Resonant sign-in failed</h1><p>\(Self.htmlEscape(errorDescription ?? "The browser callback did not include an authorization code."))</p></body></html>"
        )
        completeWaiting(with: .failure(ServerError.missingAuthorizationCode(errorDescription)))
    }

    private nonisolated static func htmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private nonisolated static func javaScriptStringLiteral(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    private nonisolated static func successHandoffPage() -> String {
        let handoffURL = AuthManager.authCompletionHandoffURL.absoluteString
        let escapedHandoffURL = htmlEscape(handoffURL)
        let scriptHandoffURL = javaScriptStringLiteral(handoffURL)

        return """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="referrer" content="no-referrer">
          <title>Opening Resonant</title>
          <style>
            :root {
              color-scheme: light dark;
              --bg: #f7f2e8;
              --panel: #fffaf1;
              --text: #201d18;
              --muted: #73695d;
              --border: #ded2c1;
              --button: #201d18;
              --button-text: #fffaf1;
            }

            @media (prefers-color-scheme: dark) {
              :root {
                --bg: #12110f;
                --panel: #1b1916;
                --text: #f4efe5;
                --muted: #b7ab9b;
                --border: #353029;
                --button: #f4efe5;
                --button-text: #12110f;
              }
            }

            * { box-sizing: border-box; }

            body {
              min-height: 100vh;
              margin: 0;
              display: grid;
              place-items: center;
              padding: 24px;
              background: var(--bg);
              color: var(--text);
              font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
            }

            main {
              width: min(100%, 440px);
              border: 1px solid var(--border);
              border-radius: 8px;
              background: var(--panel);
              padding: 28px;
              box-shadow: 0 20px 70px rgba(0, 0, 0, 0.12);
            }

            .mark {
              width: 40px;
              height: 40px;
              border-radius: 8px;
              display: grid;
              place-items: center;
              margin-bottom: 18px;
              background: var(--button);
              color: var(--button-text);
              font-weight: 700;
              letter-spacing: 0;
            }

            h1 {
              margin: 0 0 10px;
              font-size: 24px;
              line-height: 1.2;
              letter-spacing: 0;
            }

            p {
              margin: 0;
              color: var(--muted);
              font-size: 15px;
              line-height: 1.6;
            }

            a {
              display: inline-flex;
              align-items: center;
              justify-content: center;
              min-height: 44px;
              margin-top: 22px;
              padding: 0 16px;
              border-radius: 8px;
              background: var(--button);
              color: var(--button-text);
              text-decoration: none;
              font-size: 14px;
              font-weight: 600;
            }
          </style>
        </head>
        <body>
          <main>
            <div class="mark" aria-hidden="true">R</div>
            <h1>Opening Resonant</h1>
            <p>Your browser sign-in finished. Resonant is being brought back to the front.</p>
            <a href="\(escapedHandoffURL)">Open Resonant</a>
          </main>
          <script>
            (function () {
              var handoffURL = "\(scriptHandoffURL)";
              try {
                window.history.replaceState(null, document.title, "/auth/complete");
              } catch (_) {}
              window.setTimeout(function () {
                window.location.href = handoffURL;
              }, 50);
            }());
          </script>
        </body>
        </html>
        """
    }

    private nonisolated static func respond(on connection: NWConnection, statusLine: String, body: String) {
        let response = """
        \(statusLine)\r
        Content-Type: text/html; charset=utf-8\r
        Content-Length: \(body.utf8.count)\r
        Cache-Control: no-store\r
        Referrer-Policy: no-referrer\r
        X-Content-Type-Options: nosniff\r
        Connection: close\r
        \r
        \(body)
        """

        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Delivers the listener's outcome: to the pending wait, or, if nobody
    /// waits yet, kept for the next `waitForCallback` (the callback URL, or
    /// the error). Then stops the listener.
    private func completeWaiting(with result: Result<URL, Error>) {
        if let continuation = waitContinuation {
            waitContinuation = nil
            waitID = nil
            continuation.resume(with: result)
        } else {
            switch result {
            case .success(let url):
                receivedCallbackURL = url
            case .failure(let error):
                terminalWaitError = error
            }
        }

        // The listener stops here; a `start` still waiting for it never
        // hears from it again.
        finishStart(with: .failure(CancellationError()))
        stopCurrentListenerOnly()
    }

    /// Stops the listener and its timeout, keeping what it delivered
    /// (`receivedCallbackURL`, `terminalWaitError`) for a later wait.
    private func stopCurrentListenerOnly() {
        timeoutTask?.cancel()
        timeoutTask = nil
        listener?.cancel()
        listener = nil
        callbackOriginURL = nil
        expectedState = nil
    }

    /// Stops the current listener and clears its state. A pending `start`
    /// always ends with `CancellationError`. If `resumePendingWaiter`, a
    /// pending `waitForCallback` ends with `terminalError` (by default
    /// `ServerError.cancelled`); with no waiter yet, the next wait throws it.
    private func invalidateCurrentListener(
        resumePendingWaiter: Bool,
        terminalError: Error? = ServerError.cancelled
    ) {
        stopCurrentListenerOnly()
        receivedCallbackURL = nil

        finishStart(with: .failure(CancellationError()))

        guard resumePendingWaiter else {
            terminalWaitError = nil
            return
        }

        if let continuation = waitContinuation {
            waitContinuation = nil
            waitID = nil
            continuation.resume(throwing: terminalError ?? ServerError.cancelled)
        } else {
            terminalWaitError = terminalError
        }
    }
}
