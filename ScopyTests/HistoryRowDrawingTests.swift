import AppKit
import IOSurface
import ScopyKit
import SwiftUI
import XCTest

@testable import Scopy

/// The drawn rows must be indistinguishable from the SwiftUI rows they replace.
@MainActor
final class HistoryRowDrawingTests: XCTestCase {
    func testTitlesLookLikeSwiftUIText() throws {
        let titles = [
            "Scopy demo 00002  testing short text 0123456789 2 the quick brown fox jumps over the lazy dog. ",
            "中文历史记录与列表滚动，排序与分页。中文历史记录与列表滚动，排序与分页。",
            "搜索 笔记 数据库 command 剪贴板 history 中文历史记录 mixed 0123 列表", "حافظة النص العربي الطويل جدا للاختبار هنا",
            "# Scopy · 验收\n\n**Markdown** preview", "trailing newline\n", "\nleading newline",
            "tab\tseparated\tvalues and more\tcolumns", "fi ffl AVAWA To Te \"quotes\" 1/2 🍎 👩‍👩‍👧"
        ]
        for title in titles {
            for width in stride(from: 250.0, through: 450, by: 12.5) { try assertMatchesSwiftUI(content(title), rowWidth: width) }
        }
    }

    /// The metadata line repeats the end of the text, which is where its emoji come from.
    func testColorGlyphsSitOnTheSamePixelsAtEveryScale() throws {
        for text in ["✂️ 文档", "☝🏽 Combine 👨‍👩‍👧‍👦", "待办 🍎 é"] {
            for scale: CGFloat in [1, 2] { try assertMatchesSwiftUI(content(text), rowWidth: 480, scale: scale) }
        }
    }

    func testSearchEvidenceLooksLikeSwiftUIText() throws {
        let long = "command cmd testing 搜索 笔记 数据库 0123456789 the quick brown fox jumps over the lazy dog"
        let contexts = [
            SearchMatchContext(
                mode: .exact,
                fragments: [
                    SearchMatchFragment(source: .content, text: long, highlightedRanges: [.init(offset: 0, length: 7), .init(offset: 12, length: 7)])
                ],
                occurrenceCount: 2, occurrenceCountIsTruncated: false, isPositionOnly: false
            ),
            SearchMatchContext(
                mode: .fuzzy,
                fragments: [
                    SearchMatchFragment(source: .note, text: "数据库 笔记", highlightedRanges: [.init(offset: 0, length: 3)]),
                    SearchMatchFragment(source: .content, text: "sync notes", highlightedRanges: [.init(offset: 5, length: 5)])
                ],
                occurrenceCount: 120, occurrenceCountIsTruncated: true, isPositionOnly: false
            )
        ]
        for context in contexts {
            for width in stride(from: 250.0, through: 650, by: 12.5) {
                try assertMatchesSwiftUI(content("title", evidence: context), rowWidth: width)
            }
        }
    }

    func testContentComparisonSeesNormalizationAndEvidence() {
        XCTAssertNotEqual(content("caf\u{E9}"), content("cafe\u{301}"))
        XCTAssertEqual(content("cafe"), content("cafe"))
        let evidence = SearchMatchContext(
            mode: .exact, fragments: [SearchMatchFragment(source: .content, text: "cafe", highlightedRanges: [.init(offset: 0, length: 4)])],
            occurrenceCount: 1, occurrenceCountIsTruncated: false, isPositionOnly: false
        )
        XCTAssertNotEqual(content("cafe"), content("cafe", evidence: evidence))
    }

    func testARowPreparedInTheBackgroundEqualsOneDrawnOnDemandAndFollowsItsContent() throws {
        let painter = try makePainter(), direct = try makePainter()
        let id = UUID()
        painter.prepare(id, content: content("first"))
        let first = pixels(try XCTUnwrap(painter.surface(for: id, content: content("first"))))
        XCTAssertEqual(first, pixels(try XCTUnwrap(direct.surface(for: id, content: content("first")))))
        XCTAssertTrue(first.contains { $0 != 0 })
        // The row changes while its first version may still be queued.
        painter.prepare(id, content: content("second"))
        let third = pixels(try XCTUnwrap(painter.surface(for: id, content: content("third"))))
        XCTAssertEqual(third, pixels(try XCTUnwrap(direct.surface(for: id, content: content("third")))))
        XCTAssertNotEqual(third, first)
    }

    /// The window server may still be reading a row that has just left the screen.
    func testPixelsInUseAreNeverOverwritten() throws {
        let painter = try makePainter()
        let old = UUID()
        let shown = try XCTUnwrap(painter.surface(for: old, content: content("on screen")))
        let before = pixels(shown)
        shown.incrementUseCount()
        painter.keep { _ in false }
        for index in 0..<20 { XCTAssertFalse(painter.surface(for: UUID(), content: content("row \(index)")) === shown) }
        XCTAssertEqual(pixels(shown), before)
        shown.decrementUseCount()
    }

