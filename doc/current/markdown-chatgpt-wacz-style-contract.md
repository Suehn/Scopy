# ChatGPT-aligned Markdown Rendering Contract

This is the canonical contract for Scopy Markdown preview and PNG export. It records what the 2026-08-28 ChatGPT captures prove, where each archive is incomplete, and the single local implementation that Scopy must keep stable.

## Evidence Scope

Primary capture (archive locations and the extraction command are in the Evidence Appendix):

- captured page: `https://chatgpt.com/`
- archive time: 2026-08-28
- reproducible extraction: `scripts/quality/analyze-chatgpt-wacz-markdown.py`

The extraction found 653 content responses: 444 JavaScript files, 39 CSS files, 145 JSON responses with an unspecified charset, one UTF-8 JSON response, ten WOFF2 responses, two initial HTML responses, and other media/runtime resources. The wider WARC contains 660 requests, 653 responses, seven revisits, and one `warcinfo` record. The Markdown-related audit matched 270 JS/CSS files.

This capture does **not** contain a completed conversation response or hydrated final answer DOM:

- the WACZ registers the ChatGPT root page, not a recoverable `/c/<conversation-id>` document;
- the captured `/stream_status` says `IS_STREAMING` at that response time;
- the extracted conversation-like JSON responses contain zero assistant Markdown messages;
- the saved page text preserves many visible edge-case strings, but text alone cannot prove element type, computed style, line wrapping, scroll geometry, theme, or accessibility tree.

Secondary capture:

- captured page: `https://chatgpt.com/c/6a90ea40-c6e4-83ea-8a59-fb00f791fa25`
- archive time: 2026-08-28

This recording reached the named conversation, but the assistant message was still `in_progress` while the archive was being written. It does not contain a final hydrated assistant DOM or computed-style snapshot. A successful live Microsoft Edge inspection may separately supply measured layout facts for the same visible surfaces, but those measurements must be labeled `live/runtime-derived`; they are not WACZ payload evidence and cannot establish what the unfinished archived answer would finally have contained. In the 2026-08-28 hardening run, Edge tab discovery succeeded but repeated content/claim reads timed out, so that run contributes no new live-DOM or computed-style evidence.

The secondary WACZ does preserve one complete structured `search_result_group` at `messages[17].metadata.search_result_groups[0]`, including frozen titles, destinations, `openai.com` attribution, publication timestamps, thumbnail URLs, and the three thumbnail PNG responses. Scopy may map those exact visual fields into a `news` fixture while labeling the mapping: the backend objects themselves are `search_result_group` / `search_result`, not a literal `news` payload. The linked article pages were not archived, so this evidence validates card fields and thumbnail provenance, not article bodies or factual claims.

The ordinary ChatGPT Copy action observed alongside this capture writes both `text/plain` Markdown and `text/html`. Both public representations omit private reference objects and DIL metadata. That public copy is intentionally lossy for rich surfaces:

- weather, currency, and finance/stock cards disappear rather than becoming reconstructable card data;
- an `image_group` becomes consecutive ordinary Markdown images;
- news becomes ordinary links;
- the renderer may never rebuild a missing card from private reference syntax, archived runtime bundles, or network data; the closed field-preserving adapters defined below present only visible copied text. Article metadata uses the opt-in producer-side link enrichment below. Website identity uses the separately controlled native origin-icon service described under Links; neither reconstructs missing card fields.

Therefore this contract distinguishes five evidence levels:

| Level | Meaning |
| --- | --- |
| Captured runtime path | Exact parser option, component branch, CSS declaration, or render function exists in the archived code. |
| Archived structured payload | Exact frozen fields exist in a captured response; they may test a labeled Scopy surface mapping but do not prove linked content or final computed UI. |
| Saved-text observation | Characters survived into archived page text; DOM and visual layout remain unknown. |
| Live/runtime-derived | A measured live Edge DOM/layout or a fixture using those measured values; it must not be attributed to WACZ or ordinary Copy. |
| Scopy stability adaptation | A deterministic local rule needed for offline WKWebView preview/export; it is identified as Scopy behavior rather than falsely presented as observed ChatGPT DOM. |

Do not describe runtime-path evidence as a measured final DOM or computed style. A future change to dark mode, responsive thresholds, fonts, or component structure requires a new hydrated capture or live-DOM measurement before constants are changed.

## Captured Runtime Pipeline

The relevant archived code paths are:

| Concern | Extracted source | Captured behavior |
| --- | --- | --- |
| GFM deletion | `0193_chatgpt.com__cdn_assets_2afb55f3-lu3w05zggnq379p9.js.js` | `remark-gfm` uses `singleTilde: false`. |
| Archived math delimiter policy | same chunk | `remark-math` uses `singleDollarTextMath: false`; the user-requested Scopy extension below supersedes this for current single-dollar input. |
| Main KaTeX render | `0369_chatgpt.com__cdn_assets_92cd10e6-jjavjknqtcsnwvej.js.js` | `output: "html"`, `throwOnError: true`, `trust: false`; parse errors retry with `strict: "ignore"` and `throwOnError: false`. |
| Math host semantics | `0235_chatgpt.com__cdn_assets_427e2db6-b5g2la6rlxwmly3m.js.js` | host has `role="math"`, `aria-label`, `data-math-source`, and `data-client-katex-layout`. |
| Completed Markdown styling | `0601_chatgpt.com__cdn_assets_root-d7fyo9pd.css.css` | `.markdown.prose.markdown-new-styling` typography, spacing, wrapping, tables, tokens, and responsive thread-width code paths. |
| Code viewer | `0502_chatgpt.com__cdn_assets_code-block-dop2czwo.css.css` and `0503_chatgpt.com__cdn_assets_code-block-viewer-bb2wmqiy.css.css` | 14/20 code text, local horizontal scroll, preformatted content, and optional wrap mode. |
| Table component | `0606_chatgpt.com__cdn_assets_table-components-b39fqymt.css.css` plus JS matches for `data-col-size` | local horizontal scroll, measured column buckets, `fit-content`, and `min-width: 100%` of its component/thread container; Scopy expresses that minimum as the resolved current thread width. |

The archive also contains alternate/streaming Markdown and code-block paths. They are not the completed `.markdown.prose.markdown-new-styling` contract and must not be mixed into the final style merely because their assets are present.

## One Scopy Rendering Path

There is one production flow:

```text
source + MarkdownRenderContext (profile, repair policy, layout scale, frozen enrichment)
  -> MarkdownHTMLDocumentBuilder.document(source:context:)
       the same standalone document: shell + source and policy as JSON data
       + scopy-document.css + katex.min.css + the renderer bundle (unified/remark/rehype + document runtime)
  -> PreparedMarkdownDocument (source, context, content key, render key, HTML)
       -> MarkdownPreviewWebViewController (hover and pinned previews)
       -> MarkdownExportService (PNG)
```

Swift never parses Markdown. Every WebView that loads the document parses the embedded source with the same bundle, so preview and export load the same document and their parse results are identical by determinism; each source repair happens inside that parse pipeline.

Authoritative implementation surfaces:

