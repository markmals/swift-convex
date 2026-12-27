import Convex
import Foundation
import Testing

@MainActor
@Suite(
    "Live mutation delivery",
    .enabled(if: ProcessInfo.processInfo.environment["CONVEX_INTEGRATION_URL"] != nil),
    .timeLimit(.minutes(1))
)
struct LiveMutationDeliveryTests {
    private static let bodies = (0..<40).map { "message \($0)" }

    @Test func mutationsInTasksCreatedInOrderCommitInCallOrder() async throws {
        let client = try liveClient()
        let channelID = try await client.execute(
            mutation: LiveAPI.Channels.Create(name: "swift-\(UUID())")
        )

        let sends = Self.bodies.map { body in
            Task { @MainActor in
                try await client.execute(
                    mutation: LiveAPI.Messages.Send(body: body, channelID: channelID)
                )
            }
        }
        for send in sends { _ = try await send.value }

        let messages = try await client.fetch(LiveAPI.Messages.List(channelID: channelID))
        #expect(messages.map(\.body) == Self.bodies)
    }

    @Test func enqueuedMutationsCommitInCallOrder() async throws {
        let client = try liveClient()
        let channelID = try await client.execute(
            mutation: LiveAPI.Channels.Create(name: "swift-\(UUID())")
        )

        let sends = Self.bodies.map { body in
            client.enqueue(mutation: LiveAPI.Messages.Send(body: body, channelID: channelID))
        }
        for send in sends { _ = try await send.value }

        let messages = try await client.fetch(LiveAPI.Messages.List(channelID: channelID))
        #expect(messages.map(\.body) == Self.bodies)
    }

    @Test func aMutationWhoseResponseIsLostCommitsOnce() async throws {
        let direct = try liveClient()
        let channelID = try await direct.execute(
            mutation: LiveAPI.Channels.Create(name: "swift-\(UUID())")
        )
        let proxy = try await DroppingProxy(upstream: liveDeploymentURL())
        let client = ConvexClient(deploymentURL: proxy.url)

        proxy.dropNextMutationResponse()
        let messageID = try await client.execute(
            mutation: LiveAPI.Messages.Send(body: "exactly once", channelID: channelID)
        )

        #expect(proxy.droppedConnections == 1)
        let messages = try await direct.fetch(LiveAPI.Messages.List(channelID: channelID))
        #expect(messages.map(\.id) == [messageID])
    }
}
