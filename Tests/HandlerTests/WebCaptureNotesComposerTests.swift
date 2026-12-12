import XCTest
import UIKit
@testable import WebBridgeKit

/// The "notes under the picture" variant of `captureScreenshot` (build 186).
/// Pure drawing: the size is arithmetic on the metrics, and the pixels say
/// whether the number circle landed where the arithmetic says it did.
final class WebCaptureNotesComposerTests: XCTestCase {
    private let composer = WebCaptureNotesComposer(style: .default)

    /// A flat picture at scale 1, so points and pixels are the same thing.
    private func picture(width: Int = 400, height: Int = 200) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// The picture as straight RGBA rows, top row first.
    private func rgba(_ image: UIImage) -> (width: Int, height: Int, pixels: [UInt8]) {
        let cg = image.cgImage!
        var buffer = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let context = CGContext(
            data: &buffer, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )!
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return (cg.width, cg.height, buffer)
    }

    private func pixel(_ buffer: (width: Int, height: Int, pixels: [UInt8]), x: Int, y: Int) -> [UInt8] {
        let base = (y * buffer.width + x) * 4
        return Array(buffer.pixels[base..<(base + 4)])
    }

    func testNothingToSayMeansNoComposedPicture() {
        let image = picture()
        XCTAssertNil(composer.compose(image, notes: []))
        // Whitespace only is "nothing written": the note is trimmed where it
        // is made, so it never reaches the page as a blank row.
        let blank = WebCaptureNote(index: 1, text: "  \n ", x: 0.5, y: 0.5)
        XCTAssertEqual(blank.text, "")
        XCTAssertNil(composer.compose(image, notes: [blank]))
        XCTAssertEqual(composer.composedSize(for: image, notes: [blank]), image.size, "nothing to list: the picture's own size")
    }

    /// A Chinese note brings in PingFang: one line must count as one, and
    /// must fit inside a row.
    func testOneChineseLineIsOneLine() {
        let fitted = composer.measure("这里应该是「王小明」", width: 330)
        XCTAssertEqual(fitted.lines, 1)
        XCTAssertGreaterThan(fitted.height, 15, "a line is taller than the point size")
        XCTAssertLessThan(fitted.height, 28, "and shorter than a row, so the row keeps its 28 pt")
    }

    func testOneWrittenNoteAddsATitleBlockOneLineAndTheBottomInset() throws {
        let image = picture()
        let note = WebCaptureNote(index: 1, text: "这里应该是「王小明」", x: 0.2, y: 0.3)
        let merged = try XCTUnwrap(composer.compose(image, notes: [note]))
        let metrics = composer.metrics
        let expected = CGFloat(image.size.height) + metrics.titleHeight + metrics.listTopInset + metrics.lineHeight + metrics.bottomInset
        XCTAssertEqual(merged.size.width, image.size.width)
        XCTAssertEqual(merged.size.height, expected, accuracy: 0.001)
        XCTAssertEqual(merged.scale, 1, "the composed picture keeps the picture's own scale")
        let announced = composer.composedSize(for: image, notes: [note]).height
        XCTAssertEqual(announced, expected, accuracy: 0.001)
    }

    func testThreeNotesAreListedInIndexChangedOrder() throws {
        let image = picture()
        let notes = [
            WebCaptureNote(index: 3, text: "第三条", x: 0.1, y: 0.1),
            WebCaptureNote(index: 1, text: "第一条", x: 0.2, y: 0.2),
            WebCaptureNote(index: 2, text: "", x: 0.3, y: 0.3)
        ]
        let metrics = composer.metrics
        let merged = try XCTUnwrap(composer.compose(image, notes: notes))
        let expected = CGFloat(image.size.height) + metrics.titleHeight + metrics.listTopInset
            + 2 * metrics.lineHeight + metrics.rowSpacing + metrics.bottomInset
        XCTAssertEqual(merged.size.height, expected, accuracy: 0.001, "the empty note takes no row")

        // Row 1 (index 1) and Row 2 (index 3) keep distinct colours and clear
        // white paper between their circles so adjacent badges never touch.
        let listTop = CGFloat(image.size.height) + metrics.titleHeight + metrics.listTopInset
        let row1Centre = Int(listTop + metrics.lineHeight / 2)
        let row2Centre = Int(listTop + metrics.lineHeight + metrics.rowSpacing + metrics.lineHeight / 2)
        let midGapY = (row1Centre + row2Centre) / 2
        let badgeX = Int(metrics.sideInset + metrics.numberRadius)
        let mergedPixels = rgba(merged)

        let badge1 = pixel(mergedPixels, x: badgeX, y: row1Centre + Int(metrics.numberRadius) - 3)
        let badge3 = pixel(mergedPixels, x: badgeX, y: row2Centre + Int(metrics.numberRadius) - 3)
        XCTAssertEqual(Array(badge1.prefix(3)), [255, 69, 58], "index 1 uses annotationMarker1 red")
        XCTAssertEqual(Array(badge3.prefix(3)), [22, 163, 74], "index 3 uses annotationMarker3 green")
        XCTAssertNotEqual(Array(badge1.prefix(3)), Array(badge3.prefix(3)), "each index gets a distinct colour")
        let between = pixel(mergedPixels, x: badgeX, y: midGapY)
        XCTAssertEqual(Array(between.prefix(3)), [255, 255, 255], "clear paper between adjacent badges")

        let paper = pixel(mergedPixels, x: Int(image.size.width) - 4, y: row1Centre)
        XCTAssertEqual(Array(paper.prefix(3)), [255, 255, 255], "the list is on light paper")
        let picturePixel = pixel(mergedPixels, x: 200, y: 100)
        XCTAssertEqual(picturePixel[2], 230, accuracy: 6, "the picture is untouched above the notes")
    }

    func testALongNoteIsCutToTwoLinesWithAnEllipsis() throws {
        let image = picture()
        let long = String(repeating: "这里应该是王小明而不是李小明", count: 12)
        let merged = try XCTUnwrap(composer.compose(image, notes: [WebCaptureNote(index: 1, text: long, x: 0.5, y: 0.5)]))
        let metrics = composer.metrics
        XCTAssertEqual(merged.size.height,
                       CGFloat(image.size.height) + metrics.titleHeight + metrics.listTopInset + 2 * metrics.lineHeight + metrics.bottomInset,
                       accuracy: 0.001)
        let cut = composer.wrap(long, width: image.size.width - metrics.textInset - metrics.sideInset,
                                maxLines: metrics.maxLines)
        XCTAssertTrue(cut.hasSuffix("…"))
        XCTAssertLessThan(cut.count, long.count)
    }

    func testAShortNoteIsLeftAlone() {
        let kept = composer.wrap("短句", width: 330, maxLines: 2)
        XCTAssertEqual(kept, "短句")
    }

    func testTheComposedPictureIsLargerThanTheOriginalButNotWider() throws {
        let image = picture(width: 300, height: 500)
        let note = WebCaptureNote(index: 1, text: "a", x: 0.5, y: 0.5)
        let merged = try XCTUnwrap(composer.compose(image, notes: [note]))
        XCTAssertEqual(merged.size.width, 300)
        XCTAssertGreaterThan(merged.size.height, 500)
        // 500 picture + 44 title + 8 + 3 × 28 + 18
        let threeLinesWouldBe: CGFloat = 654
        XCTAssertLessThan(merged.size.height, threeLinesWouldBe, "one short note never takes a third line")
    }
}
