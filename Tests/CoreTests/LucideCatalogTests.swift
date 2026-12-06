import XCTest
@testable import WebBridgeKit

/// Guards the icon *assets* themselves. `LucideIconTests` accepts an SF
/// Symbol as a fallback, so a missing PDF goes unnoticed there; the SDK Lab
/// in Drel loads icons by raw Lucide id with no fallback, and a nil asset
/// renders as a blank badge.
final class LucideCatalogTests: XCTestCase {
    /// Icons the Drel SDK Lab names by id (`SDKLabCatalog.icons`). Each one
/// must resolve to a real PDF in the framework's resource bundle.
    static let sdkLabIcons = [
        "compass", "mic", "wifi", "pin", "map-pin", "gauge", "vibrate",
        "volume-2", "hand", "zap", "share-2", "square-pen", "clipboard",
        "layout-grid", "app-window", "info", "list-checks", "send", "bell",
        "clock", "circle-check", "arrow-right", "link", "external-link",
        "archive", "scan-line", "image", "camera", "bluetooth"
    ]

    func testEverySDKLabIconResolvesToAVectorAsset() {
        for id in Self.sdkLabIcons {
            let image = UIImage(lucideId: id)
            XCTAssertNotNil(image, "Lucide icon \"\(id)\" is not in Sources/Theme/icons.xcassets")
        }
    }

    func testTheFiveAddedForTheLabAreCatalogEntries() {
        let added = ["map-pin", "vibrate", "hand", "zap", "external-link"]
        XCTAssertEqual(Set(added).subtracting(Self.sdkLabIcons), [], "the added icons must be in the guarded list")
        for id in added {
            XCTAssertNotNil(UIImage(lucideId: id), "\"\(id)\" was added for the lab and must resolve")
        }
    }

    func testAnUnknownIdDoesNotResolve() {
        // Known-bad for the two tests above: an id that is not in the
        // catalog must be nil, otherwise the guard cannot fail.
        XCTAssertNil(UIImage(lucideId: "definitely-not-a-lucide-icon"))
    }

    func testBluetoothIsItsOwnGlyph() throws {
        // The bluetooth interface used to borrow `wifi` because the catalog
        // had no bluetooth glyph (Drel `SDKLabCatalog.icons`).
        let bluetooth = try XCTUnwrap(UIImage(lucideId: "bluetooth"))
        let wifi = try XCTUnwrap(UIImage(lucideId: "wifi"))
        XCTAssertNotEqual(bluetooth.pngData(), wifi.pngData())
    }
}
