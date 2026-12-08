//
//  WebCaptureHandler.swift
//  WebBridgeKit
//
//  `captureScreenshot`: the page asks for a picture. `scope: "page"` (the
//  default) snapshots the calling web view itself, rendered by WebKit in the
//  web process (`takeSnapshot`), so the main thread stays free and native
//  chrome (navigation bar, keyboard) is never included. `scope: "screen"`
//  renders the host app's whole interface — every window of the active
//  scene at native resolution — for feedback-style flows. The system status
//  bar is drawn by the OS and is not part of any app window, so it is not
//  in the picture. The host may present an annotation editor before the
//  picture is encoded; the result is handed back as a short-lived
//  `wbk-blob://` URL, never as base64, so a screenshot never passes through
//  the JS heap.
//

import CoreImage
import CoreMedia
import Foundation
import UIKit
import WebKit

public final class WebCaptureHandler: BaseWebNativeHandler,
    HTMLAppCapabilityRevocationHandling, HTMLAppSessionScopedHandling {
    public static let action = "captureScreenshot"
    /// Longest side choices a page may pass; 0 keeps the snapshot's pixels.
    public static let maxDimensionChoices: Set<Int> = [0, 1280, 1920, 2560]
    public static let defaultFormat = WebImageFormat.webp

    /// What a capture covers. `"screen"` needs the Screen Recording
    /// permission the first time and can be declined — the handler then
    /// falls back to the host window, so a page always gets a picture.
    public enum Scope: String, Equatable, CaseIterable {
        case screen
        case page
    }

    /// Formats this build can encode. WebP only when libwebp is linked.
    public static func availableFormats() -> [String] {
        var formats = [WebImageFormat.webp, .jpeg, .png].filter { format in
            format == .webp ? WebPEncoding.isAvailable : WebImageTranscoder.isEncodingSupported(format)
        }
        if formats.isEmpty { formats = [.png] }
        return formats.map(\.rawValue)
    }

    /// Host-supplied annotation step. Receives the downsampled snapshot and
    /// must call back exactly once with the edited image, or `nil` when the
    /// user cancels. `nil` (the default) skips editing even when the page
    /// asked for it.
    ///
    /// Handlers are created per bridge, so hosts set the static
    /// `WebCaptureHandler.annotationEditor` once at startup; the instance
    /// property is a per-handler override used by tests.
    public static var annotationEditor: ((UIImage, @escaping (UIImage?) -> Void) -> Void)?
    public var annotationEditor: ((UIImage, @escaping (UIImage?) -> Void) -> Void)? {
        didSet { effectiveEditor = annotationEditor }
    }
    private var effectiveEditor: ((UIImage, @escaping (UIImage?) -> Void) -> Void)?
    /// The editor that also returns the typed notes (build 186). A host sets
    /// this **or** `annotationEditor`; when both exist the annotated one wins
    /// and a host that only ever knew the old callback keeps working.
    public static var annotatedEditor: ((UIImage, @escaping (WebCaptureAnnotation?) -> Void) -> Void)?
    public var annotatedEditor: ((UIImage, @escaping (WebCaptureAnnotation?) -> Void) -> Void)? {
        didSet { effectiveAnnotatedEditor = annotatedEditor }
    }
    private var effectiveAnnotatedEditor: ((UIImage, @escaping (WebCaptureAnnotation?) -> Void) -> Void)?
    var notesEditor: ((UIImage, @escaping (WebCaptureAnnotation?) -> Void) -> Void)? {
        effectiveAnnotatedEditor ?? Self.annotatedEditor
    }
    /// Composes the "notes under the picture" variant. A host that never sets
    /// it gets the framework default style (system fonts, light paper).
    public static var notesComposer: WebCaptureNotesComposer = WebCaptureNotesComposer(style: .default)
    var editor: ((UIImage, @escaping (UIImage?) -> Void) -> Void)? {
        effectiveEditor ?? Self.annotationEditor
    }

    // Injectable seams for tests.
    var store: WebBlobStore = .shared
    /// Stands in for `takeSnapshot`; the size it is handed is in points.
    var snapshot: ((WKWebView, CGSize, @escaping (Result<UIImage, Error>) -> Void) -> Void)?
    var scale: () -> CGFloat = { UIScreen.main.scale }
    /// Renders the host app's whole interface. Tests inject this seam.
    var screenCapture: ((@escaping (Result<UIImage, Error>) -> Void) -> Void)?
    var encode: ((CGImage, WebImageFormat, Double) throws -> Data) = defaultEncode

    private let lock = NSLock()
    private var scopeAppID: String?
    private let workQueue = DispatchQueue(label: "com.webbridgekit.media.capture", qos: .userInitiated)

    private var appID: String {
        lock.lock(); defer { lock.unlock() }
        return scopeAppID ?? "unmanaged"
    }

    // MARK: - Session

    public func htmlAppSessionDidChange(appID: String?) {
        lock.lock(); scopeAppID = appID; lock.unlock()
    }

    public func htmlAppSessionDidEnd(appID: String?) {
        lock.lock(); scopeAppID = nil; lock.unlock()
    }

    public func htmlAppCapabilityDidRevoke() {}

    // MARK: - Request

    public struct Request: Equatable {
        public let scope: Scope
        public let edit: Bool
        public let format: WebImageFormat
        public let quality: Double
        public let maxDimension: Int
        /// How the page wants the typed notes delivered (build 186). Only
        /// meaningful with `edit`; `edit: false` never produces notes.
        public let notes: WebCaptureNotesMode
        public var lossless: Bool { format == .png || (format == .webp && quality >= 1.0) }
        public init(scope: Scope = .page, edit: Bool, format: WebImageFormat, quality: Double, maxDimension: Int,
                    notes: WebCaptureNotesMode = .both) {
            self.scope = scope
            self.edit = edit
            self.format = format
            self.quality = quality
            self.maxDimension = maxDimension
            self.notes = notes
        }
    }

    /// Validates the JSON-shaped parameters; numbers may arrive as Int or Double.
    public static func parse(_ params: [String: Any]) -> Result<Request, WebMediaPickError> {
        var problems: [String] = []
        var edit = true
        if let raw = params["edit"] as? NSNumber { edit = raw.boolValue } else if params["edit"] != nil { problems.append("edit") }

        var scope = Scope.page
        if let raw = params["scope"] as? String {
            if let parsed = Scope(rawValue: raw.lowercased()) {
                scope = parsed
            } else {
                problems.append("scope")
            }
        } else if params["scope"] != nil {
            problems.append("scope")
        }

        var format = WebImageFormat.webp
        if let raw = params["format"] as? String {
            // HEIC has no receiver among chat uploaders and no lossless story
            // here, so it is not offered for captures.
            switch raw.lowercased() {
            case "webp": format = .webp
            case "jpeg", "jpg": format = .jpeg
            case "png": format = .png
            default: problems.append("format")
            }
        } else if params["format"] != nil { problems.append("format") }

        let quality = (params["quality"] as? NSNumber)?.doubleValue ?? 1.0
        if !(0...1).contains(quality) { problems.append("quality") }
        if format == .png, let given = params["quality"], quality < 1.0 { problems.append("quality") }

        let maxDimension = (params["maxDimension"] as? NSNumber)?.intValue ?? 0
        if !maxDimensionChoices.contains(maxDimension) { problems.append("maxDimension") }

        var notes = WebCaptureNotesMode.both
        if let raw = params["notes"] as? String {
            if let parsed = WebCaptureNotesMode(rawValue: raw.lowercased()) {
                notes = parsed
            } else {
                problems.append("notes")
            }
        } else if params["notes"] != nil {
            problems.append("notes")
        }

        guard problems.isEmpty else { return .failure(.invalidParams(problems)) }
        return .success(Request(scope: scope, edit: edit, format: format, quality: quality,
                                 maxDimension: maxDimension, notes: notes))
    }

    /// Point size to ask WebKit for.
    ///
    /// `WKSnapshotConfiguration.snapshotWidth` is in points and WebKit renders
    /// the snapshot at the view's backing scale. Handing it the view's points
    /// already multiplied by the scale came back scaled twice: nine times the
    /// area on a 3× screen (a 393×600pt panel produced 3537×5400). So the
    /// view's own points go in, and the native snapshot is `viewSize × scale`
    /// pixels. With `maxDimension` (pixels) the points shrink so the longest
    /// side comes out at or under it.
    public static func snapshotPointSize(viewSize: CGSize, scale: CGFloat, maxDimension: Int) -> CGSize {
        guard viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let backingScale = scale > 0 ? scale : 1
        let longestPixels = max(viewSize.width, viewSize.height) * backingScale
        guard maxDimension > 0, longestPixels > CGFloat(maxDimension) else { return viewSize }
        // Whole pixels first, then back to points: the snapshot is these
        // points times the scale, so the cap still holds after WebKit rounds.
        let width = cappedPixels(viewSize.width * backingScale, longestPixels: longestPixels, cap: maxDimension) / backingScale
        let height = cappedPixels(viewSize.height * backingScale, longestPixels: longestPixels, cap: maxDimension) / backingScale
        return CGSize(width: width, height: height)
    }

    /// `nativePixels` scaled so the longest side is exactly `cap`. The
    /// epsilon keeps an exact result from losing a pixel to rounding
    /// (1704 × 1280 / 1704 is 1279.9999999999998 in binary).
    private static func cappedPixels(_ nativePixels: CGFloat, longestPixels: CGFloat, cap: Int) -> CGFloat {
        max(1, (nativePixels * CGFloat(cap) / longestPixels + 0.000001).rounded(.down))
    }

    // MARK: - WebNativeAPI

    public override func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
        let params = body["params"] as? [String: Any] ?? body
        switch Self.parse(params) {
        case .failure(let error):
            completion(error.response)
        case .success(let request):
            start(request, completion: completion)
        }
    }

    private func start(_ request: Request, completion: @escaping (Any) -> Void) {
        if request.format == .webp, !WebPEncoding.isAvailable {
            completion(WebMediaPickError.encodeUnsupported("webp").response)
            return
        }
        runOnMainThread {
            let appID = self.appID
            let taskID = UUID().uuidString
            switch request.scope {
            case .screen:
                self.startScreen(request: request, appID: appID, taskID: taskID, completion: completion)
            case .page:
                guard let webView = self.webView, webView.bounds.width > 0, webView.bounds.height > 0 else {
                    completion(WebMediaPickError.sourceUnavailable.response)
                    return
                }
                let pointSize = Self.snapshotPointSize(
                    viewSize: webView.bounds.size, scale: self.scale(), maxDimension: request.maxDimension
                )
                let takeSnapshot = self.snapshot ?? Self.takeSnapshot
                takeSnapshot(webView, pointSize) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure:
                        completion(WebMediaPickError.decodeFailed.response)
                    case .success(let image):
                        self.finish(image: image, request: request, appID: appID, taskID: taskID, completion: completion)
                    }
                }
            }
        }
    }

    /// The host app's whole interface; ends on the main thread.
    private func startScreen(
        request: Request, appID: String, taskID: String, completion: @escaping (Any) -> Void
    ) {
        let capture = screenCapture ?? Self.captureDeviceFrame
        capture { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let image):
                self.finish(image: image, request: request, appID: appID, taskID: taskID, completion: completion)
            case .failure:
                completion(WebMediaPickError.sourceUnavailable.response)
            }
        }
    }

    // MARK: - Device screen

    private struct AppScreenUnavailable: Error {}

    /// Renders every visible window of the active scene into one picture at
    /// the screen's native scale, bottom-up by window level, so the caller
    /// gets the app's full interface. The system status bar is drawn by the
    /// OS and is not part of any app window.
    static func captureDeviceFrame(completion: @escaping (Result<UIImage, Error>) -> Void) {
        DispatchQueue.main.async {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
                ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                let base = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else {
                completion(.failure(AppScreenUnavailable()))
                return
            }
            let format = UIGraphicsImageRendererFormat()
            format.scale = base.screen.scale
            format.opaque = true
            let image = UIGraphicsImageRenderer(bounds: base.bounds, format: format).image { context in
                context.cgContext.setFillColor(UIColor.black.cgColor)
                context.fill(base.bounds)
                for window in scene.windows where !window.isHidden {
                    window.layer.render(in: context.cgContext)
                }
            }
            completion(.success(image))
        }
    }

    private func finish(
        image: UIImage, request: Request, appID: String, taskID: String,
        completion: @escaping (Any) -> Void
    ) {
        let edit = request.edit
        let composer = Self.notesComposer
        let notesMode = request.notes
        // Everything below runs once, on the work queue, then hands the
        // payload to the main thread. The three blobs share one task so they
        // expire together.
        let deliver: (UIImage, [WebCaptureNote], UIImage?) -> Void = { marked, notes, original in
            self.workQueue.async {
                do {
                    let main = try self.stage(marked, request: request, appID: appID, taskID: taskID, suffix: "screenshot")
                    var payload = main
                    var stagedOriginal: UIImage?
                    switch notesMode {
                    case .both, .image:
                        payload["notes"] = notes.map { ["index": $0.index, "text": $0.text,
                                                         "x": Self.rounded($0.x), "y": Self.rounded($0.y)] }
                        if let merged = composer.compose(marked, notes: notes) {
                            payload["merged"] = try self.stage(merged, request: request, appID: appID, taskID: taskID,
                                                               suffix: "screenshot-notes")
                        } else {
                            payload["merged"] = NSNull()
                        }
                        stagedOriginal = original
                    case .separate:
                        payload["notes"] = notes.map { ["index": $0.index, "text": $0.text,
                                                         "x": Self.rounded($0.x), "y": Self.rounded($0.y)] }
                        payload["merged"] = NSNull()
                        stagedOriginal = original
                    case .none:
                        // The numbers stay on the picture; no text leaves.
                        payload["notes"] = [Any]()
                        payload["merged"] = NSNull()
                    }
                    if let stagedOriginal {
                        payload["original"] = try self.stage(stagedOriginal, request: request, appID: appID, taskID: taskID,
                                                              suffix: "screenshot-original")
                    } else {
                        payload["original"] = NSNull()
                    }
                    DispatchQueue.main.async { completion(payload) }
                } catch let error as WebMediaPickError {
                    DispatchQueue.main.async { completion(error.response) }
                } catch {
                    DispatchQueue.main.async { completion(WebMediaPickError.io(error.localizedDescription).response) }
                }
            }
        }

        runOnMainThread {
            if edit, let annotated = self.notesEditor {
                annotated(image) { result in
                    guard let result else { completion(["status": "cancelled"]); return }
                    deliver(result.image, result.spokenNotes, result.original)
                }
            } else if edit, let editor = self.editor {
                editor(image) { edited in
                    guard let edited else { completion(["status": "cancelled"]); return }
                    deliver(edited, [], nil)
                }
            } else {
                deliver(image, [], nil)
            }
        }
    }

    /// Encodes one picture and stages it; the receipt is what the page sees.
    private func stage(
        _ image: UIImage, request: Request, appID: String, taskID: String, suffix: String
    ) throws -> [String: Any] {
        guard let cgImage = image.cgImage else { throw WebMediaPickError.decodeFailed }
        let data = try self.encode(cgImage, request.format, request.quality)
        let blob = try self.store.stage(
            appID: appID, taskID: taskID, data: data,
            fileExtension: request.format.fileExtension, mimeType: request.format.mimeType
        )
        return [
            "id": blob.id,
            "url": store.url(for: blob).absoluteString,
            "name": "\(suffix).\(request.format.fileExtension)",
            "mime": blob.mimeType,
            "size": blob.size,
            "width": cgImage.width,
            "height": cgImage.height,
            "format": request.format.rawValue,
            "lossless": request.lossless,
            "expiresAt": Int64(blob.expiresAt.timeIntervalSince1970 * 1000)
        ]
    }


    /// Four decimals is a tenth of a point on a 1170-pixel picture.
    private static func rounded(_ value: CGFloat) -> Double {
        (Double(value) * 10_000).rounded() / 10_000
    }

    // MARK: - Snapshot

    /// `pointSize` is in view points; WebKit renders it at the backing scale.
    static func takeSnapshot(
        _ webView: WKWebView, _ pointSize: CGSize, completion: @escaping (Result<UIImage, Error>) -> Void
    ) {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        configuration.snapshotWidth = NSNumber(value: Double(pointSize.width))
        configuration.afterScreenUpdates = true
        webView.takeSnapshot(with: configuration) { image, error in
            if let image { completion(.success(image)) } else { completion(.failure(error ?? WebMediaPickError.decodeFailed)) }
        }
    }

    private static func defaultEncode(_ image: CGImage, _ format: WebImageFormat, _ quality: Double) throws -> Data {
        if format == .webp { return try WebPEncoding.encode(image, options: .init(quality: quality)) }
        var options = WebImageTranscodeOptions.default
        options = WebImageTranscodeOptions(
            quality: quality, maxDimension: 0, format: format, stripLocation: true, keepExif: false
        )
        return try WebImageTranscoder.transcode(image: UIImage(cgImage: image), options: options).data
    }
}
