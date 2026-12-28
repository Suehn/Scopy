import AppKit
import SwiftUI
import XCTest
import ScopyKit

@testable import Scopy

@MainActor
final class SearchMatchPresentationTests: XCTestCase {
    func testMixedSourcesExposeCountLabelsAndBothFragments() {
        let text = SearchMatchPresentation.attributedText(
            context: SearchMatchContext(
                mode: .exact,
                fragments: [
                    fragment(source: .content, text: "body needle", offset: 5, length: 6),
                    fragment(source: .note, text: "note needle", offset: 5, length: 6)
                ],
                occurrenceCount: 2,
                occurrenceCountIsTruncated: false,
                isPositionOnly: false
            ),
            itemType: .text,
            metadataPrefix: "10字 · 1行"
        )

        XCTAssertEqual(
            String(text.characters),
            "2 matches · Content · body needle  /  Note · note needle"
        )
        XCTAssertEqual(highlightedRunCount(in: text), 2)
        XCTAssertTrue(highlightedRuns(in: text).allSatisfy { $0[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] == .black })

        XCTAssertEqual(
            SearchMatchPresentation.accessibilityDescription(
                context: SearchMatchContext(
                    mode: .exact,
                    fragments: [
                        fragment(source: .content, text: "body needle", offset: 5, length: 6),
                        fragment(source: .note, text: "note needle", offset: 5, length: 6)
                    ],
                    occurrenceCount: 2,
                    occurrenceCountIsTruncated: false,
                    isPositionOnly: false
                ),
                itemType: .text
            ),
            "Exact search. 2 matches found. Fragment 1, Content: body needle; matches: needle."
                + " Fragment 2, Note: note needle; matches: needle."
        )
    }

    /// A combining scalar joins the space or ellipsis that replaces the whitespace before it.
    func testHighlightsSurviveScalarsThatJoinCollapsedWhitespace() throws {
        for prefix in ["a\n\u{301}", "a\t\u{FE0F}", "a\n\u{200D}", "a\n\u{1F3FD}", "a\u{600}\n", String(repeating: "0123456789", count: 60) + "\r\n\u{301}"] {
            for suffix in ["", " suffix"] {
                let context = try XCTUnwrap(SearchMatchContextBuilder.makeContext(
                    plainText: prefix + "needle" + suffix, note: nil,
                    request: SearchRequest(query: "needle", mode: .exact), coverage: .complete
                ))
                let text = SearchMatchPresentation.attributedText(context: context, itemType: .text, metadataPrefix: nil)
                let highlighted = highlightedRuns(in: text).map { String(text[$0.range].characters) }
                XCTAssertEqual(highlighted.map { $0.trimmingCharacters(in: .whitespaces) }.map { String($0.suffix(6)) }, ["needle"])
                XCTAssertLessThanOrEqual(highlighted.joined().unicodeScalars.count, 8)
            }
        }
    }

    func testAccessibilityDescriptionDistinguishesDistantSameSourceFragments() {
        let description = SearchMatchPresentation.accessibilityDescription(
            context: SearchMatchContext(
                mode: .fuzzyPlus,
                fragments: [
                    fragment(source: .content, text: "first alpha context", offset: 6, length: 5),
                    fragment(source: .content, text: "second beta context", offset: 7, length: 4)
                ],
                occurrenceCount: 2,
                occurrenceCountIsTruncated: false,
                isPositionOnly: false
            ),
            itemType: .text
        )

        XCTAssertEqual(
            description,
            "Fuzzy+ search. 2 matches found. Fragment 1, Content: first alpha context; matches: alpha."
                + " Fragment 2, Content: second beta context; matches: beta."
        )
    }

    func testAccessibilityDescriptionKeepsFullContextAndBoundsHighlightedTerms() {
        let description = SearchMatchPresentation.accessibilityDescription(
            context: SearchMatchContext(
                mode: .exact,
                fragments: [
                    SearchMatchFragment(
                        source: .note,
                        text: "a b c d e complete note context",
                        highlightedRanges: [
                            SearchMatchTextRange(offset: 0, length: 1),
                            SearchMatchTextRange(offset: 2, length: 1),
                            SearchMatchTextRange(offset: 4, length: 1),
                            SearchMatchTextRange(offset: 6, length: 1),
                            SearchMatchTextRange(offset: 8, length: 1)
                        ]
                    )
                ],
                occurrenceCount: 5,
                occurrenceCountIsTruncated: false,
                isPositionOnly: false
            ),
            itemType: .text
        )

        let visibleTerms = ListFormatter.localizedString(byJoining: ["a", "b", "c", "d"])
        XCTAssertEqual(
            description,
            "Exact search. 5 matches found. Note: a b c d e complete note context; matches: \(visibleTerms) and more."
        )
    }