    func testARetiredRowIsReusedOnceItIsFree() throws {
        let painter = try makePainter()
        let first = try XCTUnwrap(painter.surface(for: UUID(), content: content("one")))
        painter.keep { _ in false }
        XCTAssertTrue(painter.surface(for: UUID(), content: content("two")) === first)
    }

    func testTrimReleasesEverythingThatIsNotShown() async throws {
        let painter = try makePainter()
        let visible = UUID(), offscreen = UUID()
        let kept = try XCTUnwrap(painter.surface(for: visible, content: content("shown")))
        painter.prepare(offscreen, content: content("prepared"))
        weak var discarded = try XCTUnwrap(painter.surface(for: offscreen, content: content("prepared")))
        XCTAssertNotNil(discarded)
        painter.trim { $0 == visible }
        for _ in 0..<100 where discarded != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(discarded)
        XCTAssertTrue(painter.surface(for: visible, content: content("shown")) === kept)
    }

    // MARK: - Support

    private func content(_ title: String, evidence: SearchMatchContext? = nil) -> HistoryRowContent {
        let item = ClipboardItemDTO(
            id: UUID(), type: .text, contentHash: title, plainText: title, note: nil, appBundleID: nil,
            createdAt: Date(timeIntervalSince1970: 0), lastUsedAt: Date(timeIntervalSince1970: 0), isPinned: false,
            sizeBytes: title.utf8.count, fileSizeBytes: nil, thumbnailPath: nil, storageRef: nil, useCount: 1
        )
        return HistoryRowContent(
            item: item, descriptor: HistoryItemRowDescriptor(item: item, settings: .default), trailing: "4 days ago", evidence: evidence
        )
    }

    private func makePainter(width: CGFloat = 480, scale: CGFloat = 2) throws -> HistoryRowPainter {
        try XCTUnwrap(HistoryRowPainter(style: HistoryRowStyle(
            rowSize: CGSize(width: width, height: 43), scale: scale, colorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        )))
    }

    private func pixels(_ surface: IOSurface) -> [UInt8] {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return (0..<surface.height).flatMap { y in
            Array(UnsafeRawBufferPointer(start: surface.baseAddress + y * surface.bytesPerRow, count: surface.width * 4))
        }
    }

    /// Compares both lines of a drawn row with the same labels rendered by SwiftUI.
    private func assertMatchesSwiftUI(
        _ content: HistoryRowContent, rowWidth: CGFloat, scale: CGFloat = 2, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let painter = try makePainter(width: rowWidth, scale: scale)
        let actual = try pixels(XCTUnwrap(painter.surface(for: UUID(), content: content)))
        let style = painter.style
        let expected = try XCTUnwrap(style.makeContext(style.content.size))
        expected.setShouldSmoothFonts(true)
        expected.setShouldSubpixelPositionFonts(true)
        expected.setShouldSubpixelQuantizeFonts(true)
        let trailing = CTLineGetTypographicBounds(style.mono.make(content.trailing), nil, nil, nil)
        let layout = style.layout(content, trailingWidth: style.snapUp(trailing))
        let titleBox = try XCTUnwrap(layout.title)
        let title = AttributedString(content.title)
        for (text, size, color, box) in [
            (title, ScopyTypography.Size.body, NSColor.labelColor, titleBox),
            (content.secondLine, ScopyTypography.Size.caption, .secondaryLabelColor, layout.second)
        ] {
            let renderer = ImageRenderer(content: Text(text).font(.system(size: size)).foregroundStyle(Color(nsColor: color)).lineLimit(1))
            renderer.scale = scale
            renderer.proposedSize = .init(width: box.width, height: nil)
            renderer.render(rasterizationScale: scale) { _, draw in
                expected.saveGState()
                expected.translateBy(x: box.minX, y: style.content.height - box.maxY)
                draw(expected)
                expected.restoreGState()
            }
        }
        let bytes = try XCTUnwrap(expected.data).assumingMemoryBound(to: UInt8.self)
        var different = 0
        for y in 0..<expected.height {
            for x in Int(titleBox.minX * scale)..<Int(titleBox.maxX * scale) {
                for channel in 0..<4 {
                    let wanted = bytes[y * expected.bytesPerRow + x * 4 + channel]
                    if abs(Int(wanted) - Int(actual[(y * expected.width + x) * 4 + channel])) > 40 { different += 1 }
                }
            }
        }
        // An adjoining background may trim one antialiased column of a glyph.
        XCTAssertLessThanOrEqual(different, 24, "\"\(content.title)\" in a row of \(rowWidth) pt at \(scale)x", file: file, line: line)
    }
}
