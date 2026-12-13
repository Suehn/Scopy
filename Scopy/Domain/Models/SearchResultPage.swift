import Foundation

public enum SearchMatchSource: String, Sendable, Equatable, Hashable {
    case content
    case note
}

/// A highlighted range inside a bounded search-result fragment.
/// Offsets use extended grapheme clusters so UI rendering never splits user-visible characters.
public struct SearchMatchTextRange: Sendable, Equatable, Hashable {
    public let offset: Int
    public let length: Int

    public init(offset: Int, length: Int) {
        self.offset = offset
        self.length = length
    }
}

/// A short, single-line excerpt that explains one part of a search match.
public struct SearchMatchFragment: Sendable, Equatable, Hashable {
    public let source: SearchMatchSource
    /// Empty when the matched content has no visible characters; the UI shows a placeholder.
    public let text: String
    public let highlightedRanges: [SearchMatchTextRange]

    public init(
        source: SearchMatchSource,
        text: String,
        highlightedRanges: [SearchMatchTextRange]
    ) {
        self.source = source
        self.text = text
        self.highlightedRanges = highlightedRanges
    }
}

/// Search evidence for one result row. Fragments are already bounded and safe to render directly.
public struct SearchMatchContext: Sendable, Equatable, Hashable {
    public let mode: SearchMode
    public let fragments: [SearchMatchFragment]
    public let occurrenceCount: Int
    public let occurrenceCountIsTruncated: Bool
    public let isPositionOnly: Bool

    public init(
        mode: SearchMode,
        fragments: [SearchMatchFragment],
        occurrenceCount: Int,
        occurrenceCountIsTruncated: Bool,
        isPositionOnly: Bool
    ) {
        self.mode = mode
        self.fragments = fragments
        self.occurrenceCount = occurrenceCount
        self.occurrenceCountIsTruncated = occurrenceCountIsTruncated
        self.isPositionOnly = isPositionOnly
    }
}

/// Immutable input from the exact snapshot and query that supplied a large result.
/// Retains the existing strings by value until this row needs a fragment.
public struct DeferredSearchMatch: Sendable, Hashable {
    let plainText: String
    let note: String?
    let query: String
    let mode: SearchMode
    let coverage: SearchCoverage
}

/// A result item and its ready or deferred match evidence.
public struct SearchResultHit: Sendable, Equatable, Hashable {
    public let item: ClipboardItemDTO
    public let matchContext: SearchMatchContext?

    public let deferredMatch: DeferredSearchMatch?

    public init(item: ClipboardItemDTO, matchContext: SearchMatchContext?, deferredMatch: DeferredSearchMatch? = nil) {
        self.item = item
        self.matchContext = matchContext
        self.deferredMatch = deferredMatch
    }
}

/// A search projection and the SQLite snapshot that supplied its rows, order, and evidence.
public struct SearchResultPage: Sendable {
    public let mutationSeq: Int64
    public let hits: [SearchResultHit]
    public let total: Int
    public let hasMore: Bool
    /// Whether this page is complete, staged for refine, or intentionally limited to recent history.
    public let coverage: SearchCoverage

    public init(
        hits: [SearchResultHit],
        total: Int,
        hasMore: Bool,
        coverage: SearchCoverage,
        mutationSeq: Int64
    ) {
        self.mutationSeq = mutationSeq
        self.hits = hits
        self.total = total
        self.hasMore = hasMore
        self.coverage = coverage
    }
}