- `Scopy/Views/History/PreparedMarkdownDocument.swift`: asynchronous source/context preparation and the immutable value used by preview, pinning, the document cache, and export; its render key also identifies cached metrics. Preparation awaits `LinkEnrichmentStore`, whose actor owns sidecar reads, writes, pruning, and the existing bounded memory cache away from the main actor. Preview bodies consume the prepared value; appearance and enrichment notifications may replace it with an explicitly refreshed document. Its identity is never reconstructed from shared state after HTML generation. A displayed document retains its frozen sidecar if the derived cache is later pruned; an export captures the document and can change layout scale without fetching a newer sidecar.
- `Scopy/Views/History/MarkdownHTMLDocumentBuilder.swift`: the only document entrypoint (`document(source:context:)`) and the thin document shell. It never changes source bytes: the source is embedded verbatim with the policy (`allowLatexDocumentNormalize`, `allowLatexInlineTextNormalize`, `allowLooseMathRepair`, optional `linkEnrichment`) chosen by the Swift profile detector. The shell holds CSP, the two local stylesheets, the nine scale-dependent layout variables on `:root`, the source and policy as an inert `<script type="application/json" id="scopy-render-input">` block, and the deferred renderer bundle. It owns no CSS rules and no script.
- `Tools/MarkdownRenderer/src/styles/scopy-document.css`: the base document CSS (typography, code, tables, rich surfaces, tasks, footnotes, export-mode rules), copied to `Scopy/Resources/MarkdownPreview/scopy-document.css`.
- `Tools/MarkdownRenderer/src/documentRuntime.js`: the document runtime bundled into the same IIFE and exposed as `window.ScopyDocument` (`boot`, `isRenderReady`, `probeLayoutHeight`, `reportHeight`, `state`, and `export.{prepare, adjustWideContent, applyScale, watchLayout}`): rendering the embedded input, the pipe-table model and column buckets, task-list markers, terminal readiness, render-ID-scoped metrics, and export-side preparation and the layout watcher.
- `Tools/MarkdownRenderer/src/render.js`: Markdown AST/HTML AST pipeline and the source-level repairs, in this order: the policy-gated scientific LaTeX document repair (`scopyLatexDocument.js`) and inline/math-segment repair (`scopyLatexInline.js`), ATX heading whitespace, then table code-span pipes. `scopyLineScan.js` supplies the shared fence/indentation/inline-code scanning helpers for those repairs.
- `Tools/MarkdownRenderer/src/remarkScopyMath.js`: explicit math within the existing Markdown parser. It constrains upstream single-dollar acceptance and registers `scopyBackslashMath.js` text/flow constructs, which emit the existing `mathText`/`mathFlow` tokens for `remark-math` AST handling. Backslash delimiters are not rewritten into dollars; code, HTML, table-cell, and list/quote container boundaries remain with the parser. Scientific, heading, and table source repairs still precede parsing.
- `Tools/MarkdownRenderer/src/remarkScopySafeHTML.js`: the closed user-authored safe-HTML recognizer; unsupported or malformed forms fail to literal text.
- `Tools/MarkdownRenderer/src/scopyLocalImageAssets.js`: the closed bundled-image allowlist and exact public-URL mappings used by fixtures.
- `Tools/MarkdownRenderer/src/remarkScopyRich.js`: strict v2 validation and the only trusted rich-surface HAST builders.
- `Tools/MarkdownRenderer/src/remarkScopyPublicCards.js`: the closed public-copy shape adapters that promote exact visible video/product/place blocks through the same v2 validator.
- `Tools/MarkdownRenderer/src/richInteractionRuntime.js`: one delegated preview hydrator and deterministic export freeze.
- `Tools/MarkdownRenderer/src/scopyIcons.js`: original installed Codex control artwork, plus the documented Phosphor currency selector. `scopyCodexIcons.js` owns original file/app/globe artwork and deterministic SVG paint IDs.
- `Tools/MarkdownRenderer/src/scopySourceIcon.js`: shared exact-host source icons and compact failed-favicon fallback.
- `Tools/MarkdownRenderer/src/rehypeScopyKatex.js`: HTML-only math rendering and stable failure behavior.
- `Scopy/Views/History/MarkdownPreviewWebView.swift`: the one `MarkdownPreviewWebViewController` (owner lease, render IDs, metrics) and the `ReusableMarkdownPreviewWebView` representable; `Scopy/Services/Export/MarkdownWebKitEnvironment.swift` holds the shared WebKit configuration and network-blocking rules for preview and export.
- `Scopy/Services/Export/`: PNG export of the same HTML. `MarkdownExportService.swift` is the facade (errors, stages, user-facing `ExportProgress`, clipboard commit); `ExportCoordinator.swift` owns one export end to end with private state: the offscreen WebView and host panel, layout preparation that waits for phase-numbered `scopyExportLayout` pushes from `ScopyDocument.export.watchLayout` (falling back to time-based stability when animation frames stop), and the PDF, single-snapshot and tiled reliability strategies; `ExportLayoutChannel.swift` parses and phase-filters those pushes; `ExportBitmapCanvas.swift` holds the bitmap canvas and the pure `ExportRaster` rasterization and encoding; `ExportConcurrencyGate.swift` bounds concurrent exports. Page-side export work is only calls into `ScopyDocument.export`.
- `Scopy/Resources/MarkdownPreview/asset-manifest.json` plus `Tools/MarkdownRenderer/scripts/verify-assets.mjs`: the atomic renderer bundle, document CSS, and lockfile-derived KaTeX asset contract.

There is no legacy renderer selection, feature flag, shadow renderer, silent markdown-it fallback, second parser, or export-only document. Missing renderer assets are a render failure, not permission to display a semantically different document.

## `scopy-rich` v2 Structured Snapshot

Ordinary Markdown remains the public interchange fallback. When the producer actually possesses a complete structured surface, it may place one strict JSON object in a fenced block whose info string is exactly `scopy-rich`. The envelope freezes all source data needed for rendering and interaction; it is never a prompt to query, scrape, refresh, or infer. The renderer bundle recognizes and validates it while parsing the same embedded source into the Markdown AST/HTML document. Preview hydration and PNG export are two modes of that one document, not separate card renderers or source fetches.

Strict v2 is the only structured-data card input, and a closed set of public-copy presentation adapters may promote exact visible shapes into it (every candidate passes the same `normalizeRichSurface` authority; a failed candidate stays prose):

- two or more consecutive image-only paragraphs reuse the image-grid/lightbox shell from visible `src`/`alt`/`title` (exact known URLs may resolve to the closed bundled asset map; every other URL keeps only its public provenance and offline fallback);
- a paragraph that is exactly one YouTube-host link becomes a `video` card whose title is the link text;
- a link-only paragraph or `### [title](url)` heading immediately followed by a price-only paragraph becomes a `product` card;
- a paragraph of `Name` / single-link / `Address: …` (plus optional `Phone: …` / `Hours: …`) lines becomes an `entity` card, folding a duplicated bare-name paragraph above it.

**Opt-in link enrichment (default off).** The app-side `LinkEnrichmentCoordinator` uses the backend `LinkEnrichmentFetcher` to fetch Open Graph metadata for the bare links of assistant-shaped content (recognized by `utm_source=chatgpt.com` link rewriting, Codex absolute-file destinations, or reference-citation structure) and freeze it as a per-content sidecar: titles, source names, dates, snippets, and imagery downscaled into data URIs within the same strict v2 data-image limits. Candidate extraction unescapes markdown backslash escapes in destinations (ChatGPT copies write `\&` in query strings) so fetched URLs match the parsed AST URLs, skips labels longer than 64 scalars, and named plus numeric HTML entities in fetched titles/descriptions are decoded at freeze time. Requests are cookie-less, size- and time-capped, and run only through that fetcher. Each HTTP(S) initial URL, redirect, and asset URL fails closed unless a `getaddrinfo` preflight (run off Swift's cooperative pool, after trimming trailing host dots and rejecting 6to4/Teredo IPv6 ranges) resolves only public addresses, except that named-host answers may use 198.18.0.0/15 as a local Fake-IP routing token; literal URLs in that range remain rejected. URLSession still performs its own connection-time DNS lookup, so the preflight cannot bind that result to the socket; as an additional defense on non-proxy connections, `URLSessionTaskMetrics` remote addresses are checked before returning the body and private-address bodies are discarded (DNS-rebinding before delivery still cannot prevent the outbound connection, and a hostile resolver pointing a named host into the Fake-IP range remains a residual blind-request risk on networks using RFC 2544 benchmark space for real services). The renderer and WebViews never fetch HTTP(S) resources. Article metadata uses this path; website icons use the bounded native image service below. The setting gates fetching only: existing frozen sidecars remain available to document preparation, the sidecar fingerprint participates in every render/metric cache key (an empty sidecar shares the plain fingerprint, so it can never force a visually identical re-render), and enriched links render through the ordinary v2 `news` validator. Presentation stays precise about degradation: a run of two or more bare-link-only paragraphs or a bare-link list is promoted only when every link has an entry and the visible labels are degradation artifacts (all identical, or each equal to its link's source/host name); a lone bare link is promoted to a single wide news card only when its label is URL-ish, source-ish, or a ≥8-character prefix relation with the fetched title. Authored descriptive labels always stay ordinary links. Without a sidecar the degraded links render exactly as before.

