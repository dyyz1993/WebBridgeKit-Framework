import XCTest
@testable import WebBridgeKit

final class MessageChannelIsolationTests: XCTestCase {
    private let engine = MessageEngine.shared
    private let relayA = "drel.selfhosted.https://a.example"
    private let relayB = "drel.selfhosted.https://b.example"

    override func setUp() async throws {
        try await super.setUp()
        await engine.setStore(InMemoryMessageStore())
    }

    override func tearDown() async throws {
        await engine.clearAllMessages()
        await engine.setStore(InMemoryMessageStore())
        try await super.tearDown()
    }

    func testRevisionBelongsToOneSource() async throws {
        try await engine.receive(MessagePayload(
            id: "shared", title: "", body: "official", channel: "apns", revision: 10
        ))
        try await engine.receive(MessagePayload(
            id: "shared", title: "", body: "relay", channel: relayA, revision: 1
        ))
        let rows = await engine.getMessages()
        XCTAssertEqual(Set(rows.map { $0.payload.channel }), ["apns", relayA])
    }

    func testRawIDFallbackCannotCrossSources() async throws {
        try await engine.receive(MessagePayload(
            id: "shared", title: "", body: "first", channel: relayA, replacementID: "task-a"
        ))
        try await engine.receive(MessagePayload(
            id: "shared", title: "", body: "second", channel: relayB, replacementID: "task-b"
        ))
        let rows = await engine.getMessages()
        XCTAssertEqual(rows.count, 2)
    }

    func testRequestIDCannotWithdrawFromAnotherSource() async throws {
        try await engine.receive(MessagePayload(
            title: "", body: "open", channel: relayA, requestID: "approval"
        ))
        try await engine.receive(MessagePayload(
            title: "", body: "", channel: relayB, isDeleted: true, requestID: "approval"
        ))
        let rows = await engine.getMessages()
        XCTAssertEqual(rows.first?.payload.body, "open")
    }

    func testRelayReplacementAndWithdrawalLeaveOfficialReadStateAlone() async throws {
        let official = NotificationPayloadMapper.makePayload(
            identifier: "banner", userInfo: ["id": "task", "messageId": "official", "body": "first"]
        )
        try await engine.receive(official)
        let initial = await engine.getMessages()
        let row = try XCTUnwrap(initial.first)
        await engine.markAsRead(id: row.id)

        for revision in 1...2 {
            let relayed = NotificationPayloadMapper.makePayload(identifier: "banner", userInfo: [
                "id": "task", "messageId": "relay-\(revision)", "revision": revision,
                "channel": "apns", "drelSourceChannel": relayA
            ])
            try await engine.receive(relayed)
        }
        let updated = await engine.getMessages()
        XCTAssertEqual(updated.count, 2)
        let relay = try XCTUnwrap(updated.first { $0.payload.channel == relayA })
        XCTAssertEqual(relay.payload.revision, 2)
        XCTAssertFalse(relay.isRead)

        try await engine.receive(MessagePayload(
            title: "", body: "", channel: relayA, replacementID: "task", isDeleted: true, revision: 3
        ))
        let remaining = await engine.getMessages()
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.id, row.id)
        XCTAssertEqual(remaining.first?.payload, official)
        XCTAssertTrue(remaining.first?.isRead == true)
    }

    func testConfiguredAliasUpdatesStoredLegacyRecordAndCanWithdrawIt() async throws {
        let legacy = "drel.selfhosted.https://official.example"
        let store = InMemoryMessageStore()
        let stored = StoredMessage(payload: MessagePayload(
            id: "shared", title: "", body: "legacy", channel: legacy
        ), isRead: true)
        try await store.save(stored)
        await engine.setStore(store, channelAliases: [legacy: "apns", "official": "apns"])
        try await engine.receive(NotificationPayloadMapper.makePayload(
            identifier: "shared", userInfo: ["body": "updated"]
        ))
        let updated = await engine.getMessages()
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated.first?.id, stored.id)
        XCTAssertEqual(updated.first?.receivedAt, stored.receivedAt)
        XCTAssertEqual(updated.first?.payload.body, "updated")
        XCTAssertTrue(updated.first?.isRead == true)

        try await engine.receive(MessagePayload(
            id: "shared", title: "", body: "", channel: relayA, isDeleted: true
        ))
        let preserved = await engine.getMessages()
        XCTAssertEqual(preserved.count, 1)
        try await engine.receive(NotificationPayloadMapper.makePayload(
            identifier: "shared", userInfo: ["channel": "official", "delete": true]
        ))
        let remaining = await engine.getMessages()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testReplacingStoreWithoutAliasesRestoresExactMatching() async throws {
        await engine.setStore(InMemoryMessageStore(), channelAliases: ["old": "new"])
        await engine.setStore(InMemoryMessageStore())
        for channel in ["old", "new"] {
            try await engine.receive(MessagePayload(
                id: "shared", title: "", body: "", channel: channel
            ))
        }
        let rows = await engine.getMessages()
        XCTAssertEqual(rows.count, 2)
    }

    func testOfficialFallbackAndRelayPrecedence() {
        XCTAssertEqual(NotificationPayloadMapper.sourceChannel(in: [:]), "apns")
        XCTAssertEqual(NotificationPayloadMapper.sourceChannel(in: ["channel": "custom"]), "custom")
        XCTAssertEqual(NotificationPayloadMapper.sourceChannel(in: [
            "drelSourceChannel": relayA, "channel": "apns"
        ]), relayA)
    }
}
