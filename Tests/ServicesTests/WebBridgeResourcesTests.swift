import Foundation
import XCTest
@testable import WebBridgeKit

final class WebBridgeResourcesTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
        try super.tearDownWithError()
    }

    private func fixture(_ name: String, script: String? = nil) throws -> Bundle {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if let script {
            try script.write(to: url.appendingPathComponent("WebBridge.js"), atomically: true, encoding: .utf8)
        }
        return try XCTUnwrap(Bundle(url: url))
    }

    func testPackagedScriptContainsBridge() throws {
        let source = try XCTUnwrap(WebBridgeResources.bridgeScript())
        XCTAssertTrue(source.contains("window.BarkBridge"))
    }

    func testDirectFrameworkResources() throws {
        let framework = try fixture("SDK.bundle", script: "framework")
        let host = try fixture("Host.bundle", script: "host")
        let bundle = WebBridgeResources.resourceBundle(framework: framework, host: host)
        XCTAssertEqual(WebBridgeResources.bridgeScript(in: bundle), "framework")
    }

    func testNestedPodResourcesTakePriority() throws {
        _ = try fixture("SDK.bundle/WebBridgeKitResources.bundle", script: "pod")
        _ = try fixture("Host.bundle/WebBridgeKitResources.bundle", script: "other")
        let framework = try fixture("SDK.bundle", script: "framework")
        let host = try fixture("Host.bundle")
        let bundle = WebBridgeResources.resourceBundle(framework: framework, host: host)
        XCTAssertEqual(WebBridgeResources.bridgeScript(in: bundle), "pod")
    }

    func testPodBundleCanLiveInHost() throws {
        _ = try fixture("Host.bundle/WebBridgeKitResources.bundle", script: "pod")
        let framework = try fixture("SDK.bundle")
        let host = try fixture("Host.bundle")
        let bundle = WebBridgeResources.resourceBundle(framework: framework, host: host)
        XCTAssertEqual(WebBridgeResources.bridgeScript(in: bundle), "pod")
    }

    func testMissingOrBlankScriptIsRejected() throws {
        let framework = try fixture("SDK.bundle")
        let host = try fixture("Host.bundle", script: "unrelated")
        let bundle = WebBridgeResources.resourceBundle(framework: framework, host: host)
        XCTAssertNil(WebBridgeResources.bridgeScript(in: bundle))
        XCTAssertNil(WebBridgeResources.bridgeScript(in: try fixture("Empty.bundle", script: " \n")))
    }
}
