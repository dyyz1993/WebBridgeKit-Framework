//
//  WebMediaPickerCoordinator.swift
//  WebBridgeKit
//
//  Keeps the picker delegates alive for one pick and copies picked originals
//  out of the system's temporary area before the callbacks return.
//

import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

final class WebMediaPickerCoordinator: NSObject, PHPickerViewControllerDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private let task: PickTask
    private weak var handler: WebMediaPickerHandler?
    private let lock = NSLock()
    private var pendingCopies = 0
    private var copyFailed = false
    private var originals: [(url: URL, typeIdentifier: String)] = []

    init(task: PickTask, handler: WebMediaPickerHandler) {
        self.task = task
        self.handler = handler
    }

    // MARK: - PHPicker (library)

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let handler else { return }
        guard !results.isEmpty else {
            picker.dismiss(animated: true) { handler.userCancelled(self.task) }
            return
        }
        lock.lock()
        pendingCopies = results.count
        lock.unlock()
        picker.dismiss(animated: true)
        for result in results {
            let provider = result.itemProvider
            let typeIdentifier = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
                ? UTType.image.identifier : UTType.heic.identifier
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
                guard let self else { return }
                defer { self.copyFinished() }
                guard let url else {
                    self.lock.lock(); self.copyFailed = true; self.lock.unlock()
                    return
                }
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("wbk-pick-\(self.task.id)", isDirectory: true)
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let destination = directory.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension)")
                do {
                    try FileManager.default.copyItem(at: url, to: destination)
                    self.lock.lock()
                    self.originals.append((destination, typeIdentifier))
                    self.lock.unlock()
                } catch {
                    self.lock.lock(); self.copyFailed = true; self.lock.unlock()
                }
            }
        }
    }

    private func copyFinished() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let handler = self.handler else { return }
            self.lock.lock()
            self.pendingCopies -= 1
            let done = self.pendingCopies <= 0
            let failed = self.copyFailed
            let copied = self.originals
            self.lock.unlock()
            guard done else { return }
            if copied.isEmpty {
                let result = failed
                    ? WebMediaPickError.io("copy failed").response
                    : WebMediaPickError.decodeFailed.response
                handler.finish(self.task, result: result)
            } else {
                handler.pickedFiles(self.task, originals: copied)
            }
        }
    }

    // MARK: - UIImagePickerController (camera)

    func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        guard let handler else { return }
        picker.dismiss(animated: true)
        if let image = info[.originalImage] as? UIImage {
            handler.capturedImage(task, image: image)
        } else {
            handler.finish(task, result: WebMediaPickError.decodeFailed.response)
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        guard let handler else { return }
        picker.dismiss(animated: true) { handler.userCancelled(self.task) }
    }
}