Visible previews of the same content key share one enrichment task. Cancelling a consumer releases only its subscription; the last consumer requests task cancellation. A replacement for that key may be queued while the retired work finishes, and a late waiter cannot release the replacement's subscriptions. The work task retains its permit until URLSession's terminal callback completes the request, including after cancellation or a byte-limit failure. Such failures stop buffering immediately. One completed work task writes the frozen result once and notifies previews only when it is nonempty; a cancelled fetch does not freeze a synthetic empty result.

No adapter invents fields the copy does not carry: adapter cards have no thumbnails, ratings, or dates unless the source text contains them. This is also the honest ceiling of public-copy fidelity: ChatGPT's Copy action strips card payloads at the source (news collapses to bare source links; stock, weather, and exchange values may not survive as text at all), so surfaces whose visible copy lacks the data remain ordinary prose rather than fabricated cards. Full official-look cards require a producer that still possesses the structured data and writes a strict v2 envelope.

```text
Markdown source embedded by MarkdownHTMLDocumentBuilder.document
  -> renderer bundle: code-aware source repair, then parse
       -> ordinary Markdown nodes
       -> strict scopy-rich v2 validation and trusted rich-surface nodes
  -> one local HTML/CSS/SVG DOM in each preview and export WebView
```

### Envelope and frozen schema

The fence body is UTF-8 JSON with exactly one top-level object. It must contain `"version": 2` and one supported `type`; `kind` is not an alias. Every type may use the common fields `title`, `state`, `message`, `source`, `sourceUrl`, and `asOf`. Unknown keys are rejected at every object level.

Display strings are already formatted and remain literal. The renderer does not localize, refresh, fill, or infer them; unavailable display data is the literal string `—`. Numeric fields exist only where a deterministic preview interaction or chart geometry needs them. They are frozen inputs, not permission to fetch a current value.

| `type` | Type-specific v2 fields |
| --- | --- |
| `news` | `items[] { title, url, source, date, snippet, image, favicon }`. `image` and `favicon` use the closed image-reference form below. A single-item surface renders one wide horizontal card (row layout, visible snippet, thumbnail after the text, text-only when there is no `image`); multi-item surfaces render the scrollable card track, where an item without `image` renders a neutral placeholder media slot so track geometry stays uniform. |
| `web_results` | The same result fields as `news`; presentation remains a web-results list rather than a news track. |
| `image_group` | `layout` is exactly `search`, `carousel`, or `full_width`; `initialIndex`; `images[] { asset/src, alt, title, source, sourceUrl }`. |
| `weather` | `location`; `selectedUnit` is `F` or `C`; `selectedDay`; `days[] { label, condition, icon, current, high, low, hourly }`. Each temperature display pair is `{ f, c }`; each hourly numeric pair is `{ f, c }`. |
| `finance` | `asset { name, ticker }`; `quote { price, afterHours }`; `selectedRange`; unique `series[] { label, dateRange, change, changePercent, trend, points[] }`; `metrics[]`. A point is `{ label, value, displayValue }`. |
| `currency` | `from` and `to` identities; frozen numeric `amount` and positive `rate`; integer `fractionDigits`. Preview may calculate the other input in either direction from only these frozen values. |
| `video` | Required safe HTTP(S) `url` and common `title`; optional `channel`, `duration`, and `thumbnail` image reference. Renders a play-badged media card; nothing embeds or fetches a player. |
| `product` | One `product` object: required `title`; optional safe `url`, display `price`/`originalPrice`/`merchant`/`ratingCount`/`badge`, numeric `rating` 0–5 (drawn as half-star-quantized local stars), and an `image` reference. |
| `product_carousel` | `items[]` of the same product object, 2–10, rendered as a locally scrolling four-per-row track in the wide state. |
| `entity` | Required `name`; optional safe `url`, display `category`/`ratingCount`/`address`/`phone`/`hours`, `priceLevel` matching `^\$$`{1,4}, numeric `rating` 0–5, and an `image` reference. |
| `map` | Required `image` reference (a frozen static map picture; nothing fetches tiles); optional safe `url` and `pins[]` 1–12 of `{ label, detail? }` rendered as a numbered local pin list. |

An image reference contains exactly one of:

- `asset`: an ID in the renderer's closed bundled-asset allowlist, plus optional `alt`; or
- `src`: a sanitized HTTP(S) provenance URL or an allowed bounded raster data URL, plus optional `alt`.

Unknown types or assets, unknown keys, type mismatches, invalid JSON, any version other than `2`, a non-empty fence meta string, or a fence containing more than one JSON value leave the original fence rendered as ordinary code. Validation is all-or-nothing; there is no legacy-version compatibility or partial card assembled from valid-looking fragments.

### State, missingness, and limits

`state` is one of `ready`, `empty`, `partial`, or `error`:

- `ready` means every required field and collection for that type is present; exact numeric and display-string zero remain valid data;
- `empty` means the producer positively returned no results; `message` is required and type-specific body fields are absent;
- `partial` means the payload is structurally valid but intentionally incomplete in coverage; required schema fields still exist, unavailable display positions contain `—`, and `message` states the boundary;
- `error` means acquisition failed; `message` is required, type-specific body fields are absent, and no stale or guessed card body is synthesized;
- `0`, `0.00`, `+0.00%`, an empty result set, `—`, and an acquisition error are distinct and must never collapse into the same branch.

To keep one clipboard item and one export bounded, v2 applies these hard limits after UTF-8 decoding:

| Input | Limit |
| --- | ---: |
| one `scopy-rich` fence | 1 MiB, maximum nesting depth 8 |
| any display string / any URL | 4,096 / 2,048 Unicode scalars; base64 image payloads use the byte limits below |
| `news.items` / `web_results.items` | 20 each |
| `image_group.images` | 12 |
| `product_carousel.items` | 10 |
| `map.pins` | 12 |
| `weather.days` / one day's `hourly` | 10 / 24; each day has at least two hourly points |
| `finance.series` / points per series / all series points / `finance.metrics` | 8 / 256 / 1,024 / 16; each series has at least two points |
| one inline raster data image / all inline data images | 256 KiB decoded / 512 KiB decoded |

Exceeding a limit invalidates that fence and preserves it as code; the renderer does not truncate a snapshot and pretend it is complete.

### Links, images, and offline behavior

- Rich outbound links may be emitted only by a handler's explicit `url` or `sourceUrl` field and must pass sanitized HTTP(S) validation. The common envelope `sourceUrl` remains frozen provenance metadata unless its surface handler explicitly renders it; it is never an implicit fallback link. An explicit user click in preview is cancelled inside WKWebView and handed to the native workspace opener after host, credential, control-character, and length validation; programmatic navigation never opens externally. Export links remain inert. Private ChatGPT refs, DIL fields, conversation/session identifiers, and invented citation targets are neither schema fields nor fallback link sources.
- `data:image/png`, `data:image/jpeg`, `data:image/gif`, and `data:image/webp` may be embedded only within the size limits. Payload HTML, SVG, scripts, CSS, and other data MIME types are rejected as images.
- A recognized `asset` resolves only to its bundled local file. An HTTP(S) image `src` is retained as provenance but is never fetched for offline rendering; both modes show the same deterministic placeholder and frozen `alt`. Unknown assets, simultaneous `asset` and `src`, missing sources, and rejected data images invalidate a strict v2 envelope.
- Card icons, chart axes, and chart geometry are deterministic local SVG generated from validated frozen inputs. The exact SVG markup, HTML, base CSS, local files, and interaction runtime are shared by preview and export; canvas, remote icon kits, and export-only reconstruction are forbidden.

### Captured light-state design rules

The supplied 2026-08-28 screenshots, captured runtime paths, and any separately labeled successful live measurements establish reusable layout rules, not screenshot-specific width/height overrides. The WACZ is a valid ZIP/WACZ with indexed WARC responses, CSS, JavaScript, fonts, images, conversation data, and GenUI traffic, but it does not contain the hydrated final component DOM. WACZ evidence therefore supplies data/resources/code paths; only a successful live inspection may supply final geometry and computed style.

