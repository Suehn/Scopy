import AppKit
import CoreText
import SwiftUI

/// One line of text in one font, laid out like SwiftUI's `Text` with `lineLimit(1)` and tail
/// truncation. Immutable, and CoreText lines may be built on any thread.
struct HistoryRowTextLine: @unchecked Sendable {
    /// A stretch of plain or search-highlighted text.
    struct Segment: Equatable, Sendable {
        var text: String
        var isMatch = false
    }

    private static let ellipsis = "\u{2026}"
    private static let tokenKey = NSAttributedString.Key("HistoryRowTextLine.token")
    private static let matchKey = NSAttributedString.Key("HistoryRowTextLine.match")
    private static let contextColorKey = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)

    /// From the top of the line box, which is rounded to whole points.
    let baseline: CGFloat
    let height: CGFloat
    private let pointSize: CGFloat
    /// Outlines snap to `baseline`; color glyphs keep the remainder and round to the next pixel.
    private let colorGlyphDrop: CGFloat
    private let plain: [NSAttributedString.Key: Any]
    private let match: [NSAttributedString.Key: Any]

    init(font: NSFont) {
        pointSize = font.pointSize
        baseline = ceil(font.ascender)
        height = baseline + ceil(-font.descender)
        colorGlyphDrop = max(0, (height + font.ascender + font.descender) / 2 - baseline)
        plain = [.font: font, Self.contextColorKey: true]
        match = [
            .font: NSFont.systemFont(ofSize: font.pointSize, weight: .bold), Self.matchKey: true,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
        ]
    }

    /// Search evidence as styled by `SearchMatchPresentation`: only matches carry a background.
    static func segments(_ text: AttributedString) -> [Segment] {
        text.runs.map { Segment(text: String(text[$0.range].characters), isMatch: $0.swiftUI.backgroundColor != nil) }
    }

    // MARK: - Layout

    func make(_ text: String) -> CTLine { CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: plain)) }

    func make(_ segments: [Segment], fitting width: CGFloat) -> CTLine? {
        guard let text = firstParagraph(of: segments) else { return nil }
        let line = CTLineCreateWithAttributedString(text)
        guard CTLineGetTypographicBounds(line, nil, nil, nil) > width else { return line }
        return truncate(line, to: width)
    }

    /// Whether `make` is known to cut this text exactly where SwiftUI does. Near a change of font
    /// or highlight, near full-width punctuation and in right-to-left text, SwiftUI's choice
    /// follows no rule we could reproduce.
    func cutsLikeSwiftUI(_ segments: [Segment], fitting width: CGFloat) -> Bool {
        guard let paragraph = firstParagraph(of: segments) else { return true }
        let line = CTLineCreateWithAttributedString(paragraph)
        guard CTLineGetTypographicBounds(line, nil, nil, nil) > width else { return true }
        let runs = runs(of: line)
        if runs.contains(where: { CTRunGetStatus($0).contains(.rightToLeft) }) { return false }
        if segments.count == 1, cutsBeforeHan(paragraph.string as NSString, runs, line: line, width: width) { return true }
        // From the character before the earliest cut to the one after the first that does not fit.
        let text = paragraph.string as NSString
        let cut = text.rangeOfComposedCharacterSequence(at: index(in: line, at: width - pointSize)).location
        let first = cut > 0 ? text.rangeOfComposedCharacterSequence(at: cut - 1).location : 0
        let last = min(NSMaxRange(text.rangeOfComposedCharacterSequence(at: index(in: line, at: width))), text.length - 1)
        var atCut: [NSAttributedString.Key: Any]?
        for run in runs {
            let range = CTRunGetStringRange(run)
            guard range.location <= last, range.location + range.length > first else { continue }
            if let atCut, Self.differ(atCut, run.attributes) { return false }
            atCut = run.attributes
        }
        return !(first...last).contains { Self.isFullWidthPunctuation(text.character(at: $0)) }
    }

    /// A common mix is known to be safe: printable ASCII that ends in a space, followed by Han text
    /// of which not even one character fits together with an ellipsis, 1.8 em in all. The cut then
    /// lies within the ASCII font.
    private func cutsBeforeHan(_ text: NSString, _ runs: [CTRun], line: CTLine, width: CGFloat) -> Bool {
        guard runs.count > 1 else { return false }
        let han = CTRunGetStringRange(runs[1]).location
        guard han > 0, 0x3400...0x9FFF ~= text.character(at: han), text.character(at: han - 1) == 0x20,
              CTLineGetOffsetForStringIndex(line, han, nil) >= width - 1.7 * pointSize else { return false }
        return (0..<han).allSatisfy { 0x20...0x7E ~= text.character(at: $0) }
    }

    /// The character that lies across a position inside the line.
    private func index(in line: CTLine, at x: CGFloat) -> Int {
        // CoreText reports the nearest boundary between two characters.
        let index = CTLineGetStringIndexForPosition(line, CGPoint(x: x, y: 0))
        let isPast = CTLineGetOffsetForStringIndex(line, index, nil) > x
        // Full-width punctuation at the end is wider than its last boundary says.
        return min(max(0, isPast ? index - 1 : index), CTLineGetStringRange(line).length - 1)
    }

    private static func isFullWidthPunctuation(_ unit: UInt16) -> Bool {
        // The middle dot is full-width in some interface languages.
        0x00B7 == unit || 0x2010...0x2027 ~= unit || 0x3000...0x303F ~= unit || 0x30FB...0x30FC ~= unit || 0xFE10...0xFE6F ~= unit || 0xFF00...0xFFEF ~= unit
    }

    /// What the line would show if it had room for everything.
    private func firstParagraph(of segments: [Segment]) -> NSAttributedString? {
        let text = NSMutableAttributedString()
        for segment in segments {
            text.append(NSAttributedString(string: segment.text, attributes: segment.isMatch ? match : plain))
        }
        // Only the first paragraph is visible, and a further one always leaves an ellipsis.
        let end = text.string.firstIndex(where: \.isNewline)
        if let end {
            guard end != text.string.startIndex else { return nil }
            let start = NSRange(end..., in: text.string).location
            text.deleteCharacters(in: NSRange(location: start, length: text.length - start))
        } else {
            // Trailing spaces hang past the edge; CoreText would let them stretch the limit.
            while text.length > 0, text.string.hasSuffix(" ") {
                text.deleteCharacters(in: NSRange(location: text.length - 1, length: 1))
            }
        }
        if end != nil { text.append(NSAttributedString(string: Self.ellipsis, attributes: plain)) }
        return text
    }

    /// The ellipsis takes the style and the font of the first character it hides. That can make it
    /// wider, so the cut is repeated until both agree.
    private func truncate(_ line: CTLine, to width: CGFloat) -> CTLine? {
        var token = plain
        var result: CTLine?
        for _ in 0..<4 {
            token[Self.tokenKey] = true
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: Self.ellipsis, attributes: token))
            guard let truncated = CTLineCreateTruncatedLine(line, width, .end, ellipsis) else { return result }
            result = truncated
            let hidden = runs(of: truncated).filter { $0.attributes[Self.tokenKey] == nil }
                .map { CTRunGetStringRange($0) }.map { $0.location + $0.length }.max() ?? 0
            guard let next = runs(of: line).first(where: {
                let range = CTRunGetStringRange($0)
                return range.location <= hidden && hidden < range.location + range.length
            })?.attributes, Self.differ(next, token) else { break }
            token = next
        }
        return result
    }

    private static func differ(_ lhs: [NSAttributedString.Key: Any], _ rhs: [NSAttributedString.Key: Any]) -> Bool {
        (lhs[matchKey] == nil) != (rhs[matchKey] == nil) || !CFEqual(lhs[.font] as CFTypeRef, rhs[.font] as CFTypeRef)
    }

    private func runs(of line: CTLine) -> [CTRun] { CTLineGetGlyphRuns(line) as? [CTRun] ?? [] }

    // MARK: - Drawing

    /// Draws with the baseline at `origin`, bottom-up.
    func draw(_ line: CTLine, at origin: CGPoint, scale: CGFloat, color: CGColor, highlight: CGColor, in context: CGContext) {
        let runs = runs(of: line)
        // A highlight is as tall as the whole line, including fallback fonts elsewhere in it.
        var ascent: CGFloat = 0, descent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, &descent, nil)
        context.setFillColor(highlight)
        for run in runs where run.attributes[Self.matchKey] != nil {
            var start = CGPoint.zero
            let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil)
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &start)
            // SwiftUI rounds the sides, and only the sides, down to whole pixels.
            let left = floor(start.x * scale) / scale, right = floor((start.x + width) * scale) / scale
            context.fill(CGRect(x: origin.x + left, y: origin.y - descent, width: right - left, height: ascent + descent))
        }
        for run in runs {
            var y = origin.y
            if let font = run.attributes[.font], CTFontGetSymbolicTraits(font as! CTFont).contains(.traitColorGlyphs) {
                // As observed: a sixth of a pixel does not move them, a third does.
                y -= ceil(colorGlyphDrop * scale - 0.2) / scale
            }
            // A match sets its own color, and leaves it set.
            context.setFillColor(color)
            context.textPosition = CGPoint(x: origin.x, y: y)
            CTRunDraw(run, context, CFRange(location: 0, length: 0))
        }
    }
}

private extension CTRun {
    var attributes: [NSAttributedString.Key: Any] { CTRunGetAttributes(self) as? [NSAttributedString.Key: Any] ?? [:] }
}
