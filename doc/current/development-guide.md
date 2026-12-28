---
doc_type: guide
status: active
owner: maintainers
last_reviewed: 2026-12-13
canonical: true
related_versions:
  - v0.70.0
  - v0.65.2
  - v0.65.0
---

# Development Guide

This document is the canonical implementation guide for the current Scopy codebase. It explains how the repo is structured, how the main runtime paths work, and how to safely change the project without drifting from release, performance, and documentation contracts.

## Reference State

- Version metadata: [../meta/release-current.yml](../meta/release-current.yml)
- Active requirements: [product-spec.md](./product-spec.md)
- Release workflow: [release-runbook.md](./release-runbook.md)

## Architecture Overview

Scopy is intentionally split into four layers:

| Layer | Responsibility | Main paths |
| --- | --- | --- |
| App / UI shell | App lifecycle, panel/window coordination, menu bar, view composition, settings shell | `Scopy/AppDelegate.swift`, `Scopy/Views`, `Scopy/Observables`, `Scopy/Presentation` |
| Backend library | Clipboard ingest, persistence, search, settings, protocols, domain models | `Scopy/Application`, `Scopy/Domain`, `Scopy/Infrastructure`, `Scopy/Services` |
| UI support library | Reusable non-app-shell UI support code | `ScopyUISupport` |
| Tooling | Benchmarks and release/doc scripts | `Tools/ScopyBench`, `scripts`, `Makefile` |

The app target imports backend/UI support through SwiftPM products rather than compiling every backend source directly into the UI shell.

## Repository Layout

| Path | Purpose |
| --- | --- |
| `project.yml` | XcodeGen project definition and build-script wiring |
| `Package.swift` | SwiftPM products: `ScopyKit`, `ScopyUISupport`, `ScopyBench` |
| `Scopy/Application` | Backend facade `ClipboardBackend`; its concurrency primitives in `Concurrency/` |
| `Scopy/Domain` | DTOs, protocols, and domain-level types |
| `Scopy/Infrastructure` | Search engine, persistence helpers, settings/configuration infrastructure |
| `Scopy/Services` | Storage, clipboard monitoring (`ClipboardMonitor` plus the `Services/Capture` read/decide/extract/spool/pipeline/writer types), and concrete service primitives |
| `Scopy/Observables` | State/view-model layer that adapts backend protocols to SwiftUI |
| `Scopy/Views` | Main panel, header, history items, settings pages |
| `Scopy/Resources` | Markdown preview assets, bundled tools, third-party runtime resources |
| `ScopyTests` | Native unit and integration tests over production objects (`Helpers/RealStack.swift`) |
| `doc/current` | Active docs |
| `doc/releases` | Release index, changelog window, immutable release history |

## Runtime Flows

### 1. Application Startup

1. `AppDelegate.applicationDidFinishLaunching` boots the menu bar app, windows/panel, and root state wiring.
2. `AppState` creates its lifetime service in the initializer with `ClipboardServiceFactory`, honouring `SCOPY_SERVICE_DB_PATH`, `SCOPY_SERVICE_MONITOR_PASTEBOARD`, and `SCOPY_SERVICE_MONITOR_INTERVAL_MS` when set; `--uitesting` does not change the service, so a scripted launch sets the first two to a temporary database and a private pasteboard. `AppState.start()` starts it, subscribes to `eventStream`, applies settings, and triggers the initial loads. Concurrent callers await the same startup task. A stop cancels the remaining initial loads and joins startup before stopping the backend; a service that finishes starting still gets an event consumer for shutdown. `ClipboardBackend.start()` takes the storage-root writer lock before touching any shared directory; a second instance fails to start with a visible message.
3. `ClipboardBackend.start()` brings up `ClipboardMonitor`, `StorageService`, and `SearchEngineImpl`.

Implication: app shell code should stay orchestration-only; backend initialization belongs behind `ClipboardServiceProtocol`.

### 2. Clipboard Ingest

1. `ClipboardMonitor` polls the pasteboard and hands each change to the `Services/Capture` types: `PasteboardReadSession` reads it once, `CapturePolicy` picks the type, `CapturedTextExtraction` normalizes text off the main actor, and the serial bounded ingest queue keeps history order equal to copy order. Externally backed captures are first written as owned payload + pending envelope artifacts under the Application Support ingest spool; legacy cache envelopes are migrated or drained without overwriting a replayable destination. With the default 500 ms setting, the first ten seconds after launch and each observed external change use a 100 ms cadence. Once idle, the timer checks elapsed time since a key press or left click to resume fast polling. It reads no key codes or input payloads. Settings above 500 ms and explicit service overrides remain fixed. Polling cannot recover overwritten representations. LF-only text without special separators, NBSP or BOM skips replacement and uses the same trim.
2. `ClipboardBackend.handleNewContent(_:)` decides how to ingest, deduplicate, and schedule cleanup. `CapturedPayload` carries the durable ingest reference together with its prepared storage. Transforms write a distinct owned output and read it back before publishing the new payload, hash, and size; the original remains replayable. Work files live through their last consumer, including cancelled transforms, while only acknowledgement cleans the spool source. The envelope UUID is the ingest idempotency key.
3. `StorageService` (an actor; its file-system work never runs on the main thread) retains durable spool sources, validates every path against the owned root, and places any managed candidate at a unique destination without consuming the source.
4. `SQLiteClipboardRepository` resolves the receipt, item insert/dedup mutation, and content-free `ingest_receipts` write in one `BEGIN IMMEDIATE` transaction. It captures the resulting summary row, total, and mutation sequence in that transaction and synchronously appends the fact after COMMIT. Outcomes are `inserted`, `updated`, or `alreadyApplied`; receipt replay and maintenance do not create another history mutation.
5. Acknowledgement moves the pending envelope to a non-replay terminal marker before receipt removal and bounded artifact cleanup. Failure before that transition leaves enough evidence for restart replay.

Implication: clipboard semantics, dedup, cleanup triggering, and safe file handling are backend responsibilities, not view responsibilities. This protocol guarantees D1 process-restart consistency, not power-loss durability.

### 3. History Loading And Search

