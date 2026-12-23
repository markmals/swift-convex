import ConvexNative
public import Foundation
public import Observation

/// A connection to one Convex deployment, driven by the official Rust Convex client.
///
/// Every operation accepts a generated request value, so the backend function, its
/// arguments, and its result type are fixed at compile time. The client is safe to share
/// across tasks and actors; all operations share one native connection.
///
/// Reading ``connectionState`` or ``authenticationProviderState`` participates in
/// Observation tracking. Those properties change on runtime threads, not the main actor.
public final class ConvexClient: Observable, Sendable {
    private let transport: any ConvexTransport
    private let status: ClientStatus
    private let authentication: AuthenticationInstaller

    /// Creates a client for `deploymentURL`, such as `https://happy-otter-123.convex.cloud`.
    ///
    /// Nothing connects until the first operation; an invalid URL fails that operation.
    public convenience init(deploymentURL: URL) {
        self.init { onConnectionChange in
            NativeTransport(
                client: NativeClient(
                    deploymentURL: deploymentURL.absoluteString,
                    onConnectionChange: { onConnectionChange(ConvexConnectionState($0)) }
                )
            )
        }
    }

    init(
        makeTransport: (_ onConnectionChange: @escaping @Sendable (ConvexConnectionState) -> Void)
            -> any ConvexTransport
    ) {
        let status = ClientStatus()
        self.status = status
        transport = makeTransport { status.setConnectionState($0) }
        authentication = AuthenticationInstaller(status: status)
    }

    // MARK: - One-shot operations

    /// Runs a query once and returns its current result.
    ///
    /// A `nil` result of a nullable query is a successful value. Use ``observe(_:)`` or
    /// ``snapshots(for:)`` to follow later changes.
    public func fetch<Request: QueryRequest>(_ request: Request) async throws -> Request.Output {
        try await perform(request, as: .query)
    }

    /// Runs a mutation and returns its result.
    ///
    /// ## Mutation order
    ///
    /// The client sends its mutations to the deployment in the order it queues them, and the
    /// deployment runs them one at a time in that order. This method queues its mutation on the
    /// caller's actor before it first suspends; ``enqueue(mutation:)`` queues before it returns.
    /// So mutations are sent in the order the app calls them whenever those calls have an order:
    ///
    /// - calls made one after another in one task or function;
    /// - calls that start on the same actor, including calls in tasks created there in order
    ///   with explicit isolation, such as `Task { @MainActor in … }`;
    /// - ``enqueue(mutation:)`` calls, from any context.
    ///
    /// Calls that race on different actors or threads are queued in the order they reach the
    /// client. A plain `Task { … }`, a detached task, or a task-group child starts at no fixed
    /// time, so a call inside one has no order relative to other tasks; call
    /// ``enqueue(mutation:)`` before creating such a task to fix its place.
    ///
    /// Queuing never waits for the connection or for earlier mutations: later mutations are sent
    /// while earlier ones are still in flight. Queries, actions, and authentication changes are
    /// not part of this order.
    ///
    /// ## Delivery
    ///
    /// A mutation commits at most once. If the connection drops before its result arrives, the
    /// client resends it after reconnecting, and the deployment answers a retry of a mutation it
    /// already committed with the original result instead of running it again. The deployment
    /// keeps what it needs to recognize a retry for a limited time, two weeks by default, so only
    /// a retry after a longer disconnection could run again.
    ///
    /// A mutation runs under the identity the connection has when the client sends it, because
    /// authentication changes are not ordered with queued mutations. One that was sent before the
    /// authentication provider changed fails, rather than being resent under the new identity,
    /// if the connection drops before it completes.
    ///
    /// Calling this method queues the mutation even when the calling task is already canceled.
    /// Canceling stops the wait, not the mutation: the deployment may still commit it. If the
    /// arguments cannot be encoded, nothing is queued and this throws
    /// ``ConvexClientError/encoding(functionPath:underlying:)``.
    @discardableResult
    nonisolated(nonsending) public func execute<Request: MutationRequest>(
        mutation request: Request
    ) async throws -> Request.Output {
        try await queue(request).output()
    }

    /// Queues a mutation and returns a task that completes with its result.
    ///
    /// The mutation is queued before this method returns, behind every mutation this client
    /// queued before it, so its place follows the call order described in
    /// ``execute(mutation:)``, which also describes how it is delivered. Queuing doesn't wait
    /// for the connection or for earlier mutations.
    ///
    /// The task completes with the decoded output, or throws what ``execute(mutation:)`` would
    /// throw. If the arguments cannot be encoded, nothing is queued and the task throws
    /// ``ConvexClientError/encoding(functionPath:underlying:)``. Canceling or discarding the
    /// task stops the wait, not the mutation: the deployment may still commit it.
    @discardableResult
    public func enqueue<Request: MutationRequest>(mutation request: Request) -> Task<
        Request.Output, any Error
    > {
        let mutation: QueuedMutation<Request.Output>
        do {
            mutation = try queue(request)
        } catch {
            return Task { throw error }
        }
        return Task { try await mutation.output() }
    }

