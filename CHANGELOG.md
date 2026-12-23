# Changelog

## 0.2.0 (2026-12-23)

### Breaking Changes

#### Send mutations in call order and commit each at most once

- New `enqueue(mutation:)` queues a mutation and returns a task for its result
- Mutations reach the deployment in call order, several in flight at once
- `execute(mutation:)` queues on the caller's actor before suspending
- Resent mutations after a dropped connection commit once (convex 0.11.1)
- `execute(mutation:)` in a canceled task still sends its mutation
- Actions in flight during a dropped connection fail instead of running twice
- Requests sent before an authentication change fail after a reconnect instead of running as the new user
- `execute(mutation:)` returns once live queries reflect the write

## 0.1.0 (2026-11-18)

### Breaking Changes

#### Add generated Swift contracts and live Observable queries for Convex

Generate typed Swift requests, document IDs, and results from a separately exported backend contract. The Convex module provides live Observation models with `observe(_:)`, async query snapshots with `snapshots(for:)`, one-shot queries with `fetch(_:)`, and typed operations with `execute(mutation:)` and `execute(action:)`. Authentication and all operations use the shared Rust runtime. SwiftPM plugins generate source locally without TypeScript or Rust build tooling in application builds. Initial runtime support is arm64 iOS 17 and macOS 14; unsupported contract shapes fail generation instead of silently widening types.

### Distribution

Install the public package with Swift Package Manager using version `0.1.0` or later. The Swift library and generator use the MIT license; the native bridge and bundled dependencies retain their existing licenses and notices.
