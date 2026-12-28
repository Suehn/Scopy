---
doc_type: guide
status: active
owner: maintainers
last_reviewed: 2026-12-13
canonical: true
---

# Feature Map

Compact navigation guide for agents and maintainers verifying Scopy end to end. Normative behavior lives in [product-spec.md](./product-spec.md) and [architecture.md](./architecture.md); this file maps each user-facing surface to its runtime owners, verification commands, and known gotchas.

## Verification Entrypoints

- **Native strict unit & integration tests**: `make test-unit` (`ScopyTestHost`, Swift 6, warnings as errors)
- **Markdown renderer contract**: `make markdown-renderer-deps && npm test --prefix Tools/MarkdownRenderer && make markdown-assets-verify`
- **Tooling, E2E safety & structural lint**: `make test-tooling` (`scripts/tests/`, `scripts/e2e/test_run.py`, `scripts/lint/structure.py`)
- **Real-app differential E2E** (requires Accessibility trust + exclusive desktop slot):
  - `bash scripts/e2e/build-tools.sh`
  - `python3 scripts/e2e/run.py --scenario lifecycle|crash-kill9|interaction|cancel-export|live-large-recopy --baseline <app> [--candidate <app>] --output <new-dir>`
  - `python3 scripts/e2e/export.py --baseline <app> [--candidate <app>] --output <new-dir>`
- **Performance A/B** (Release, quiet desktop, A/A noise floor + ABBA): `scripts/perf-scroll/compare_search.py`, `scripts/perf-scroll/compare_export.py`, `make test-snapshot-perf-release`

## Surface Map

| Surface | User Entrypoint | Primary Code Owners | Automated Verification | Gotchas |
| --- | --- | --- | --- | --- |
| **Clipboard Capture & Spool** | Copy text/RTF/HTML/image/file in any app | `ClipboardMonitor`, `Services/Capture/*`, `ClipboardBackend`, `StorageService`, `SQLiteClipboardRepository` | `ScopyTests` (`StorageCommitProtocolTests`, `ClipboardMonitorTests`, `StorageServiceTests`), `scripts/e2e/run.py --scenario lifecycle`, `--scenario crash-kill9` | Only `ScopyE2E.*` private pasteboards in E2E; general pasteboard mutation invalidates a run. |
| **History Panel & Pagination** | Global hotkey (`⇧⌘C`) or status bar click; scroll | `AppDelegate`, `FloatingPanel`, `HistoryViewModel`, `HistoryListState`, `HistoryListView`, `HistoryTableView` | `ScopyTests` (`FloatingPanelTests`, `HistoryViewModel*`, `HistoryListStateTests`), `scripts/e2e/run.py --scenario interaction --checks paging keyboard hotkey quick_slot` | `FloatingPanel` is non-activating. Check background drags and control hits separately. Keep identity across recycling and the transition between drawn and hosted rows. Prefetch on scrolling or keyboard navigation. |
| **History Row Rendering** | Open the panel, scroll, select or hover an item | `HistoryTableView`, `HistoryCanvas`, `HistoryRowPainter`, `HistorySelectionLayers`, `HistoryRowCell`, `HistoryItemView` | `HistoryRowDrawingTests`, `HistoryRowInteractionTests`, `HistoryListRowUpdateTests` | Compare rendered rows with the SwiftUI label. Verify the first press, accessibility actions, scrolling and selection when rendering switches to SwiftUI. |
| **Search & Match Evidence** | Type in `History.SearchField`, switch mode/filter | `SearchEngineImpl`, `SearchReadStore`, `FullIndexRanker`, `ShortQueryIndex`, `LoweredTextMatcher`, `FuzzySubsequence`, `SearchMatchContextBuilder`, `HistoryRowLiveStateFanout` | `ScopyTests` (`SearchMatchingTests`, `SearchEngineTests`, `SearchDifferentialOracleTests`, `SearchMatchContextBuilderTests`), `scripts/e2e/run.py --scenario interaction --checks search_modes filters` | `Exact` ≥3 chars is unified case-insensitive literal substring; `≤2` chars & `Regex` intentionally scan recent 2,000 items. |
| **Pin, Copy, Delete, Undo & Quit** | `⏎`, `⌘1–9`, `⌥⌫`, `⌘Z`, context menu, `⌘Q` | `HistoryViewModel`, `SQLiteClipboardRepository`, `AppDelegate`, `PasteboardWriter` | `ScopyTests`, `scripts/e2e/run.py --scenario interaction --checks pin_unpin_undo delete_quit`, `--scenario live-large-recopy` | `kAEQuitReason` (logout/restart) must never be vetoed by a failed user delete. |
| **Markdown Preview, Links & Pinned Windows** | Hover row (`1.0s` delay), click Pin, click links | `PreparedMarkdownDocument`, `MarkdownHTMLDocumentBuilder`, `MarkdownPreviewWebView`, `PinnedPreviewController`, `LinkEnrichmentFetcher`, `Tools/MarkdownRenderer/src/*` | `npm test --prefix Tools/MarkdownRenderer`, `ScopyTests` (`MarkdownPreviewNavigationPolicyTests`, `LinkEnrichmentTests`, `WebViewLifecycleTests`), `scripts/e2e/run.py --scenario interaction --checks preview` | `WKWebView` HTTP(S) stays blocked; `scopy-file:` must never execute `.app`/scripts or traverse `..`; host tests need `ScopyTestHost` accessory policy for WebKit paint frames. |
| **PNG Export & pngquant** | Export button in preview | `MarkdownExportService`, `ExportCoordinator`, `ExportBitmapCanvas`, `PngquantService` | `ScopyTests` (`MarkdownExportServiceTests`, `PngquantServiceTests`), `scripts/e2e/export.py --expect-route pdf|tiled`, `scripts/e2e/run.py --scenario cancel-export` | 1× and 2× normal heights use PDF rasterization (`SCOPY_EXPORT_PDF_GLOBAL_SCALE_MISMATCH`); very tall content uses tiled snapshot. |
| **Settings & Hotkeys** | `⌘,` or status menu → Settings… | `SettingsView`, `SettingsStore`, `HotKeyRecorder`, `HotKeyService`, `AppDelegate.applyHotKey` | `ScopyTests` (`SettingsTests`, `AppDelegateTests`), `scripts/e2e/run.py --scenario interaction --checks settings` | Hotkeys persist immediately; other fields use Save/Cancel patch transactions; `UserDefaults.standard` also holds panel frame & preview scale outside `SettingsStore`. |
| **Release & Tooling Hygiene** | `make docs-validate`, `make release-validate`, `make tag-release` | `scripts/release/*`, `scripts/docs/*`, `scripts/lint/structure.py`, `Makefile`, `.github/workflows/*` | `make docs-validate`, `make release-validate`, `make test-release-policy`, `make test-tooling` | Tags are explicit maintainer actions; `Package.swift` and `project.yml` excludes must remain exact complements. |