| Surface | Responsive rule and wide-reference state |
| --- | --- |
| Rich thread | The logical layout viewport selects the canonical 40rem or 48rem thread column, and the wide threshold equals the 816px output surface: 100% scale and zoom-out render the 48rem desktop column (matching the captured desktop references), while zooming in past 100% (logical viewport < 816) selects the narrow 40rem reading column, whose card tracks keep their contractual local horizontal scroll. Cards fill that column, stay on `#fcfcfc`, and use a 10% black hairline plus the shared 20px radius. No component may key behavior off the physical WKWebView width. |
| News | A horizontal snap track uses 16px gaps and `calc((100% - 2 * gap) / 3)` item basis; narrow containers retain a locally scrolling card width. Each card has a 144px media slot, 12px radius, 16px horizontal copy inset, 12/16 source and date text, and a 14/20 five-line title. The wide reference resolves to three approximately 245px columns without storing that resolved width. |
| Search images | The group occupies the thread width as a reserved three-slot search rail rather than stretching a short result set. Each item takes one flexible 5:4 slot with 4px gaps, so the captured two-result state fills two slots and deliberately leaves the third available. Narrow containers use 128px locally scrolling items. Source raster assets and the fullscreen preview lightbox are shared by preview/export. |
| Finance | The card height is content-derived: padded quote header, range controls whose 4.5rem minimum slots distribute across available width and locally scroll only when needed, a chart whose height clamps between compact and wide states, and an auto-fit metric grid. The chart uses a vertical fade, stable nice-number ticks, and rounded trend strokes. Metrics resolve to three, two, or one label/value columns from a 12rem minimum column rule rather than a screenshot-width branch. |
| Weather | The card height is content-derived from a 20px inset header/current section, full-bleed locally scrolling daily strip, compact metric selector row, and 120px chart plus its bottom inset. Daily controls flex to available width with a 90px minimum; hourly SVG width grows by point slots and owns horizontal overflow instead of squeezing 24 observations into the page width. |
| Currency | The converter uses two equal content rows with a 20px horizontal inset and divider. The amount controls remain editable, preserve currency identity, and scale with the card rather than a captured screenshot width. |

### Stable identity, accessibility, RTL, and overflow

Content IDs derive from validated AST source order, not array memory addresses or the per-load WebView render ID. The card root is `scopy-rich-<type>-<zero-based-document-ordinal>`; descendants append a semantic role and zero-based source index. The same source therefore yields the same IDs in preview and export without a content digest. They never share the footnote `scopy-fn-*` namespace, and the opaque `data-scopy-render-id` remains load-specific.

Each card is a labeled section. Result collections use list semantics; metrics and weather values use labeled value semantics; informative images require frozen alternative text; decorative icons are hidden from assistive technology. Weather and finance charts carry accessible labels and equivalent point lists, so color and SVG geometry are not their only meaning. `empty`, `partial`, and `error` messages remain visible text, not color-only badges.

Grouped source citations keep the compact primary pill inline. Their supporting-source panel uses a continuous hover/focus bridge and a runtime-computed inline offset clamped to 12px from both viewport edges; this is collision handling, not a source-position-specific screenshot offset.

The card root uses `dir="auto"` and logical CSS properties. Tickers, currency codes, signed numbers, date/range tokens, chart axes, and numeric values use LTR isolation without rewriting surrounding Arabic or Hebrew. Cards stay within the current 40rem/48rem thread column. Long titles and values wrap; carousels, charts, and dense tracks may own local horizontal overflow. No rich surface may widen the Markdown document, PNG canvas, or Swift popover.

### Preview interaction and frozen export

Preview hydrates only pre-rendered v2 DOM and uses delegated, idempotent local handlers. It may switch weather unit/day panels, switch finance range panels, edit either side of the frozen-rate currency pair, inspect pre-rendered chart points, and navigate a local-image lightbox. These actions neither mutate the Markdown source nor fetch, refresh, or invent data. Invalid numeric input is visibly invalid and does not overwrite the peer value; keyboard, focus restoration, ARIA state, and Escape behavior are part of the interaction contract.

Any older active text that describes rich preview as inert or non-interactive is obsolete and must be deleted or marked non-canonical. Only export is frozen; preview interaction is required for the supported v2 controls above.

Export constructs the same standalone HTML in a separate WebView and freezes its envelope-selected initial state. Before capture it closes transient lightboxes/tooltips, disables every rich action and link, removes them from the tab order, and installs a cancellation delegate. PDF, one-shot, and tiled capture therefore observe one deterministic frozen DOM. Preview's transient edited values are not a second source and do not leak into export.

Rich v2 exports remain true-color PNGs. Palette reduction is skipped whenever the rendered document contains a validated `data-scopy-version="2"` surface because low-color pngquant settings collapse subtle chart gradients, weather icons, and source imagery even though the shared DOM/CSS is correct. Ordinary Markdown exports may continue to honor the user's PNG compression settings.

## Markdown Semantics

### Blocks and inline syntax

| Input | Result |
| --- | --- |
| ATX headings | `#` through `######`; the renderer repairs missing whitespace such as `#标题` outside code before parsing (one to six `#`, at most three leading spaces, no `#!`, remainder at most 200 grapheme clusters). Heading elements receive no generated `id`. |
| Paragraphs and line breaks | CommonMark paragraphs; the local assistant-style path turns source newlines into `<br>` through `remark-breaks`. |
| Emphasis | CommonMark emphasis/strong nodes with the `remark-cjk-friendly/parseOnly` CJK delimiter extension: Chinese-adjacent punctuation and inline math can be enclosed in `*`/`**` without inserting spaces. |
| Deletion | Only paired double tildes such as `~~text~~` create `<del>`; `~text~` remains literal. |
| Inline code | Backtick spans block Markdown/math parsing inside them. Delimiter length follows CommonMark, including embedded backticks. |
| Fenced code | Backtick or tilde fences; a four-backtick outer fence can contain a three-backtick example without splitting into two blocks. |
| Links/images/autolinks | Parsed by CommonMark/GFM, then sanitized. HTTP(S), normal relative/absolute local paths, Codex-style absolute file paths with an optional `:line` suffix, and the explicit local `plugin:` integration path are preserved according to the sanitizer schema. A `file:` URL is not widened into an allowed source merely because it names a local file. |
| Lists/tasks | Ordered/unordered and nested lists; GFM tasks retain disabled checked/unchecked inputs which the document runtime paints consistently for preview and PNG. |
| Tables | GFM pipe tables; alignment markers are supported. Unescaped `|` is a column delimiter even inside mathematical text. |
| Safe HTML extension | Attribute-free, correctly paired `u`, `kbd`, `mark`, `sub`, and `sup` may wrap phrasing Markdown; exact block `details` with optional bare `open` and one plain, non-empty `summary` may wrap flow Markdown. Complete HTML comments disappear. |
| Residual raw HTML | Unsupported, attributed, malformed, mismatched, flow-wrapping inline, excessive-depth, or otherwise unrecognized HTML remains visible escaped text. `<script>` can never survive as an executable element. |
| Thematic breaks | CommonMark thematic breaks become `<hr>`. |
| Footnotes | GFM footnotes are supported. Renderer-generated IDs use exactly one namespace: definition `scopy-fn-<normalized-id>`, reference `scopy-fnref-<normalized-id>`, and repeated references append `-2`, `-3`, etc. Heading IDs are not synthesized. |

Source repairs run in `render.js` before parsing, and Node tests exercise those production transformations. Code and destination preservation remains required across source repair and parsing:

- fenced code, indented code, inline code, links, images, reference definitions, URLs, and file paths are protected before loose scientific-text repair;
- `#标题` repair does not rewrite code fences, indented code, or shebangs;
- table-row code spans escape their internal unescaped pipe so examples such as `` `| A | B |` `` remain in one cell;
- three-or-more-backtick fence-marker examples inside a table cell remain cell text;
- source-citation promotion requires explicit source-like parenthesized HTTP(S) references; normal links, local file links, and Codex path links are not restyled as citations.

### IDs and fragment stability

The renderer owns only IDs it generates. The safe-HTML subset accepts no source attributes or IDs, all residual raw HTML is literal, and headings have no slugging plugin. Footnote `href` and `id` values are generated in the same `scopy-` namespace before sanitization; the sanitizer must not add a second clobber prefix. This prevents visually valid but broken footnote navigation.

### HTML and sanitizer boundary

