import XCTest
@testable import WebBridgeKit

final class BridgeHandlerFactoriesTests: XCTestCase {
    func testFactoryKeysMatchDispatchedCommands() {
        let dispatched = WebJavaScriptBridge.ALLOWED_COMMANDS.subtracting(["getCapabilities"])
        XCTAssertEqual(Set(BridgeHandlerFactories.make().keys), dispatched)
    }
}
