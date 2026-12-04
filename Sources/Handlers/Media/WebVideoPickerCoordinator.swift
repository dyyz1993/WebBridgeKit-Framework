//
//  WebVideoPickerCoordinator.swift
//  WebBridgeKit
//

import Foundation
import PhotosUI
import UIKit
import UniformTypeIdentifiers

final class WebVideoPickerCoordinator: NSObject, PHPickerViewControllerDelegate {
    private let task: VideoPickTask
    private weak var handler: WebVideoPickerHandler?

    init(task: VideoPickTask, handler: WebVideoPickerHandler) {
        self.task = task
        self.handler = handler
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let handler else { return }
        guard let result = results.first else {
            picker.dismiss(animated: true) { handler.userCancelled(self.task) }
            return
        }
        picker.dismiss(animated: true)

        let provider = result.itemProvider
        let typeIdentifier: String
        if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
            typeIdentifier = UTType.movie.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.mpeg4Movie.identifier) {
            typeIdentifier = UTType.mpeg4Movie.identifier
        } else if provider.hasItemConformingToTypeIdentifier(UTType.quickTimeMovie.identifier) {
            typeIdentifier = UTType.quickTimeMovie.identifier
        } else {
            handler.finish(task, result: WebVideoPickError.decodeFailed.response)
            return
        }

        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            guard let self else { return }
            guard let url else {
                DispatchQueue.main.async {
                    self.handler?.finish(self.task, result: WebVideoPickError.io("copy failed").response)
                }
                return
            }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("wbk-video-pick-\(self.task.id)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent("\(UUID().uuidString).\(url.pathExtension)")
            do {
                try FileManager.default.copyItem(at: url, to: destination)
                DispatchQueue.main.async {
                    self.handler?.pickedFile(self.task, url: destination)
                }
            } catch {
                DispatchQueue.main.async {
                    self.handler?.finish(self.task, result: WebVideoPickError.io(error.localizedDescription).response)
                }
            }
        }
    }
}