    private func queue<Request: MutationRequest>(_ request: Request) throws -> QueuedMutation<
        Request.Output
    > {
        let arguments = try ClientCoding.arguments(of: request)
        let pending = try transport.enqueueMutation(
            path: Request.functionPath,
            arguments: arguments
        )
        return QueuedMutation(pending: pending, functionPath: Request.functionPath)
    }

    /// Runs an action and returns its result.
    ///
    /// Actions are never retried automatically: an action that was already sent when the
    /// connection drops fails instead of being resent. Canceling the calling task stops the
    /// wait, not the action: its side effects may still happen.
    @discardableResult
    public func execute<Request: ActionRequest>(action request: Request) async throws
        -> Request.Output
    {
        try await perform(request, as: .action)
    }

    private func perform<Request: ConvexRequest>(
        _ request: Request,
        as kind: OperationKind
    ) async throws -> Request.Output {
        let arguments = try ClientCoding.arguments(of: request)
        let payload = try await transport.call(
            kind,
            path: Request.functionPath,
            arguments: arguments
        )
        return try ClientCoding.decode(
            Request.Output.self,
            from: payload,
            functionPath: Request.functionPath
        )
    }

    // MARK: - Live queries

    /// Returns query snapshots, starting when the sequence is first iterated.
    ///
    /// Each call creates an independent subscription for a single consumer.
    public func snapshots<Request: QueryRequest>(for request: Request) -> QueryEvents<
        Request.Output
    > {
        let transport = transport
        return QueryEvents(functionPath: Request.functionPath) { onUpdate, onError in
            try await transport.subscribe(
                path: Request.functionPath,
                arguments: ClientCoding.arguments(of: request),
                onUpdate: onUpdate,
                onError: onError
            )
        }
    }

    /// Returns an observable model that follows the query's result on the main actor.
    ///
    /// The model subscribes immediately and keeps its subscription until it is canceled or
    /// deinitialized. Keep it in stable state, such as a view's `@State`, rather than
    /// recreating it in `body`; create a new model when the request changes.
    @MainActor
    public func observe<Request: QueryRequest>(_ request: Request) -> Query<Request.Output> {
        Query(events: snapshots(for: request))
    }

    // MARK: - Status and authentication

    /// The runtime's current connection state.
    public var connectionState: ConvexConnectionState {
        status.connectionState
    }

    /// What the installed authentication provider last reported.
    ///
    /// This reflects token lookups only; a supplied token can still be rejected by the server.
    public var authenticationProviderState: ConvexAuthenticationProviderState {
        status.authenticationProviderState
    }

    /// Installs the provider that supplies identity tokens, or signs out when `provider` is `nil`.
    ///
    /// Replacements apply in call order and complete even if the calling task is canceled.
    /// After a replacement starts, token lookups still running on the previous provider are
    /// discarded instead of restoring its session. Returning means the runtime accepted the
    /// change, not that the deployment accepted a token.
    public func setAuthenticationProvider(_ provider: (any ConvexAuthenticationProvider)?)
        async throws
    {
        try await authentication.install(provider, using: transport)
    }
}

/// A mutation in the transport's queue, decoded as its request's output once it completes.
struct QueuedMutation<Output: ConvexValueCodable>: Sendable {
    let pending: any ConvexPendingMutation
    let functionPath: String

    func output() async throws -> Output {
        let payload = try await pending.result()
        return try ClientCoding.decode(Output.self, from: payload, functionPath: functionPath)
    }
}

/// Converts requests and results at the native boundary, attributing failures to the endpoint.
enum ClientCoding {
    static func arguments<Request: ConvexRequest>(of request: Request) throws -> [String: String] {
        do {
            return try request.encodeArguments()
        } catch {
            throw ConvexClientError.encoding(functionPath: Request.functionPath, underlying: error)
        }
    }

    static func decode<Output: ConvexValueCodable>(
        _ type: Output.Type,
        from payload: String,
        functionPath: String
    ) throws -> Output {
        do {
            return try ConvexCodec.decode(type, from: payload)
        } catch {
            throw ConvexClientError.decoding(functionPath: functionPath, underlying: error)
        }
    }
}