1. `HistoryViewModel.load()` calls `fetchHistoryPage(limit:after: nil)`: every pinned row plus the first unpinned page, so pinned rows do not consume the initial recent-page quota. The backend defers the startup orphan scan for two seconds. Stop cancels the delay and awaits any cleanup already under way.
2. `HistoryViewModel.loadMore()` seeks from `HistoryListState.recentCursor` using `fetchHistoryPage(limit:after:)`. The initial recent page is 50 items and subsequent pages are at most 300. Apply each recent page once, merging newer commits received during the fetch before advancing the cursor. A tail page never advances the prefix's version (see [architecture.md](./architecture.md)). Search keeps cancellable 50-row batches and publishes evidence with each batch.
3. `HistoryViewModel.search()` builds a `SearchRequest` and calls `search(query:)`. `HistoryRequestLifecycle` owns the primary replacement, refresh, or pagination task and its refinement task. A replacement or refresh advances the request version; pagination joins an existing page or refresh and cannot page rows from a pending replacement. Only the current version publishes results. Undo is keyed by item ID, so no refresh or query change invalidates it.
4. `SearchEngineImpl` routes `exact`, `fuzzy`, `fuzzyPlus`, and `regex` requests. SQL paths run through `SearchReadStore` (read-only connection, statement cache, shared filter and paging clauses); fuzzy ranking runs in `FullIndexRanker` / `FuzzyMatcher` over the index that `FullIndexStore` holds, and one- and two-character queries use `ShortIndexStore`. Both stores build detached with the sequence from their read snapshot, then reconcile through the shared journal using independent cursors. A query applies no fact later than its own snapshot; a gap uses a complete scan, the same ranker, and hydration inside one read transaction. Opening the panel in either fuzzy mode starts or joins the shared interactive full-index build for at least 2,000 items. An idle session still releases it after 60 seconds. Exact and regex modes never start this warmup.
5. Exact search execution (`SearchEngineImpl.searchExact`) and match-evidence generation (`SearchMatchContextBuilder`) must share `SearchQueryNormalization.normalizedExactQuery(_:)`, so trimming affects the recent-only cutoff, matching, and evidence identically. Both match the lowercased query as one `String.range(of:)` substring of the lowercased content or note: queries of three or more characters take candidates from `clipboard_fts_trigram` (`SearchReadStore.searchTrigram`, also looking up composed, decomposed, and `;`/`` ` `` singleton forms) and verify each row in Swift; shorter ones scan the recent cache. Evidence searches `text.lowercased()` and maps ranges back through the few scalars whose lowercase changes UTF-16 length. The unicode61 tokenizer serves only staged fuzzy evidence, and `attach(to:request:)` returns a page without evidence when preparation fails for any reason but cancellation. Query routing is the `switch request.mode` in the engine; there is no separate planner.
6. The backend's sole history publisher emits `CommittedHistoryChange` values in order. UI rows and totals compare their own snapshot versions; a gap explicitly refreshes the loaded projection and retained identities. `HistoryItemsSnapshot.requestedItemIDs` defines which absences are authoritative, and a newer user query supersedes gap recovery. Ordinary mutations do not need an ad hoc full reload.
7. Search results expose `SearchCoverage` so UI can distinguish complete results, staged fuzzy refinement, and intentional recent-only limits.
8. Search result pages and engine results carry `SearchCoverage` directly. Match-evidence generation adds FTS phrase evidence only for `stagedRefine` coverage; recent-only and incomplete coverage keep the plain evidence path. Ordinary service clients receive eager match evidence. The history panel opts into `deferLargeMatchContexts`. For more than 8,192 UTF-8 bytes of text plus note, `DeferredSearchMatch` captures that result's original input, query, mode and coverage. A serial actor runs the same `SearchMatchContextBuilder` only for registered rows. The fan-out cancels work on unmount, removal or replacement. Check cancellation again before publishing the result to the row.
9. Recency decides before the score, so a recent-sorted fuzzy ranking (`FullIndexRanker.rankComplete`, and one- and two-character queries in `SearchReadStore.searchShortQuerySubstring`) scores rows newest first and stops once the window and one more hit are in and the next row starts another (pinned, last used) group; its `total` is `-1` until the scan reaches the end. The next consecutive page of the same query continues that scan (the ranker's `SortedMatchesCache`; the read store while `mutation_seq` is unchanged). In relevance order the read store keeps every candidate's prefix score and each full read, so any page of the same query and filters reuses them while `mutation_seq` is unchanged. The SQL short-query path reads order and recency from the covering `idx_recent_order` and filters through index-only rowid subqueries, because a row's recency columns lie behind its text's overflow pages; relevance reads each plain text's first 4 KB through blob I/O, decides there when those bytes end between two ASCII characters, and reads a row in full only while its best possible score could still enter the window. Above 10% (recent) or 50% (relevance) of the rows, short-index candidates cost more to pass to SQL than they save, and the path scans every row.
10. Fuzzy+ matches an ASCII word of three or more characters as a substring of whole characters, so while the short index is installed the full index keeps only candidates that hold each adjacent byte pair of such words in the short index's ASCII bigram postings (`FullIndexRanker.requiredASCIIBigrams`, `ShortQueryIndex.items(containingASCIIBigrams:)`). Pairs with ";" or "`" are skipped (U+037E and U+1FEF are canonically equivalent to them), an item the short index does not hold passes, and words under three characters, non-ASCII words and fuzzy mode are never filtered. On a heavy-text corpus, queries made only of such words go to FTS while typing and to SQL substring search on refine, so the filter serves mixed queries there and every such query on lighter corpora.
11. Evidence work is linear in each source and never makes a large non-ASCII String build UTF-16 breadcrumbs. `SearchMatchContextBuilder` tokenizes a source's contiguous UTF-8 with unicode61 in one call, takes UTF-16 token ranges from a forward byte count, and compares a token with a query token by its folded bytes. It falls back to `String ==` unless both are NFC-inert (NFC quick-check Yes with combining class 0), so canonical equivalence is unchanged. A token edge that is not a Character boundary still drops that item's evidence. Literal search runs through a UTF-16 `NSString` subclass shared by every term. A CFString copy must not replace it: Foundation's grapheme handling differs on that path (for example, `4.5` matches before a skin-tone modifier only there), while the subclass keeps the bridged String's results. Fragments convert ranges whose bounds are on Character boundaries by a UTF-8 scan, and pass any other range to `Range(_:in:)`, whose behaviour differs between OS releases.

12. `FuzzySubsequence` scores a fuzzy subsequence match (a fuzzy-mode query, or a fuzzy+ non-ASCII word, of three or more characters) over UTF-16 units for an ASCII term and characters otherwise, by the better of its leftmost greedy match and its first contiguous occurrence. Greedy ends at the earliest element any match can end at, so the occurrence ends at or after greedy's last match `L` and scores higher only when it starts before `2L - F - 2(m - 1)` (`F` the first match, `m` the term length); the scan starts `m - 1` elements before `L` and stops at that bound. A character that is a single plain starter (`UTF8Text.isPlainStarter`) followed by another, or by the end, is compared as a scalar: plain starters are NFC-stable and break from each other except CR LF, which `SearchMatchingTests` checks for every such scalar on the running OS, so the comparison keeps `Character` equality; every other character reads through the String. ASCII terms jump between bytes with `memchr` and count UTF-16 units only up to the matches. Evidence highlights exactly the scored match over the same elements of `content + "\n" + note`, including an occurrence after the greedy end or across the separator. Scoring the occurrence with `Character` comparisons had measured 1.4–1.9× slower on full-index queries. With the scalar comparison, an interleaved A/B on 2026-10-18 (full index, against greedy-only scoring) measured fuzzy+ `原文错了嘛` 21.1 → 16.0 ms, `这个问题` 154.4 → 71.0 ms, and fuzzy `cmd` 10.3 → 6.9 ms and `abc` 9.1 → 6.3 ms; two-character `数学`, a substring query, was unchanged.

Implication: changes to search semantics belong in the request model, search engine, and user-visible docs together.

### 4. Preview And Export

1. `HistoryItemView` routes hover interactions into `HistoryHoverPreviewPipeline` request values for image, text, Markdown file, and file preview flows.
2. `HistoryHoverPreviewPipeline` owns preview planning, cache-hit/cache-miss event emission, suppression checks, and bounded preview work before the row applies UI state. Image and file preparation are structured child tasks; metadata reads and decoding are bounded by two pools, one for the user's files and one for documents and stored images, so files on a volume that has stopped answering cannot hold up the rest. Cancellation reaches detached workers, but their permits remain held until the underlying work returns.
3. `HoverPreviewLoader` owns image/file preview decode and downsampling helpers so the row view does not carry raw ImageIO logic.
4. `PreparedMarkdownDocument.prepare` resolves the source and frozen sidecar asynchronously, then calls the sole builder, `MarkdownHTMLDocumentBuilder.document(source:context:)`. The resulting value carries its context, source digest, render key, and HTML through the cache, hover/pinned model, and export. Views read that value; they never reconstruct its identity from a newer sidecar. Appearance and enrichment notifications explicitly refresh a preview, while export keeps the captured context when changing layout scale. Read [the canonical renderer contract](./markdown-chatgpt-wacz-style-contract.md) for syntax, rich/public-copy adapters, typography, layout, navigation, asset integrity, and readiness requirements.
5. pngquant integration uses the maintainer fork documented in `Scopy/Resources/ThirdParty/pngquant/PROVENANCE.md`; update binary and provenance together. `PngquantService` runs asynchronously in file mode and waits for process termination before returning or removing temporary files. Cancellation and timeout send TERM, then KILL after 250 ms if the process remains alive. `compressPNGFile(_:to:options:)` preserves its input and accepts only exit 0 with a nonempty regular output file; declined or failed work removes the output. In-place compression uses the same operation before atomic replacement. Exports use a memory-mapped PAM `ExportBitmapCanvas`; ImageIO encodes when palette reduction is disabled or pngquant declines or fails, while cancellation ends the export. Validated rich-v2 documents retain true-color output. Use page-side layout readiness after scroll/resize/scale changes, not sleeps.
6. `MarkdownPreviewWebViewController` owns the reusable WebView; representables use owner leases and per-navigation render IDs. An unowned hover prewarm may preload the next document into it (no readiness, no visibility change; its probed height serves host geometry only, and the paint deadline starts when the document becomes visible). Preview scale is local UI state, not an implicit Settings save.
7. `ExportCoordinator` owns one task from rule preparation and the matching WebKit navigation through capture and encoding. It awaits canvas allocation, fill, and each tile's scaling/drawing as sequential background steps; WebKit and progress delivery stay on the main actor. Cancellation or timeout can deliver failure immediately, but resources and the concurrency slot remain owned until that task exits. Synchronous Core Graphics/ImageIO work must return before the next cancellation boundary. The existing 10 s PDF wait and snapshot fallback remain bounded waits: WebKit exposes no cancellation handle there, so timeout does not prove the native operation stopped.
8. `ThumbnailCache` owns its cache, per-path loads, pending priority queue, and individual waiters. It admits at most two active decodes, 64 pending paths, and 128 waiters; only a matching load publishes one `NSImage`. `remove` and `clear` retire cache publication and resume waiters, while an in-progress ImageIO decode keeps its active slot until it returns. The 32 MiB decoded-byte `NSCache` cost limit is an eviction hint, not a hard memory ceiling. `IconService` resolves an application's name and lazily loaded icon from the same cached LaunchServices result.

Search marker: `SCOPY_EXPORT_PDF_GLOBAL_SCALE_MISMATCH`

- Forced PDF export has an extra failure mode that preview and snapshot export do not have: pre-PDF global-scale budgeting uses the WKWebView viewport width, while PDF rasterization ultimately uses the real PDF page boxes.
- If the PDF page box is narrower than the viewport, the final raster height becomes larger than the earlier estimate. Long content can then fail only on the PDF path with symptoms such as clipped long exports or `PDF rasterization too large`.
- When touching Markdown export, keep the PDF preflight/re-scale guard next to this marker and check a long real-app export at 200% resolution, which takes the PDF path (no automated UI test covers it since the raw-HTML export tests were removed).
- Global export scale must preserve the already-laid-out content width. Do not compensate by widening `#content` by `1 / scale`; that changes paragraph line breaks and table column measurement instead of scaling the preview-equivalent layout.

Implication: preview/export work must remain background-safe and should not mutate unrelated persisted content.

#### Hover Transfer Contract

- `HistoryItemPreviewCoordinator` owns preview kind/token state, whether a late result still has a preview to land in (`acceptsPreviewResults`, read when the result arrives), active popover screen geometry, fixed popover-exit cleanup, and the hover-intent controller. `HistoryItemView` starts and cancels transfer lifecycle but does not own geometry math.
- `HoverPreviewIntentPolicy` is the pure geometry/time state machine. Keep it independent of AppKit, SwiftUI, wall-clock reads, and async scheduling so every placement direction and edge case stays deterministic.
- `HoverPreviewIntentController` owns one cancellable `@MainActor` task, samples `NSEvent.mouseLocation` at approximately `16.67ms` only during row-to-popover transfer, and stops no later than `500ms`. It must not become observable.
- `PopoverWindowObserver` is the narrow AppKit bridge. It reports `NSWindow.frame` in screen coordinates on attach, move, resize, and screen change; emits `nil` on close; deduplicates unchanged frames; and removes every notification observer during teardown.
- Safe-triangle geometry is rebuilt only when the target frame changes. The steady-state sample path must not allocate collections or recompute angular tangents.
- `HistoryListInteractionCoordinator` owns the active transfer item ID. Other rows may show visual hover, but must defer selection, dismissal, and preview work until the transfer ends; `HistoryListView` also guards cross-row dismissal/presentation to tolerate AppKit exit/enter ordering at screen edges.
- The coordinator must reject stale geometry and close callbacks by preview kind and token. Row re-entry, target arrival, replacement, scroll, system close, explicit dismissal, invalidation, and teardown must release transfer ownership and cancel both fixed-delay and intent tasks exactly once.
- Row-to-popover uses directional intent. Popover-to-row keeps the fixed `120ms` grace and does not reuse the triangle policy.

### 4.1 Storage Cleanup Execution

1. `StorageService` builds repository `DeletePlan` values whose `DeleteCandidate` snapshots include item ID, type, content hash, recency, size, and storage ref for cleanup-by-count, cleanup-by-age, cleanup-by-size, image-only cleanup, external-storage cleanup, and composite cleanup.
2. Planning is advisory. `SQLiteClipboardRepository.commitDeletePlan(_:)` starts `BEGIN IMMEDIATE`, reloads each candidate, revalidates the full cleanup snapshot plus unpinned state, deletes only matching rows, and captures exact storage refs from those rows in the same transaction.
3. `StorageService.applyDeletePlan` immediately reports the committed `CleanupResult` before bounded file cleanup. External refs are containment-validated, reserved by canonical path, and batch-checked for surviving owners before unlink; a file failure never rolls the database deletion back.
4. The committed deletion set enters `StorageCommitJournal` once. Search reads it with its own cursor and applies tombstones; the backend's independent publisher emits `.history(CommittedHistoryChange)` with the exact IDs, total, and sequence. Neither reader drains the other's entries. A missing range requests a database snapshot, and cancellation of the initiating cleanup task cannot erase an already committed fact.
5. `HistoryViewModel` removes those IDs in linear time, preserves pagination state, and merges the commit's authoritative total by version instead of issuing a separate total reread or full list reload.

Implication: new cleanup variants must use the commit-time revalidating executor. A pre-transaction plan is never authority to delete a row or file.

User deletion is separate: `delete(itemID:)` only sets `deleted_at`, so Undo and a recopy of the same content can revive the row with its ID, payload, and thumbnail. A new live read must filter `deleted_at IS NULL` (and a query forced onto a partial index must state that predicate); a storage-ownership read must not, or orphan cleanup would delete an undoable payload. Physical removal goes only through `purgeSoftDeletedItems`, which reuses the bounded, reservation-checked file cleanup above.

### 4.2 Lossless Storage Byte Accounting

1. `SQLiteStatement.bindInt(_:at:)`, `columnInt(_:)`, and `columnIntOptional(_:)` represent Swift `Int`, not C `int`; on the supported 64-bit macOS baseline they must use `sqlite3_bind_int64` and `sqlite3_column_int64`.
2. Keep `Int32` only for SQLite parameter/column indexes and other APIs whose declared contract is 32-bit. Do not narrow payload sizes, file sizes, limits, offsets, booleans, or use counts through `Int32(value)`.
3. Keep explicit `bindInt64`/`columnInt64` for row IDs and SQL aggregates whose durable contract is intentionally `Int64`.
4. SQLite `INTEGER` already stores signed 64-bit values. An adapter correction does not require a migration or `PRAGMA user_version` bump when column semantics are unchanged.
5. File-size aggregation must use checked addition and return `nil` when no exact `Int` result exists. Do not wrap, saturate, or materialize file contents to measure a logical size.
6. Any byte-accounting change must cover ordinary values plus `Int32.max + 1`, a sparse 5 GiB file, disk reopen, CAS/batch update, cleanup stopping, nullable values, and overflow behavior.

Implication: storage, search hydration, cleanup planning, and presentation must observe the same exact positive byte count without changing the public DTO shape.

### 4.3 List Interaction Coordination

1. `HistoryListView` owns `HistoryListInteractionCoordinator` and passes it into rows / observers as list-scoped state.
2. `HistoryItemView` keeps its passive descriptor and content revision directly, but creates one optional `HistoryItemInteractionState` only for a real hover/action or owned asynchronous lifetime. Do not restore eager row controllers.
3. The coordinator owns one tokenized active slot and one suppressed-hover candidate. Row lifecycle holds ownership tokens, not broadcast observers or raw UUID registrations.
4. Scroll-end cooldown may restore a stationary pointer only when item, revision, token, pointer location, and visibility still match.
5. The AppKit adapter starts pointer suppression only when `NSScroller.testPart(_:)` identifies an actionable vertical or horizontal scroller part; mouse-up must match the originating token.
6. Stable context-menu predicates belong in `HistoryItemPresentationCache`, keyed by `ClipboardItemContentRevision`. Keep `markdownMenuSignalCache` separate from the exact Markdown export-capability cache: exact `true` or `false` always wins, while the heuristic caches both outcomes, prewarms off-main, deduplicates in-flight work, and rejects stale generation completion.
7. `HistoryRelativeTimeClock` pauses while scrolling or hidden. `HistoryItemRelativeTimeView` observes the bucket in SwiftUI. The table uses `onBucketChange` for drawn rows. Keep the tick out of `HistoryListView.body` and refresh the labels on resuming. The bounded relative-time cache is keyed by item ID and replaces its entry when `lastUsedAt` or the clock bucket changes. Interaction sessions do not store derived time strings.
8. Scroll and pointer suppression stay list-local; do not reintroduce process-global hover/scroll coordination state.
9. `HistoryTableView` binds passive rows to `HistoryCanvas`. The first press must reach the SwiftUI row even when no hover preceded it. Keep the host while it owns a menu, editor, preview or asynchronous action. Capture shared settings and the Markdown controller once in `HistoryListView.body`. Keep only IDs and section metadata across table updates. Retaining the model's arrays forces the next append to copy the entire loaded prefix. Use `ClipboardItemContentRevision.resolve(item:)` on hot paths.
10. `ScrollCursorSetCoalescer` (installed at launch) drops `-[NSCursor set]` calls that re-set the already-current cursor within 100 ms because AppKit and SwiftUI re-set the arrow cursor on every scroll frame; keep it, and do not add per-frame cursor changes to the list.
11. Measure a Release panel using `scripts/perf-scroll/` with both `--mode wheel` and `--mode wheel --phased`. Use `sample` for attribution and compare identical cold and warm thumbnail states separately. Profile `list.recent_page_apply_ms` for the model commit and `list.table_append_ms` for synchronous AppKit updates. Neither includes later presentation. Compare `list.thumbnail_updated` with `list.thumbnail_mounted` to identify offscreen writes.
12. "Scrolling" is one unified state in `ListLiveScrollObserverView`: live-scroll notifications (trackpad gestures) and the list clip view's `boundsDidChange` (mouse wheel, momentum tail) both start it, and it ends only when the gesture finished and the clip view has been still for `boundsSettleInterval`. Legacy mouse-wheel events post no live-scroll notifications, so the bounds signal is what keeps hover sessions and preview decodes from starting while rows pass under the pointer. Scrolls the app performs itself (keyboard selection follow) are masked through `ListProgrammaticScrollGate` so they do not retire the hovered row.
13. `HistoryRowLiveStateFanout` owns search evidence and updates only changed keys on append. Selection, evidence, quick slots and hover popovers reach `HistoryRowCell` or the hosted `HistoryLiveRow` through a registration token. An old row cannot detach its replacement. Set `lastSelectionSource` before `selectedID` so the table follows keyboard navigation only. Keep the content closure a function of the item, shared row context and live state.
14. Keep `.id(id)` on the equatable SwiftUI row so reuse cannot transfer a task or preview to another item. `HistoryTableView.Metrics` must match the row fonts, line count, padding and file/image settings, including placeholder height. Keep the table mounted across empty results. Verify viewport origin and cell identity when paging. Measure the document height and scroller thumb with mixed row heights. Derive offscreen positions from visible anchors. A fully specified viewport uses the proposed size. Let AppKit measure other proposals. A panel ordered out for a second should release its row layers and draw the visible rows on reopening.
15. Keep `HistoryItemView.init` trivial. The SwiftUI row resolves the descriptor lazily in `body` for `HistoryItemRowLabel`. Keep the drawn row on the same `HistoryItemPresentationCache` and use memoized revisions for display-text prewarm. Do not move descriptor, text-metric, or digest work back into `init`.
16. Hover previews start no work until the pointer has rested on a row for `HistoryHoverPreviewPipeline.prefetchDelayNanos` (300 ms, or the preview delay if shorter). For text and Markdown the pipeline then detects and prepares a complete `PreparedMarkdownDocument` off the main actor, and emits `.prewarmMarkdownDocument` so `MarkdownPreviewWebViewController.prewarm` loads it into the unowned shared WebView at the popover width. The page's `ScopyDocument.probeLayoutHeight` (DOM-built height, not terminal readiness) seeds metrics under that document's render key so the popover can reuse the measured document when the delay elapses. Initial preparation uses `MarkdownPreviewLayoutScalePreference.active(settings:)`; subsequent scale or enrichment changes prepare replacement values through the same entrypoint. `HistoryHoverPreviewPipeline.logHoverStage` writes the stage timeline (info level).
17. Search keeps the current rows until the versioned replacement arrives. An identical refine leaves the projection intact. Hold an empty staged page until refinement. On failure, keep the rows and show the error and retry action in the footer. Read loading and profiling state in the leaf views. A thumbnail updates the indexed item and its section in place, then notifies the row for that ID. Respect cancellation, path and content identity without waiting for scrolling to stop.
18. During a scroll, `HistoryViewModel.rowDidAppear` starts prefetch within 40 rows of the end. Keyboard navigation checks the selected row directly. A stationary first page never prefetches just because row 11 became visible. The end trigger still loads another page when exposed. `listStructure` carries the two counts and a replacement generation. An unchanged generation guarantees that both section prefixes survive, so request only newly appended IDs and insert their ranges before the end trigger. Reorders, content edits and replacements invalidate that guarantee even if coalesced with an append. Never infer an append from count growth alone. The content revision memo uses the full Swift UUID hash for bucket selection and compares complete UUIDs for equality. Its process-local hash never becomes a persistent content key.
19. `PasteboardReadSession` lazily reads each needed representation once per clipboard change and shares its result with type selection and extraction. `CapturedTextExtraction` owns the actor boundary: RTF import, HTML text extraction, normalization, Markdown/TeX heuristics and explicit PNG encoding run off the main actor. HTML text is extracted only when it can change the stored text (`preferredPlainText` rules: empty string, authored Markdown, or TeX characters possible per `mayContainTeXCharacters`). `HTMLPlainText` reproduces the line breaks, list markers and cell boundaries of AppKit's HTML importer, because existing history is deduplicated by that text; compare against the importer before changing it. AppKit image representation materialization may still decode on the main thread. Preserve the stored text and hash semantics when changing these boundaries.
20. Search index disk caches use `SearchIndexBinaryCodec` (`*.shortindex.v5.bin`, `*.fullindex.v9.bin`): the header carries the mutation sequence so a stale cache is rejected before checksum and decode, and decoding a 15 MB short index takes about 55 ms instead of 2.9 s. Do not reintroduce property-list encoding for postings or item tables. The `.crc32` sidecar (zlib CRC-32) guards against truncation and corruption only; a format change bumps the cache version so older files are deleted and rebuilt once.
21. `HoverPreviewImageCache` accepts entries up to 256 MB (the 64 Mpx decode budget at 4 bytes per pixel) under a 320 MB total; rejecting large previews meant decoding a tall screenshot again on every hover. The decode budget itself is unchanged so very tall images keep their sharpness.
22. Two things measured as no gain and must not be retried without new evidence: replacing per-row `.onHover` with one list-level tracking area plus a per-row marker platform view (the `PointerRegionUpdater` cost comes from `NSHostingView` cell reinsertion, not from `.onHover`, and the marker costs as much as it saves), and merging the row's background/overlay/animation modifiers into one node (the floor-experiment gain came from hover churn that the unified scroll state already removes).

23. `PinnedPreview` captures the rendered model and, for Markdown, its transferred controller before popover dismissal. The list detaches the old host and installs a fresh hover controller synchronously. `PinnedPreviewController` then owns one snapshot/panel record from admission, before its host mounts on the next main-actor turn; deletion, replacement, or clear may retire it during that interval. Mount and close callbacks must match that record's identity. Closing cancels the snapshot's export and explicitly detaches its WebView. `PreviewControls` overlays compact window actions and Markdown controls without reserving layout space, while `ResizablePreview` owns a popover's explicit size and clears resize liveness on disappearance and token invalidation. Only successful presentation hides the history panel.
24. `FloatingPanel` closes when focus leaves it for anything but a pinned preview or a window attached to it (`FloatingPanelDismissPolicy`). A click decides synchronously from `NSApp.currentEvent`: AppKit installs the new key window only after `resignKey` returns, and deferring a run loop turn would reorder the close against the status-item toggle, which reads `isPresented`. Without a click, and only while a window is attached, the panel looks one turn later at which window became key. It also follows the attached window that holds focus, because AppKit no longer tells the panel when that focus leaves Scopy. Its `sendEvent` hands every key to the text view while an input method composes; SwiftUI's `onKeyPress` would otherwise run first.

Implication: SwiftUI row rendering should remain decoupled from global singleton churn during fast scroll and preview suppression.

### 5. Settings And Hotkey Flow

1. `SettingsView` maintains a transactional draft copy of `SettingsDTO`. Showing its existing window preserves the draft; closing releases the hosting view and its input monitors.
2. Saving applies a `SettingsPatch` merge rather than overwriting with stale snapshots. The patch excludes the independently committed hotkey.
3. `AppDelegate.applyHotKey` serializes registration and persistence and returns their result directly. The settings view does not poll persistence to infer registration success.
4. `HotKeyRecordingSession` owns one suspension of the global shortcut. An old session cannot finish a replacement session; cancellation restores the latest committed shortcut. `.settingsChanged` returns through `AppState` and the same application path, but does not resume the global shortcut during recording.
5. `HotKeyService` accepts only `kEventHotKeyPressed`, throttles repeat presses, and checks that the registration still exists when a queued event reaches the main actor.

Implication: if you touch settings behavior, preserve the Save/Cancel model and the immediate hotkey-apply semantics.

## Product Behavior

[product-spec.md](./product-spec.md) owns the current feature surface, search modes, paging limits, item actions, and settings behavior. Use the runtime entrypoints above to implement those requirements; do not maintain a second feature matrix here.

## Build, Test, And Validation Workflow

### Lightweight Development Workflow

[AGENTS.md](../../AGENTS.md) owns shared autonomy, delegation, and validation rules. Use the current task for its outcome, constraints, and acceptance evidence; routine work needs no separate PRD, journal, or plan file.

- For a long task, keep a compact checkpoint in the same conversation: current scope, checkout/commit, completed changes, evidence paths, and the next unresolved step. Re-read live Git and relevant artifacts after resuming. Save a proposal only when others need durable design review; archived task files are context, not active requirements.
- Treat mid-task user corrections as updates to the current objective. Before dependent edits or publication, reconcile the changed scope with work already performed and tools still running; a new instruction does not undo completed actions.
- Reuse completed validation only when the relevant source, dependencies/assets, build flags, and environment match, and identify that evidence. A documentation follow-up does not invalidate unchanged runtime evidence; a renderer dependency change does. Keep blocked, failed, skipped, and unattempted gates distinct.
- Keep stable project rules in `AGENTS.md`, product contracts in their canonical documents, and repeatable procedures in narrowly scoped skills. A new model is a reason to inspect conflicting rules, not to copy its API manual, fix a model/effort setting for every task, or add a new agent framework.
- Improve instructions from an observed failure. Review a small set of representative requests for the intended outcome, accidental scope expansion, unnecessary questions, and redundant checks. A skill's frontmatter validator proves structure only; do not claim agent behavior improved without observing subsequent runs.

These choices apply the [Astra instruction-following and verification guidance](https://developers.openai.com/api/docs/guides/latest-model#prompting-best-practices) and [Codex best practices](https://learn.chatgpt.com/guides/best-practices), checked on 2026-09-05. They are project workflow choices; model pricing, API features, and product availability remain in current official documentation.

### Baseline Build/Test

- `make build` / `make release` compile Debug / Release without replacing the installed app.
- `make run` builds and launches this checkout's Debug app. Run and real-input profile targets resolve the app from the selected configuration's Xcode build settings; an older `build/Debug` bundle is not a launch source. Project generation already skips unchanged inputs, so there is one Debug build entrypoint.
- `./deploy.sh release --no-launch` builds and installs into `/Applications`; use it when installation is intended. The flag skips launch only. Xcode products stay in isolated DerivedData while SwiftPM continues to own `.build`
- Xcode 26.1.1 and the Swift 6.2 compiler are the current toolchain. `project.yml` and `Package.swift` select Swift 6 language mode while keeping macOS 14 as the deployment target; full concurrency checking therefore applies to ordinary builds too. Default MainActor isolation and `NonisolatedNonsendingByDefault` are not enabled.
- `make test-unit` runs native correctness once with Swift warnings as errors.
- Native tests use production objects: `RealStack` builds storage, search, and `RealClipboardService` on a temporary root, and `InterceptingClipboardService` is the only test `ClipboardServiceProtocol`. It can hold, fail, or wrap a real call and inject an event the backend cannot produce on demand (a gap, a thumbnail for text, one bulk commit over rows really deleted); it never stores rows of its own. Do not add hand-written service fakes.
- Native tests reuse `ScopyTestHost` to run the AppKit event loop without starting Scopy's SwiftUI app or backend. Its accessory activation policy permits real WebKit windows without a Dock icon. A standalone `xctest` process can report a visible AppKit window while its WebKit document stays hidden and receives no paint frames; do not replace paint readiness with a timer to make such a run pass.
- `make test-tooling` checks project regeneration and per-worktree test build isolation without Xcode or GUI access; CI runs the same entrypoint.
- Explicit test DerivedData paths are scoped by a hash of the checkout path, then by variant (`Scopy-Tests` and `Scopy-TSan`). Parallel worktrees do not share test products or build databases. Plain builds retain Xcode's default project-path isolation; tagged release packaging also uses a checkout-specific DerivedData root.
- The XcodeGen cache tracks project/package configuration, source and resource paths, and generator version. Source-content edits remain incremental; adding/removing a resource regenerates the project just like adding/removing Swift source.
- `make test-tsan` when the environment supports the hosted test path; the command auto-skips the known-bad `macOS 26.x + Xcode 26.2 (17C52)` hosted runtime combination
- Hosted TSan CI lives in `.github/workflows/tsan.yml` on `macos-15 + Xcode 26.1.1`; `make test-tsan` explicitly enables Thread Sanitizer. Treat that workflow as the supported real-coverage path until the local Apple runtime issue is resolved.
- Preserve final bundled-resource validation in packaging. The package has no resources and the former SwiftPM resource-staging phase was removed; do not restore that phase from historical instructions.

### Performance Validation

- `make test-snapshot-perf-release` is the backend search gate on a `make snapshot-perf-db` copy; record the copy's SHA-256 so both sides of a comparison use the same data. Service-layer runs disable thumbnail scheduling because a database-only snapshot does not include its external media. Its prepared `cm` run searches `md` untimed before each sample, so every sample ranks afresh instead of reusing the cached relevance scores. Media and real-app comparisons require a complete isolated seed.
- `make perf-search-warm-load` reports full-index warm-load latency and peak RSS.
- ScopyBench `--reset-query <text>` searches another query untimed before every run, so each timed search misses the per-query ranking cache as a new keystroke does; `--pages <n>` times n consecutive pages, as scrolling loads them. Both are engine-layer options.
- `make perf-scroll-wheel`, `make perf-search-type`, and `make perf-capture` drive the Release app with real input (`scripts/perf-scroll/`); they need `perf-db`, Accessibility trust for the terminal, and a quiet desktop. They fail closed: a run whose workload did not reach the app exits non-zero.
- The [comparison runners](../../scripts/perf-scroll/COMPARISON.md) freeze engine and real-app export inputs, run A/A and ABBA schedules, and retain failed attempts. Their instructions define the observer scope and isolation for each workload; the evidence protocol below governs conclusions.
- XCTest performance inputs and in-progress outputs must use the test bundle, DerivedData, or `/tmp`, not runtime `#filePath` or direct repository paths under `~/Documents`. Copy only completed evidence back to `logs/` after the test succeeds.
- Display-link callback intervals describe callback cadence, not presented frames. Never relabel them FPS without compositor-backed evidence.
- Use the thumbnail cache and scheduler for both drawn and hosted rows. The visible row owns its request. A prepared row may use a cached image, and a completion for a reused cell must be discarded. Loading a page queues at most 128 missing thumbnails and turns the rest away; rows in view ask for theirs through `requestThumbnails`, which puts them first. Check image selection with no hover, enabled and disabled thumbnails, each supported height, and a wide image that needs its SwiftUI layout.
- `canvas.scene_ms` is the time to update the row layers in one frame. Check `canvas.visible_rows`, `canvas.placeholder_rows` and `canvas.fallback` alongside the physical scroll distance, loaded rows and final viewport. None of them confirms visible text. Compare the displayed panel while scrolling and again at rest, including clipped rows, changing selection, search matches, light and dark appearances, and media. Report process CPU and peak footprint separately from main run-loop time.
- `swiftui.row_host_body_ms` measures `HistoryItemView.body`, while `swiftui.row_label_body_ms` measures the separate `HistoryItemRowLabel.body` evaluation. Their scopes differ from the retired `swiftui.row_body_ms`; neither is a total SwiftUI layout/drawing time, and neither is directly comparable to that older metric. `list.body` and `row.init` retain their existing counter meanings.

#### Performance Evidence Protocol

1. Declare the metric, workload (script and arguments), threshold, and expected direction before measuring.
2. Build A and B as Release from clean commits (worktrees); record both `git rev-parse HEAD` values and the app binary SHA-256s.
3. Use one snapshot copy (SHA-256 recorded) and a warm copy per side; discard one warm-up run per side.
4. Quiet desktop, no other Scopy instance, mains power, pointer parked outside the list; record chip, memory, macOS and Xcode builds.
5. Measure the A/A noise floor first (three interleaved pairs of the same build), then run ABBA (at least three pairs; five when the expected effect is under 5%).
6. Keep the app profiler on for ratios (its counters prove the workload happened); for absolute CPU claims add a run with the profiler off and state its overhead.
7. Every run must prove the workload happened: `active count > 0` for scrolling, the Accessibility readback for typing, a window observation for hover, `UI check: OK` for capture. Discard and report invalid runs.
8. Record per-run raw values, per-side mean and sd, the delta, and whether the ranges overlap. Report max-type metrics as the median of per-run maxima.
9. Conclude only when every B run beats every A run, or |Δmean| exceeds both twice the pooled sd and the A/A resolution. Name the single variable that caused the change; state what was not measured; never extrapolate to "the whole app is N× faster".
10. Conclusions go to `doc/perf/studies/` or the release note; raw data stays in `logs/`; never attach `.trace` files (they embed the recording environment).

#### Local UI Verification Path

XCUITest is blocked by system authentication on the maintainer's machine and hangs `testmanagerd` when attempted; UI changes are verified by driving the real app instead:

For capture, quit, and restart comparisons, use [scripts/e2e/README.md](../../scripts/e2e/README.md). Its driver stages copied bundles with a fresh test identity, initializes and removes only that identity's settings domain, and uses isolated storage and private pasteboards. A database path and `CFFIXED_USER_HOME` alone do not isolate UserDefaults on the maintainer's host. That scenario's pass does not cover settings, preview/export, or performance paths it did not execute.

1. `make release` (or `make build`) and `make perf-scroll-tools`. Never `./deploy.sh` for verification (it replaces the installed app).
2. Prepare a temporary directory with a warm `perf-db` copy or an empty database seeded through a private pasteboard (`scripts/perf-scroll/build/pbwrite`).
3. Park the pointer (`build/warp 1400 40`), then launch the binary directly with `SCOPY_SERVICE_DB_PATH=… SCOPY_SERVICE_MONITOR_PASTEBOARD=<private> SCOPY_PROFILE_OPEN_PANEL=1` (add `SCOPY_SCROLL_PROFILE=1 SCOPY_PROFILE_ACCESSIBILITY=1` when row identifiers are needed; that mode is for functional checks only).
4. Wait for the panel with `build/winpos <pid>`; click into the panel before sending keys; drive with `build/click`, `build/typekeys`, `build/wheel`, `build/warp`, or the global hotkey through `build/panelwatch --hotkey 8`.
5. Observe with `build/axsearch` / `build/axrows` (values and geometry), `CGWindowListCopyWindowInfo` (window level and bounds), the private pasteboard change count (`build/enterlatency`), `log stream --predicate 'subsystem == "com.scopy.app"'`, `build/hoverstall` (main-thread stalls), and the profile JSON counters.
6. Write the expected values down, assert them, terminate with SIGTERM, delete the temporary directory, and record the command, app SHA-256, and output in the commit or release note.
7. PNG export is checked without a screenshot: launch with `--uitesting SCOPY_UITEST_AUTO_EXPORT_MARKDOWN=1 SCOPY_UITEST_AUTO_EXPORT_MARKDOWN_PATH=<fixture> SCOPY_EXPORT_DUMP_PATH=<file>` plus the temporary `SCOPY_SERVICE_DB_PATH` and private `SCOPY_SERVICE_MONITOR_PASTEBOARD` from step 3 and compare the dump byte-for-byte or pixel-wise with the previous build.

### Documentation And Release Validation

- `make docs-validate`
- `make release-validate`
- `make test-release-policy`
- `make tag-release` only after the applicable build, unit, strict-concurrency, scope-specific, documentation, and release gates have passed and the release candidate is committed

## Common Change Playbooks

The paths below identify flows to trace and contracts to verify. Edit only affected owners; listing adjacent modules does not require changes to every module or test file. Apply performance gates when the changed path or claim makes them relevant.

### Search Behavior

- Trace search requests through `SearchRequest`, `SearchMode`, and the search engine; update their owners when request or mode semantics change.
- Keep exact-search query normalization shared between `SearchEngineImpl.searchExact` and `SearchMatchContextBuilder` (`SearchQueryNormalization.normalizedExactQuery(_:)`).
- `SearchDifferentialOracleTests` checks Exact against a naive substring oracle and every fuzzy index path against the others on a hard-text corpus; `SearchEngineTests` covers ordering, `total`, `hasMore`, and coverage across the SQL and index paths. A deliberate ranking change updates their expectations in the same commit.
- Re-check `SearchCoverage`, refine behavior, and any recent-only hint paths together.
- Re-check header controls, search hints, pagination, and requirements docs.
- Run search-focused performance validation when query execution, paging, or index work changes.

### Clipboard Or Storage Semantics

- Trace capture through `ClipboardMonitor`, `ClipboardBackend`, and `StorageService` as one flow.
- Re-check copy/replay semantics, external storage validation, cleanup behavior, and any item-model field assumptions.
- Preserve the durable-spool contract: retain source through commit, make receipt + mutation atomic, transition the envelope to terminal before receipt removal, and treat receipt replay as a no-op even when the item was later deleted.
- Route new cleanup variants through `StorageService.applyDeletePlan`; extend `DeleteCandidate` when a new policy predicate affects eligibility so commit-time revalidation remains complete.
- Test post-plan pin and payload replacement, shared storage refs, caller cancellation after commit, bulk queue delivery, and history pagination/total convergence.
- Preserve the lossless Swift-`Int` SQLite adapter. For byte-count changes, test values above `Int32.max`, disk reopen, cleanup stopping, and checked filesystem aggregation.
- For release-grade storage changes run `make build`, `make test-unit`, `make test-snapshot-perf-release`, the applicable cleanup tests, and TSan where the hosted environment supports it. When events or projections change, also use the [local UI verification path](#local-ui-verification-path); performance claims follow the [performance evidence protocol](#performance-evidence-protocol).

### Settings Or Hotkey Changes

- Trace the affected setting through `SettingsDTO`, settings pages, `SettingsView`, and runtime application; include the hotkey path when it changes.
- Preserve Save/Cancel and `settingsChanged` behavior.
- Verify `/tmp/scopy_hotkey.log` behavior when the hotkey path changes.
- Tests and ScopyBench isolate settings with `SettingsStore(suiteName: <tempDir>/settings)` and delete `<tempDir>` afterwards. Never use a unique plain suite name: cfprefsd keeps an empty `~/Library/Preferences/<name>.plist` even after `removePersistentDomain(forName:)`, and deleting that file races its asynchronous write.

### Preview Or Export Changes

- Trace the affected behavior through preview UI, the shared rendering pipeline, and `MarkdownExportService`.
- Keep hover preview planning in `HistoryHoverPreviewPipeline`; row views should apply typed events rather than own decode/cache/metric policy.
- For hover-preview work, run focused native coverage and exercise the affected Markdown, image, or file preview through the [local UI verification path](#local-ui-verification-path).
- For hover-transfer changes, cover geometry/session behavior, controller cancellation and generation replacement, list-level transfer ownership, stale popover-token geometry, and real pointer trajectories both through and outside the row-to-popover corridor.
- The task-based controller lifecycle remains subject to the strict native gate. Real pointer trajectories come from the local UI path (`scripts/perf-scroll/verify_hover_preview.sh`, `verify_hover_after_scroll.sh`, and `build/hoverstall`).
- For Markdown renderer fixes, add a minimal reproduction at the failing boundary and run the renderer gates in `AGENTS.md`. Existing Node tests under `Tools/MarkdownRenderer/test/` and Swift `MarkdownRenderingTests` cover different boundaries; update assertions and shared fixtures when their contract changes. Add isolated export UI coverage when the PNG output contract changes.
- Re-check pngquant settings interactions, preview latency, and output pasteboard behavior.

### File Action Or Context Menu Changes

- Keep file-system action resolution behind `ClipboardServiceProtocol.fileURLs(itemID:)`; views should not read persistence or storage paths directly.
- Treat AirDrop and Open Containing Folder as different contracts: AirDrop may use temporary PNGs for image rows, while Open Containing Folder must only reveal real source files.
- Update unit coverage for service URL resolution and UI coverage for menu visibility/action identifiers in the same change.

### Release Or Documentation Changes

- For an ordinary documentation change, update affected canonical docs and run `make docs-validate`. Update release metadata, notes, indexes, and changelog only for an authorized release or a changed release fact.
- Keep ordinary workflows top-level read-only. A release/documentation push validates only; only the explicit maintainer `make tag-release` / `make push-release` path may create a tag.
- Run `make test-release-policy` whenever `.github/workflows/`, release scripts, or release Make targets change.
- For release/versioning fixes, test both `scripts/version.sh --tag` and the release packaging path so the app bundle version, DMG name, and release metadata resolve from the same tag.
- Avoid putting new truth into compatibility directories or legacy archives.

## Important Invariants

- `project.yml` is the baseline source for Swift/Xcode/deployment targets.
- Normative docs live under `doc/current` and `doc/meta`; `doc/releases` is the release record. `doc/perf`, `doc/reviews`, and `doc/proposals` hold evidence and drafts and never override `doc/current`.
- The legacy `doc/implementation`, `doc/profiles`, and `doc/specs` directories and root aliases were removed; do not recreate redirects, symlinks, or compatibility stubs.
- Heavy work should stay off the main thread; correctness beats opportunistic speedups.
- Views should not directly become persistence clients.
- Every SQLite connection opens only a database at the current schema with all required tables (`SQLiteSchema.requireCurrentSchema`); code does not branch on optional tables or older schemas.
- Full- and short-index construction runs detached on independent read-only connections. Complete snapshot queries after a journal gap use the same detached boundary, keeping their scan, ranking, and hydration in one read transaction.
- Every ScopyKit source compiles only into ScopyKit. `Package.swift` (ScopyKit excludes) and `project.yml` (app and test-bundle excludes) partition the top-level entries of `Scopy/`; a file compiled into both `ScopyKit` and the app target produces two copies of its static state. App-side sources are also compiled directly into `ScopyTests` and `ScopyTSanTests` by design; both use the minimal `ScopyTestHost`, with the real application entrypoints excluded.
- Release publication consumes a deliberate existing tag; ordinary CI must never create or push one.
- Select roadmap work by evidenced severity, affected surface, recurrence/likelihood, and confidence relative to implementation/rollback cost. Prefer crashes, data-integrity failures, unsafe release paths, and measured systemic bottlenecks over cosmetic cleanup or speculative micro-optimization.

## Code Conventions

- **Module ownership.** Backend code (`Application`, `Domain`, `Infrastructure`, `Services`, `Utilities`, `Extensions`) belongs to ScopyKit; app code (`Design`, `Observables`, `Presentation`, `Views`, top-level files) belongs to the Scopy target.
- **Access control.** In ScopyKit, mark `public` only what the app or ScopyBench uses; tests use `@testable import`. The app target never needs `public`.
- **One primary type per file**, named after the file. Split a large file along ownership seams into separate types with explicit inputs and outputs (a store, a pure policy, a SQL gateway, a state machine) when a change touches it; do not split by line count alone, and do not widen `private` state just to spread one type over extensions.
- **No foreign-language source in Swift strings** beyond short parameters: CSS, JS, and HTML live under `Scopy/Resources` and the renderer package where they are tested and covered by the asset manifest.
- **Naming roles.** `…Policy` is a pure decision type (no side effects, clock, or async). `…Snapshot` is an immutable copy. `…Outcome` is an enum of alternative results; `…Result` is a struct of counts. `…Token` is compared by identity to reject stale callbacks. `generation` is a staleness counter; `revision` is content identity.
- **Test seams.** A production symbol that exists only for tests is named `…ForTesting`, compiled only under `#if DEBUG`, and has no production caller; prefer a test-target extension when no private state is needed.
- **Hooks.** Launch arguments and environment variables are read once into `static let` values, never per row or per frame. A hook that no script, test, or document sets is deleted.
- **Comments** are English and explain why (invariants, measured causes, rejected alternatives), not version history or archived documents.
- **Experiments** and A/B switches stay on branches; merged code has one implementation per behaviour.

## Glossary

- **capture / ingest**: capture reads and normalizes one pasteboard change; ingest is the idempotent path that writes it to storage.
- **spool / envelope / terminal marker / receipt**: the Application Support staging directory; one replayable description of an externally backed capture; the acknowledged state that is never replayed; the `ingest_receipts` row proving the envelope was committed.
- **publish**: deliver a `CommittedHistoryChange` or explicit journal-gap notification to the UI. Search independently reads the committed journal; placing a file at its managed path is *placement*, not publication.
- **mutation sequence**: the database history position captured by a write transaction or read snapshot. It is distinct from a UI request version, content revision, and derived thumbnail readiness.
- **projection / publish (UI)**: the rows, evidence, coverage, and selection the view model exposes to the list; a publication is one atomic change to it.
- **content revision** (`ClipboardItemContentRevision`): the identity of an item's content, used to invalidate stale preview, note, and export work. It is not a list change counter.
- **render ID**: the identity of one preview WebView load; stale callbacks are dropped by comparing it.
- **lease**: a revocable exclusive right (mutation gate, external image source, pasteboard write, WebView ownership).
- **coverage**: how complete a result set is relative to full history (`complete`, `stagedRefine`, `incomplete`, `recentOnly`).
- **match evidence** (`SearchMatchContext`): the matched excerpt, source, and count shown on a result row.
- **summary row**: a row projection without the payload blob; distinct from aggregate summaries such as `CleanupResult`.
- **plan / commit (cleanup)**: an advisory candidate snapshot taken outside the transaction, and the revalidated deletion inside it.
- **tombstone**: the placeholder slot of a deleted item in an in-memory search index.
- **full index / short index**: the in-memory fuzzy index over all history (`FullFuzzyIndex`, owned by `FullIndexStore`) and the one- and two-character candidate index (`ShortQueryIndex`, owned by `ShortIndexStore`).
- **read store**: `SearchReadStore`, the search engine's read-only connection and every SQL query it runs.
- **backend**: `ClipboardBackend`, the actor behind `RealClipboardService` that composes monitor, storage, search, and settings.
- **pinned item** vs **pinned preview**: an item kept at the top of the list, and a preview detached into its own window; the code keeps both names.

## Logging And Privacy

- Use the categories defined by [`ScopyLog`](../../Scopy/Utilities/ScopyLogger.swift) for production logs; add a category there when a new subsystem needs one. Do not create ad hoc `Logger` instances or call `print` / `NSLog` in production paths. SQLite failures log the extended result code and category publicly and the message privately.
- Treat clipboard text, query strings, file paths, bundle identifiers, note contents, raw payloads, and unfiltered error descriptions as private by default. Never log clipboard bodies, image bytes, note contents, or file contents.
- Counts, durations, thresholds, and feature-state values may be public only when they cannot reveal user content.
- Avoid per-item logging in clipboard polling, list rendering, search candidates, or other hot loops unless it is sampled or guarded by an explicit diagnostic/profile flag.

## Related Docs

- Active requirements: [product-spec.md](./product-spec.md)
- High-leverage task selection: [high-leverage-change-guide.md](./high-leverage-change-guide.md)
- Release workflow: [release-runbook.md](./release-runbook.md)
- Short maintainer navigation: [maintainer-guide.md](./maintainer-guide.md)
- Current release window: [../releases/README.md](../releases/README.md)
