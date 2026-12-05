import XCTest
@testable import WebBridgeKit

/// `PHPickerViewController` runs out of process and needs no photo-library
/// permission — until it is configured with a `PHPhotoLibrary`. That makes the
/// host touch PhotoKit, and TCC kills a host without
/// `NSPhotoLibraryUsageDescription` with SIGKILL on first use (Drel 177,
/// 2026-12-05). Drel's Store build ships without that key on purpose, so no
/// picker in the framework may take a photo library.
final class WebPhotoPickerPrivacyGuardTests: XCTestCase {
    private static let forbiddenFragments = [
        "PHPickerConfiguration(photoLibrary:",
        "photoLibrary: .shared()"
    ]

    private func repositoryRoot(file: StaticString = #filePath) -> URL {
        var url = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
        while url.path != "/" {
            let project = url.appendingPathComponent("project.yml")
            let sources = url.appendingPathComponent("Sources")
            if FileManager.default.fileExists(atPath: project.path),
               FileManager.default.fileExists(atPath: sources.path) {
                return url
            }
            url.deleteLastPathComponent()
        }
        XCTFail("repository root not found from \(file)")
        return URL(fileURLWithPath: "/")
    }

    private func swiftSources(under directory: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        return enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .sorted { $0.path < $1.path }
    }

    func testNoPickerIsConfiguredWithAPhotoLibrary() throws {
        let sources = swiftSources(under: repositoryRoot().appendingPathComponent("Sources"))
        XCTAssertFalse(sources.isEmpty, "the Sources tree must be reachable from the test sources")

        var offenders: [String] = []
        for source in sources {
            let text = try String(contentsOf: source, encoding: .utf8)
            for fragment in Self.forbiddenFragments where text.contains(fragment) {
                offenders.append("\(source.lastPathComponent): \(fragment)")
            }
        }
        XCTAssertEqual(
            offenders, [],
            "a picker that takes a PHPhotoLibrary gets a host without NSPhotoLibraryUsageDescription killed by TCC"
        )
    }
}
