import Testing

@testable import Convex

@MainActor
@Suite("Client mutation queue", .timeLimit(.minutes(1)))
struct ClientMutationQueueTests {
    typealias Fixtures = ClientFixtures

    private static let bodies = (0..<100).map { "message \($0)" }

    @Test func enqueueQueuesBeforeReturningInCallOrder() async throws {
        let transport = Fixtures.Transport(respond: { call in try #require(call.arguments["body"]) }
        )
        let client = transport.makeClient()

        let sends = Self.bodies.map { body in
            client.enqueue(mutation: Fixtures.SendMessage(channel: "general", body: body))
        }

        #expect(try transport.calls.map(\.arguments) == Self.bodies.map(Self.sendArguments))
        #expect(transport.calls.allSatisfy { $0.kind == .mutation && $0.path == "messages:send" })
        var outputs: [String] = []
        for send in sends { outputs.append(try await send.value) }
        #expect(outputs == Self.bodies)
    }

    @Test func callsInTasksCreatedInOrderOnAnActorQueueInCreationOrder() async throws {
        let transport = Fixtures.Transport(respond: { call in try #require(call.arguments["body"]) }
        )
        let client = transport.makeClient()

        let sends = Self.bodies.map { body in
            Task { @MainActor in
                try await client.execute(
                    mutation: Fixtures.SendMessage(channel: "general", body: body)
                )
            }
        }
        var outputs: [String] = []
        for send in sends { outputs.append(try await send.value) }

        #expect(try transport.calls.map(\.arguments) == Self.bodies.map(Self.sendArguments))
        #expect(outputs == Self.bodies)
    }

    @Test func laterMutationsQueueWhileEarlierOnesAreUnanswered() async throws {
        let answers = Fixtures.Gate()
        let transport = Fixtures.Transport(respond: { call in
            await answers.wait()
            return try #require(call.arguments["body"])
        })
        let client = transport.makeClient()

        let first = client.enqueue(
            mutation: Fixtures.SendMessage(channel: "general", body: "first")
        )
        let second = Task { @MainActor in
            try await client.execute(
                mutation: Fixtures.SendMessage(channel: "general", body: "second")
            )
        }
        _ = await transport.nextQueuedMutation()
        _ = await transport.nextQueuedMutation()

        #expect(
            try transport.calls.map(\.arguments) == ["first", "second"].map(Self.sendArguments)
        )
        answers.open()
        #expect(try await first.value == "first")
        #expect(try await second.value == "second")
    }

    @Test func aCanceledCallerStillQueuesItsMutation() async throws {
        let transport = Fixtures.Transport(respond: { _ in
            try await Task.sleep(for: .seconds(600))
            throw Fixtures.Failure.unexpectedCall
        })
        let client = transport.makeClient()

        let call = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.execute(
                mutation: Fixtures.SendMessage(channel: "general", body: "sent anyway")
            )
        }

        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(try transport.calls.map(\.arguments) == [Self.sendArguments("sent anyway")])
    }

    @Test func cancelingAnEnqueuedMutationStopsOnlyTheWait() async throws {
        let transport = Fixtures.Transport(respond: { _ in
            try await Task.sleep(for: .seconds(600))
            throw Fixtures.Failure.unexpectedCall
        })
        let client = transport.makeClient()

        let send = client.enqueue(mutation: Fixtures.SendMessage(channel: "general", body: "sent"))
        send.cancel()

        await #expect(throws: CancellationError.self) { try await send.value }
        #expect(try transport.calls.map(\.arguments) == [Self.sendArguments("sent")])
    }

    @Test func anUnencodableMutationQueuesNothing() async throws {
        let transport = Fixtures.Transport(respond: { call in try #require(call.arguments["body"]) }
        )
        let client = transport.makeClient()

        let broken = client.enqueue(mutation: Fixtures.UnencodableMutation())
        let next = client.enqueue(mutation: Fixtures.SendMessage(channel: "general", body: "next"))

        let error = await #expect(throws: ConvexClientError.self) { try await broken.value }
        guard case .encoding(let functionPath, let underlying)? = error else {
            Issue.record("Expected an encoding failure, got \(String(describing: error))")
            return
        }
        #expect(functionPath == "messages:broken")
        #expect(underlying as? Fixtures.Failure == .unencodable)
        #expect(try await next.value == "next")
        #expect(try transport.calls.map(\.arguments) == [Self.sendArguments("next")])
    }

    private static func sendArguments(_ body: String) throws -> [String: String] {
        ["body": try ConvexCodec.encode(body), "channel": try ConvexCodec.encode("general")]
    }
}
