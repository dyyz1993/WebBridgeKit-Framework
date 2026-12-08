//
//  WebCaptureAnnotation.swift
//  WebBridgeKit
//

import CoreGraphics
import UIKit

/// What a host annotation step hands back to `captureScreenshot`: the marked
/// picture plus the numbered notes the user typed beside it.
///
/// The notes are the point of the second iteration of the editor (Drel build
/// 186, 2026-12-08): a page that gets a picture with ①②③ on it and the text
/// for each number can read the text instead of guessing at pixels.
public struct WebCaptureNote: Equatable, Sendable {
    /// 1…10, the number printed on the picture.
    public let index: Int
    /// What the user wrote. Already trimmed; an empty string means "number
    /// only" — the editor still returns the note so the page can see the
    /// marker, and `WebCaptureAnnotation.payloadNotes` drops it.
    public let text: String
    /// Where the number sits, relative to the picture: 0…1 from the top-left.
    public let x: CGFloat
    public let y: CGFloat

    public init(index: Int, text: String, x: CGFloat, y: CGFloat) {
        self.index = index
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }


    /// The same note from a point on the picture (the editor's coordinate
    /// space): the centre of the number, in the picture's own points.
    public init(index: Int, text: String, center: CGPoint, imageSize: CGSize) {
        let x = imageSize.width > 0 ? center.x / imageSize.width : 0
        let y = imageSize.height > 0 ? center.y / imageSize.height : 0
        self.init(index: index, text: text, x: x, y: y)
    }
}

/// The editor's answer. `finish(nil)` stays "the user cancelled".
public struct WebCaptureAnnotation {
    /// The picture with every mark (numbers, strokes, frames, mosaic, typed
    /// text) baked in. This is what `url` points at, as before.
    public let image: UIImage
    /// The notes the user typed, or typed and then cleared. Sorted by index.
    public let notes: [WebCaptureNote]
    /// The picture before any mark, for a page that wants to forward the
    /// clean screenshot. Optional: an editor may not keep one.
    public let original: UIImage?

    public init(image: UIImage, notes: [WebCaptureNote], original: UIImage? = nil) {
        self.image = image
        self.notes = notes.sorted { $0.index < $1.index }
        self.original = original
    }

    /// Only the notes that say something — an empty one never reaches the
    /// page as `"text": ""`.
    public var spokenNotes: [WebCaptureNote] { notes.filter { !$0.text.isEmpty } }
}

/// How the page wants the notes delivered alongside the picture.
public enum WebCaptureNotesMode: String, Sendable, CaseIterable {
    /// The composed picture (notes under the screenshot) *and* the structured
    /// notes. The default: the page picks what it needs.
    case both
    /// Only the composed picture.
    case image
    /// Only the structured notes.
    case separate
    /// Neither: the picture keeps its numbers, no note text leaves the app.
    case none
}
