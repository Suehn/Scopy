import AppKit
import Foundation

/// Text representation of a capture: which of `.string`, RTF text and HTML text is stored, the
/// Markdown/TeX heuristics behind that choice, RTF/HTML/KaTeX extraction, and `normalizeText`.
enum CapturedTextExtraction {
    /// Chooses between the pasteboard `.string` and the text extracted from the rich payload.
    ///
    /// Prefer the pasteboard-provided `.string` when it is a faithful plain-text representation of the rich
    /// payload. Some apps provide `.string` that is already a lossy transformation (e.g. rich -> Markdown), which
    /// can corrupt TeX-heavy content; in those cases, fall back to the text extracted from the rich payload.
    private static func preferredPlainText(candidate: String?, extracted: String?, type: ClipboardItemType) -> String {
        let candidate = candidate ?? ""
        if candidate.isEmpty {
            return extracted ?? ""
        }

        guard let extracted, !extracted.isEmpty else {
            return candidate
        }

        if Self.normalizeText(candidate) == Self.normalizeText(extracted) {
            return candidate
        }

        // Some producers place the authored Markdown in `text/plain` and its rendered copy in `text/html`.
        // Preserve that source representation when it is clearly Markdown and the HTML-derived text confirms
        // that both payloads describe the same content. The HTML payload itself remains the stored rich payload.
        if type == .html, Self.isClearlyStructuredMarkdown(candidate) {
            if Self.textRepresentationsAreRelated(candidate, extracted) {
                return candidate
            }
            return extracted
        }

        // If the extracted text is TeX-heavy and the pasteboard `.string` differs materially from it, prefer the
        // extracted version to avoid storing a transformed/Markdown-converted representation.
        if Self.containsTeXCommands(extracted) {
            return extracted
        }

        return candidate
    }

