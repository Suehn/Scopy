import Foundation

/// Decides whether a markdown item is assistant-shaped content whose degraded links may be
/// enriched, and extracts the exact candidate URLs. Recognition must cover ChatGPT web
/// copies, Codex output, and similar assistant markdown, while ordinary prose stays out.
enum LinkEnrichmentEligibility {
    static let maximumCandidateURLs = 13

    static func candidateURLs(in markdown: String) -> [String] {
        guard isAssistantContent(markdown) else { return [] }
        var seen = Set<String>()
        var results: [String] = []
        var openFence: (marker: Character, length: Int)?
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            if let fence = codeFence(onLine: line) {
                if let current = openFence {
                    if fence.marker == current.marker, fence.length >= current.length, fence.isBare {
                        openFence = nil
                    }
                } else {
                    openFence = (fence.marker, fence.length)
                }
                continue
            }
            // Links shown as code are examples, not sources to fetch.
            guard openFence == nil, let link = bareLink(onLine: String(line)) else { continue }
            guard !isNonArticleHost(link.url), seen.insert(link.url).inserted else { continue }
            guard link.label.unicodeScalars.count <= 64 else { continue }
            results.append(link.url)
            if results.count == maximumCandidateURLs { break }
        }
        return results
    }

    /// Assistant-content gate. Signals, any one of which qualifies:
    /// - links rewritten by ChatGPT's share/copy path (`utm_source=chatgpt.com`);
    /// - Codex-style absolute local file destinations;
    /// - reference-style source citations plus real markdown structure.
    static func isAssistantContent(_ markdown: String) -> Bool {
        let sample = String(markdown.prefix(80_000))
        if sample.contains("utm_source=chatgpt.com") { return true }
        if sample.contains("](/Users/") || sample.contains("](/Volumes/") || sample.contains("](~/") {
            return true
        }
        // Labels are bounded, single-line and bracket-free (as CommonMark labels are), so an unclosed `[` cannot
        // make every later match attempt rescan the rest of the sample (quadratic backtracking on an 80 KB input).
        let hasReferenceDefinitions = sample.range(
            of: #"(?m)^\[[^\[\]\n]{1,256}\]:\s+https?://"#,
            options: .regularExpression
        ) != nil
        let hasCitationGroups = sample.range(
            of: #"\(\[[^\[\]\n]{1,256}\]\[[^\[\]\n]{1,256}\]"#,
            options: .regularExpression
        ) != nil
        let hasHeadings = sample.range(of: #"(?m)^#{1,6}\s"#, options: .regularExpression) != nil
        return (hasReferenceDefinitions || hasCitationGroups) && hasHeadings
    }

    /// A CommonMark fence line: up to three spaces of indentation, then three or more backticks or tildes.
    /// `isBare` is true when nothing but whitespace follows the run, which a closing fence requires.
    private static func codeFence(onLine line: Substring) -> (marker: Character, length: Int, isBare: Bool)? {
        let indentation = line.prefix(while: { $0 == " " })
        guard indentation.count <= 3 else { return nil }
        let rest = line.dropFirst(indentation.count)
        guard let marker = rest.first, marker == "`" || marker == "~" else { return nil }
        let run = rest.prefix(while: { $0 == marker })
        guard run.count >= 3 else { return nil }
        let info = rest.dropFirst(run.count)
        // A backtick fence's info string may not contain backticks; otherwise the line is inline code.
        if marker == "`", info.contains("`") { return nil }
        return (marker, run.count, info.allSatisfy(\.isWhitespace))
    }

    /// A line that is exactly one markdown link (optionally as a `-`/`*` list item):
    /// the degraded shape ChatGPT's Copy leaves behind for news and lone articles.
    /// Markdown backslash escapes inside the destination (ChatGPT copies commonly write
    /// `\&` in query strings) are unescaped so the fetched URL matches the parsed AST URL.
    private static func bareLink(onLine line: String) -> (label: String, url: String)? {
        let pattern = #"^\s*(?:[-*]\s+)?\[([^\]\[]+)\]\((https?://[^\s()]+)\)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges == 3,
              let labelRange = Range(match.range(at: 1), in: line),
              let urlRange = Range(match.range(at: 2), in: line)
        else { return nil }
        let url = unescapeMarkdownPunctuation(String(line[urlRange]))
        return (String(line[labelRange]), url)
    }

    private static func unescapeMarkdownPunctuation(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        var previousWasBackslash = false
        for character in value {
            if previousWasBackslash {
                if !character.isASCII || character.isLetter || character.isNumber {
                    result.append("\\")
                }
                result.append(character)
                previousWasBackslash = false
            } else if character == "\\" {
                previousWasBackslash = true
            } else {
                result.append(character)
            }
        }
        if previousWasBackslash { result.append("\\") }
        return result
    }

    /// Hosts whose lone links already have a dedicated presentation (video cards) or are
    /// unlikely to carry article metadata worth a request.
    private static func isNonArticleHost(_ url: String) -> Bool {
        guard let host = URL(string: url)?.host?.lowercased() else { return true }
        let excluded: Set<String> = [
            "youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be",
            "localhost"
        ]
        if excluded.contains(host) || host.hasSuffix(".local") { return true }
        return false
    }
}