    func testSingleBodyFragmentKeepsCompactMetadataPrefix() {
        let text = SearchMatchPresentation.attributedText(
            context: SearchMatchContext(
                mode: .exact,
                fragments: [fragment(source: .content, text: "tail needle", offset: 5, length: 6)],
                occurrenceCount: 1,
                occurrenceCountIsTruncated: false,
                isPositionOnly: false
            ),
            itemType: .text,
            metadataPrefix: "100字 · 8行"
        )

        XCTAssertEqual(String(text.characters), "100字 · 8行 · tail needle")
        XCTAssertEqual(highlightedRunCount(in: text), 1)
    }

    func testFileAndPositionOnlyEvidenceUseExplicitLabels() {
        let text = SearchMatchPresentation.attributedText(
            context: SearchMatchContext(
                mode: .regex,
                fragments: [SearchMatchFragment(source: .content, text: "…archive.txt", highlightedRanges: [])],
                occurrenceCount: 3,
                occurrenceCountIsTruncated: true,
                isPositionOnly: true
            ),
            itemType: .file,
            metadataPrefix: nil
        )

        XCTAssertEqual(String(text.characters), "3+ matches · Position match · Path · …archive.txt")
        XCTAssertEqual(highlightedRunCount(in: text), 0)
    }

    func testImageAndNoteEvidenceUseExplicitSourceLabels() {
        let text = SearchMatchPresentation.attributedText(
            context: SearchMatchContext(
                mode: .exact,
                fragments: [
                    fragment(source: .content, text: "image clue", offset: 6, length: 4),
                    fragment(source: .note, text: "note clue", offset: 5, length: 4)
                ],
                occurrenceCount: 2,
                occurrenceCountIsTruncated: false,
                isPositionOnly: false
            ),
            itemType: .image,
            metadataPrefix: nil
        )

        XCTAssertEqual(String(text.characters), "2 matches · Image · image clue  /  Note · note clue")
    }

    func testBlankFragmentShowsPlaceholder() {
        let context = SearchMatchContext(
            mode: .regex,
            fragments: [SearchMatchFragment(source: .content, text: "", highlightedRanges: [])],
            occurrenceCount: 2,
            occurrenceCountIsTruncated: false,
            isPositionOnly: true
        )

        let text = SearchMatchPresentation.attributedText(context: context, itemType: .text, metadataPrefix: nil)
        XCTAssertEqual(String(text.characters), "2 matches · Position match · (Blank content)")
        XCTAssertEqual(
            SearchMatchPresentation.accessibilityDescription(context: context, itemType: .text),
            "Regex search. 2 matches found. Position match. Content: (Blank content)."
        )
    }

    func testRowLabelRendersSearchEvidenceInsteadOfMetadata() throws {
        let item = ClipboardItemDTO(
            id: UUID(),
            type: .text,
            contentHash: "evidence-row",
            plainText: "# 周报\n\n本周沪深 300 指数上涨，创业板指数回落。\n" + String(repeating: "补充说明。", count: 40),
            appBundleID: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            lastUsedAt: Date(timeIntervalSince1970: 1_700_000_000),
            isPinned: false,
            sizeBytes: 512,
            thumbnailPath: nil,
            storageRef: nil,
            useCount: 1
        )
        let context = try XCTUnwrap(SearchMatchContextBuilder.makeContext(
            plainText: item.plainText,
            note: item.note,
            request: SearchRequest(query: "指数", mode: .exact),
            coverage: .complete
        ))
        XCTAssertEqual(context.occurrenceCount, 2)

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            let plain = try renderRowLabel(item: item, context: nil, appearance: appearanceName)
            let evidence = try renderRowLabel(item: item, context: context, appearance: appearanceName)
            XCTAssertNotEqual(plain, evidence, "evidence must replace the metadata line in \(appearanceName.rawValue)")
        }
    }

    private func renderRowLabel(
        item: ClipboardItemDTO,
        context: SearchMatchContext?,
        appearance: NSAppearance.Name
    ) throws -> Data {
        let label = HistoryItemRowLabel(
            item: item,
            descriptor: HistoryItemRowDescriptor(item: item, settings: .default),
            searchMatchContext: context,
            statusMessage: nil,
            quickSlot: 1,
            interactionCoordinator: HistoryListInteractionCoordinator()
        )
        let hostingView = NSHostingView(rootView: label.frame(width: 480, height: 64))
        hostingView.appearance = NSAppearance(named: appearance)
        hostingView.frame = NSRect(x: 0, y: 0, width: 480, height: 64)
        hostingView.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds))
        hostingView.cacheDisplay(in: hostingView.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func fragment(
        source: SearchMatchSource,
        text: String,
        offset: Int,
        length: Int
    ) -> SearchMatchFragment {
        SearchMatchFragment(
            source: source,
            text: text,
            highlightedRanges: [SearchMatchTextRange(offset: offset, length: length)]
        )
    }

    private func highlightedRunCount(in text: AttributedString) -> Int {
        highlightedRuns(in: text).count
    }

    private func highlightedRuns(in text: AttributedString) -> [AttributedString.Runs.Run] {
        text.runs.filter { $0[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] != nil }
    }
}
