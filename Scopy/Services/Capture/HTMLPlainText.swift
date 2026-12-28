import Foundation

/// The visible text of an HTML document, produced from its bytes alone: no network, no file
/// access, and no main-thread work.
///
/// Rich captures deduplicate by this text and existing history was hashed with the text of
/// AppKit's HTML importer, so line breaks, list markers, table cells and whitespace follow that
/// importer. Images contribute nothing; the importer wrote U+FFFC for each one, which made
/// different image-only copies equal.
struct HTMLPlainText {
    static func text(of html: String) -> String {
        var builder = HTMLPlainText()
        var tokenizer = HTMLTokenizer(html)
        while let token = tokenizer.next() {
            switch token {
            case .text(let text): builder.append(text)
            case .tag(let tag) where tag.isClosing: builder.close(tag.name)
            case .tag(let tag): builder.open(tag)
            }
        }
        builder.closeElements(from: 0)
        return String(decoding: builder.output, as: UTF8.self)
    }

    private enum Flow {
        case inline
        /// `display: block`. Inside a list item it ends with a line separator, not a paragraph.
        case block
        /// Lists, list items, table parts and other block-level boxes.
        case paragraph
    }

    private struct Element {
        let name: String
        let flow: Flow
        let isHidden: Bool
        let keepsWhitespace: Bool
        /// Output length when the element opened; an element that adds nothing is an empty line.
        let start: Int
    }

    private struct List {
        let marker: String
        /// The number of the last paragraph; an ordered list counts from its `start`.
        var paragraphCount: Int
    }

    private enum LastCharacter {
        case newline, lineSeparator, space, otherWhitespace, text
    }

