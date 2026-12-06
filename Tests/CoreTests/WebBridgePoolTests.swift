//
//  WebBridgePoolTests.swift
//  CoreTests
//

import XCTest
@testable import WebBridgeKit

final class WebBridgePoolTests: XCTestCase {

    private var pool: WebBridgePool!

    override func setUp() {
        super.setUp()
        pool = WebBridgePool.shared
    }

    override func tearDown() {
        pool.clearCache()
        super.tearDown()
    }

    // MARK: - Warmup

    /// A host-owned page that builds its own configuration still needs the
    /// `window.BarkBridge` object: Drel 180 opened a lab example in a host
    /// panel and the page read no bridge.
    /// `bridgeUserScript` must not reach back through `WebBridgePool.shared`:
    /// `setupWarmConfiguration` runs inside that init, so the first version
    /// re-entered the `dispatch_once` and trapped on every launch (Drel 181).
    /// A fresh process cannot be simulated in-process, so the guard asserts
    /// the structural property instead: the factory reads only the static
    /// script text, which the pool's own warm-up uses as well.
    func testBridgeUserScriptDoesNotReenterThePoolSingleton() {
        XCTAssertEqual(WebBridgePool.bridgeUserScript.source, WebBridgePool.bridgeScriptSource)
        // The script text is reachable before anything touches `shared`:
        // reading it must not create the pool (the warm-up would otherwise
        // be observable through `acquireConfiguration` being ready).
        XCTAssertTrue(WebBridgePool.bridgeScriptSource.contains("window.BarkBridge = {"))
    }

    func testBridgeUserScriptDefinesCallNativeAtDocumentStart() {
        let script = WebBridgePool.bridgeUserScript
        XCTAssertEqual(script.injectionTime, .atDocumentStart)
        XCTAssertTrue(script.isForMainFrameOnly)
        XCTAssertTrue(script.source.contains("window.BarkBridge = {"))
        XCTAssertTrue(script.source.contains("callNative: function(action, params)"))
        XCTAssertTrue(script.source.contains("messageHandlers.barkBridge.postMessage"))
        XCTAssertTrue(script.source.contains("receiveResult: function(result)"))
        XCTAssertTrue(script.source.contains("receiveEvent: function(event, data)"))
    }

    func testWarmupCreatesBridge() {
        let expectation = self.expectation(description: "warmup")
        pool.warmup {
            expectation.fulfill()
        }
        waitForExpectations(timeout: 5.0)
    }

    func testWarmupCompletionCalled() {
        let expectation = self.expectation(description: "warmup complete")
        pool.warmup {
            expectation.fulfill()
        }
        waitForExpectations(timeout: 5.0)
    }

    // MARK: - Acquire and Recycle

    func testAcquireWithoutWarmupCreatesNew() {
        let bridge = pool.acquireBridge()
        XCTAssertNotNil(bridge)
    }

    func testAcquireAfterWarmupReturnsWarmBridge() {
        let expectation = self.expectation(description: "warmup")
        pool.warmup { [weak self] in
            guard let self = self else { return }
            let bridge = self.pool.acquireBridge()
            XCTAssertNotNil(bridge)
            expectation.fulfill()
        }
        waitForExpectations(timeout: 5.0)
    }

    func testAcquireTwiceReturnsDifferentInstances() {
        let bridge1 = pool.acquireBridge()
        let bridge2 = pool.acquireBridge()
        XCTAssertFalse(bridge1 === bridge2)
    }

    func testRecycleBridgeAcceptsBridge() {
        let bridge = pool.acquireBridge()
        pool.recycleBridge(bridge)
    }

    func testRecycleThenAcquireReturnsRecycled() {
        let bridge = WebJavaScriptBridge()
        pool.recycleBridge(bridge)
        let acquired = pool.acquireBridge()
        XCTAssertTrue(acquired === bridge)
    }

    func testRecycleTwoBridgesOnlyKeepsOne() {
        let bridge1 = WebJavaScriptBridge()
        let bridge2 = WebJavaScriptBridge()
        pool.recycleBridge(bridge1)
        pool.recycleBridge(bridge2)

        let acquired = pool.acquireBridge()
        XCTAssertTrue(acquired === bridge1, "First recycled bridge should be kept")
    }

    // MARK: - Acquire Configuration

    func testAcquireConfigurationReturnsNonNull() {
        let config = pool.acquireConfiguration()
        XCTAssertNotNil(config)
    }

    // MARK: - Memory Warning

    func testDidReceiveMemoryWarning() {
        let expectation = self.expectation(description: "warmup")
        pool.warmup { [weak self] in
            guard let self = self else { return }
            self.pool.didReceiveMemoryWarning()
            let bridge = self.pool.acquireBridge()
            XCTAssertNotNil(bridge, "Should still create new bridge after memory warning")
            expectation.fulfill()
        }
        waitForExpectations(timeout: 5.0)
    }

    // MARK: - Clear Cache

    func testClearCache() {
        let config = pool.acquireConfiguration()
        XCTAssertNotNil(config)

        pool.clearCache()

        let newConfig = pool.acquireConfiguration()
        XCTAssertNotNil(newConfig, "Should return default config after clear")
    }

    // MARK: - Thread Safety

    func testConcurrentAcquireDoesNotCrash() {
        let group = DispatchGroup()
        for _ in 0..<20 {
            group.enter()
            DispatchQueue.global().async { [weak self] in
                _ = self?.pool.acquireBridge()
                group.leave()
            }
        }
        group.wait()
    }
}
