//  NetworkHelperTests.swift
//  UtilsTests

import Foundation
import XCTest
@testable import WebBridgeKit

final class NetworkHelperTests: XCTestCase {
    private final class FixtureProtocol: URLProtocol {
        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            if url.path == "/offline" || url.path == "/bad-url" {
                let code: URLError.Code = url.path == "/offline" ? .notConnectedToInternet : .badURL
                let error = URLError(code, userInfo: [NSLocalizedDescriptionKey: "fixture: " + url.path])
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let code = url.path == "/ok" ? 200 : 404
            guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("deterministic response".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func fetch(_ path: String) async throws -> Data {
        let url = try XCTUnwrap(URL(string: "https://network.test/\(path)"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return try await NetworkHelper(urlSession: session).fetch(url: url)
    }

    func testSharedSingleton() {
        XCTAssertTrue(NetworkHelper.shared === NetworkHelper.shared)
    }

    func testTransportErrorBecomesNetworkRequestFailure() async throws {
        do {
            _ = try await fetch("offline")
            XCTFail("Expected an offline error")
        } catch WebBridgeError.networkRequestFailed(let reason) {
            XCTAssertEqual(reason, "fixture: /offline")
        }
    }

    func testFetchWithInvalidURLThrowsAsync() async throws {
        do {
            _ = try await fetch("bad-url")
            XCTFail("Expected an invalid URL error")
        } catch WebBridgeError.networkRequestFailed(let reason) {
            XCTAssertEqual(reason, "fixture: /bad-url")
        }
    }

    func testFetchWithHTTPErrorCodeThrowsAsync() async throws {
        do {
            _ = try await fetch("missing")
            XCTFail("Expected a 404 response to fail")
        } catch WebBridgeError.networkRequestFailed(let reason) {
            XCTAssertEqual(reason, "HTTP status code: 404")
        }
    }

    func testFetchSuccessReturnsDataAsync() async throws {
        let data = try await fetch("ok")
        XCTAssertEqual(data, Data("deterministic response".utf8))
    }
}
