import ConvexNativeBindings

/// A mutation queued by ``NativeClient/enqueueMutation(_:arguments:)``.
///
/// It keeps its client's native runtime alive, so the mutation can complete while anything
/// still holds it.
public final class NativePendingMutation: Sendable {
    private let outcome: PendingMutation
    private let client: NativeClient

    init(outcome: PendingMutation, client: NativeClient) {
        self.outcome = outcome
        self.client = client
    }

    /// Waits for the mutation's Convex-encoded result.
    ///
    /// Task cancellation stops the wait and throws `CancellationError`; the mutation may still
    /// commit. Only the first call receives the result; a later call throws
    /// ``NativeError/internalError(_:)``.
    public func result() async throws -> String {
        try await client.perform { cancellation in
            try await outcome.result(cancellation: cancellation)
        }
    }
}
