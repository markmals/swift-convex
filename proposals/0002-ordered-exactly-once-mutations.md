---
id: proposal.0002
title: Ordered, Exactly-Once Mutations
authors: [Claude (agent, for Mark Malstrom)]
status: awaiting-implementation
pull-request: https://github.com/markmals/swift-convex/pull/6
issues: []
supersedes: []
---

# Ordered, Exactly-Once Mutations

## Summary

A client's mutations reach the deployment in the order the app calls them, stay in flight together, and commit at most once even when a dropped connection makes the client resend them. Apps get Convex's ordered mutation queue without building their own.

## Motivation

Apps that show a change at once and send it in the background depend on two properties of the transport: a change is applied once, and changes are applied in the order they were made. swift-convex 0.1.0 provides neither.

- **Duplicate commits after a reconnect.** swift-convex pins the official Rust client `convex` 0.10.4 (`RustRuntime/Cargo.lock`), which starts a new WebSocket session for every connection. When a mutation's response is lost to a dropped connection, the client resends the mutation under the new session, the deployment cannot recognize it as a retry, and it commits again: a second trip or event for one tap of **Save**.
- **Unordered sending.** `RuntimeClient::mutation` (`RustRuntime/src/client.rs`) spawns a Tokio task for each call before the request reaches the Convex worker, and `ConvexClient.execute(mutation:)` is a nonisolated async method, which in Swift 6 starts on the global concurrent executor rather than on the caller's actor. Two mutations started close together can therefore be sent in either order: an edit can arrive before the create it edits, and "mark completed" followed quickly by "mark cancelled" can commit as cancelled-then-completed, leaving the wrong state under last-write-wins.
- **Actions resent after a reconnect.** convex 0.10.4 resends every unanswered request after reconnecting, actions included, although `execute(action:)` documents that "Actions are never retried automatically."

The first consumer to hit this is Field Guide, whose proposal for instant trip and event changes (`proposals/0004-instant-changes.md` in that repository) depends on swift-convex `from: "0.1.0"`. Its current plan works around both problems itself: it keeps at most one change in flight per session, paying a full round trip per change on cellular connections, and considers adding creation keys to its schema to filter duplicate creates. Every other app would have to repeat that work.

## Domain grounding

### Established context

