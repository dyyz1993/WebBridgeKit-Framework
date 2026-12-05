import XCTest
@testable import WebBridgeKit

/// `pickImage` / `pickVideo` present PHPicker, which runs out of process and
/// needs no photo-library permission. The only thing a PhotoKit authorization
/// request can add is a TCC kill: Drel's Store build ships without
/// `NSPhotoLibraryUsageDescription` on purpose, and iOS terminates such a host
/// with SIGKILL the moment PhotoKit asks for access (Drel 177 and 178).
final class HTMLAppSystemPermissionAdapterTests: XCTestCase {
    private let adapter = HTMLAppSystemPermissionAdapter()

    private static let forbiddenFragments = [
        "import Photos",
        "PHPhotoLibrary.requestAuthorization",
        "PHPhotoLibrary.shared()"
    ]

    func testPhotoLibraryStatusIsGrantedWithoutAskingPhotoKit() {
        XCTAssertEqual(adapter.authorizationStatus(for: .photoLibrary), .granted)
    }

    func testPhotoLibraryRequestCompletesGrantedWithoutASystemPrompt() {
        let completed = expectation(description: "photoLibrary request completed")
        adapter.requestAuthorization(for: .photoLibrary) { status in
            XCTAssertEqual(status, .granted)
            completed.fulfill()
        }
        wait(for: [completed], timeout: 1)
    }

    func testAdapterNeverTouchesPhotoKit() throws {
        let source = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/Runtime/HTMLAppSystemPermissionAdapter.swift"),
            encoding: .utf8
        )
        let offenders = Self.forbiddenFragments.filter { source.contains($0) }
        XCTAssertEqual(
            offenders, [],
            "a PhotoKit authorization request gets a host without NSPhotoLibraryUsageDescription killed by TCC"
        )
    }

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
}
