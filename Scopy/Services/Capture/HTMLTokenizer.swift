import Foundation

/// Splits HTML that is already in memory into text and tags. It never loads a resource.
/// Comments and the contents of elements that are never rendered as text are dropped here.
struct HTMLTokenizer {
    struct Tag {
        /// Lowercased element name.
        let name: String
        let isClosing: Bool
        fileprivate let attributes: ArraySlice<UInt8>

        /// The value of the first attribute with this lowercased name; empty when it has no value.
        func attribute(_ name: String) -> String? {
            var index = attributes.startIndex
            let end = attributes.endIndex
            while index < end {
                while index < end, attributes[index].isHTMLWhitespace || attributes[index] == UInt8(ascii: "/") { index += 1 }
                let nameStart = index
                while index < end, !attributes[index].isHTMLWhitespace,
                      attributes[index] != UInt8(ascii: "="), attributes[index] != UInt8(ascii: "/") { index += 1 }
                let nameEnd = index
                while index < end, attributes[index].isHTMLWhitespace { index += 1 }
                var value = attributes[index..<index]
                if index < end, attributes[index] == UInt8(ascii: "=") {
                    index += 1
                    while index < end, attributes[index].isHTMLWhitespace { index += 1 }
                    if index < end, attributes[index] == UInt8(ascii: "\"") || attributes[index] == UInt8(ascii: "'") {
                        let close = attributes[(index + 1)...].firstIndex(of: attributes[index]) ?? end
                        value = attributes[(index + 1)..<close]
                        index = min(close + 1, end)
                    } else {
                        let start = index
                        while index < end, !attributes[index].isHTMLWhitespace { index += 1 }
                        value = attributes[start..<index]
                    }
                }
                if nameEnd - nameStart == name.utf8.count,
                   HTMLTokenizer.lowercased(attributes[nameStart..<nameEnd]) == name {
                    return String(decoding: HTMLTokenizer.decodingEntities(value), as: UTF8.self)
                }
            }
            return nil
        }
    }

    enum Token {
        /// UTF-8 text between two tags, with character references decoded.
        case text(ArraySlice<UInt8>)
        case tag(Tag)
    }

    private enum Markup {
        case tag(Tag)
        case dropped
        case literalText
    }

    private static let undisplayedElements: Set<String> = [
        "script", "style", "title", "iframe", "noembed", "noframes"
    ]

    private let bytes: [UInt8]
    private var index = 0

    init(_ html: String) {
        // HTML ignores a zero byte; some producers end the data with one.
        bytes = html.replacingOccurrences(of: "\r\n", with: "\n").utf8.filter { $0 != 0 }
    }

    mutating func next() -> Token? {
        while index < bytes.count {
            let start = index
            if bytes[index] == UInt8(ascii: "<") {
                switch scanMarkup() {
                case .tag(let tag): return .tag(tag)
                case .dropped: continue
                case .literalText: index = start + 1
                }
            }
            while index < bytes.count, bytes[index] != UInt8(ascii: "<") { index += 1 }
            return .text(Self.decodingEntities(bytes[start..<index]))
        }
        return nil
    }

    /// Consumes the markup at `index`, which is at a `<`.
    private mutating func scanMarkup() -> Markup {
        guard index + 1 < bytes.count else { return .literalText }
        let isClosing = bytes[index + 1] == UInt8(ascii: "/")
        let nameStart = index + (isClosing ? 2 : 1)
        guard nameStart < bytes.count, bytes[nameStart].isASCIILetter else {
            switch bytes[index + 1] {
            case UInt8(ascii: "!") where bytes[index...].starts(with: Array("<!--".utf8)):
                index += 4
                if bytes[index...].first == UInt8(ascii: ">") { index += 1 } else { skip(past: "-->") }
                return .dropped
            case UInt8(ascii: "!"), UInt8(ascii: "?"), UInt8(ascii: "/"):
                skip(past: ">")
                return .dropped
            default:
                return .literalText
            }
        }

        var nameEnd = nameStart
        while nameEnd < bytes.count, !bytes[nameEnd].isHTMLWhitespace,
              bytes[nameEnd] != UInt8(ascii: "/"), bytes[nameEnd] != UInt8(ascii: ">") { nameEnd += 1 }
        let end = tagEnd(from: nameEnd)
        let tag = Tag(
            name: Self.lowercased(bytes[nameStart..<nameEnd]),
            isClosing: isClosing,
            attributes: bytes[nameEnd..<end]
        )
        index = min(end + 1, bytes.count)
        guard Self.undisplayedElements.contains(tag.name) else { return .tag(tag) }
        if !isClosing, bytes[end - 1] != UInt8(ascii: "/") { skipContents(of: tag.name) }
        return .dropped
    }

