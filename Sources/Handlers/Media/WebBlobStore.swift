//
//  WebBlobStore.swift
//  WebBridgeKit
//
//  Short-lived on-disk blobs handed to web pages as `wbk-blob://` URLs.
//

import CryptoKit
import Foundation
import Security

/// A staged file the page can `fetch` through its `wbk-blob://` URL.
public struct WebBlobFile: Equatable, Sendable {
    public let id: String
    public let fileName: String
    public let url: URL
    public let size: Int64
    public let mimeType: String
    public let createdAt: Date
    public let expiresAt: Date
}

public enum WebBlobStoreError: Error, Equatable, LocalizedError {
    case full
    case expired
    case notFound
    case io(underlying: String)

    public var errorDescription: String? {
        switch self {
        case .full: return "Blob store is full"
        case .expired: return "Blob has expired"
        case .notFound: return "Blob not found"
        case .io(let underlying): return "Blob I/O failed: \(underlying)"
        }
    }
}

/// Files live under
/// `Library/Caches/WebBridgeKit/blobs/<appID-hash>/<taskID>/<token>.<ext>`.
/// Every blob carries an unguessable 128-bit token in its name, expires after
/// `timeToLive`, and the whole store is capped by `quotaBytes` (oldest first).
/// The system may purge Caches at any time; pages must treat a missing blob as
/// a transient failure, never as durable storage.
public final class WebBlobStore {
    public static let shared = WebBlobStore()

    public static let defaultTimeToLive: TimeInterval = 10 * 60
    public static let defaultQuotaBytes: Int64 = 512 * 1024 * 1024

    private let rootDirectory: URL
    private let timeToLive: TimeInterval
    private let quotaBytes: Int64
    private let now: () -> Date
    private struct Entry {
        let url: URL
        let createdAt: Date
        let mimeType: String
    }

    private let lock = NSLock()
    private var index: [String: Entry] = [:]

    public init(
        rootDirectory: URL = WebBlobStore.defaultRootDirectory(),
        timeToLive: TimeInterval = WebBlobStore.defaultTimeToLive,
        quotaBytes: Int64 = WebBlobStore.defaultQuotaBytes,
        now: @escaping () -> Date = Date.init
    ) {
        self.rootDirectory = rootDirectory
        self.timeToLive = timeToLive
        self.quotaBytes = quotaBytes
        self.now = now
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        rebuildIndex()
        purgeExpired()
    }

