---
default: major
---

# Send mutations in call order and commit each at most once

- New `enqueue(mutation:)` queues a mutation and returns a task for its result
- Mutations reach the deployment in call order, several in flight at once
- `execute(mutation:)` queues on the caller's actor before suspending
- Resent mutations after a dropped connection commit once (convex 0.11.1)
- `execute(mutation:)` in a canceled task still sends its mutation
- Actions in flight during a dropped connection fail instead of running twice
- Requests sent before an authentication change fail after a reconnect instead of running as the new user
- `execute(mutation:)` returns once live queries reflect the write