    /// Whether HTML extraction can produce TeX, including delimiters synthesized from math annotations.
    private static func mayContainTeXCharacters(htmlData: Data, string: String?) -> Bool {
        if let string, string.contains("\\") || string.contains("$") {
            return true
        }
        let backslash = UInt8(ascii: "\\"), dollar = UInt8(ascii: "$"), ampersand = UInt8(ascii: "&"), hash = UInt8(ascii: "#")
        var previous: UInt8 = 0
        for byte in htmlData {
            if byte == backslash || byte == dollar { return true }
            if previous == ampersand, byte == hash { return true }
            previous = byte
        }
        // Math annotations such as `E = mc^2` need extraction even without literal TeX delimiters.
        if let text = Self.decodeHTMLDataToString(htmlData) {
            if text.range(of: "application/x-tex", options: .caseInsensitive) != nil
                || text.range(of: "&dollar", options: .caseInsensitive) != nil
                || text.range(of: "&bsol", options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    /// Text-representation extraction off the main thread. HTML text is extracted only when it can change
    /// the stored text.
    static func makeTextRawData(
        rtfData: Data?,
        htmlData: Data?,
        string: String?,
        appBundleID: String?
    ) async -> ClipboardMonitor.RawClipboardData? {
        // 3. RTF
        if let rtfData {
            let rtfPlainText = Self.normalizeText(
                Self.preferredPlainText(candidate: string, extracted: Self.extractPlainTextFromRTF(rtfData), type: .rtf)
            )
            var plainText = rtfPlainText
            if let htmlData {
                // The HTML text can only win when the RTF text is empty or fragmented, or when TeX may be
                // involved (`shouldPreferRichPlainText`); otherwise the extraction is skipped.
                let htmlTextCanWin = rtfPlainText.isEmpty
                    || Self.isLikelyFragmentedCopyText(rtfPlainText)
                    || Self.mayContainTeXCharacters(htmlData: htmlData, string: string)
                if htmlTextCanWin {
                    let extracted = Self.extractPlainTextFromHTML(htmlData)
                    let htmlPlainText = Self.normalizeText(
                        Self.preferredPlainText(candidate: string, extracted: extracted, type: .html)
                    )
                    if Self.shouldPreferRichPlainText(htmlPlainText, over: rtfPlainText) {
                        plainText = htmlPlainText
                    }
                }
            }
            return ClipboardMonitor.RawClipboardData(
                type: .rtf,
                plainText: plainText,
                rawData: rtfData,
                appBundleID: appBundleID,
                sizeBytes: rtfData.count
            )
        }

        // 4. HTML
        if let htmlData {
            let candidate = string ?? ""
            // `preferredPlainText` returns the pasteboard string unless it is empty, is authored Markdown,
            // or the HTML text carries TeX; only those cases need the HTML text.
            let needsHTMLText = candidate.isEmpty
                || Self.isClearlyStructuredMarkdown(candidate)
                || Self.mayContainTeXCharacters(htmlData: htmlData, string: string)
            let plainText: String
            if needsHTMLText {
                let extracted = Self.extractPlainTextFromHTML(htmlData)
                plainText = Self.normalizeText(Self.preferredPlainText(candidate: string, extracted: extracted, type: .html))
            } else {
                plainText = Self.normalizeText(candidate)
            }
            return ClipboardMonitor.RawClipboardData(
                type: .html,
                plainText: plainText,
                rawData: htmlData,
                appBundleID: appBundleID,
                sizeBytes: htmlData.count
            )
        }

        // 5. Plain text: the lowest-priority representation.
        if let string {
            let normalizedText = Self.normalizeText(string)
            return ClipboardMonitor.RawClipboardData(
                type: .text,
                plainText: normalizedText,
                rawData: nil,
                appBundleID: appBundleID,
                sizeBytes: normalizedText.utf8.count
            )
        }
        return nil
    }

    private static func isClearlyStructuredMarkdown(_ text: String) -> Bool {
        // This is intentionally stricter than preview eligibility. Clipboard MIME selection should only override
        // rich-text extraction for unambiguous source Markdown, not prose that happens to contain punctuation.
        let sample = text.count > 64_000 ? String(text.prefix(64_000)) : text
        let lines = sample.split(separator: "\n", omittingEmptySubsequences: false)

        var score = 0
        var listItemCount = 0
        var blockquoteCount = 0
        var fenceCount = 0
        var sawTableRow = false
        var sawTableDelimiter = false

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                fenceCount += 1
            }
            if Self.isATXHeading(line) {
                score += 2
            }
            if Self.isMarkdownListItem(line) {
                listItemCount += 1
            }
            if line.hasPrefix("> ") {
                blockquoteCount += 1
            }
            if line.contains("|") {
                sawTableRow = true
                if Self.isMarkdownTableDelimiter(line) {
                    sawTableDelimiter = true
                }
            }
        }

        if fenceCount >= 2 { score += 2 }
        if listItemCount >= 2 { score += 2 } else if listItemCount == 1 { score += 1 }
        if blockquoteCount >= 2 { score += 2 } else if blockquoteCount == 1 { score += 1 }
        if sawTableRow && sawTableDelimiter { score += 2 }
        if Self.containsPairedMarkdownMarker("**", in: sample) || Self.containsPairedMarkdownMarker("__", in: sample) {
            score += 1
        }
        if Self.containsMarkdownLink(in: sample) { score += 2 }
        if Self.containsPairedMarkdownMarker("$$", in: sample)
            || (sample.contains("\\(") && sample.contains("\\)"))
            || (sample.contains("\\[") && sample.contains("\\]")) {
            score += 2
        }

        return score >= 2
    }

    private static func isATXHeading(_ line: String) -> Bool {
        let markerCount = line.prefix { $0 == "#" }.count
        guard (1...6).contains(markerCount), line.count > markerCount else { return false }
        return line[line.index(line.startIndex, offsetBy: markerCount)].isWhitespace
    }

    private static func isMarkdownListItem(_ line: String) -> Bool {
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
            return true
        }

        var index = line.startIndex
        var digitCount = 0
        while index < line.endIndex, line[index].isNumber, digitCount < 9 {
            digitCount += 1
            index = line.index(after: index)
        }
        guard digitCount > 0, index < line.endIndex, line[index] == "." else { return false }
        index = line.index(after: index)
        return index < line.endIndex && line[index].isWhitespace
    }