`remarkScopySafeHTML` first folds only a closed, source-attribute-free subset into explicit custom Markdown AST nodes. `remarkLiteralHTML` then converts every remaining Markdown AST `html` node to text before the HTML AST exists. `remark-rehype` runs with `allowDangerousHtml: false`, explicit handlers for the safe nodes, and then `rehype-sanitize`. This means:

- paired `u`, `kbd`, `mark`, `sub`, and `sup` may contain ordinary phrasing Markdown and nest with a single well-formed stack; a mismatch literalizes the whole phrasing region;
- a `details` block must start with exactly `<details>` or `<details open>` and one plain, non-empty, maximum-4,096-character `<summary>...</summary>` header, then close in the same flow container; preview toggles it while export deterministically opens it and removes interaction;
- attributes, compact one-line details bodies, missing/empty/unclosed summaries, flow content inside an inline safe tag, unsupported tags such as `<div>`/`<br>`, scripts, and malformed comments remain literal;
- complete valid HTML comments are removed outside code; inline/fenced code preserves comment source as code;
- the existence of CSS rules for an element is not permission for raw source to create that element;
- syntax highlighting, KaTeX, tasks, footnotes, and source citations remain trusted renderer-generated structures;
- source is JSON-encoded into the standalone document, so `</script>` cannot break out of the payload script.

### CJK emphasis adaptation (2026-09-05)