    /// The index of the `>` that ends a tag. One inside a quoted attribute value does not.
    private func tagEnd(from start: Int) -> Int {
        var cursor = start
        var followsEquals = false
        while cursor < bytes.count {
            let byte = bytes[cursor]
            if byte == UInt8(ascii: ">") { return cursor }
            if followsEquals, byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                guard let close = bytes[(cursor + 1)...].firstIndex(of: byte) else {
                    // An unclosed quote: end the tag at the next `>` rather than losing the rest.
                    return bytes[cursor...].firstIndex(of: UInt8(ascii: ">")) ?? bytes.count
                }
                cursor = close
                followsEquals = false
            } else if !byte.isHTMLWhitespace {
                followsEquals = byte == UInt8(ascii: "=")
            }
            cursor += 1
        }
        return cursor
    }

    private mutating func skip(past terminator: StaticString) {
        let pattern = terminator.withUTF8Buffer(Array.init)
        while index < bytes.count {
            if bytes[index] == pattern[0], bytes[index...].starts(with: pattern) {
                index += pattern.count
                return
            }
            index += 1
        }
    }

    private mutating func skipContents(of name: String) {
        let length = name.utf8.count
        while index < bytes.count {
            let nameStart = index + 2
            if bytes[index] == UInt8(ascii: "<"), nameStart + length <= bytes.count,
               bytes[index + 1] == UInt8(ascii: "/"),
               Self.lowercased(bytes[nameStart..<(nameStart + length)]) == name {
                skip(past: ">")
                return
            }
            index += 1
        }
    }

    fileprivate static func lowercased(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.map { (0x41...0x5A).contains($0) ? $0 | 0x20 : $0 }, as: UTF8.self)
    }
}

// MARK: - Character References

extension HTMLTokenizer {
    /// U+00A0...U+00FF in order. Together with `&amp;`, `&lt;`, `&gt;` and `&quot;`, only these are
    /// also recognized without the closing semicolon.
    private static let latin1Names = """
    nbsp iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 \
    acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest Agrave Aacute Acirc Atilde Auml \
    Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde \
    Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig agrave aacute acirc atilde auml aring aelig \
    ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide \
    oslash ugrave uacute ucirc uuml yacute thorn yuml
    """

    /// The other HTML 4 names, plus the HTML 5 names of ASCII punctuation.
    private static let otherNames = """
    OElig:152 oelig:153 Scaron:160 scaron:161 Yuml:178 fnof:192 circ:2C6 tilde:2DC Alpha:391 Beta:392 Gamma:393 \
    Delta:394 Epsilon:395 Zeta:396 Eta:397 Theta:398 Iota:399 Kappa:39A Lambda:39B Mu:39C Nu:39D Xi:39E \
    Omicron:39F Pi:3A0 Rho:3A1 Sigma:3A3 Tau:3A4 Upsilon:3A5 Phi:3A6 Chi:3A7 Psi:3A8 Omega:3A9 alpha:3B1 \
    beta:3B2 gamma:3B3 delta:3B4 epsilon:3B5 zeta:3B6 eta:3B7 theta:3B8 iota:3B9 kappa:3BA lambda:3BB mu:3BC \
    nu:3BD xi:3BE omicron:3BF pi:3C0 rho:3C1 sigmaf:3C2 sigma:3C3 tau:3C4 upsilon:3C5 phi:3C6 chi:3C7 psi:3C8 \
    omega:3C9 thetasym:3D1 upsih:3D2 piv:3D6 ensp:2002 emsp:2003 thinsp:2009 zwnj:200C zwj:200D lrm:200E \
    rlm:200F ndash:2013 mdash:2014 lsquo:2018 rsquo:2019 sbquo:201A ldquo:201C rdquo:201D bdquo:201E dagger:2020 \
    Dagger:2021 bull:2022 hellip:2026 permil:2030 prime:2032 Prime:2033 lsaquo:2039 rsaquo:203A oline:203E \
    frasl:2044 euro:20AC image:2111 weierp:2118 real:211C trade:2122 alefsym:2135 larr:2190 uarr:2191 rarr:2192 \
    darr:2193 harr:2194 crarr:21B5 lArr:21D0 uArr:21D1 rArr:21D2 dArr:21D3 hArr:21D4 forall:2200 part:2202 \
    exist:2203 empty:2205 nabla:2207 isin:2208 notin:2209 ni:220B prod:220F sum:2211 minus:2212 lowast:2217 \
    radic:221A prop:221D infin:221E ang:2220 and:2227 or:2228 cap:2229 cup:222A int:222B there4:2234 sim:223C \
    cong:2245 asymp:2248 ne:2260 equiv:2261 le:2264 ge:2265 sub:2282 sup:2283 nsub:2284 sube:2286 supe:2287 \
    oplus:2295 otimes:2297 perp:22A5 sdot:22C5 lceil:2308 rceil:2309 lfloor:230A rfloor:230B lang:27E8 rang:27E9 \
    loz:25CA spades:2660 clubs:2663 hearts:2665 diams:2666 \
    Tab:9 NewLine:A excl:21 num:23 dollar:24 percnt:25 apos:27 lpar:28 rpar:29 ast:2A midast:2A plus:2B comma:2C \
    period:2E sol:2F colon:3A semi:3B equals:3D quest:3F commat:40 lsqb:5B lbrack:5B bsol:5C rsqb:5D rbrack:5D \
    Hat:5E lowbar:5F grave:60 lcub:7B lbrace:7B verbar:7C vert:7C VerticalLine:7C rcub:7D rbrace:7D
    """

