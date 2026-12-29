//
//  WebBlobURLSchemeHandler.swift
//  WebBridgeKit
//
//  Serves `wbk-blob://<token>/<fileName>` sub-resources from WebBlobStore.
//

import Foundation
import WebKit

public enum WebBlobURLSchemeError: Error, Equatable {
    case navigationNotAllowed
    case notFound
    case expired
    case unreadable

    var urlError: URLError {
        switch self {
        case .navigationNotAllowed: return URLError(.unsupportedURL)
        case .notFound: return URLError(.fileDoesNotExist)
        case .expired: return URLError(.resourceUnavailable)
        case .unreadable: return URLError(.cannotOpenFile)
        }
    }
}

/// Parses a single-range `Range: bytes=a-b` header against a file size.
struct WebBlobRange: Equatable {
    let lower: Int64
    let upper: Int64 // inclusive

    init?(request: URLRequest, fileSize: Int64) {
        guard let header = request.value(forHTTPHeaderField: "Range")?.lowercased(),
              header.hasPrefix("bytes="),
              fileSize > 0 else { return nil }
        let spec = header.dropFirst("bytes=".count).split(separator: ",").first ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            // suffix range: last N bytes
            guard let suffix = Int64(endText), suffix > 0 else { return nil }
            lower = max(0, fileSize - suffix)
            upper = fileSize - 1
        } else {
            guard let start = Int64(startText), start < fileSize else { return nil }
            lower = start
            upper = min(endText.isEmpty ? fileSize - 1 : (Int64(endText) ?? fileSize - 1), fileSize - 1)
        }
        guard lower <= upper else { return nil }
    }

    init(full fileSize: Int64) {
        lower = 0
        upper = max(0, fileSize - 1)
    }

    var length: Int64 { upper - lower + 1 }
}

/// Pure response construction so headers and ranges are unit-testable
/// without a WKURLSchemeTask.
enum WebBlobResponseBuilder {
    static let chunkSize = 1024 * 1024

    static func isNavigation(_ request: URLRequest) -> Bool {
        let accept = request.value(forHTTPHeaderField: "Accept")?.lowercased() ?? ""
        return accept.contains("text/html")
    }

    static func token(from url: URL) -> String? {
        guard url.scheme?.lowercased() == WebBlobURLSchemeHandler.scheme else { return nil }
        let token = url.host ?? ""
        guard token.count == 32, token.allSatisfy({ $0.isHexDigit }) else { return nil }
        return token
    }

    static func response(url: URL, blob: WebBlobFile, range: WebBlobRange?) -> HTTPURLResponse? {
        let partial = range.map { $0.lower != 0 || $0.upper != max(0, blob.size - 1) } ?? false
        var headers: [String: String] = [
            "Content-Type": blob.mimeType,
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
            "Accept-Ranges": "bytes",
            "Content-Disposition": "inline; filename=\"\(blob.fileName)\""
        ]
        let served = range ?? WebBlobRange(full: blob.size)
        if partial {
            headers["Content-Range"] = "bytes \(served.lower)-\(served.upper)/\(blob.size)"
        }
        headers["Content-Length"] = String(served.length)
        return HTTPURLResponse(
            url: url, statusCode: partial ? 206 : 200, httpVersion: "HTTP/1.1", headerFields: headers
        ) ?? HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)
    }
}

/// Streams staged blobs to WebKit in 1 MiB chunks so a large file never sits
/// whole in memory. Blobs are sub-resources only: a main-frame request is
/// refused so a page can never navigate away to its own temporary file.
public final class WebBlobURLSchemeHandler: NSObject, WKURLSchemeHandler {
    public static let scheme = "wbk-blob"

    private let store: WebBlobStore
    private let lock = NSLock()
    private var stopped: Set<ObjectIdentifier> = []
    private var openHandles: [ObjectIdentifier: FileHandle] = [:]

    public init(store: WebBlobStore = .shared) {
        self.store = store
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            fail(urlSchemeTask, .notFound)
            return
        }
        if WebBlobResponseBuilder.isNavigation(urlSchemeTask.request) {
            fail(urlSchemeTask, .navigationNotAllowed)
            return
        }
        guard let token = WebBlobResponseBuilder.token(from: url) else {
            fail(urlSchemeTask, .notFound)
            return
        }
        let blob: WebBlobFile
        do {
            blob = try store.file(for: token)
        } catch WebBlobStoreError.expired {
            fail(urlSchemeTask, .expired)
            return
        } catch {
            fail(urlSchemeTask, .notFound)
            return
        }
        let range = WebBlobRange(request: urlSchemeTask.request, fileSize: blob.size)
        guard let response = WebBlobResponseBuilder.response(url: url, blob: blob, range: range) else {
            urlSchemeTask.didFailWithError(URLError(.badServerResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        stream(urlSchemeTask, from: blob.url, range: range ?? WebBlobRange(full: blob.size))
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        stopped.insert(key)
        let handle = openHandles.removeValue(forKey: key)
        lock.unlock()
        try? handle?.close()
    }

    // MARK: - Streaming

    private func stream(_ task: WKURLSchemeTask, from fileURL: URL, range: WebBlobRange) {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            fail(task, .unreadable)
            return
        }
        let key = ObjectIdentifier(task)
        lock.lock()
        openHandles[key] = handle
        stopped.remove(key)
        lock.unlock()

        var offset = range.lower
        let end = range.upper + 1
        func finish() {
            lock.lock()
            let open = openHandles.removeValue(forKey: key)
            lock.unlock()
            try? open?.close()
        }
        func sendNext() {
            lock.lock()
            let isStopped = stopped.contains(key)
            lock.unlock()
            guard !isStopped else { finish(); return }
            do {
                try handle.seek(toOffset: UInt64(offset))
                let data = try handle.read(upToCount: Int(min(Int64(WebBlobResponseBuilder.chunkSize), end - offset))) ?? Data()
                if data.isEmpty {
                    finish()
                    task.didFinish()
                    return
                }
                offset += Int64(data.count)
                task.didReceive(data)
                if offset >= end {
                    finish()
                    task.didFinish()
                } else {
                    DispatchQueue.main.async(execute: sendNext)
                }
            } catch {
                finish()
                task.didFailWithError(WebBlobURLSchemeError.unreadable.urlError)
            }
        }
        sendNext()
    }

    private func fail(_ task: WKURLSchemeTask, _ error: WebBlobURLSchemeError) {
        lock.lock()
        let handle = openHandles.removeValue(forKey: ObjectIdentifier(task))
        lock.unlock()
        try? handle?.close()
        task.didFailWithError(error.urlError)
    }
}
