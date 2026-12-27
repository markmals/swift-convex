import Foundation
import Network
import os

/// A loopback TCP proxy to a live deployment that can cut the connection carrying the
/// deployment's next mutation response, so the client never receives it.
///
/// The client speaks unencrypted WebSocket to the loopback fixture, and frames from the server
/// are unmasked, so a mutation response is visible in the byte stream as its JSON message type.
final class DroppingProxy: Sendable {
    struct Failure: Error {
        let description: String
    }

    /// The deployment URL to give a client so it connects through the proxy.
    let url: URL
    private let listener: NWListener
    private let relay: Relay

    init(upstream deployment: URL) async throws {
        guard let host = deployment.host, let port = deployment.port.flatMap(UInt16.init(exactly:))
        else {
            throw Failure(description: "\(deployment) has no host and port")
        }
        let relay = Relay(upstream: .hostPort(host: .init(host), port: .init(integerLiteral: port)))
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { relay.accept($0) }
        let listeningPort = try await relay.start(listener)
        self.relay = relay
        self.listener = listener
        url = URL(string: "http://127.0.0.1:\(listeningPort.rawValue)")!
    }

    deinit {
        listener.cancel()
        relay.stop()
    }

    /// Cuts the connection that carries the deployment's next mutation response, instead of
    /// forwarding it.
    func dropNextMutationResponse() {
        relay.armDrop()
    }

    /// Connections cut so far.
    var droppedConnections: Int {
        relay.droppedConnections
    }
}

private final class Relay: Sendable {
    private struct State: Sendable {
        var dropArmed = false
        var droppedConnections = 0
        var connections: [NWConnection] = []
    }

    private static let marker = Array(#""MutationResponse""#.utf8)

    private let upstream: NWEndpoint
    private let queue = DispatchQueue(label: "DroppingProxy")
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(upstream: NWEndpoint) {
        self.upstream = upstream
    }

    var droppedConnections: Int {
        state.withLock { $0.droppedConnections }
    }

    func armDrop() {
        state.withLock { $0.dropArmed = true }
    }

    func start(_ listener: NWListener) async throws -> NWEndpoint.Port {
        let queue = queue
        return try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                let outcome: Result<NWEndpoint.Port, any Error>
                switch state {
                case .ready:
                    guard let port = listener.port else { return }
                    outcome = .success(port)
                case .failed(let error):
                    outcome = .failure(error)
                default:
                    return
                }
                let isFirst = resumed.withLock { resumed in
                    defer { resumed = true }
                    return !resumed
                }
                if isFirst { continuation.resume(with: outcome) }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        for connection in state.withLock({ $0.connections }) {
            connection.cancel()
        }
    }

    func accept(_ client: NWConnection) {
        let deployment = NWConnection(to: upstream, using: .tcp)
        state.withLock { $0.connections += [client, deployment] }
        client.start(queue: queue)
        deployment.start(queue: queue)
        forward(from: client, to: deployment, inspecting: false, tail: [])
        forward(from: deployment, to: client, inspecting: true, tail: [])
    }

    /// Copies bytes until either side closes. `tail` holds the end of the previous chunk, so a
    /// marker split across two reads is still found.
    private func forward(
        from source: NWConnection,
        to destination: NWConnection,
        inspecting: Bool,
        tail: [UInt8]
    ) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) {
            [self] data, _, isComplete, error in
            var tail = tail
            if let data, !data.isEmpty {
                let window = tail + data
                if inspecting, takeArmedDrop(in: window) {
                    source.cancel()
                    destination.cancel()
                    return
                }
                destination.send(content: data, completion: .contentProcessed { _ in })
                tail = Array(window.suffix(Self.marker.count - 1))
            }
            if isComplete || error != nil {
                source.cancel()
                destination.cancel()
                return
            }
            forward(from: source, to: destination, inspecting: inspecting, tail: tail)
        }
    }

    private func takeArmedDrop(in window: [UInt8]) -> Bool {
        state.withLock { state in
            guard state.dropArmed, window.firstRange(of: Self.marker) != nil else { return false }
            state.dropArmed = false
            state.droppedConnections += 1
            return true
        }
    }
}
