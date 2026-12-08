//
//  WebCaptureNotesComposer.swift
//  WebBridgeKit
//

import CoreGraphics
import UIKit

/// Draws the notes as a list under the screenshot: one picture a person can
/// read without any app, the shape the user chose for "merge into the image"
/// (Drel build 186).
///
/// The look is fixed when the picture is made — it does not follow the system
/// appearance later — so the caller passes the colours explicitly.
public struct WebCaptureNotesComposer {
    public struct Style {
        public let titleFont: UIFont
        public let bodyFont: UIFont
        public let numberFont: UIFont
        public let paper: UIColor
        public let ink: UIColor
        public let secondary: UIColor
        public let numberFill: UIColor
        public let numberInk: UIColor
        public let rule: UIColor
        public let title: String

        public init(titleFont: UIFont, bodyFont: UIFont, numberFont: UIFont,
                    paper: UIColor, ink: UIColor, secondary: UIColor,
                    numberFill: UIColor, numberInk: UIColor, rule: UIColor, title: String) {
            self.titleFont = titleFont
            self.bodyFont = bodyFont
            self.numberFont = numberFont
            self.paper = paper
            self.ink = ink
            self.secondary = secondary
            self.numberFill = numberFill
            self.numberInk = numberInk
            self.rule = rule
            self.title = title
        }


        /// The fallback a host gets for never setting one: system fonts on
        /// light paper, the same red number circle the editor draws.
        public static var `default`: Style {
            Style(
                titleFont: .systemFont(ofSize: 13, weight: .semibold),
                bodyFont: .systemFont(ofSize: 15),
                numberFont: .systemFont(ofSize: 15, weight: .bold),
                paper: ThemeTokens.Color.cardBackground,
                ink: ThemeTokens.Color.text,
                secondary: ThemeTokens.Color.textSecondary,
                numberFill: ThemeTokens.Color.error,
                numberInk: ThemeTokens.Color.cardBackground,
                rule: ThemeTokens.Color.border,
                title: "Notes"
            )
        }
    }

    /// Points. The composed picture is in the picture's own pixel space; these
    /// are in points of that space, i.e. divided by the picture's scale.
    public struct Metrics {
        public let sideInset: CGFloat
        public let titleHeight: CGFloat
        /// Space between the title block and the first row.
        public let listTopInset: CGFloat
        public let lineHeight: CGFloat
        public let bottomInset: CGFloat
        public let numberRadius: CGFloat
        public let textInset: CGFloat
        public let maxLines: Int

        public init(sideInset: CGFloat = 18, titleHeight: CGFloat = 44, listTopInset: CGFloat = 8, lineHeight: CGFloat = 28,
                    bottomInset: CGFloat = 18, numberRadius: CGFloat = 15,
                    textInset: CGFloat = 52, maxLines: Int = 2) {
            self.sideInset = sideInset
            self.titleHeight = titleHeight
            self.listTopInset = listTopInset
            self.lineHeight = lineHeight
            self.bottomInset = bottomInset
            self.numberRadius = numberRadius
            self.textInset = textInset
            self.maxLines = maxLines
        }
    }

    public let style: Style
    public let metrics: Metrics

    public init(style: Style, metrics: Metrics = Metrics()) {
        self.style = style
        self.metrics = metrics
    }

    /// The picture plus the notes, at the picture's own scale. `nil` when
    /// there is nothing to list (no note says anything).
    public func compose(_ image: UIImage, notes: [WebCaptureNote]) -> UIImage? {
        guard let layout = layout(image, notes: notes) else { return nil }
        return compose(image, layout: layout)
    }

    /// The size the composed picture would have, in points: what a host needs
    /// to lay the result out before it is drawn. The picture's own size when
    /// there is nothing to list.
    public func composedSize(for image: UIImage, notes: [WebCaptureNote]) -> CGSize {
        guard let listHeight = layout(image, notes: notes)?.listHeight else { return image.size }
        return CGSize(width: image.size.width,
                      height: image.size.height + metrics.titleHeight + metrics.listTopInset + listHeight + metrics.bottomInset)
    }

    // MARK: - Layout

    /// One note as it will be printed.
    struct Row {
        let note: WebCaptureNote
        /// The text cut to `maxLines`, with an ellipsis when it was cut.
        let text: String
        let lines: Int
        /// What the lines need at this width. Taller than
        /// `lines × font.lineHeight` when Chinese glyphs bring in a fallback
        /// font whose lines are taller than the first font's.
        let textHeight: CGFloat
        /// The room the row gets: at least `lines × lineHeight`.
        let height: CGFloat
    }

    struct Layout {
        let rows: [Row]
        let listHeight: CGFloat
    }

