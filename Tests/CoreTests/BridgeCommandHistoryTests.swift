import XCTest
@testable import WebBridgeKit

final class BridgeCommandHistoryTests: XCTestCase {
    private func entry(_ action: String, id: Int) -> CommandTraceEntry {
        CommandTraceEntry(action: action, input: ["id": id], timestamp: Date(),
                          callbackId: String(id), status: .received)
    }

    func testBoundedHistoryKeepsNewestHundredInOrder() {
        let history = BridgeCommandHistory()
        for id in 0...100 {
            history.append(entry("share", id: id))
        }
        XCTAssertEqual(history.recent(limit: 200).compactMap(\.callbackId), (1...100).map { String($0) })
        XCTAssertEqual(history.recent(limit: 2).compactMap(\.callbackId), ["99", "100"])
        XCTAssertTrue(history.recent(limit: 0).isEmpty)
    }

    func testUpdateTouchesOnlyLatestMatchingAction() throws {
        let history = BridgeCommandHistory()
        history.append(entry("share", id: 1))
        history.append(entry("share", id: 2))
        history.append(entry("scan", id: 3))
        history.update(action: "share", status: .executing)
        history.update(action: "share", status: .succeeded, result: "ok")
        history.update(action: "scan", status: .failed, error: "cancelled")
        let entries = history.entries(for: "share")
        XCTAssertEqual(entries.map(\.status), [.received, .succeeded])
        XCTAssertNil(entries.first?.completedAt)
        XCTAssertNotNil(entries.last?.completedAt)
        XCTAssertEqual(entries.last?.result as? String, "ok")
        XCTAssertEqual(history.entries(for: "scan").first?.error, "cancelled")
    }

    func testClearAndLateCompletionAreLocalToOneBridge() {
        let first = BridgeCommandHistory()
        let second = BridgeCommandHistory()
        first.append(entry("share", id: 1))
        second.append(entry("share", id: 2))
        first.clear()
        first.update(action: "share", status: .failed)
        XCTAssertTrue(first.entries(for: "share").isEmpty)
        XCTAssertEqual(second.entries(for: "share").first?.status, .received)
    }
}