    public static func defaultRootDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("WebBridgeKit/blobs", isDirectory: true)
    }

    // MARK: - Staging

    /// Writes `data` atomically and returns the blob descriptor.
    public func stage(
        appID: String, taskID: String, data: Data, fileExtension: String, mimeType: String
    ) throws -> WebBlobFile {
        let token = Self.makeToken()
        let directory = try taskDirectory(appID: appID, taskID: taskID)
        let fileName = "\(token).\(fileExtension)"
        let fileURL = directory.appendingPathComponent(fileName)
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            throw WebBlobStoreError.io(underlying: error.localizedDescription)
        }
        return register(fileURL: fileURL, token: token, fileName: fileName, mimeType: mimeType, size: Int64(data.count))
    }

    /// Moves a file into the blob store without loading it into memory.
    /// Falls back to a copy when the source and destination are on different volumes.
    public func stageFile(
        at sourceURL: URL, appID: String, taskID: String, fileExtension: String, mimeType: String
    ) throws -> WebBlobFile {
        let token = Self.makeToken()
        let directory = try taskDirectory(appID: appID, taskID: taskID)
        let fileName = "\(token).\(fileExtension)"
        let fileURL = directory.appendingPathComponent(fileName)
        do {
            try FileManager.default.moveItem(at: sourceURL, to: fileURL)
        } catch {
            do {
                try FileManager.default.copyItem(at: sourceURL, to: fileURL)
            } catch {
                throw WebBlobStoreError.io(underlying: error.localizedDescription)
            }
        }
        let size = Self.fileSize(at: fileURL)
        return register(fileURL: fileURL, token: token, fileName: fileName, mimeType: mimeType, size: size)
    }

    private func register(
        fileURL: URL, token: String, fileName: String, mimeType: String, size: Int64
    ) -> WebBlobFile {
        let created = now()
        let blob = WebBlobFile(
            id: token, fileName: fileName, url: fileURL, size: size, mimeType: mimeType,
            createdAt: created, expiresAt: created.addingTimeInterval(timeToLive)
        )
        lock.lock()
        index[token] = Entry(url: fileURL, createdAt: created, mimeType: mimeType)
        lock.unlock()
        evictIfNeeded()
        return blob
    }

    /// `wbk-blob://<token>/<fileName>` for a staged blob.
    public func url(for blob: WebBlobFile) -> URL {
        URL(string: "\(WebBlobURLSchemeHandler.scheme)://\(blob.id)/\(blob.fileName)")
            ?? blob.url
    }

    // MARK: - Lookup

    /// Resolves a token to its file, or throws `notFound` / `expired`.
    public func file(for token: String) throws -> WebBlobFile {
        lock.lock()
        let entry = index[token]
        lock.unlock()
        guard let entry, FileManager.default.fileExists(atPath: entry.url.path) else {
            throw WebBlobStoreError.notFound
        }
        let expiresAt = entry.createdAt.addingTimeInterval(timeToLive)
        guard expiresAt > now() else {
            try? FileManager.default.removeItem(at: entry.url)
            lock.lock(); index[token] = nil; lock.unlock()
            throw WebBlobStoreError.expired
        }
        return WebBlobFile(
            id: token, fileName: entry.url.lastPathComponent, url: entry.url,
            size: Self.fileSize(at: entry.url), mimeType: entry.mimeType,
            createdAt: entry.createdAt, expiresAt: expiresAt
        )
    }

    /// Total bytes currently indexed (best effort; used by tests and eviction).
    public var totalBytes: Int64 {
        lock.lock()
        let urls = Array(index.values)
        lock.unlock()
        return urls.reduce(0) { sum, entry in
            sum + Self.fileSize(at: entry.url)
        }
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return index.count
    }

    // MARK: - Cleanup

    /// Removes every blob of one HTML app session (session end or revoke).
    public func removeSession(appID: String) {
        let directory = rootDirectory.appendingPathComponent(Self.scopeDirectory(appID: appID), isDirectory: true)
        lock.lock()
        index = index.filter { !$0.value.url.hasDirectoryPrefix(directory) }
        lock.unlock()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes one task's blobs (cancel).
    public func removeTask(appID: String, taskID: String) {
        let directory = rootDirectory
            .appendingPathComponent(Self.scopeDirectory(appID: appID), isDirectory: true)
            .appendingPathComponent(taskID, isDirectory: true)
        lock.lock()
        index = index.filter { !$0.value.url.hasDirectoryPrefix(directory) }
        lock.unlock()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Removes a single staged blob.
    public func remove(_ blob: WebBlobFile) {
        lock.lock()
        index[blob.id] = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: blob.url)
    }

    public func removeAll() {
        lock.lock(); index.removeAll(); lock.unlock()
        try? FileManager.default.removeItem(at: rootDirectory)
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    /// Drops expired files and, when over quota, the oldest files first.
    public func purgeExpired() {
        let current = now()
        var survivors: [(URL, Date, Int64)] = []
        lock.lock()
        let entries = index
        lock.unlock()
        for (token, entry) in entries {
            guard FileManager.default.fileExists(atPath: entry.url.path) else {
                lock.lock(); index[token] = nil; lock.unlock()
                continue
            }
            let size = Self.fileSize(at: entry.url)
            if entry.createdAt.addingTimeInterval(timeToLive) <= current {
                try? FileManager.default.removeItem(at: entry.url)
                lock.lock(); index[token] = nil; lock.unlock()
            } else {
                survivors.append((entry.url, entry.createdAt, size))
            }
        }
        var total = survivors.reduce(0) { $0 + $1.2 }
        guard total > quotaBytes else { return }
        for (url, _, size) in survivors.sorted(by: { $0.1 < $1.1 }) where total > quotaBytes {
            try? FileManager.default.removeItem(at: url)
            lock.lock(); index = index.filter { $0.value.url != url }; lock.unlock()
            total -= size
        }
    }

    private func evictIfNeeded() {
        guard totalBytes > quotaBytes else { return }
        purgeExpired()
    }

    // MARK: - Internals

    private static func attributes(at url: URL) -> [FileAttributeKey: Any]? {
        try? FileManager.default.attributesOfItem(atPath: url.path)
    }

    private static func fileSize(at url: URL) -> Int64 {
        (attributes(at: url)?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func scopeDirectory(appID: String) -> String {
        let digest = SHA256.hash(data: Data(appID.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func mimeType(forExtension fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        default: return "application/octet-stream"
        }
    }

    private func taskDirectory(appID: String, taskID: String) throws -> URL {
        let directory = rootDirectory
            .appendingPathComponent(Self.scopeDirectory(appID: appID), isDirectory: true)
            .appendingPathComponent(taskID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw WebBlobStoreError.io(underlying: error.localizedDescription)
        }
        return directory
    }

    private func rebuildIndex() {
        guard let enumerator = FileManager.default.enumerator(
            at: rootDirectory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return }
        var rebuilt: [String: Entry] = [:]
        for case let url as URL in enumerator {
            let token = url.deletingPathExtension().lastPathComponent
            guard token.count == 32, token.allSatisfy({ $0.isHexDigit }) else { continue }
            let created = (Self.attributes(at: url)?[.creationDate] as? Date) ?? now()
            rebuilt[token] = Entry(url: url, createdAt: created, mimeType: Self.mimeType(forExtension: url.pathExtension))
        }
        lock.lock()
        index = rebuilt
        lock.unlock()
    }
}

private extension URL {
    func hasDirectoryPrefix(_ directory: URL) -> Bool {
        path.hasPrefix(directory.path + "/")
    }
}