    /// Every note that says something, in index order, measured. `nil` when
    /// there is nothing to list.
    func layout(_ image: UIImage, notes: [WebCaptureNote]) -> Layout? {
        let spoken = notes.filter { !$0.text.isEmpty }.sorted { $0.index < $1.index }
        guard !spoken.isEmpty else { return nil }
        let textWidth = image.size.width - metrics.textInset - metrics.sideInset
        let rows = spoken.map { note -> Row in
            let text = wrap(note.text, width: textWidth, maxLines: metrics.maxLines)
            let fitted = measure(text, width: textWidth)
            return Row(note: note, text: text, lines: fitted.lines, textHeight: fitted.height,
                       height: max(CGFloat(fitted.lines) * metrics.lineHeight, fitted.height))
        }
        return Layout(rows: rows, listHeight: rows.reduce(0) { $0 + $1.height })
    }

    private func compose(_ image: UIImage, layout: Layout) -> UIImage {
        let scale = image.scale
        let width = image.size.width
        let textWidth = width - metrics.textInset - metrics.sideInset
        let listTop = image.size.height + metrics.titleHeight + metrics.listTopInset
        let height = listTop + layout.listHeight + metrics.bottomInset
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            style.paper.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            image.draw(at: .zero)
            let top = image.size.height
            let titleSize = (style.title as NSString).size(withAttributes: [.font: style.titleFont])
            (style.title as NSString).draw(at: CGPoint(x: metrics.sideInset, y: top + metrics.titleHeight / 2 - titleSize.height / 2),
                                           withAttributes: [.font: style.titleFont, .foregroundColor: style.ink])
            style.rule.setFill()
            context.fill(CGRect(x: metrics.sideInset, y: top + metrics.titleHeight - 1,
                                width: width - metrics.sideInset * 2, height: 1 / scale))
            var rowTop = listTop
            for row in layout.rows {
                let centre = CGPoint(x: metrics.sideInset + metrics.numberRadius, y: rowTop + row.height / 2)
                style.numberFill.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: centre.x - metrics.numberRadius, y: centre.y - metrics.numberRadius,
                                                         width: metrics.numberRadius * 2, height: metrics.numberRadius * 2))
                let number = String(row.note.index) as NSString
                let numberSize = number.size(withAttributes: [.font: style.numberFont])
                number.draw(at: CGPoint(x: centre.x - numberSize.width / 2, y: centre.y - numberSize.height / 2),
                            withAttributes: [.font: style.numberFont, .foregroundColor: style.numberInk])
                let textRect = CGRect(x: metrics.textInset, y: rowTop + (row.height - row.textHeight) / 2,
                                      width: textWidth, height: row.textHeight)
                NSAttributedString(string: row.text, attributes: [.font: style.bodyFont, .foregroundColor: style.ink])
                    .draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                rowTop += row.height
            }
        }
    }

    // MARK: - Measuring

    /// How many lines the text breaks into at this width, and how tall they
    /// are, from one pass of the typesetter: the count is whatever CoreText
    /// broke, and the height is what those lines need, so a row is exactly
    /// as tall as its text whatever fallback font a Chinese glyph brings in.
    func measure(_ text: String, width: CGFloat) -> (lines: Int, height: CGFloat) {
        guard !text.isEmpty, width > 0 else { return (1, style.bodyFont.lineHeight) }
        let attributed = NSAttributedString(string: text, attributes: [.font: style.bodyFont])
        let setter = CTFramesetterCreateWithAttributedString(attributed)
        let constraint = CGSize(width: width, height: 10_000)
        var fitRange = CFRange(location: 0, length: 0)
        let fitted = CTFramesetterSuggestFrameSizeWithConstraints(
            setter, CFRange(location: 0, length: attributed.length), nil, constraint, &fitRange
        )
        let frame = CTFramesetterCreateFrame(
            setter, CFRange(location: 0, length: 0),
            CGPath(rect: CGRect(origin: .zero, size: constraint), transform: nil), nil
        )
        let lines = max(1, CFArrayGetCount(CTFrameGetLines(frame)))
        return (lines, fitted.height > 0 ? fitted.height : CGFloat(lines) * style.bodyFont.lineHeight)
    }

    /// Breaks the text with the typographic ellipsis when it runs past
    /// `maxLines`. Character-level: a note is short, and this has to be
    /// exact, not a guess at where the typesetter would have cut it.
    func wrap(_ text: String, width: CGFloat, maxLines: Int) -> String {
        guard width > 0, measure(text, width: width).lines > maxLines else { return text }
        let ellipsis = "\u{2026}"
        var kept = Substring(text)
        while !kept.isEmpty, measure(String(kept) + ellipsis, width: width).lines > maxLines {
            kept = kept.dropLast()
        }
        return String(kept) + ellipsis
    }
}