- Convex documents the ordering guarantee its own clients give: "When mutations are called from the React or Rust clients, they are executed one at a time in a single, ordered queue" ([Convex: Mutations](https://docs.convex.dev/functions/mutation-functions)).
- Convex clients get that order by fixing each mutation's place at the call and pipelining the rest. The JavaScript client hands the request to its connection when `mutation()` is called and returns a promise. convex-rs `ConvexClient::mutation` sends `ClientRequest::Mutation` on an unbounded channel during the future's first poll, before awaiting the result; one worker task assigns increasing request IDs and writes messages in channel order ([convex 0.11.1 `src/client/mod.rs`, `src/client/worker.rs`](https://docs.rs/crate/convex/0.11.1/source/src/client/worker.rs)). Later mutations never wait for earlier results.
- The backend makes retries idempotent by recording each successful mutation in its `_session_requests` table, keyed by session ID and request ID, and answering a retry with the recorded outcome instead of running it again ([convex-backend `crates/model/src/session_requests`](https://github.com/get-convex/convex-backend/blob/main/crates/model/src/session_requests/mod.rs)). Records are kept for up to 14 days by default (`MAX_SESSION_CLEANUP_DURATION` in [`crates/common/src/knobs.rs`](https://github.com/get-convex/convex-backend/blob/main/crates/common/src/knobs.rs)).
- That only works if the client keeps its session ID across reconnects. convex-rs started doing so in [commit 57f87c8](https://github.com/get-convex/convex-rs/commit/57f87c8) ("Share websocket session IDs across reconnects ... makes mutations properly idempotent across reconnect retries"), released in convex 0.11.1 on 2026-11-30, the latest release on crates.io.
- The [convex 0.11.0/0.11.1 changelog](https://docs.rs/crate/convex/0.11.1/source/CHANGELOG.md) also records: actions that were already sent when the connection drops fail with "Connection lost while action was in flight" instead of being resent; mutations and actions made before an authentication change fail on reconnect instead of being resent as the new user; `mutation(...).await` completes only once subscribed queries reflect the write; a WebSocket deadlock and stale messages after a reconnect are fixed; and new typed path errors replace some uses of `anyhow::Error` (a breaking Rust API change).
- Swift concurrency defines when a call runs relative to others:
  - In Swift 6 language mode, a nonisolated async function runs on the global concurrent executor ([SE-0338](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0338-clarify-execution-non-actor-async.md)); called from an actor, it leaves the actor before its body runs, so concurrent calls reach the body in no defined order.
  - A `nonisolated(nonsending)` async function runs on the caller's actor until it suspends ([SE-0461](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0461-async-function-isolation.md)).
  - A task created with an explicitly isolated closure, such as `Task { @MainActor in … }`, is enqueued directly on that actor, and such tasks "are guaranteed to start executing on the main actor in the order in which they were created" ([SE-0431](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0431-isolated-any-functions.md)). A plain `Task { … }` that only implicitly inherits isolation is excluded from that guarantee, and detached tasks and task-group children have no start order.
  - `Task.immediate` ([SE-0472](https://github.com/swiftlang/swift-evolution/blob/main/proposals/0472-task-start-synchronously-on-caller-context.md)) starts a task synchronously but requires iOS 26 and macOS 26, above this package's floors.

### Relevant constraints and principles

- [AGENTS.md](../AGENTS.md): reuse the official Rust client and do not reimplement its sync protocol; native artifacts are built by maintainers with provenance and checksums; generated UniFFI output is never hand-edited; Swift 6 strict concurrency without unchecked `Sendable`; arm64 iOS 17 and macOS 14.
- [VISION.md](../VISION.md): "Reuse proven transport. Preserve Convex's authentication and subscription semantics instead of starting a competing networking stack."

### Quality bar

- The ordering rule is one an app developer can apply by reading the call site, and it matches Convex's other clients: a mutation's place in the queue is fixed by a synchronous step at the call, never by task scheduling.
- Mutations stay pipelined: ordering never costs a round trip per mutation.
- A dropped connection never commits one call twice.
- Both properties are proven against the real backend, and deterministically by `mise run check` without one.

### Remaining uncertainty

- Reading convex 0.11.1's worker suggests that if the connection fails while the worker is handing a new mutation to the WebSocket, the worker drops the mutation's result channel (`communicate(...).await?` runs before `tx.send`), so the caller gets a transport error even though the mutation stays queued, is resent, and commits. This is upstream behavior that this change neither causes nor can repair without the lost result; it is tracked in Beads rather than here.

## Existing baseline

- `RuntimeClient::mutation` validates the request, then `run` spawns a Tokio task that waits for the lazily created shared `ConvexClient` and calls `ConvexClient::mutation`. Order is lost twice: tasks start in any order on the multi-threaded runtime, and the first calls all wait for the shared client to be created and resume in any order. Preserve: validation before any network use (`InvalidRequest`), the lazy runtime and client, and cancellation that ends the wait without promising the mutation did not run.
- `NativeClient.mutation`, `NativeTransport.call(.mutation, …)` and `ConvexClient.execute(mutation:)` are async throughout, and the outermost one hops to the global executor before doing anything.
- `AuthenticationInstaller` already fixes call order synchronously, under a lock, before anything suspends. That is the right principle, but it also serializes completion, which mutations must not do.
- Field Guide's draft proposal 0004 shows the cost of leaving this to apps: a per-session queue with one change in flight.

## Proposed solution

Update to convex 0.11.1, and give each client one mutation queue whose order is fixed synchronously by the call that queues a mutation. `execute(mutation:)` queues on the caller's actor before it first suspends. A new synchronous `enqueue(mutation:)` queues before it returns and hands back a `Task` for the result, so a fire-and-forget change needs no task of its own to keep its place. The native bridge accepts mutations synchronously and hands them to the Convex worker in queue order without waiting for any result.

```swift
@MainActor
func markCompleted(_ event: Event) {
    pending.show(.completed, for: event)
    let saved = client.enqueue(mutation: API.Events.SetStatus(eventID: event.id, status: .completed))
    Task {
        do {
            _ = try await saved.value
            pending.confirm(event)
        } catch {
            pending.undo(event, because: error)
        }
    }
}
```

```text
enqueue(create), then enqueue(rename)                 → create commits before rename; both are in flight together
Task { @MainActor in execute(a) }, then the same for b → a commits before b
the connection drops after the deployment commits a    → the client resends a after reconnecting; it commits once; the call returns its original result
an action is in flight when the connection drops        → the action fails and is never resent
```

## Detailed design

### Public client contract: [`Sources/Convex/Client/ConvexClient.swift`](../Sources/Convex/Client/ConvexClient.swift)

**Mutation order.** The doc comment of `execute(mutation:)` states this rule, and `enqueue(mutation:)` refers to it:

- The client sends its mutations to the deployment in the order it queues them, and the deployment runs them one at a time in that order.
- `enqueue(mutation:)` queues before it returns. `execute(mutation:)` queues on the caller's actor before it first suspends.
- So mutations are sent in the order the app calls them whenever those calls have an order: calls made one after another in one task or function; calls that start on the same actor, including `execute(mutation:)` calls in tasks created there in order with explicit isolation, such as `Task { @MainActor in … }`; and `enqueue(mutation:)` calls from any context.
- Calls that race on different actors or threads are queued in the order they reach the client. A plain `Task { … }`, a detached task, or a task-group child starts at no fixed time, so a call inside one has no order relative to other tasks; calling `enqueue(mutation:)` before creating such a task fixes it.
- Queuing never waits for the connection or for earlier mutations: later mutations are sent while earlier ones are still in flight.
- Queries, actions, and authentication changes are not part of this order.

**`execute(mutation:)`** keeps its signature and `@discardableResult`, and is declared `nonisolated(nonsending)`. Beyond the order rule, its doc comment states:

- A mutation commits at most once. If the connection drops before its result arrives, the client resends it after reconnecting, and the deployment answers a retry of a mutation it already committed with the original result instead of running it again. The deployment keeps what it needs to recognize a retry for a limited time (two weeks by default), so only a retry after a longer disconnection could run again.
- Authentication changes are not ordered with queued mutations, so a mutation runs under the identity the connection has when the client sends it. A mutation sent before the authentication provider changes fails, rather than being resent under the new identity, if the connection drops before it completes.
- Calling it queues the mutation even when the calling task is already canceled. Canceling stops the wait, not the mutation: the deployment may still commit it.
- If the arguments cannot be encoded, nothing is queued and it throws `ConvexClientError.encoding`; a path or argument the native runtime rejects queues nothing and throws `ConvexClientError.runtime`.

**`enqueue(mutation:)`** is new:

```swift
@discardableResult
public func enqueue<Request: MutationRequest>(mutation request: Request) -> Task<Request.Output, any Error>
```

It is synchronous and callable from any context. The mutation is queued before it returns, with the same delivery and retry behavior as `execute(mutation:)`. The returned task completes with the decoded output or the failure `execute(mutation:)` would throw; an encoding or validation failure queues nothing, and the task throws it. Canceling the task stops the wait, not the mutation. Discarding the task does not cancel the mutation.

**Lifetime.** A mutation that is being awaited, through `execute(mutation:)` or an `enqueue(mutation:)` task, keeps the client's native runtime alive until its result arrives or its wait is canceled.

**`execute(action:)`** keeps "Actions are never retried automatically" and adds that an action already sent when the connection drops fails instead of being resent.

The type-level doc comment of `ConvexClient` is unchanged; the operation list in the [README](../README.md#use-generated-requests) gains `enqueue(mutation:)`.

### Transport seam: [`Sources/Convex/Client/ConvexTransport.swift`](../Sources/Convex/Client/ConvexTransport.swift) and [`NativeTransport.swift`](../Sources/Convex/Client/NativeTransport.swift)

- `ConvexTransport` gains a synchronous `enqueueMutation(path:arguments:) throws -> any ConvexPendingMutation`. `ConvexPendingMutation` is a new `Sendable` protocol with `result() async throws -> String`, returning the Convex-encoded result. `call(_:path:arguments:)` remains for queries and actions, and `OperationKind` loses `.mutation`.
- `NativeTransport` implements it over `NativeClient.enqueueMutation`, translating `NativeError` to `ConvexClientError` for both queuing and the result, as it does for other operations.

### Native Swift boundary: [`Sources/ConvexNative/NativeClient.swift`](../Sources/ConvexNative/NativeClient.swift)

- `mutation(_:arguments:) async throws -> String` is replaced by `enqueueMutation(_:arguments:) throws -> NativePendingMutation`. It queues the mutation behind every mutation the client queued before it and never suspends. Malformed paths or arguments throw `NativeError.internalError` and queue nothing.
- `NativePendingMutation` is a new `Sendable` class with `result() async throws -> String`. Task cancellation stops the wait and throws `CancellationError`; the mutation may still commit. Only the first call receives the result. It keeps its `NativeClient` alive while it exists.

### Rust bridge: [`RustRuntime/src/client.rs`](../RustRuntime/src/client.rs)

- `RuntimeClient::mutation` becomes a synchronous export returning `Arc<PendingMutation>`. It validates the request, then appends it to the client's mutation queue, an unbounded channel whose send is the linearization point for concurrent callers. The first call starts the runtime and the queue's submitter task.
- The submitter takes queued mutations one at a time in queue order, waits for the shared `ConvexClient`, starts `ConvexClient::mutation`, and polls it once (convex hands the request to its worker on that first poll), then lets the rest run on its own task. It never waits for a result before taking the next mutation. A failure to create the shared client fails that mutation and the submitter continues.
- `PendingMutation::result(cancellation)` waits for the result. Cancellation stops the wait. Only the first call receives the result; a later call fails with `Internal`.
- Queries, actions, subscriptions, and authentication keep their current paths.

### Dependencies and artifacts

- [`RustRuntime/Cargo.toml`](../RustRuntime/Cargo.toml) and `Cargo.lock`: `convex` and `convex_sync_types` move to `=0.11.1`, keeping rustls with ring and webpki roots; the bridge adapts to 0.11's API changes. The crate version becomes 0.2.0, which the `Convex-Client` header reports.
- [`RustRuntime/NOTICE`](../RustRuntime/NOTICE) names convex 0.11.1 and the ordered mutation queue among swift-convex's changes.
- The UniFFI bindings in `Sources/ConvexNativeBindings` are regenerated by `mise run native:build` with the pinned UniFFI 0.32.2. A new native artifact is built from committed sources, packaged with `mise run native:package`, published as the GitHub prerelease `native-runtime-0.2.0`, and pinned by URL and checksum in [`Package.swift`](../Package.swift), following [the native artifact process](../guides/verification.md#native-artifacts).

### Guides

- [`guides/using-convex.md`](../guides/using-convex.md), "Read once or perform an operation": explains mutation order with the `enqueue(mutation:)` and explicit-isolation patterns, at-most-once commits across reconnects, and that an action in flight during a drop fails; the precise rule stays in the API documentation, which the guide links.
- [`guides/verification.md`](../guides/verification.md): the live fixture also proves mutation order and a single commit across a dropped connection; the consumer's compiler checks include `enqueue(mutation:)` with a non-mutation request.

### Tests

- Rust, in `mise run native:test` (`RustRuntime/tests/`): a loopback endpoint that speaks just enough of the sync protocol proves that mutations arrive in queue order and are all in flight before any is answered; that a mutation left unanswered by a dropped connection is resent after reconnecting with the same session ID and request ID; and that an action sent before a drop fails and is not resent.
- Swift unit (`Tests/ConvexTests`): `enqueue(mutation:)` queues before returning, in call order; `execute(mutation:)` calls in tasks created in order with `@MainActor` isolation queue in creation order; later mutations queue while earlier ones are unanswered; a canceled caller still queues its mutation; an unencodable mutation queues nothing.
- Native Swift (`Tests/ConvexNativeTests`): malformed mutations are rejected synchronously without contacting the deployment; cancellation ends a pending mutation's wait.
- Live (`Tests/ConvexIntegrationTests`, against the [fixture backend](../guides/verification.md#live-fixture)): mutations started back to back, through `execute(mutation:)` in ordered tasks and through `enqueue(mutation:)`, commit in call order; through a loopback TCP proxy that drops the connection as the deployment's mutation response passes, a mutation commits exactly one message and the call returns that message's ID.
- Consumer: `Consumer/CompileFailures.json` adds `enqueue(mutation:)` with an action request.

## Compatibility

Source compatible: existing callers of `execute(mutation:)` compile unchanged. `nonisolated(nonsending)` compiles for the iOS 17 and macOS 14 floors and needs no newer Swift runtime.

Behavior changes, released as breaking (0.2.0, a minor bump under 0.x semantic versioning, which Knope produces from a `major` change file):

- Mutations are sent in queue order; before, concurrent calls were sent in any order.
- `execute(mutation:)` in an already-canceled task now sends its mutation; before, it threw `CancellationError` without sending.
- `execute(mutation:)` encodes arguments on the caller's actor before suspending.
- A mutation left unanswered by a dropped connection commits at most once; before, it could commit twice.
- An action already sent when the connection drops fails with "Connection lost while action was in flight"; before, it was resent and could run twice.
- A mutation or action sent before an authentication provider change fails if the connection drops before it completes; before, it was resent under the new identity.
- `execute(mutation:)` returns only once the native client's query results reflect the write.

Applications download the new native artifact automatically; no stored data or configuration changes.

## Implications on adoption

Apps raise their dependency floor to `from: "0.2.0"`. SwiftPM's `from: "0.1.0"` already admits 0.2.0 when dependencies are updated, but only the new floor guarantees these properties. No migration is needed. Pinning 0.1.0 reverts it.

## Scope

- The convex 0.11.1 update and its native artifact, bindings, NOTICE, and Package.swift pin.
- The ordered mutation queue in the Rust bridge, the native Swift boundary, the transport seam, and `ConvexClient`, including `enqueue(mutation:)`.
- The contract documentation, guide, README, and consumer compiler check above.
- Rust, Swift unit, native Swift, and live tests above, and a 0.2.0 release.

### Out of scope

- Optimistic updates of local query results. convex-rs has them only unreleased, and apps can layer their own over ordered mutations.
- Ordering mutations relative to actions, queries, or authentication changes. Convex's clients do not order these either.
- Keeping queued mutations across launches; a released client's unsent mutations are lost, as today.
- The transport error convex-rs can report for a mutation that still commits (see Remaining uncertainty), `ConvexApplicationError.message` always being `nil`, and the native build failing in checkouts whose path contains spaces. Each is filed in Beads.
- Changes to Field Guide.

## Preview

- Artifact: prerelease package. The pull-request branch pins the published `native-runtime-0.2.0` prerelease asset, so any SwiftPM package can depend on `.package(url: "https://github.com/markmals/swift-convex.git", branch: "ordered-mutations")` and exercise the change, for example Field Guide locally without committing the change. The live suite against the fixture backend exercises both guarantees end to end.
- Reason: the native artifact must be published for the release anyway, so the branch is a realistic, installable package at no extra cost and without a throwaway tag. The repository and its assets are public.

## Policies and decisions checked

- `policies/` and `decisions/` hold no records, so none apply.
- [VISION.md](../VISION.md) "Reuse proven transport" is honored: ordering and retry identity come from the official convex client; the bridge only preserves the order in which calls reach it.
- [AGENTS.md](../AGENTS.md) boundaries are honored: no sync-protocol reimplementation (the Rust test endpoint is a test double), regenerated rather than hand-edited bindings, a provenance-checked native artifact, and no unchecked `Sendable`.

## Future directions

- Optimistic updates, if convex-rs releases `mutation_with_optimistic_update`.
- Recommending `Task.immediate` for ordered fire-and-forget calls once the platform floors reach iOS 26 and macOS 26.

## Alternatives considered

- **Serialize mutations, one round trip at a time** (await each result before sending the next). Rejected: every change pays a round trip, which is what Field Guide is trying to escape, and Convex's own clients pipeline.
- **Only make `execute(mutation:)` `nonisolated(nonsending)`, without `enqueue(mutation:)`.** Rejected: ordered fire-and-forget calls would depend on remembering explicit task isolation, and code without a shared actor would have no way to order concurrent calls.
- **Only add `enqueue(mutation:)`, leaving `execute(mutation:)` as is.** Rejected: `Task { @MainActor in try await client.execute(mutation: …) }`, the most natural pattern, would keep reordering.
- **An async lock in Swift or a Tokio mutex in the bridge.** Rejected: the order in which tasks reach a lock is again scheduling order. The place must be fixed synchronously at the call.
- **A custom handle type instead of `Task`.** Rejected: `Task` already caches its result for several awaiters, carries cancellation, and is familiar.
- **Patch convex 0.10.4 to share session IDs.** Rejected: 0.11.1 is released with the fix and also stops resending actions; carrying a fork contradicts reusing the official client.
- **Client-generated creation keys in each app's schema** (Field Guide's other option). Rejected for this library: the 0.11.1 update fixes duplicates for every mutation of every app.

## Open questions

None.