    /// Browsers stop nesting at the same depth.
    private static let maximumDepth = 512

    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "center", "dd", "details", "dialog", "dir", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup",
        "hr", "legend", "listing", "main", "menu", "nav", "p", "pre", "search", "section", "summary", "xmp"
    ]
    private static let tableParts: Set<String> = ["caption", "thead", "tbody", "tfoot", "tr", "td", "th"]
    private static let paragraphs: Set<String> = tableParts.union(["table", "ul", "ol", "li"])
    private static let voidElements: Set<String> = [
        "area", "base", "col", "embed", "img", "input", "link", "meta", "param", "source", "track", "wbr"
    ]
    private static let hiddenElements: Set<String> = [
        "annotation", "annotation-xml", "audio", "datalist", "rp", "template"
    ]
    private static let blocksThatKeepParagraphOpen: Set<String> = ["dd", "dt", "legend"]
    private static let lineSeparator = Array("\u{2028}".utf8)

    private var output: [UInt8] = []
    private var lastCharacter = LastCharacter.newline
    /// The last character is a collapsed space or a generated break, which a following paragraph
    /// break replaces.
    private var lastCharacterIsSoft = false
    private var elements: [Element] = []
    private var lists: [List] = []

    // MARK: - Elements

    private mutating func open(_ tag: HTMLTokenizer.Tag) {
        let name = tag.name
        switch name {
        case "html", "head", "body":
            return
        case "br":
            appendLineBreak(tag)
            return
        default:
            if Self.voidElements.contains(name) { return }
            if Self.tableParts.contains(name), !elements.contains(where: { $0.name == "table" }) { return }
        }
        closeElements(endedByOpening: name)

        let style = tag.attribute("style").map(Self.declarations) ?? [:]
        let parent = elements.last
        let display = style["display"]
        let isHidden = parent?.isHidden == true || Self.hiddenElements.contains(name) || display == "none"
            || (display == nil && tag.attribute("hidden") != nil)
        let flow: Flow
        if let display, display.hasPrefix("inline") || display == "contents" {
            flow = .inline
        } else if Self.paragraphs.contains(name) {
            flow = .paragraph
        } else if display == "block" || (display == nil && Self.blocks.contains(name)) {
            flow = .block
        } else {
            flow = display == nil ? .inline : .paragraph
        }
        let keepsWhitespace = style["white-space"].map { $0.hasPrefix("pre") }
            ?? (["pre", "textarea", "listing", "xmp"].contains(name) || parent?.keepsWhitespace == true)

        if !isHidden, flow == .paragraph || (flow == .block && lists.isEmpty) { endParagraph() }
        guard elements.count < Self.maximumDepth else { return }
        elements.append(Element(
            name: name, flow: flow, isHidden: isHidden, keepsWhitespace: keepsWhitespace, start: output.count
        ))
        if name == "ul" || name == "ol" {
            let first = tag.attribute("start").flatMap { Int($0) } ?? 1
            lists.append(List(marker: listMarker(for: tag, style: style), paragraphCount: max(0, min(first, 1_000_000) - 1)))
        }
        if name == "q", !isHidden { append(ArraySlice("“".utf8)) }
        if name == "hr" { closeElements(from: elements.count - 1) }
    }

    private mutating func close(_ name: String) {
        switch name {
        case "html", "head", "body":
            return
        case "br":
            endParagraph(always: true)
            return
        default:
            break
        }
        let isTablePart = name == "table" || Self.tableParts.contains(name)
        guard let index = elements.lastIndex(where: { element in
            element.name == name || (isTablePart ? element.name == "table" : Self.isScopeBoundary(element.name))
        }), elements[index].name == name else {
            if name == "p" {
                // An unmatched `</p>` is an empty paragraph.
                endParagraph()
                endParagraph(always: true)
            }
            return
        }
        if name == "q", !elements[index].isHidden { append(ArraySlice("”".utf8)) }
        if elements[index].flow == .inline, name != "ul", name != "ol",
           elements[(index + 1)...].contains(where: { $0.flow != .inline }) {
            // `<b><p>a</b>b</p>`: the formatting ends, the paragraph inside it stays open.
            elements.remove(at: index)
        } else {
            closeElements(from: index)
        }
    }

    private static func isScopeBoundary(_ name: String) -> Bool {
        name == "table" || name == "td" || name == "th" || name == "caption"
    }

    /// Closes the elements whose end tag HTML lets an author omit before `name`.
    private mutating func closeElements(endedByOpening name: String) {
        let ended: Set<String>
        let boundary: (String) -> Bool
        switch name {
        case "li":
            ended = ["li"]
            boundary = { $0 == "ul" || $0 == "ol" || $0 == "menu" || Self.isScopeBoundary($0) }
        case "dt", "dd":
            ended = ["dt", "dd"]
            boundary = { $0 == "dl" || Self.isScopeBoundary($0) }
        case "td", "th":
            ended = ["td", "th", "caption"]
            boundary = { $0 == "table" }
        case "tr":
            ended = ["tr", "caption"]
            boundary = { $0 == "table" }
        case "thead", "tbody", "tfoot", "caption":
            ended = ["thead", "tbody", "tfoot", "caption"]
            boundary = { $0 == "table" }
        default:
            guard Self.blocks.contains(name) || Self.paragraphs.contains(name),
                  !Self.blocksThatKeepParagraphOpen.contains(name) else { return }
            ended = ["p"]
            boundary = Self.isScopeBoundary
        }
        guard let index = elements.lastIndex(where: { ended.contains($0.name) || boundary($0.name) }),
              ended.contains(elements[index].name) else { return }
        closeElements(from: index)
    }

    private mutating func closeElements(from index: Int) {
        while elements.count > index {
            let element = elements.removeLast()
            if !element.isHidden {
                switch element.flow {
                case .inline:
                    break
                case .block where !lists.isEmpty:
                    appendLineSeparator()
                case .block, .paragraph:
                    let isEmpty = output.count <= element.start
                    if isEmpty, element.name == "li" { appendListMarkerIfNeeded() }
                    endParagraph(always: isEmpty)
                }
            }
            if element.name == "ul" || element.name == "ol" { lists.removeLast() }
        }
    }

    // MARK: - Text

    private mutating func append(_ text: ArraySlice<UInt8>) {
        guard elements.last?.isHidden != true else { return }
        if elements.last?.keepsWhitespace == true {
            appendPreformatted(text)
            return
        }

        var pendingSpace = false
        var isLeading = true
        let suppressesLeadingSpace = switch lastCharacter {
        case .newline, .lineSeparator, .otherWhitespace: true
        case .space: lastCharacterIsSoft
        case .text: false
        }
        var index = text.startIndex
        while index < text.endIndex {
            // The importer also treats U+200B as a collapsible space.
            let isZeroWidthSpace = text[index] == 0xE2 && text[index...].starts(with: [0xE2, 0x80, 0x8B])
            if isZeroWidthSpace || text[index].isHTMLWhitespace {
                pendingSpace = !isLeading || !suppressesLeadingSpace
                index += isZeroWidthSpace ? 3 : 1
                continue
            }
            if isLeading || pendingSpace { appendListMarkerIfNeeded() }
            if pendingSpace { output.append(0x20) }
            output.append(text[index])
            lastCharacter = .text
            lastCharacterIsSoft = false
            pendingSpace = false
            isLeading = false
            index += 1
        }
        if pendingSpace {
            output.append(0x20)
            lastCharacter = .space
            lastCharacterIsSoft = true
        }
    }

    private mutating func appendPreformatted(_ text: ArraySlice<UInt8>) {
        var text = text
        if text.first == 0x0A, let element = elements.last, element.name == "pre", output.count == element.start {
            text.removeFirst() // HTML ignores the line break right after `<pre>`.
        }
        guard let first = text.first else { return }
        if lastCharacterIsSoft, first == 0x0A || first == 0x0D || first == 0x0C { removeSoftCharacter() }
        for byte in text {
            appendListMarkerIfNeeded()
            output.append(byte)
            lastCharacter = switch byte {
            case 0x0A: .newline
            case 0x20: .space
            case 0x09, 0x0C, 0x0D: .otherWhitespace
            default: .text
            }
        }
        lastCharacterIsSoft = false
    }

    // MARK: - Breaks

    private mutating func endParagraph(always: Bool = false) {
        guard always || lastCharacter != .newline else { return }
        if lastCharacterIsSoft, lastCharacter == .space || lastCharacter == .lineSeparator { removeSoftCharacter() }
        output.append(0x0A)
        lastCharacter = .newline
        lastCharacterIsSoft = true
    }

    private mutating func appendLineSeparator() {
        appendListMarkerIfNeeded()
        output.append(contentsOf: Self.lineSeparator)
        lastCharacter = .lineSeparator
        lastCharacterIsSoft = true
    }

    private mutating func appendLineBreak(_ tag: HTMLTokenizer.Tag) {
        guard elements.last?.isHidden != true, tag.attribute("class") != "Apple-interchange-newline" else { return }
        switch elements.last(where: { $0.flow != .inline })?.name {
        case "p", "li", "h1", "h2", "h3", "h4", "h5", "h6":
            appendLineSeparator()
        default:
            output.append(0x0A)
            lastCharacter = .newline
            lastCharacterIsSoft = true
        }
    }

    private mutating func removeSoftCharacter() {
        guard !output.isEmpty else { return }
        output.removeLast(lastCharacter == .lineSeparator ? Self.lineSeparator.count : 1)
    }

    // MARK: - Lists

    /// Every paragraph inside a list starts with that list's marker.
    private mutating func appendListMarkerIfNeeded() {
        guard lastCharacter == .newline, let index = lists.indices.last else { return }
        lists[index].paragraphCount += 1
        let marker = Self.markerText(lists[index].marker, number: lists[index].paragraphCount)
        output.append(contentsOf: "\t\(marker)\t".utf8)
    }

    private func listMarker(for tag: HTMLTokenizer.Tag, style: [String: String]) -> String {
        let styled = (style["list-style-type"] ?? style["list-style"])?.split(separator: " ").map(String.init)
        if let known = styled?.first(where: { Self.markerText($0, number: 1) != "1" || $0 == "decimal" }) { return known }
        let type = tag.attribute("type")
        guard tag.name == "ul" else {
            return switch type {
            case "a": "lower-alpha"
            case "A": "upper-alpha"
            case "i": "lower-roman"
            case "I": "upper-roman"
            default: "decimal"
            }
        }
        if let type = type?.lowercased(), ["disc", "circle", "square"].contains(type) { return type }
        return ["disc", "circle"].indices.contains(lists.count) ? ["disc", "circle"][lists.count] : "square"
    }

    private static func markerText(_ marker: String, number: Int) -> String {
        switch marker {
        case "none": return ""
        case "disc": return "•"
        case "circle": return "◦"
        case "square": return "▪"
        case "lower-alpha", "lower-latin": return alphabetic(number)
        case "upper-alpha", "upper-latin": return alphabetic(number).uppercased()
        case "lower-roman": return roman(number)
        case "upper-roman": return roman(number).uppercased()
        default: return String(number)
        }
    }

    private static func alphabetic(_ number: Int) -> String {
        var text = ""
        var rest = number
        while rest > 0 {
            text = String(UnicodeScalar(UInt8(0x61 + (rest - 1) % 26))) + text
            rest = (rest - 1) / 26
        }
        return text
    }

    private static func roman(_ number: Int) -> String {
        guard number < 4_000 else { return String(number) }
        var text = ""
        var rest = number
        for (value, digits) in [
            (1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
            (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")
        ] {
            while rest >= value {
                text += digits
                rest -= value
            }
        }
        return text
    }

    /// The declarations of a `style` attribute that decide layout here.
    private static func declarations(_ style: String) -> [String: String] {
        var declarations: [String: String] = [:]
        for declaration in style.split(separator: ";") {
            guard let colon = declaration.firstIndex(of: ":") else { continue }
            let property = declaration[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard ["display", "white-space", "list-style", "list-style-type"].contains(property) else { continue }
            declarations[property] = declaration[declaration.index(after: colon)...].prefix { $0 != "!" }
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return declarations
    }
}
