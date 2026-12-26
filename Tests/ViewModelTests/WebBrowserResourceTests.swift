import UIKit
import WebKit
import XCTest
@testable import WebBridgeKit

final class WebBrowserResourceTests: XCTestCase {
    @MainActor
    func testDefaultBrowserInstallsPackagedBridgeOnlyWhenEnabled() throws {
        let previous = WebBridgeHostCapabilityPolicy.containerOnlyOverride
        defer { WebBridgeHostCapabilityPolicy.containerOnlyOverride = previous }
        let source = try XCTUnwrap(WebBridgeResources.bridgeScript())

        WebBridgeHostCapabilityPolicy.containerOnlyOverride = false
        let (enabled, _) = WKWebViewConfiguration.createDefault()
        let scripts = enabled.userContentController.userScripts.filter { $0.source == source }
        XCTAssertEqual(scripts.count, 1)
        XCTAssertEqual(scripts.first?.injectionTime, .atDocumentStart)
        XCTAssertEqual(scripts.first?.isForMainFrameOnly, true)

        WebBridgeHostCapabilityPolicy.containerOnlyOverride = true
        let (disabled, _) = WKWebViewConfiguration.createDefault()
        XCTAssertFalse(disabled.userContentController.userScripts.contains { $0.source == source })
    }

    @MainActor
    func testLucideAssetIsReadableFromSDKBundle() {
        XCTAssertNotNil(UIImage(lucideId: "bell"))
    }
}
