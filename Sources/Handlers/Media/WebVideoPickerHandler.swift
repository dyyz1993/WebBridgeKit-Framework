//
//  WebVideoPickerHandler.swift
//  WebBridgeKit
//
//  `pickVideo`: native video selection with on-device export.
//  The result is a short-lived `wbk-blob://` URL, never a base64 payload.
//

import AVFoundation
import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

public final class WebVideoPickerHandler: BaseWebNativeHandler,
    HTMLAppCapabilityRevocationHandling, HTMLAppSessionScopedHandling {
    public static let action = "pickVideo"
    public static let maximumCount = 1
    static let progressEvent = "onPickVideoProgress"

    var store: WebBlobStore = .shared
    var presenter: ((UIViewController) -> Void)?
    var isExportSupported: (URL) -> Bool = { url in
        AVAssetExportSession(
            asset: AVURLAsset(url: url),
            presetName: AVAssetExportPresetHighestQuality
        ) != nil
    }

    private let lock = NSLock()
    private var tasks: [String: VideoPickTask] = [:]
    private var scopeAppID: String?
    private let workQueue = DispatchQueue(label: "com.webbridgekit.video.pick", qos: .userInitiated)

    private var appID: String {
        lock.lock(); defer { lock.unlock() }
        return scopeAppID ?? "unmanaged"
    }

    public override func handle(body: [String: Any], completion: @escaping (Any) -> Void) {
        let params = body["params"] as? [String: Any] ?? body
        if params["action"] as? String == "cancel" {
            cancel(taskID: params["taskId"] as? String, completion: completion)
            return
        }
        switch Self.parse(params) {
        case .failure(let error):
            completion(error.response)
        case .success(let request):
            start(request, completion: completion)
        }
    }

    struct Request: Equatable {
        let options: WebVideoTranscodeOptions
    }

    static func parse(_ params: [String: Any]) -> Result<Request, WebVideoPickError> {
        var problems: [String] = []
        if let raw = params["source"] as? String {
            guard raw == "library" else { return .failure(.invalidParams(["source"])) }
        } else if params["source"] != nil {
            problems.append("source")
        }
        let maxCount = (params["maxCount"] as? NSNumber)?.intValue ?? 1
        if maxCount != maximumCount { problems.append("maxCount") }

        switch WebVideoTranscodeOptions.parse(params) {
        case .failure(.invalidParams(let fields)):
            problems += fields
            return .failure(.invalidParams(problems))
        case .failure(let error):
            return .failure(error)
        case .success(let options):
            guard problems.isEmpty else { return .failure(.invalidParams(problems)) }
            return .success(Request(options: options))
        }
    }

    private func start(_ request: Request, completion: @escaping (Any) -> Void) {
        runOnMainThread {
            let task = VideoPickTask(
                id: UUID().uuidString,
                appID: self.appID,
                request: request,
                completion: completion
            )
            self.lock.lock()
            self.tasks[task.id] = task
            self.lock.unlock()
            self.presentLibrary(task)
        }
    }

    private func presentLibrary(_ task: VideoPickTask) {
        // No `photoLibrary:` argument: see WebMediaPickerHandler.presentLibrary.
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = 1
        configuration.filter = .videos
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        let coordinator = WebVideoPickerCoordinator(task: task, handler: self)
        picker.delegate = coordinator
        task.coordinator = coordinator
        task.presented = picker
        present(picker, task: task)
    }

    private func present(_ picker: UIViewController, task: VideoPickTask) {
        if let presenter {
            presenter(picker)
        } else if let top = topViewController {
            top.present(picker, animated: true)
        } else {
            finish(task, result: WebVideoPickError.io("no presenter").response)
        }
    }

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
            task.exportSession?.cancelExport()
            task.presented?.dismiss(animated: true)
            self.store.removeTask(appID: task.appID, taskID: task.id)
            task.finish(WebVideoPickError.cancelled.response) { payload in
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
            task.exportSession?.cancelExport()
            task.presented?.dismiss(animated: true)
            store.removeTask(appID: task.appID, taskID: task.id)
            task.finish(WebVideoPickError.cancelled.response) { payload in
                task.takeCompletion()?(payload)
            }
        }
    }

    func userCancelled(_ task: VideoPickTask) {
        finish(task, result: ["taskId": task.id, "cancelled": true, "files": []])
    }

    func pickedFile(_ task: VideoPickTask, url: URL) {
        progress(task, phase: "picking", progress: 0)
        workQueue.async { [weak self] in
            guard let self else { return }
            self.export(task: task, sourceURL: url)
        }
    }

    private func export(task: VideoPickTask, sourceURL: URL) {
        guard isExportSupported(sourceURL) else {
            fail(task, error: WebVideoPickError.encodeUnsupported("mp4"))
            return
        }

        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            fail(task, error: WebVideoPickError.decodeFailed)
            return
        }

        let options = task.request.options
        guard let exportSession = AVAssetExportSession(
            asset: asset,
            presetName: options.preset.avPresetName
        ) else {
            fail(task, error: WebVideoPickError.encodeUnsupported("mp4"))
            return
        }

        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wbk-video-\(task.id)-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: outputURL)

        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true
        if let maxFPS = options.maxFPS {
            let composition = AVMutableVideoComposition()
            composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(maxFPS))
            exportSession.videoComposition = composition
        }

        if options.trimStart != nil || options.trimDuration != nil {
            let start = CMTime(seconds: options.trimStart ?? 0, preferredTimescale: 600)
            let duration = CMTime(
                seconds: options.trimDuration ?? max(0, asset.duration.seconds - start.seconds),
                preferredTimescale: 600
            )
            exportSession.timeRange = CMTimeRange(start: start, duration: duration)
        }

        task.exportSession = exportSession
        startProgressTimer(task: task, session: exportSession)

        exportSession.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                task.progressTimer?.invalidate()
                task.progressTimer = nil

                if task.isCancelled {
                    try? FileManager.default.removeItem(at: outputURL)
                    self.store.removeTask(appID: task.appID, taskID: task.id)
                    self.finish(task, result: WebVideoPickError.cancelled.response)
                    return
                }

                switch exportSession.status {
                case .completed:
                    self.stageResult(
                        task: task,
                        sourceURL: sourceURL,
                        outputURL: outputURL,
                        videoTrack: videoTrack
                    )
                case .failed:
                    let underlying = exportSession.error?.localizedDescription ?? "export failed"
                    try? FileManager.default.removeItem(at: outputURL)
                    self.fail(task, error: WebVideoPickError.exportFailed(underlying))
                case .cancelled:
                    try? FileManager.default.removeItem(at: outputURL)
                    self.store.removeTask(appID: task.appID, taskID: task.id)
                    self.finish(task, result: WebVideoPickError.cancelled.response)
                default:
                    try? FileManager.default.removeItem(at: outputURL)
                    self.fail(task, error: WebVideoPickError.exportFailed("unexpected export status"))
                }
            }
        }
    }

    private func startProgressTimer(task: VideoPickTask, session: AVAssetExportSession) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            task.progressTimer?.invalidate()
            task.progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.progress(task, phase: "exporting", progress: session.progress)
            }
        }
    }

    private func stageResult(
        task: VideoPickTask,
        sourceURL: URL,
        outputURL: URL,
        videoTrack: AVAssetTrack
    ) {
        defer {
            try? FileManager.default.removeItem(at: outputURL)
            try? FileManager.default.removeItem(at: sourceURL)
        }
        do {
            let blob = try store.stageFile(
                at: outputURL,
                appID: task.appID,
                taskID: task.id,
                fileExtension: "mp4",
                mimeType: "video/mp4"
            )
            let outputAsset = AVURLAsset(url: blob.url)
            let outputTrack = outputAsset.tracks(withMediaType: .video).first
            let transformedSize = videoTrack.naturalSize.applying(videoTrack.preferredTransform)
            let width = Int(abs(transformedSize.width))
            let height = Int(abs(transformedSize.height))
            let fps = outputTrack?.nominalFrameRate ?? videoTrack.nominalFrameRate
            let duration = outputAsset.duration.seconds
            let bytesOriginal = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
            let payload: [String: Any] = [
                "taskId": task.id,
                "files": [[
                    "id": blob.id,
                    "url": store.url(for: blob).absoluteString,
                    "name": blob.fileName,
                    "mime": blob.mimeType,
                    "size": blob.size,
                    "duration": duration,
                    "width": width,
                    "height": height,
                    "fps": fps,
                    "bytesOriginal": bytesOriginal,
                    "expiresAt": Int64(blob.expiresAt.timeIntervalSince1970 * 1000)
                ]]
            ]
            progress(task, phase: "done", progress: 1)
            finish(task, result: payload)
        } catch {
            fail(task, error: error)
        }
    }

    private func fail(_ task: VideoPickTask, error: Error) {
        let payload: [String: Any]
        switch error {
        case let pickError as WebVideoPickError:
            payload = pickError.response
        case WebBlobStoreError.full:
            payload = WebVideoPickError.storeFull.response
        default:
            payload = WebVideoPickError.io(error.localizedDescription).response
        }
        store.removeTask(appID: task.appID, taskID: task.id)
        finish(task, result: payload)
    }

    func finish(_ task: VideoPickTask, result: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.tasks[task.id] = nil
            self.lock.unlock()
            task.finish(result) { [weak self] payload in
                guard let completion = task.takeCompletion() else { return }
                if payload["success"] == nil {
                    self?.resolve(payload, completion: completion)
                } else {
                    completion(payload)
                }
            }
        }
    }

    private func progress(_ task: VideoPickTask, phase: String, progress: Float) {
        sendEventToJS(event: Self.progressEvent, data: [
            "taskId": task.id,
            "phase": phase,
            "progress": progress
        ])
    }
}

final class VideoPickTask {
    let id: String
    let appID: String
    let request: WebVideoPickerHandler.Request
    private var completion: ((Any) -> Void)?
    private let lock = NSLock()
    private var finished = false
    var isCancelled = false
    weak var presented: UIViewController?
    var coordinator: WebVideoPickerCoordinator?
    var exportSession: AVAssetExportSession?
    var progressTimer: Timer?

    init(
        id: String,
        appID: String,
        request: WebVideoPickerHandler.Request,
        completion: @escaping (Any) -> Void
    ) {
        self.id = id
        self.appID = appID
        self.request = request
        self.completion = completion
    }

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
