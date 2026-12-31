import XCTest
@testable import WebBridgeKit

final class ManifestCacheWriterTests: XCTestCase {
    private typealias Writer = PersistentManifestLoader.CacheWriter
    private let page = PersistentManifestLoader.WebManifest(
        persistent: true,
        resources: ["app.js": "https://example.com/app.js"],
        version: "2.0",
        appid: "example",
        name: "Example",
        icon: "https://example.com/icon.png"
    )

    override func tearDown() {
        ServiceLocator.shared.clearServices()
        ServiceLocator.shared.reset()
        super.tearDown()
    }

    func testInjectedStoreReceivesMetadataAndHTMLWithoutChangingSharedCache() throws {
        let key = UUID().uuidString
        let store = RecordingManifestStore()
        store.manifests[key] = Manifest(isPinned: true, isFavorite: true, accessCount: 7)
        ServiceLocator.shared.register(manifestStore: store)

        Writer().record(page, html: "updated", cacheID: key)

        XCTAssertEqual(store.operations, ["read", "manifest", "html"])
        let entry = try XCTUnwrap(store.manifests[key])
        XCTAssertEqual(entry.resources, page.resources)
        XCTAssertEqual(entry.version, page.version)
        XCTAssertEqual(entry.appid, page.appid)
        XCTAssertEqual(entry.name, page.name)
        XCTAssertEqual(entry.icon, page.icon)
        XCTAssertEqual(entry.isPinned, true)
        XCTAssertEqual(entry.isFavorite, true)
        XCTAssertEqual(entry.accessCount, 8)
        XCTAssertNotNil(entry.lastUpdated)
        XCTAssertNotNil(entry.lastAccessed)
        XCTAssertEqual(store.getHTML(for: key), "updated")
        XCTAssertNil(ManifestStore.shared.getManifest(for: key))
        XCTAssertNil(ManifestStore.shared.getHTML(for: key))
    }

    func testEachLoadCapturesItsOwnStoreAndStartsAtOneVisit() throws {
        let key = UUID().uuidString
        let first = RecordingManifestStore()
        let second = RecordingManifestStore()
        ServiceLocator.shared.register(manifestStore: first)
        let inFlight = Writer()
        ServiceLocator.shared.register(manifestStore: second)

        inFlight.record(page, html: "first", cacheID: key)
        Writer().record(page, html: "second", cacheID: key)

        XCTAssertEqual(first.getHTML(for: key), "first")
        XCTAssertEqual(second.getHTML(for: key), "second")
        for store in [first, second] {
            let entry = try XCTUnwrap(store.manifests[key])
            XCTAssertEqual(entry.isPinned, false)
            XCTAssertEqual(entry.isFavorite, false)
            XCTAssertEqual(entry.accessCount, 1)
        }
    }

    func testLegacyMissingFlagsStayUnsetAndMissingCountStartsAtOne() throws {
        let store = RecordingManifestStore()
        store.manifests["legacy"] = Manifest(isPinned: nil, isFavorite: nil, accessCount: nil)
        Writer(store: store).record(page, html: "legacy", cacheID: "legacy")
        let entry = try XCTUnwrap(store.manifests["legacy"])
        XCTAssertNil(entry.isPinned)
        XCTAssertNil(entry.isFavorite)
        XCTAssertEqual(entry.accessCount, 1)
    }

    func testUnregisteredWriterFallsBackToSharedCache() {
        ServiceLocator.shared.clearServices()
        let key = UUID().uuidString
        let shared = ManifestStore.shared
        defer {
            shared.removeManifest(for: key)
            shared.removeHTML(for: key)
        }

        Writer().record(page, html: "fallback", cacheID: key)

        XCTAssertEqual(shared.getManifest(for: key)?.accessCount, 1)
        XCTAssertEqual(shared.getHTML(for: key), "fallback")
    }
}

private final class RecordingManifestStore: ManifestCacheManaging {
    var manifests: [String: Manifest] = [:]
    private var pages: [String: String] = [:]
    private(set) var operations: [String] = []

    func getManifest(for key: String) -> Manifest? {
        operations.append("read")
        return manifests[key]
    }

    func saveManifest(_ manifest: Manifest, for key: String) {
        operations.append("manifest")
        manifests[key] = manifest
    }

    func saveHTML(_ html: String, for key: String) {
        operations.append("html")
        pages[key] = html
    }

    func getHTML(for key: String) -> String? { pages[key] }
    func removeHTML(for key: String) { pages[key] = nil }
    func removeManifest(for key: String) { manifests[key] = nil }
    func getAllPageKeys() -> [String] { Array(Set(manifests.keys).union(pages.keys)) }
    func clearAll() {
        manifests.removeAll()
        pages.removeAll()
    }
}
