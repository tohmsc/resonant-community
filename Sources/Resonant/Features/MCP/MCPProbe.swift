import Foundation

/// Starts the MCP server the way a client would (the wrapper, over stdio),
/// does the handshake and lists its tools. "Registered" only says a config
/// file mentions us; this says the server behind it actually answers.
enum MCPProbe {
    enum Result: Sendable, Equatable {
        case success(toolCount: Int)
        case failure(String)
    }

    static func run(executable: String, timeout: TimeInterval = 15) async -> Result {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(executable: executable, timeout: timeout))
            }
        }
    }

    static let requests: Data = {
        let lines = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"resonant-check","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        ]
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }()

    /// Reads newline-delimited JSON-RPC output; returns the tool count from the
    /// `tools/list` reply (id 2), an error, or nil while it hasn't arrived yet.
    static func parse(_ output: Data) -> Result? {
        for line in output.split(separator: UInt8(ascii: "\n")) {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  (json["id"] as? Int) == 2 else { continue }
            if let tools = (json["result"] as? [String: Any])?["tools"] as? [Any] {
                return .success(toolCount: tools.count)
            }
            let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? "unexpected reply"
            return .failure("Server replied with an error: \(message)")
        }
        return nil
    }

    private static func runBlocking(executable: String, timeout: TimeInterval) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        let lock = NSLock()
        var buffer = Data()
        var outcome: Result?
        let done = DispatchSemaphore(value: 0)
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            lock.lock(); defer { lock.unlock() }
            guard outcome == nil else { return }
            if chunk.isEmpty {
                outcome = .failure("Server exited before answering.")
                done.signal()
                return
            }
            buffer.append(chunk)
            if let parsed = parse(buffer) { outcome = parsed; done.signal() }
        }

        do {
            try process.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            return .failure("Couldn't start \(executable): \(error.localizedDescription)")
        }
        stdin.fileHandleForWriting.write(requests)

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        stdout.fileHandleForReading.readabilityHandler = nil
        try? stdin.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }

        lock.lock(); defer { lock.unlock() }
        if timedOut, outcome == nil { return .failure("Server didn't answer within \(Int(timeout)) seconds.") }
        return outcome ?? .failure("Server didn't answer.")
    }
}