    private static let semicolonOptionalReferences: [String: UInt32] = {
        var references: [String: UInt32] = ["amp": 0x26, "lt": 0x3C, "gt": 0x3E, "quot": 0x22]
        for (offset, name) in latin1Names.split(separator: " ").enumerated() {
            references[String(name)] = 0xA0 + UInt32(offset)
        }
        return references
    }()

    private static let namedReferences: [String: UInt32] = {
        var references = semicolonOptionalReferences
        for entry in otherNames.split(separator: " ") {
            let parts = entry.split(separator: ":")
            references[String(parts[0])] = UInt32(parts[1], radix: 16)
        }
        return references
    }()

    /// What browsers read for a numeric reference to 0x80...0x9F: its Windows-1252 character.
    private static let windows1252: [UInt32] = [
        0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, 0x2C6, 0x2030, 0x160, 0x2039, 0x152, 0x8D, 0x17D, 0x8F,
        0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178
    ]

    fileprivate static func decodingEntities(_ text: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        guard var reference = text.firstIndex(of: UInt8(ascii: "&")) else { return text }
        var output: [UInt8] = []
        output.reserveCapacity(text.count)
        var copied = text.startIndex
        while reference < text.endIndex {
            if let (scalar, end) = character(ofReferenceAt: reference, in: text) {
                output.append(contentsOf: text[copied..<reference])
                output.append(contentsOf: String(Character(scalar)).utf8)
                copied = end
            }
            reference = text[max(copied, reference + 1)...].firstIndex(of: UInt8(ascii: "&")) ?? text.endIndex
        }
        output.append(contentsOf: text[copied...])
        return output[...]
    }

    private static func character(
        ofReferenceAt start: Int,
        in text: ArraySlice<UInt8>
    ) -> (UnicodeScalar, end: Int)? {
        var cursor = start + 1
        guard cursor < text.endIndex else { return nil }

        if text[cursor] == UInt8(ascii: "#") {
            cursor += 1
            var radix: UInt32 = 10
            if cursor < text.endIndex, text[cursor] | 0x20 == UInt8(ascii: "x") {
                radix = 16
                cursor += 1
            }
            let digits = cursor
            var value: UInt32 = 0
            while cursor < text.endIndex,
                  let digit = Character(UnicodeScalar(text[cursor])).hexDigitValue.map(UInt32.init), digit < radix {
                value = min(value * radix + digit, 0x110000)
                cursor += 1
            }
            guard cursor > digits else { return nil }
            if cursor < text.endIndex, text[cursor] == UInt8(ascii: ";") { cursor += 1 }
            if (0x80...0x9F).contains(value) { value = windows1252[Int(value - 0x80)] }
            return ((value == 0 ? nil : UnicodeScalar(value)) ?? "\u{FFFD}", cursor)
        }

        let nameStart = cursor
        // The longest known name is `VerticalLine`.
        while cursor < text.endIndex, cursor - nameStart < 12, text[cursor].isASCIIAlphanumeric { cursor += 1 }
        if cursor < text.endIndex, text[cursor] == UInt8(ascii: ";"),
           let value = namedReferences[String(decoding: text[nameStart..<cursor], as: UTF8.self)] {
            return UnicodeScalar(value).map { ($0, cursor + 1) }
        }
        while cursor > nameStart {
            if let value = semicolonOptionalReferences[String(decoding: text[nameStart..<cursor], as: UTF8.self)] {
                return UnicodeScalar(value).map { ($0, cursor) }
            }
            cursor -= 1
        }
        return nil
    }
}

extension UInt8 {
    /// Space, tab, line feed, form feed or carriage return.
    var isHTMLWhitespace: Bool {
        self == 0x20 || self == 0x0A || self == 0x09 || self == 0x0D || self == 0x0C
    }

    fileprivate var isASCIILetter: Bool { (0x61...0x7A).contains(self | 0x20) }

    fileprivate var isASCIIAlphanumeric: Bool { isASCIILetter || (0x30...0x39).contains(self) }
}
