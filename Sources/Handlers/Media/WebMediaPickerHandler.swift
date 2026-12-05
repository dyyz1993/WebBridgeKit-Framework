//
//  WebMediaPickerHandler.swift
//  WebBridgeKit
//
//  `pickImage`: native photo picker/camera with on-device downsampling and
//  encoding. Results are handed to the page as short-lived `wbk-blob://` URLs
//  instead of base64, so large photos never pass through the JS heap.
//

import AVFoundation
import Foundation
import PhotosUI
import UIKit

public final class WebMediaPickerHandler: BaseWebNativeHandler,
    HTMLAppCapabilityRevocationHandling, HTMLAppSessionScopedHandling {
    public static let action = "pickImage"
    public static let maximumCount = 9
    static let progressEvent = "onPickImageProgress"

    // Injectable seams for tests.
    var store: WebBlobStore = .shared
    var presenter: ((UIViewController) -> Void)?
    var fileTranscoder: (URL, WebImageTranscodeOptions) throws -> WebImageOutput = WebImageTranscoder.transcode(fileURL:options:)
    var imageTranscoder: (UIImage, WebImageTranscodeOptions) throws -> WebImageOutput = WebImageTranscoder.transcode(image:options:)
    var isCameraAvailable: () -> Bool = { UIImagePickerController.isSourceTypeAvailable(.camera) }
    var cameraAuthorization: () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .video) }
    var requestCameraAccess: (@escaping (Bool) -> Void) -> Void = { AVCaptureDevice.requestAccess(for: .video, completionHandler: $0) }
    var supportsEncoding: (WebImageFormat) -> Bool = WebImageTranscoder.isEncodingSupported

    private let lock = NSLock()
    private var tasks: [String: PickTask] = [:]
    private var scopeAppID: String?
    private let workQueue = DispatchQueue(label: "com.webbridgekit.media.pick", qos: .userInitiated)

    /// The app whose session owns the blobs; "unmanaged" outside a session.
    private var appID: String {
        lock.lock(); defer { lock.unlock() }
        return scopeAppID ?? "unmanaged"
    }

    // MARK: - WebNativeAPI

    public override func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
        let params = body["params"] as? [String: Any] ?? body
        if params["action"] as? String == "cancel" {
            cancel(taskID: params["taskId"] as? String, completion: completion)
            return
        }
        switch Self.parse(params) {
        case .failure(let error):
            reject(error, completion: completion)
        case .success(let request):
            start(request, completion: completion)
        }
    }

    struct Request: Equatable {
        enum Source: String { case camera, library }
        let source: Source
        let maxCount: Int
        let options: WebImageTranscodeOptions
    }

    /// Validates the JSON-shaped parameters; numbers may arrive as Int or Double.
    static func parse(_ params: [String: Any]) -> Result<Request, WebMediaPickError> {
        var source = Request.Source.library
        var problems: [String] = []
        if let raw = params["source"] as? String {
            guard let parsed = Request.Source(rawValue: raw) else {
                return .failure(.invalidParams(["source"]))
            }
            source = parsed
        } else if params["source"] != nil {
            problems.append("source")
        }
        let maxCount = (params["maxCount"] as? NSNumber)?.intValue ?? 1
        if maxCount > maximumCount { return .failure(.tooMany(maximumCount)) }
        if maxCount < 1 { problems.append("maxCount") }
        var options = WebImageTranscodeOptions.default
        switch WebImageTranscodeOptions.parse(params) {
        case .failure(.invalidParams(let fields)): problems += fields
        case .failure(let error): return .failure(error)
        case .success(let parsed): options = parsed
        }
        guard problems.isEmpty else { return .failure(.invalidParams(problems)) }
        return .success(Request(source: source, maxCount: source == .camera ? 1 : maxCount, options: options))
    }

    /// Error payloads are returned as-is so the page sees the stable `code`
    /// and `error` name at the top level, like `rejectPermissionDenied`.
    private func reject(_ error: WebMediaPickError, completion: @escaping (Any) -> Void) {
        completion(error.response)
    }

    // MARK: - Starting

    private func start(_ request: Request, completion: @escaping (Any) -> Void) {
        if request.source == .camera, !isCameraAvailable() {
            reject(.sourceUnavailable, completion: completion)
            return
        }
        guard supportsEncoding(request.options.format) else {
            reject(.encodeUnsupported(request.options.format.rawValue), completion: completion)
            return
        }
        runOnMainThread {
            let task = PickTask(id: UUID().uuidString, appID: self.appID, request: request, completion: completion)
            self.lock.lock()
            self.tasks[task.id] = task
            self.lock.unlock()
            switch request.source {
            case .library: self.presentLibrary(task)
            case .camera: self.presentCamera(task)
            }
        }
    }

    private func presentLibrary(_ task: PickTask) {
        // No `photoLibrary:` argument on purpose. Passing `PHPhotoLibrary.shared()`
        // makes the picker touch PhotoKit, and TCC kills a host that ships without
        // NSPhotoLibraryUsageDescription (Drel's Store build) on first use.
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = task.request.maxCount
        configuration.filter = .images
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        let coordinator = WebMediaPickerCoordinator(task: task, handler: self)
        picker.delegate = coordinator
        task.coordinator = coordinator
        task.presented = picker
        present(picker, task: task)
    }

    private func presentCamera(_ task: PickTask) {
        switch cameraAuthorization() {
        case .denied, .restricted:
            finish(task, result: WebMediaPickError.permissionDenied("camera").response)
        case .notDetermined:
            requestCameraAccess { [weak self] granted in
                self?.runOnMainThread {
                    guard let self else { return }
                    if granted { self.presentCameraAuthorized(task) } else {
                        self.finish(task, result: WebMediaPickError.permissionDenied("camera").response)
                    }
                }
            }
        default:
            presentCameraAuthorized(task)
        }
    }

    private func presentCameraAuthorized(_ task: PickTask) {
        guard isCameraAvailable() else {
            finish(task, result: WebMediaPickError.sourceUnavailable.response)
            return
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        let coordinator = WebMediaPickerCoordinator(task: task, handler: self)
        picker.delegate = coordinator
        task.coordinator = coordinator
        task.presented = picker
        present(picker, task: task)
    }

    private func present(_ picker: UIViewController, task: PickTask) {
        if let presenter {
            presenter(picker)
        } else if let top = topViewController {
            top.present(picker, animated: true)
        } else {
            finish(task, result: WebMediaPickError.io("no presenter").response)
        }
    }

    // MARK: - Cancel / lifecycle

    private func cancel(taskID: String?, completion: @escaping (Any) -> Void) {
        runOnMainThread {
            guard let taskID, let task = self.tasks[taskID] else {
                self.resolve(["taskId": taskID ?? "", "status": "idle"], completion: completion)
                return
            }
            self.lock.lock()
            self.tasks[taskID] = nil
            self.lock.unlock()
            task.isCancelled = true
            task.presented?.dismiss(animated: true)
            self.store.removeTask(appID: task.appID, taskID: task.id)
            task.finish(WebMediaPickError.cancelled.response) { payload in
                task.takeCompletion()?(payload)
            }
            self.resolve(["taskId": task.id, "status": "cancelled"], completion: completion)
        }
    }

    public func htmlAppCapabilityDidRevoke() {
        runOnMainThread { self.cancelAll() }
    }

    public func htmlAppSessionDidEnd(appID: String?) {
        runOnMainThread {
            self.cancelAll()
            self.store.removeSession(appID: appID ?? self.appID)
            self.lock.lock()
            self.scopeAppID = nil
            self.lock.unlock()
        }
    }

    public func htmlAppSessionDidChange(appID: String?) {
        lock.lock()
        scopeAppID = appID
        lock.unlock()
    }

    private func cancelAll() {
        lock.lock()
        let pending = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for task in pending {
            task.isCancelled = true
            task.presented?.dismiss(animated: true)
            store.removeTask(appID: task.appID, taskID: task.id)
            task.finish(WebMediaPickError.cancelled.response) { payload in
                task.takeCompletion()?(payload)
            }
        }
    }

    // MARK: - Results (called by the coordinator on the main queue)

    func userCancelled(_ task: PickTask) {
        finish(task, result: ["taskId": task.id, "cancelled": true, "files": []])
    }

    /// Library path: original files copied out of the picker's temp area.
    func pickedFiles(_ task: PickTask, originals: [(url: URL, typeIdentifier: String)]) {
        progress(task, index: 0, total: originals.count, phase: "picking")
        workQueue.async { [weak self] in
            guard let self else { return }
            var files: [[String: Any]] = []
            for (index, original) in originals.enumerated() {
                if task.isCancelled { break }
                self.progress(task, index: index, total: originals.count, phase: "compressing")
                do {
                    let output = try autoreleasepool { try self.fileTranscoder(original.url, task.request.options) }
                    let blob = try self.store.stage(
                        appID: task.appID, taskID: task.id, data: output.data,
                        fileExtension: output.format.fileExtension, mimeType: output.format.mimeType
                    )
                    files.append(Self.describe(blob, output: output, store: self.store))
                } catch {
                    self.cleanup(originals: originals)
                    self.fail(task, error: error)
                    return
                }
                self.progress(task, index: index, total: originals.count, phase: "done")
            }
            self.cleanup(originals: originals)
            if task.isCancelled {
                self.store.removeTask(appID: task.appID, taskID: task.id)
                self.finish(task, result: WebMediaPickError.cancelled.response)
            } else {
                self.finish(task, result: ["taskId": task.id, "files": files])
            }
        }
    }

    /// Camera path: a single already-decoded image.
    func capturedImage(_ task: PickTask, image: UIImage) {
        progress(task, index: 0, total: 1, phase: "compressing")
        workQueue.async { [weak self] in
            guard let self else { return }
            do {
                let output = try autoreleasepool { try self.imageTranscoder(image, task.request.options) }
                let blob = try self.store.stage(
                    appID: task.appID, taskID: task.id, data: output.data,
                    fileExtension: output.format.fileExtension, mimeType: output.format.mimeType
                )
                self.progress(task, index: 0, total: 1, phase: "done")
                self.finish(task, result: ["taskId": task.id, "files": [Self.describe(blob, output: output, store: self.store)]])
            } catch {
                self.fail(task, error: error)
            }
        }
    }

    private func fail(_ task: PickTask, error: Error) {
        let payload: [String: Any]
        switch error {
        case let pickError as WebMediaPickError: payload = pickError.response
        case WebBlobStoreError.full: payload = WebMediaPickError.storeFull.response
        default: payload = WebMediaPickError.io(error.localizedDescription).response
        }
        store.removeTask(appID: task.appID, taskID: task.id)
        finish(task, result: payload)
    }

    /// Resolves at most once, always on the main queue, then forgets the task.
    /// Error payloads (they carry `success: false`) go back verbatim so the
    /// page sees `code`/`error`; success payloads are wrapped by `resolve`.
    func finish(_ task: PickTask, result: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.tasks[task.id] = nil
            self.lock.unlock()
            task.finish(result) { [weak self] payload in
                guard let completion = task.takeCompletion() else { return }
                if payload["success"] == nil { self?.resolve(payload, completion: completion) }
                else { completion(payload) }
            }
        }
    }

    private func progress(_ task: PickTask, index: Int, total: Int, phase: String) {
        sendEventToJS(event: Self.progressEvent, data: [
            "taskId": task.id, "index": index, "total": total, "phase": phase
        ])
    }

    private func cleanup(originals: [(url: URL, typeIdentifier: String)]) {
        let directories = Set(originals.map { $0.url.deletingLastPathComponent() })
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
    }

    static func describe(_ blob: WebBlobFile, output: WebImageOutput, store: WebBlobStore) -> [String: Any] {
        [
            "id": blob.id, "url": store.url(for: blob).absoluteString, "name": blob.fileName,
            "mime": blob.mimeType, "size": blob.size, "width": output.width, "height": output.height,
            "bytesOriginal": output.bytesOriginal,
            "expiresAt": Int64(blob.expiresAt.timeIntervalSince1970 * 1000)
        ]
    }
}

/// One in-flight pick. The handler owns it until it finishes exactly once.
final class PickTask {
    let id: String
    let appID: String
    let request: WebMediaPickerHandler.Request
    private var completion: ((Any) -> Void)?
    private let lock = NSLock()
    private var finished = false
    var isCancelled = false
    weak var presented: UIViewController?
    var coordinator: WebMediaPickerCoordinator?

    init(id: String, appID: String, request: WebMediaPickerHandler.Request, completion: @escaping (Any) -> Void) {
        self.id = id
        self.appID = appID
        self.request = request
        self.completion = completion
    }

    /// Runs `completion` with the result the first time only.
    func finish(_ result: [String: Any], resolve: @escaping ([String: Any]) -> Void) {
        lock.lock()
        let first = !finished
        finished = true
        lock.unlock()
        if first { resolve(result) }
    }

    func takeCompletion() -> ((Any) -> Void)? {
        lock.lock(); defer { lock.unlock() }
        let taken = completion
        completion = nil
        return taken
    }
}