    private static func isMarkdownTableDelimiter(_ line: String) -> Bool {
        let cells = line.split(separator: "|", omittingEmptySubsequences: true)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            let core = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 3 && core.allSatisfy { $0 == "-" }
        }
    }

    private static func containsPairedMarkdownMarker(_ marker: String, in text: String) -> Bool {
        guard let first = text.range(of: marker) else { return false }
        return text[first.upperBound...].range(of: marker) != nil
    }

    private static func containsMarkdownLink(in text: String) -> Bool {
        guard let closeBracket = text.range(of: "](") else { return false }
        return text[..<closeBracket.lowerBound].contains("[")
            && text[closeBracket.upperBound...].contains(")")
    }

    private static func textRepresentationsAreRelated(_ candidate: String, _ extracted: String) -> Bool {
        let candidateTokens = Self.comparisonTokens(in: candidate)
        let extractedTokens = Self.comparisonTokens(in: extracted)
        guard candidateTokens.count >= 2, extractedTokens.count >= 2 else { return false }

        var candidateCounts: [String: Int] = [:]
        candidateCounts.reserveCapacity(candidateTokens.count)
        for token in candidateTokens {
            candidateCounts[token, default: 0] += 1
        }

        var commonCount = 0
        for token in extractedTokens {
            guard let count = candidateCounts[token], count > 0 else { continue }
            commonCount += 1
            candidateCounts[token] = count - 1
        }

        let extractedCoverage = Double(commonCount) / Double(extractedTokens.count)
        let candidateCoverage = Double(commonCount) / Double(candidateTokens.count)
        return extractedCoverage >= 0.75 && candidateCoverage >= 0.65
    }

    private static func comparisonTokens(in text: String) -> [String] {
        let bounded = text.count > 64_000 ? String(text.prefix(64_000)) : text
        let sample = Self.strippingInlineMarkdownDestinations(bounded)
        var tokens: [String] = []
        tokens.reserveCapacity(min(sample.count / 5, 8_192))
        var current = ""

        for character in sample.lowercased() {
            // Ideographs do not need spaces between words. Rich extraction may join table cells
            // or strip emphasis inside a sentence; neither should change their comparison units.
            if character.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                if !current.isEmpty {
                    tokens.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                tokens.append(String(character))
            } else if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func strippingInlineMarkdownDestinations(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex

        while index < text.endIndex {
            let next = text.index(after: index)
            if text[index] == "]", next < text.endIndex, text[next] == "(" {
                var cursor = text.index(after: next)
                var depth = 1
                var isEscaped = false

                while cursor < text.endIndex {
                    let character = text[cursor]
                    let after = text.index(after: cursor)
                    if isEscaped {
                        isEscaped = false
                    } else if character == "\\" {
                        isEscaped = true
                    } else if character == "(" {
                        depth += 1
                    } else if character == ")" {
                        depth -= 1
                        if depth == 0 {
                            result.append("]")
                            index = after
                            break
                        }
                    }
                    cursor = after
                }

                if depth == 0 {
                    continue
                }
            }

            result.append(text[index])
            index = next
        }

        return result
    }

    private static func containsTeXCommands(_ text: String) -> Bool {
        // Heuristic: detect common TeX signals so we can prefer an extracted rich payload representation
        // over a corrupted pasteboard `.string` (e.g. KaTeX/MathML selection from web pages).
        if !text.contains("\\") && !text.contains("$") {
            return false
        }

        var sawBackslash = false
        var dollarCount = 0
        for ch in text {
            if ch == "$" {
                dollarCount += 1
                if dollarCount >= 2 { return true }
            }

            if sawBackslash {
                if ch.isLetter { return true } // \frac, \varepsilon, ...
                if ch == "(" || ch == "[" || ch == ")" || ch == "]" { return true } // \( \) \[ \]
                sawBackslash = false
                continue
            }

            if ch == "\\" {
                sawBackslash = true
            }
        }

        return false
    }

    private static func shouldPreferRichPlainText(_ candidate: String, over baseline: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        if baseline.isEmpty { return true }

        if Self.containsTeXCommands(candidate), !Self.containsTeXCommands(baseline) {
            return true
        }

        if Self.isLikelyFragmentedCopyText(baseline), !Self.isLikelyFragmentedCopyText(candidate) {
            return true
        }

        return false
    }

    private static func isLikelyFragmentedCopyText(_ text: String) -> Bool {
        // Typical symptom when copying KaTeX-rendered equations as plain text: a lot of 1-2 character lines.
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count >= 8 else { return false }

        var shortLineCount = 0
        for line in lines {
            if line.count <= 2 { shortLineCount += 1 }
        }

        return Double(shortLineCount) / Double(lines.count) >= 0.6
    }

    /// Canonical text for both the content hash and the stored plain text: unifies line
    /// separators, replaces NBSP, removes BOM, and trims surrounding whitespace. Replayed text
    /// therefore loses its surrounding whitespace (architecture-review-2026-09 §3.2).
    private static func normalizeText(_ text: String) -> String {
        // Plain LF text only needs trimming. Inspect scalars rather than Characters so a
        // CRLF grapheme or a separator next to a combining mark cannot escape replacement.
        let needsReplacement = text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x0D, 0x85, 0xA0, 0x2028, 0x2029, 0xFEFF: true
            default: false
            }
        }
        guard needsReplacement else { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
            // Unicode line separators become '\n'.
            .replacingOccurrences(of: "\u{2028}", with: "\n") // LINE SEPARATOR
            .replacingOccurrences(of: "\u{2029}", with: "\n") // PARAGRAPH SEPARATOR
            .replacingOccurrences(of: "\u{0085}", with: "\n") // NEXT LINE
            // Normalize NBSP/BOM that commonly appear in PDF/web copies.
            .replacingOccurrences(of: "\u{00A0}", with: " ")  // NO-BREAK SPACE
            .replacingOccurrences(of: "\u{FEFF}", with: "")   // BOM / ZERO WIDTH NO-BREAK SPACE
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func extractPlainTextFromRTF(_ data: Data) -> String? {
        guard let attributedString = NSAttributedString(rtf: data, documentAttributes: nil) else {
            return nil
        }
        return attributedString.string
    }

    /// Reads only `data`; resources the document refers to are never loaded.
    static func extractPlainTextFromHTML(_ data: Data) -> String? {
        guard let html = Self.decodeHTMLDataToString(data) else { return nil }
        if html.range(of: "application/x-tex", options: .caseInsensitive) != nil {
            let extracted = Self.extractMarkdownLikeTextFromKaTeXHTML(html)
            if !extracted.isEmpty {
                return extracted
            }
        }
        return HTMLPlainText.text(of: html)
    }

    /// Byte order mark, then the declared charset, then UTF-8, which pasteboard HTML normally is
    /// without saying so. Bytes that fit none of these keep the declared charset, or are guessed without one.
    private static func decodeHTMLDataToString(_ data: Data) -> String? {
        let start = Array(data.prefix(3))
        if start == [0xEF, 0xBB, 0xBF] { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if start.starts(with: [0xFF, 0xFE]) || start.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        // Markup starts with ASCII, so a zero in the first pair is UTF-16 without a mark.
        if start.count > 1, start[0] == 0 || start[1] == 0 {
            return String(data: data, encoding: start[0] == 0 ? .utf16BigEndian : .utf16LittleEndian)
        }
        let declared = Self.declaredHTMLEncoding(in: data)
        if let declared, let html = String(data: data, encoding: declared) { return html }
        if let html = String(data: data, encoding: .utf8) { return html }
        // A few damaged bytes do not change a declared encoding; they become U+FFFD.
        let options: [StringEncodingDetectionOptionsKey: Any] = if let declared {
            [.suggestedEncodingsKey: [declared.rawValue], .useOnlySuggestedEncodingsKey: true, .allowLossyKey: true]
        } else {
            [.allowLossyKey: false]
        }
        var decoded: NSString?
        let encoding = NSString.stringEncoding(
            for: data, encodingOptions: options, convertedString: &decoded, usedLossyConversion: nil
        )
        if encoding != 0, let decoded { return decoded as String }
        return String(data: data, encoding: .isoLatin1)
    }

    private static func declaredHTMLEncoding(in data: Data) -> String.Encoding? {
        guard let head = String(data: data.prefix(4_096), encoding: .isoLatin1),
              let declaration = head.range(
                of: #"<meta[^>]*charset\s*=\s*["']?\s*[A-Za-z0-9_:.-]+"#, options: [.regularExpression, .caseInsensitive]
              ),
              let name = head[declaration].split(whereSeparator: { "=\"' \t\r\n\u{0C}".contains($0) }).last else {
            return nil
        }
        // Like browsers, read each label as the superset that real pages use.
        let encoding: CFStringEncodings
        switch name.lowercased() {
        case "utf-16", "utf-16le", "utf-16be":
            return .utf8 // The declaration itself was readable as ASCII.
        case "iso-8859-1", "latin1", "us-ascii", "ascii":
            return .windowsCP1252
        case "gb2312", "gb_2312-80", "gbk", "x-gbk", "gb18030": encoding = .GB_18030_2000
        case "big5", "big5-hkscs": encoding = .big5_HKSCS_1999
        case "shift_jis", "shift-jis", "sjis", "x-sjis": encoding = .dosJapanese
        case "euc-kr", "ks_c_5601-1987": encoding = .dosKorean
        default:
            let encoding = CFStringConvertIANACharSetNameToEncoding(String(name) as CFString)
            guard encoding != kCFStringEncodingInvalidId else { return nil }
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
        }
        return String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encoding.rawValue))
        )
    }

    private static func extractMarkdownLikeTextFromKaTeXHTML(_ html: String) -> String {
        // Fast path: avoid work when there's no KaTeX marker.
        if !html.localizedCaseInsensitiveContains("katex") {
            return ""
        }

        var output = ""
        output.reserveCapacity(min(html.utf8.count, 16_384))

        var inKaTeX = false
        var kaTeXSpanDepth = 0
        var kaTeXIsDisplay = false

        var inAnnotation = false
        var annotationIsDisplay = false
        var annotationBuffer = ""

        var tokenizer = HTMLTokenizer(html)
        while let token = tokenizer.next() {
            let tag: HTMLTokenizer.Tag
            switch token {
            case .text(let text):
                if inAnnotation {
                    annotationBuffer.append(String(decoding: text, as: UTF8.self))
                } else if !inKaTeX {
                    Self.appendCollapsingWhitespace(String(decoding: text, as: UTF8.self), to: &output)
                }
                continue
            case .tag(let next):
                tag = next
            }

            if inAnnotation {
                if tag.isClosing, tag.name == "annotation" {
                    let tex = annotationBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    annotationBuffer = ""
                    inAnnotation = false

                    if !tex.isEmpty {
                        if annotationIsDisplay {
                            Self.appendNewlines(1, to: &output)
                            output.append("$$\n")
                            output.append(tex)
                            output.append("\n$$")
                            Self.appendNewlines(1, to: &output)
                        } else {
                            output.append("$")
                            output.append(tex)
                            output.append("$")
                        }
                    }
                }
                continue
            }

            switch tag.name {
            case "br":
                Self.appendNewlines(1, to: &output)
            case "p", "div", "section", "article":
                if tag.isClosing {
                    Self.appendNewlines(2, to: &output)
                }
            case "h1", "h2", "h3", "h4", "h5", "h6":
                if tag.isClosing {
                    Self.appendNewlines(2, to: &output)
                } else if let level = Int(tag.name.dropFirst()) {
                    Self.appendNewlines(output.isEmpty ? 0 : 2, to: &output)
                    output.append(String(repeating: "#", count: level))
                    output.append(" ")
                }
            case "li":
                if tag.isClosing {
                    Self.appendNewlines(1, to: &output)
                } else {
                    Self.appendNewlines(output.isEmpty ? 0 : 1, to: &output)
                    output.append("- ")
                }
            case "annotation":
                if !tag.isClosing, tag.attribute("encoding")?.lowercased() == "application/x-tex" {
                    inAnnotation = true
                    annotationIsDisplay = kaTeXIsDisplay
                    annotationBuffer = ""
                }
            case "span":
                if tag.isClosing {
                    if inKaTeX {
                        kaTeXSpanDepth -= 1
                        if kaTeXSpanDepth <= 0 {
                            inKaTeX = false
                            kaTeXSpanDepth = 0
                            kaTeXIsDisplay = false
                        }
                    }
                } else {
                    if inKaTeX {
                        kaTeXSpanDepth += 1
                    } else if let classAttr = tag.attribute("class"),
                              classAttr.localizedCaseInsensitiveContains("katex") {
                        inKaTeX = true
                        kaTeXSpanDepth = 1
                        kaTeXIsDisplay = classAttr.localizedCaseInsensitiveContains("katex-display")
                    }
                }
            default:
                break
            }
        }

        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func appendCollapsingWhitespace(_ text: String, to output: inout String) {
        for ch in text {
            if ch.isWhitespace || ch.isNewline {
                if output.isEmpty { continue }
                if output.last == " " || output.last == "\n" { continue }
                output.append(" ")
            } else {
                output.append(ch)
            }
        }
    }

    private static func appendNewlines(_ count: Int, to output: inout String) {
        guard count > 0 else { return }
        while output.last == " " {
            output.removeLast()
        }
        let existingNewlines = output.reversed().prefix { $0 == "\n" }.count
        output.append(String(repeating: "\n", count: max(0, count - existingNewlines)))
    }
}