CommonMark 0.31.2 delimiter flanking rules leave `这是**重点。**请注意` and `请看**“重要结论”**并继续` literal, and can leave `**` around adjacent math. Scopy uses the maintained [remark-cjk-friendly](https://github.com/tats-u/markdown-cjk-friendly) parsing extension within the same remark pipeline, rather than regular-expression replacement, HTML injection, or invisible-space insertion. This is a user-facing Scopy adaptation. ASCII-only emphasis rules, code islands, escapes and malformed whitespace are preserved; `** 加粗 **` is still not valid strong syntax.

## Formula Contract

Supported explicit math forms:

| Source form | Mode |
| --- | --- |
| `$...$` with the bounded rules below | inline |
| `\(...\)` | inline |
| `\[...\]` on its own line, or a standalone multiline `\[` / body / `\]` block | display |
| `\[...\]` embedded in an ordinary text line | inline |
| single-line `$$...$$` | inline |
| standalone multiline `$$` / body / `$$` block | display |
| fenced `math` block | display |

As requested on 2026-09-05, Scopy supports single-dollar inline math. This is a **Scopy behavior extension**, not a claim about the archived ChatGPT parser. `remarkScopyMath` reuses upstream `micromark-extension-math` dollar tokenization and `remark-math` AST handling, with the single-dollar restrictions below. Its backslash text/flow constructs enter the same math nodes while preserving their source body and parsed containers. Neither delimiter family uses a second parser or source rewriting into another delimiter.

- A pair must enclose nonempty content on one line, with no whitespace immediately inside either delimiter. `$x+1$`, `$NPV$`, and `中文$x$之后` render; `$ x $`, `$x $`, and unclosed `$x` remain literal.
- The opening delimiter cannot immediately follow an ASCII letter/digit/underscore, slash, backslash, dot, or dollar. The closing delimiter cannot immediately precede an ASCII letter/digit/underscore, slash, backslash, or dollar. This deliberately conservative boundary protects amounts and path/identifier fragments while allowing CJK adjacency. For intentional math at an excluded boundary, use `\(...\)` or `$$...$$`.
- `$5 and $10`, `US$5 to US$10`, `$19.99–$29.99`, `$HOME/$PATH`, code spans/fences/indented code, and link destinations remain ordinary source. A rejected currency opener must not consume a later valid formula. Formula syntax is allowed in link **labels**, not destinations.
- Explicitly paired numeric text such as `$5$` is math. Arbitrary prose can be ambiguous; a literal dollar in an otherwise formula-shaped pair must be escaped as `\$` or placed in code. No parser can infer the author's intent from identical source characters.
- The native Markdown eligibility heuristic accepts CJK-adjacent pairs so these inputs can reach the renderer; JavaScript remains the syntax authority. Render cache version is incremented when these semantics change.

The whitespace/digit safeguards are informed by [Pandoc's `tex_math_dollars` rules](https://pandoc.org/MANUAL.html#extension-tex_math_dollars); Scopy's ASCII/path exclusions are stricter. The existing double-dollar, backslash, and fenced-math behavior is unchanged.

KaTeX behavior:

1. Render with `displayMode` from the parsed node, `output: "html"`, `strict: "error"`, `throwOnError: true`, and `trust: false`.
2. On a strict/parse failure, emit a warning and retry with `strict: "ignore"`, `throwOnError: true`, and `trust: false`.
3. If the retry throws, emit a stable `.katex-error` span containing the original literal source.
4. Load `mhchem` locally for chemistry syntax; never load runtime assets from the network.
5. Wrap each formula in a semantic host with `role="math"`, `aria-label=<full source>`, `data-math-source=<full source>`, and `data-client-katex-layout`.
6. Cap user-declared KaTeX geometry at 20em so inputs such as `\\rule{100000em}{100000em}` cannot expand preview or PNG height without bound. This is a Scopy stability guard; it is not claimed as an observed ChatGPT runtime option.
7. Do not put `content-visibility:auto` on formula hosts. WebKit can omit off-viewport formulas from a full-document PNG snapshot even though their intrinsic placeholders remain. Scopy keeps every formula paintable; this is an export-stability guard.
8. The main answer path is HTML-only KaTeX. CSS or auxiliary code mentioning `.katex-mathml` does not prove that the captured main answer used a MathML+HTML pair.
9. `mathStrictCount`, `mathRelaxedCount`, and `mathErrorCount` are returned in render metadata from the actual render outcome and asserted by renderer tests; the app does not consume them. Authored/ChatGPT source bytes bypass loose formula normalization; only the explicitly selected OCR/scientific profile may repair source before this one parser runs.
10. The renderer IIFE (with the document runtime), the base document CSS, KaTeX CSS, and every CSS-referenced KaTeX font are one asset set; KaTeX is lockfile-derived and the document CSS must equal its renderer-package source. The manifest records exact hashes and KaTeX version; build/test reject a mixed, missing, stale, or flat-duplicated app-bundle layout instead of falling back to host fonts or another renderer.

The optional loose-math repair is a Scopy input adaptation for clearly detected OCR/scientific or LaTeX-document profiles. It is disabled for ordinary ChatGPT/authored Markdown, and profile selection may change only bounded source repair—not the renderer, CSS, or output architecture.

Temporary protection within source-repair passes uses `scopySourcePlaceholders`: each pass chooses a prefix absent from its input, resolves previously protected fragments when storing an enclosing fragment, and restores only its own tokens. Literal source resembling an internal token remains source. This mechanism does not extend Markdown syntax or select a different parser.

## Typography, Fonts, and Rhythm

The completed-style runtime path resolves to the following light-theme geometry at a 16px root. These are code-path values from the capture, not a measured final DOM instance:

| Element | Size / line-height | Weight | Block rhythm |
| --- | ---: | ---: | --- |
| body/root | 16 / 26px | 400 | zero outer margin |
| h1 | 24 / 32px | 600 | top 0, bottom 8px |
| h2 | 20 / 28px | 600 | top 16px, bottom 4px |
| h3 | 18 / 28px | 600 | top 16px, bottom 4px |
| h4 | 16 / 24px | 600 | top 16px, bottom 0 |
| h5 | 16 / 26px | 600 | 0 |
| h6 | 16 / 26px | 400 | 0 |
| paragraph | 16 / 26px | 400 | 4px block margin; adjacent `p + p` uses 16px |
| list | 16 / 26px | 400 | margin 0; 26px start padding |
| list item | 16 / 26px | 400 | 6px start padding; bold marker |
| blockquote | 16 / 24px | 400 | bottom 8px; padding `8px 0 8px 24px` |
| table | 14 / 24px | 400 | table owns its row padding/borders |

The quote bar is a pseudo-element, not a traditional border: 4px wide, inset 8px from top and bottom, with a 2px radius.

Inline code uses the local mono stack, `0.875em`, weight 500, inherited line height, `2.4px 4.8px` padding, 4px radius, low-alpha background/stroke, and `overflow-wrap: anywhere`. The same rule applies inside headings; there is no h3-only size override.

Code cards use 14/20px monospace text, 24px radius, a local neutral surface, an in-card language label, `white-space: pre`, `min-width: max-content`, and local horizontal scrolling. Highlighting is explicit-language only (`detect: false`) so the same source does not change colors as the bundled language detector evolves. Export may opt into pre-wrap only as a post-layout bitmap-fit strategy.

Scopy body font stack:

```text
-apple-system-body, ui-sans-serif, -apple-system, system-ui,
Segoe UI, Helvetica, Apple Color Emoji, Arial, sans-serif,
Segoe UI Emoji, Segoe UI Symbol
```

Mono stack:

```text
ui-monospace, SFMono-Regular, SF Mono, Menlo, Consolas,
Liberation Mono, monospace
```

Font evidence must be stated carefully. The WACZ declares 63 `@font-face` entries, but only 14 faces have archived bytes: 11 KaTeX faces (ten external WOFF2 plus one inline Size3), one external OpenAI Sans Semibold, and two inline Circle faces. The initial body lacks `data-type-stack="openaisans"`; therefore the archive does not prove that completed answer text used OpenAI Sans. Scopy deliberately uses the macOS/system stack for ordinary text and bundled KaTeX fonts for math, with no network dependency. CJK, Arabic, Hebrew, emoji, and uncommon scripts may use system fallback fonts.

## Links, Citations, Tasks, and Tables

Ordinary links receive the external-link treatment only when their sanitized destination is an absolute HTTP(S) URL with a host, no credentials, no encoded or decoded control characters, and at most 8,192 UTF-8 bytes. Those links use the local blue accent, reveal an underline on hover, and prepend a 1em source icon: verified bundled favicon for an exact mapped host, otherwise a native website-icon resource with the original installed Codex light globe as its terminal fallback. A CSS word joiner keeps the icon with the start of the label without inserting characters into copied text; long labels retain ordinary inline wrapping. Image-only anchors keep their image without an extra source icon. An explicit preview click opens the validated HTTP(S) destination through the native workspace URL handler; export is inert.

A Codex file link such as `[render.js](/Users/hh/Documents/code/Scopy/Tools/MarkdownRenderer/src/render.js:25)` retains the absolute path and one-based `:25` suffix as its Markdown destination. It is local, receives a file-kind icon rather than an external affordance, and never becomes a source citation. An explicit preview click validates the absolute path (rejecting `.` / `..` segments before `~` expansion) plus optional one-based line/column suffix; ordinary existing non-executable documents open through the native workspace opener, while directories, applications, packages, scripts, Mach-O/`#!` executables, and location files are only revealed in Finder (`NSWorkspace.activateFileViewerSelecting`), and missing targets do nothing. Programmatic navigation, remote hosts, relative paths, double-slash paths, queries, fragments, credentials, and control characters are rejected. Relative paths retain their file-kind icon. `plugin:` and `app://` mentions select the original installed Codex application artwork by normalized identifier (22 supported keys). Unknown identifiers use Codex's own light-globe treatment. Both retain the non-HTTP visual classification and remain inert. Same-document footnote/fragment links alone retain in-WebView navigation. Raw `file:` URLs are sanitized away rather than treated as an alias for the Codex absolute-path form.

File, media, application and control SVGs come from the locally installed Codex 26.901.41600 (build 7982), with immutable source/fixture hashes in `Tools/MarkdownRenderer/test/fixtures/codex-*` and provenance in `THIRD_PARTY_NOTICES.md`. Paths, colors, gradients and optical viewBoxes stay unchanged. Each file/app occurrence receives deterministic namespaced paint IDs, including gradient, mask and filter references. Local filenames distinguish document, PDF, Office, image, notebook, language-specific code, folder and unknown-file artwork. Audio/video links explicitly adapt Codex's attachment glyphs; Codex's original file resolver does not itself classify those extensions. File/app labels use the source-declared 1rem glyph centered inside a 1lh icon box, 3px label gap, .125rem side padding and 500 weight. These declarations and actual Scopy WebKit geometry are verified; they do not claim a live Codex DOM comparison.

Rich image, play, star, map-pin, close and left/right controls now use original Codex artwork. The original play-light-20 is an outlined triangle. The currency selector's combined up/down icon remains the existing Phosphor path because an equivalent Codex component was not found; it is not presented as a Codex asset.

After render readiness, PNG export inspects the actual DOM for rich surfaces, file/app mentions and source raster icons and retains true color on every PDF/snapshot/tiled path. Inspecting the initial JavaScript-driven HTML shell alone cannot determine whether those assets are present. A palette-enabled real-app fixture verifies the output stays RGB/RGBA.

Source artwork is shared across ordinary HTTP(S) links, citation primary/supporting sources, and rich `news`/`web_results` source rows. The exact lowercase destination host, never the visible label or a suffix match, selects a bundled asset in `scopyLocalImageAssets.js`. Verified EleBank and HSBC HK artwork is included alongside the existing OpenAI, Investing.com and Reuters assets; original official URLs and hashes are recorded in `Tools/MarkdownRenderer/THIRD_PARTY_NOTICES.md`. Every unknown host uses the deterministic local globe. This front-positioned treatment follows the user's 2026-09-05 comparison screenshot; it is a user-requested Scopy presentation, not a claim that the older unfinished WACZ proves these banks' final DOM.

A descriptive ordinary link may additionally reuse the exact URL's existing frozen enrichment favicon after the same bounded raster data-URI validation used by rich v2; only the first 48 frozen entries in ascending URL order are considered (the sidecar is embedded with sorted keys) and ordinary-link data-URI output has a 512 KiB character budget counting repeated occurrences. Over-budget icons use the bundled/globe fallback. Its authored label and inline shape stay intact. Frozen enrichment icons take precedence and require no new request. Rich results continue to prefer their explicit validated image reference, then the exact-host map, then native origin discovery and globe fallback. A corrupt favicon becomes a compact local globe during the shared image-readiness phase, without expanding into the generic image-error message. Preview and PNG consume these same terminal image outcomes.

**Native website icons (2026-09-11).** Ordinary links, source citations and rich source labels share one `scopySourceIcon` identity rule. After sanitization, only renderer-created source glyphs may become `scopy-source-icon://host/https` (or `/http`) images. This resource carries no article path, query, credentials or non-default port. Authored images cannot use the scheme. A document admits at most 24 distinct origins and 256 icon occurrences. The preview WebView and PNG export register the same `SourceIconSchemeHandler`; it delegates to `SourceIconService` in the backend. The independent **网站图标（联网获取并缓存）** setting defaults on and uses normal Save/Cancel transactions; disabling it permits cached icons but no new requests. Ordinary XCTest/UI exports disable icon networking unless explicitly enabled for live verification.

The service reuses `LinkEnrichmentFetcher`'s cookie-less, credential-less, public-DNS/redirect validation and bounded image decoding. It tries the origin's `/favicon.ico` first and fetches declared homepage icon links only when `/favicon.ico` fails (attribute order, relative URLs and rel token lists supported; no page title required), emits only downscaled PNG at most 64 px / 32 KiB, deduplicates in-flight work, and limits work to six origins plus 24 queued. Each origin flight owns its consumer set; one consumer's cancellation leaves the others intact, and the last consumer's departure cancels the shared fetch. A live flight persists its result once. The disk/memory cache holds at most 256 origins, with 30-day positive and one-hour negative expiry; cached successes remain usable offline. The existing DNS-preflight/Fake-IP residual boundary above also applies. No third-party favicon aggregator or issuer-specific mapping is added.

Native icons settle within the shared 10-second image deadline; ordinary images retain 1.5 seconds. WebKit's `document.fonts.ready` can wait for image-dependent layout, so its independent font deadline starts after images settle. Current-owner/render-ID guards, stylesheet checks, two paint frames and export true-color preservation still apply. A failed or stopped resource cannot publish a late callback; failure replaces only its compact source glyph. Preview and export use the same cache and terminal image path, without an extra Markdown parser or export renderer.

Ordinary Markdown images also never trigger network access. The two exact ChatGPT Search documentation URLs present in `chatgpt_public_copy_markdown_sample.md` map to their corresponding bundled raster assets so that public-copy rendering is deterministic across machines. Matching is full-string exact, including query parameters; every other HTTP(S) image retains provenance/alt text and the deterministic offline fallback rather than being fetched or inferred.

Source citations are separate. Only a parenthesized source-like HTTP(S) reference such as `([AP News][1])` is promoted to an inline citation pill. A concrete group such as `([AP News][1], [Reuters][2])` becomes the first source plus `+1` while retaining a focusable supporting-source list in preview. If copied text literally says `AP News +1` but exposes only one URL, Scopy may preserve that count but must not invent a supporting destination. A normal `([guide][1])`, local path, or Codex file link remains ordinary. Saved WACZ text can prove label survival, not this final citation DOM or its computed layout; those require current renderer tests or a labeled live inspection.

Task rows do not depend on WebKit's platform checkbox tint. The parsed disabled checkbox supplies checked state; Scopy paints one checked/unchecked marker path so preview and PNG use identical geometry and colors.

Every pipe table uses one table model:

- `.scopy-chatgpt-table-container` owns local horizontal scrolling;
- `.scopy-chatgpt-table-wrapper` is `width: fit-content`, has the current thread width as its minimum, and is centered inside the full-width scrolling container;
- table text is 14/24px;
- header cells are weight 600, line-height 16px, and have 8px block padding;
- body cells have 10px block padding;
- non-final columns have 24px end padding;
- the last body row removes its bottom border and keeps 24px bottom padding;
- cell text uses `word-break: normal` and `overflow-wrap: anywhere`;
- table-local overflow never requests a wider Swift hover popover.

Column bucket thresholds are based on each column's longest whitespace-collapsed cell text (`tableColumnSize` in `documentRuntime.js`, pinned by `document-runtime.test.js`):

| Length | Bucket | Min/max width as fraction of thread max width |
| ---: | --- | --- |
| `<= 40` | `sm` | 4/24 to 6/24 |
| `41...100` | `md` | 6/24 to 8/24 |
| `101...160` | `lg` | 8/24 to 12/24 |
| `> 160` | `xl` | 14/24 to 18/24 |

There is no `xs` bucket for ordinary Markdown pipe tables and no separate two-column/wide-table renderer. Horizontal overflow is the natural result of the same model at a narrow viewport.

An unescaped pipe remains a real delimiter. The captured edge corpus visibly loses the geometric-series condition `(|r|<1)` after the opening `(`; the strongest explanation is the unescaped `|r|` inside a pipe table. Correct source is `\lvert r\rvert < 1` or an escaped pipe. The renderer must not guess that a syntactic table delimiter was intended as math.

## Width, Scale, and Overflow

Scopy separates layout width, display fit, and bitmap export:

- fixed preview/PNG output surface: 816px;
- content inline padding: 24px per side;
- default thread max width: 40rem / 640px;
- wide thread max width: 48rem / 768px when the logical layout viewport is at least 816px; the logical viewport is `816 / scale` in both previews and PNG;
- ordinary answer blocks and short tables are centered on that thread column;
- ordinary text and inline code: `overflow-wrap: anywhere; word-break: normal`;
- code, KaTeX display, and tables own local horizontal overflow;
- images are constrained to the content width.

The user-selected ChatGPT layout scale is clamped to 80...200%. Layout occurs in an internal viewport of `816 / scale`, then WebKit-style visual zoom maps it back to the fixed 816px output surface. Changing this selected scale causes real reflow; it must not reuse line breaks from another scale or enlarge the PNG canvas to simulate zoom.

Preview fit-to-host scaling is display-only: a host narrower than 816px scales the fixed surface down by `hostWidth / 816`; a wider host centers it without magnifying it. Resizing must preserve the internal viewport, font metrics, line breaks, table baseline, HTML/cache key and PNG target width. The preview WebView controller and export consume this same document runtime without a separate responsive-layout mode. Compact native controls overlay the document edges and do not reserve a header row.

The current production document is the captured light-theme branch. The WACZ contains light/dark token code paths but no hydrated theme class or final computed style. Do not invent a dark palette from asset presence alone; dark-mode parity remains a separately capturable/visually verifiable extension.

## Unicode, RTL, and Large Input

- UTF-8 source passes through without normalization, truncation, or grapheme rewriting.
- CJK, Arabic, Hebrew, Devanagari, Hangul, combining marks, variation selectors, ZWJ emoji, and skin-tone sequences are preserved as characters.
- the answer root uses `dir="auto"`; list, quote, footnote, citation, and link spacing uses logical inline properties so RTL layout mirrors correctly.
- formula hosts force `direction: ltr` and `unicode-bidi: isolate` so surrounding RTL text does not reorder mathematical syntax.
- the captured flat text proves character survival, not Arabic shaping, bidi visual order, emoji baseline, caret movement, or computed fallback font.
- a 100,000-character unbroken token is not truncated by the renderer; CSS handles wrapping outside preformatted code.
- ZWJ has real emoji coverage in the captured text. ZWSP and NBSP are named but were not actually present as independent test characters; ZWNJ was not independently tested.
- ASCII-art first-line indentation seen in flattened text cannot be attributed to source or renderer because the text extractor may trim the first line. Visual monospace alignment requires a real DOM/screenshot test.

## Preview and Export Stability

Preview and export load the same document (source and policy payload, base CSS, document runtime) and parse it with the same bundle, so the parse result, rich-interaction runtime, KaTeX CSS/fonts, syntax-highlighting output, and bundled rich assets are identical. Scripts, fonts and ordinary images remain local. Website icons may resolve through the shared native origin service, with offline cache and compact terminal fallback; HTTP(S) WebView access remains blocked. Preview hydrates supported controls; export freezes those same controls in the envelope-selected initial state before capture.

Each preview WebView load receives a new opaque render ID inserted into `data-scopy-render-id`. Every size/readiness message must carry that ID. The export WebView keeps the placeholder and uses its own phase-numbered `scopyExportLayout` channel instead. Scopy accepts a preview message only when:

- it comes from the main frame;
- its render ID matches the current load;
- the navigation belongs to the current load.

Metric deduplication compares width, height, horizontal-overflow state, success/failure state, error reason, and render ID. A same-size failure cannot be swallowed as a duplicate success, and a late message from an earlier document cannot resize or mark the new preview ready.

The document runtime coalesces height reports while retaining any forced report requested before delivery. The queued callback carries the render ID from scheduling and is discarded if that load is no longer current. Pinning transfers a captured preview and its Markdown controller to one window owner; closing or reconciling it detaches that controller even if the new host has not mounted yet.

An unowned preview WebView may preload the document a popover is about to show (hover prewarm). It publishes no readiness, changes no visibility, and its probed height (`ScopyDocument.probeLayoutHeight`) is used only for host geometry, cached under the exact render cache key. A hidden document gets no animation frames, so its paint deadline starts only when it becomes visible; it never fails or replaces its rendered DOM while offscreen.

The document remains hidden until the renderer, both stylesheets (`katex.min.css` and `scopy-document.css`), `document.fonts`, every local image load/error outcome, task/table/rich runtime, two paint frames, and a current layout epoch reach a terminal ready state. ResizeObserver and interactive-details/rich-control changes are coalesced through requestAnimationFrame. The reusable WebView becomes opaque only for a current-owner terminal success; a terminal failure leaves the static source/DOM available behind a visible reason instead of producing a blank first hover. Renderer failure is reported as failure; it does not silently switch engines.

PNG export captures the prepared preview document; menu and automation exports prepare a document through the same path first. An export layout-scale change preserves the captured source, profile, repair policy, and enrichment snapshot. HTML preparation and bitmap allocation, fill, scaling, drawing, and encoding stay off the main actor; WebKit work stays on it. Background bitmap steps are joined in order, and pngquant temporary files remain owned until its process exits. Its PDF, one-shot snapshot, and tiled snapshot paths are reliability strategies for one frozen DOM, not alternate renderers. The PDF callback wait remains bounded at 10 s with snapshot fallback; a timeout does not establish that the underlying WebKit operation was cancelled. The export freeze closes transient overlays/tooltips, disables rich controls and links, removes them from the tab order, and cancels activation. Export-only code wrapping or table scaling may run only after preview-equivalent layout is ready and only to fit bitmap constraints; it may not change Markdown parsing, typography, content width, table/card models, or frozen source data.

One `ExportCoordinator` task owns document loading, the matching navigation, capture, encoding, and resource teardown. Completion is delivered at most once. Abort/cancellation immediately fails any pending WebKit reply (`evaluateJavaScript`, `takeSnapshot`, `createPDF`) so a hung WebContent process tears down and releases its concurrency slot when the pipeline task exits. Native snapshot and PDF operations expose no cancellation handle; bounding their result wait does not prove that WebKit stopped the underlying operation.

## Edge-case Acceptance Matrix

| Family | Required behavior |
| --- | --- |
| single vs double tilde | single literal; double deletion |
| `$` currency/shell/math ambiguity | bounded single-dollar pairs render; currency, escaped dollars, syntax islands and path/identifier fragments remain literal |
| code syntax islands | no Markdown/math repair inside inline/fenced/indented code |
| nested fences | longer outer fence preserves shorter inner fence text |
| safe HTML | exact attribute-free paired subset becomes semantic nodes; valid complete comments disappear; details is interactive in preview and frozen open in export |
| residual raw HTML/script | malformed, attributed, unsupported, or unsafe source is visible escaped text; no executable element |
| escaped table pipe | remains in the cell |
| unescaped table pipe | splits cells; source author must escape or use LaTeX delimiters |
| empty/aligned/wide tables | semantic cells preserved; one column model; local horizontal overflow |
| tasks | checked and unchecked state preserved and disabled |
| footnotes and repeated refs | one `scopy-` ID namespace; every fragment target exists |
| ordinary, Codex file, and source links | only explicit source-like parenthesized HTTP(S) links become citation pills; Codex absolute paths preserve `:line` and remain local |
| CJK/RTL/combining/emoji | exact character preservation; visual shaping requires WebView verification |
| long unbroken text | no renderer truncation; `anywhere` wrapping outside code |
| long code/math/table | local overflow rather than page/popover width mutation |
| KaTeX outcomes | strict success, relaxed retry, and literal error surface are counted separately; no silent source truncation or alternate renderer |
| stale WebView message | ignored by render ID/navigation/main-frame gates |
| same-size failure | delivered because outcome/error participates in deduplication |
| preview vs PNG | identical parse result, HTML, base CSS, local assets, and runtime; preview hydrates, export freezes before capture |
| `scopy-rich` validity | strict v2 object renders a supported card; every other version and invalid/unknown/oversized input remains a code fence |
| video/product/entity/map validity | missing required url/title/name/image, out-of-range rating or priceLevel, oversized carousels or pin lists invalidate the envelope into a code fence |
| public-copy card adapters | only the exact video-link, link-plus-price, and name/link/address shapes promote; near misses (trailing prose, missing address, non-price second paragraph) stay ordinary Markdown |
| consecutive public images | two or more image-only paragraphs may share the image-grid/lightbox presentation; only `src`/`alt`/`title` survive and no missing card metadata is inferred |
| rich state | zero, empty, partial, missing `—`, and error remain visibly distinct |
| rich image source | allowlisted asset renders bundled bytes; remote URL never fetches; unknown or ambiguous asset/source input invalidates the envelope |
| rich interaction | weather/day, finance/range, currency, chart, and local-image controls use only pre-rendered frozen data; export disables all actions |
| rich identity/a11y/RTL | content-derived stable IDs, labeled semantics, LTR numeric isolation, and local overflow |

The primary archived page exercised 103 broad edge families. Its saved-text evidence directly supports escape preservation, code preventing secondary parsing, nested fences, residual-HTML literalization, combining/emoji character survival, and no long-content truncation. The safe-HTML extension is a user-required Scopy behavior verified by local parser/WebView tests, not a claim that the incomplete archive proved those semantic nodes. The archive directly exposes only one parser/source failure: the unescaped `|r|` table case. Final DOM semantics, checkbox paint, RTL visual ordering, exact wrapping, and actual overflow remain unprovable from that WACZ alone.

## Required Verification

After renderer or preview/export changes:

```bash
cd Tools/MarkdownRenderer
npm test
npm run build
npm run verify:assets

cd ../..
make build
make test-unit
make docs-validate
git diff --check
```

For interactive preview changes, follow the [development guide's local UI verification path](./development-guide.md#local-ui-verification-path).

Then compare a real-app PNG export against the previous build: launch the Debug app directly with `--uitesting`, `SCOPY_UITEST_AUTO_EXPORT_MARKDOWN=1`, `SCOPY_UITEST_AUTO_EXPORT_MARKDOWN_PATH=<fixture>`, `SCOPY_EXPORT_DUMP_PATH=<png>`, a temporary `SCOPY_SERVICE_DB_PATH` and a private `SCOPY_SERVICE_MONITOR_PASTEBOARD`, for at least `user_markdown_stress.md` and `chatgpt_rich_copy_sample.md`, and report a byte comparison (or a pixel diff with the reason for any difference).

Focused renderer assertions live in:

- `Tools/MarkdownRenderer/test/chatgpt-wacz-20260828.test.js`
- `Tools/MarkdownRenderer/test/render.test.js`
- `Tools/MarkdownRenderer/test/source-icons.test.js`
- `Tools/MarkdownRenderer/test/safe-html.test.js`
- `Tools/MarkdownRenderer/test/asset-contract.test.js`
- `Tools/MarkdownRenderer/test/document-runtime.test.js`
- `Tools/MarkdownRenderer/test/source-repairs.test.js` and `Tools/MarkdownRenderer/test/scientific-repairs.test.js` (synthetic scientific-profile goldens in `test/fixtures/scientific-repairs.json`)
- `Tools/MarkdownRenderer/test/corpus.test.js` and `Tools/MarkdownRenderer/test/policy-contract.test.js`, paired with the corpus-contract section of `ScopyTests/MarkdownRenderingTests.swift` over the same `cases.json` and `test/fixtures/policy-contract.json`
- `ScopyTests/MarkdownRenderingTests.swift`: shell structure, embedding, cache key and render identity; and the typography table, quote bar, inline code, code card, and table rules as computed styles in real WebKit
- `ScopyTests/WebViewLifecycleTests.swift` (live readiness, terminal image fallback, stylesheet failure, resize, icons)

Style rules are verified as computed styles, never as CSS or script source substrings.

Real user fixtures, rich-surface provenance, and strict v2 examples live in:

- `ScopyTests/Fixtures/Markdown/user_markdown_stress.md` (the complete 2,728-line Markdown/math/table/Unicode stress input)
- `ScopyTests/Fixtures/Markdown/chatgpt_rich_copy_sample.md` (copied visible text; ordinary-Markdown degradation, never synthesized cards)
- `ScopyTests/Fixtures/Markdown/chatgpt_public_copy_markdown_sample.md` (exact public copy; ordinary images may receive the field-preserving image-group presentation adapter)
- `ScopyTests/Fixtures/Markdown/chatgpt_rich_surfaces.md`
- `ScopyTests/Fixtures/Markdown/markdown_link_icons.md` (bank links, unknown hosts, local/plugin links, citations, tasks, footnotes and source cards)
- `ScopyTests/Fixtures/Markdown/README.md`

Whole-fixture Node coverage is in `Tools/MarkdownRenderer/test/user-fixtures.test.js`. Real-app PNG export runs through `scripts/e2e/export.py` (see `scripts/e2e/README.md`), which drives the app's `--uitesting` auto-export entry point and compares the PNG dumps of two builds; a run that cannot launch the app is environment-blocked and cannot be counted as a pass.

A screenshot can verify the currently rendered geometry, but it cannot redefine parser semantics or replace the source-derived contract. Dark, narrow, and preview-versus-export golden-image coverage should be added only with an isolated harness that does not mutate the user's general pasteboard.

## Evidence Appendix

Maintainer-local capture locations (not in the repository):

- primary archive: `~/Downloads/my-archiving-session.wacz`
- secondary archive: `~/Downloads/my-archiving-session (1).wacz`
- extraction output: `/tmp/scopy-wacz-extract/my-archiving-session-20260828`

```bash
python3 scripts/quality/analyze-chatgpt-wacz-markdown.py \
  ~/Downloads/my-archiving-session.wacz \
  --out-dir /tmp/scopy-wacz-extract/my-archiving-session-20260828 \
  --force
```
