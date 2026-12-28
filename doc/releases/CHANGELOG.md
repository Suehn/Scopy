# Scopy 变更日志

所有重要变更记录在此文件中。

格式基于 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.0.0/)，
版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。
下列版本条目只记录当时行为，不是当前实现契约；与 `doc/current/` canonical 文档或当前源码/测试冲突时，以后者为准，不得恢复旧兼容路径。

## [Unreleased]

### Notes

- No unreleased entries.

## [v0.88.1] - 2026-12-28

### 不丢内容

- 旧图片不再因为一个没有写在设置里的 800 MB 上限被删除。现在只按设置里的上限清理。
- 磁盘写满或数据库暂时写不进时，新复制的内容会按顺序等待并自动重试，底栏会显示提示。以前这些内容可能直接丢失。
- 退出时，已经读到但还没入库的小段文本会先保存。
- 筛选列表翻页或刷新时，刚复制的内容不再从列表里消失。搜索和筛选翻到底不再漏条目。

### 复制网页内容

- 取出网页文字时不再联网，也不再占用主线程。含图片、表单输入框等少数内容取出的文字与以前不同，再次复制时会新增一条。

### 搜索

- 需要重建索引时，中文搜索更快出结果。在 1 万条长文本的测试库里，从约 0.5 秒降到约 0.15 秒。
- 含罕见字符的内容不再让搜索闪退。正则模式可以只用筛选，不填关键词。

### 面板和预览

- 用输入法选字时，方向键、回车和 Esc 只影响候选，不再移动列表或复制。
- 每次打开面板都可以直接打字搜索。
- 搜索框为空时，⌘⌫ 会询问是否清空历史，置顶条目保留。这个快捷键以前可能没有反应。
- 弹出确认框时，面板不再关闭。
- 没有辅助功能权限时，“Paste-optimized for Codex”会说明没有自动粘贴的原因和授权方法。
- 图片或文件读不出来时，预览不再一直转圈。固定还没排好版的 Markdown 预览，内容会补上。
- 更改系统强调色或缩略图高度后，列表立即更新。
- 网络磁盘没有响应时，列表、右键菜单和预览不再等它。

### 其他

- 列表项里的 `[x]` 文字不再被删掉。
- 录制快捷键时切换到其他应用会取消录制，不会误录按键。

## [v0.88.0] - 2026-12-28

### 历史列表

- 滚动更顺，也更省电。没有在操作的行改由 Scopy 直接画好，滚动时只移动画好的内容。测试中，滚动时主线程的工作量降到上一版的 4% 到 9%，内存与上一版持平。
- 再次打开面板和显示搜索结果更快。
- 用方向键选中图片时，高亮会立即出现。
- 缩略图会在滚到之前提前加载。

### 修复

- 一次载入很多图片时，部分行会一直停在占位图。现在停下来后，画面里的图片都会补上缩略图。
- 修改缩略图高度后，画面里的图片会马上换成新尺寸。

## [v0.87.1] - 2026-12-13

### 兼容性修复

- 恢复 Intel Mac 支持。0.87.0 的安装包仅含 Apple 芯片版本，0.87.1 同时包含 arm64 与 x86_64。打包时会检查主程序的两种架构及内嵌组件的签名完整性。

### 从 0.86.0 升级的主要变化

- 滚动列表时只追加新页。缩略图准备好就更新对应行，连续输入不会反复加载额外分页。
- 优先读取首屏历史，打开模糊搜索面板时提前准备索引。长文本先显示结果，再为可见行补上命中片段和高亮。
- 大段中英文复制后更快进入历史。连续复制时加快采样，减少漏记。系统剪贴板两次检查之间被覆盖的内容仍可能丢失。
- 在「设置 → 剪贴板 → 剪贴板采样间隔」里，设为 500 毫秒或更短时，活跃期每 100 毫秒检查一次。空闲后按原设置检查，更长的设置保持固定间隔。

### 性能取舍

- 图文混排时搜索预热会暂时占用更多内存。纯文本和搜索结果的滚动测试中，长停顿减少，CPU 用时增加约 13%。

## [v0.87.0] - 2026-12-13

### 历史列表与搜索

- 向下滚动加载下一页时，只追加新行。缩略图准备好就显示，屏幕外的图片更新不会让整个列表重新绘制。
- 连续输入关键词时，首屏不再自动请求下一页。滚轮、触控板、方向键和列表底部仍能触发加载。
- 打开模糊搜索面板时，Scopy 会在后台准备大历史库的索引。长文本先显示排序结果，再给可见行补上匹配片段和高亮。切换查询会取消旧片段。
- 启动时先读取历史，稍后检查未被引用的外部文件。

### 复制

- 连续复制时更快检查剪贴板，减少短时间内多次复制造成的漏记。原有设置保留。在「设置 → 剪贴板 → 剪贴板采样间隔」中，设为 500 毫秒或更短时，活跃期间每 100 毫秒检查一次。更长的设置保持固定间隔。
- 复制大段中英文时，普通文本会跳过不必要的替换。保留换行、空白、内容哈希和去重规则。
- 系统剪贴板只保留当前内容。两次检查之间已经被覆盖的内容仍可能漏记。

### 安装包

- 修复安装包复制时展开 Sparkle 更新框架符号链接的问题。打包前会验证应用及内嵌组件的签名完整性。

## [v0.86.0] - 2026-10-28

### Changed

- Committed history facts, page results, and search indexes carry database snapshot versions. Independent readers consume a bounded journal and recover missing ranges with scoped snapshots.
- Capture binds replay identity and prepared payload ownership. Transforms preserve the durable source until acknowledgement and keep work files alive through their consumers.
- Preview, pinning, and PNG export share a prepared document with its exact source and frozen render context. Sidecar I/O runs away from the main actor, concurrent previews share one fetch, and export preserves the displayed enrichment snapshot.
- Bitmap allocation and tile drawing run as joined background steps. pngquant waits for process exit before returning or cleaning temporary files and supports output files that preserve the source.
- Backslash math is tokenized by the existing Markdown parser, using the same math AST and KaTeX path.
- Build and performance tools resolve current products and report callback metrics without legacy frame/drop aliases.

### Fixed

- An item copied again before its pending deletion commits is retained and restored, including when its notification is delayed or falls outside the bounded history log.
- Explicit-math parsing keeps the correct source positions when Markdown begins with a byte-order mark.

## [v0.85.0] - 2026-10-25

### Changed

- Capture reuses each pasteboard representation once. Shutdown waits for accepted capture, storage and publication work before closing the database and releasing its writer lock.
- History requests, row subscriptions, relative-time updates and hotkey recording have explicit owners. Closing Settings releases its draft and input handlers; Save/Cancel and existing keyboard behavior are preserved.
- Hover preparation, pinned previews, export and thumbnail loading retain their resources until the owned work finishes. Pending pinned windows can be invalidated before they appear, and old callbacks cannot close a replacement.
- Search shares one UTF-8 traversal helper and reduces repeated scans and temporary allocations. SQLite cancellation follows the task executing the query.
- Markdown tables prepare their structure once and finalize column sizes after images settle; scientific-source placeholders restore in one pass. Preview and PNG still use the same renderer and document.
- Development, tests and releases use Xcode 26.1.1 and Swift 6, with a macOS 14 deployment target.

### Fixed

- EXIF-rotated hover images decode to the displayed width.
- Invalidated thumbnail work cannot repopulate the cache or release its concurrency slot before decoding ends.
- Orphan cleanup uses the same path reservations as payload placement, without discarding a sweep after an unrelated database write.

### Performance

- On the same isolated 10,000-row snapshot, Release A/A plus A–B–B–A comparisons against v0.84.0 reduced the median full-index build phase from 1,560 to 892 ms and the measured warm Chinese query from 25.187 to 21.972 ms. Warm-load time and benchmark peak RSS remained within noise; no tail-latency or whole-app improvement is claimed.

## [v0.84.0] - 2026-10-18

### Changed

- A fuzzy-mode query, or a fuzzy+ non-ASCII word, of three or more characters scores the better of its leftmost scattered match and its first contiguous occurrence. Hits are unchanged; a row that contains the whole term after an earlier scattered start now ranks as a contiguous match.

### Fixed

- Fuzzy highlights show the match that was scored, so `原文错了嘛` is highlighted as one phrase instead of `原文` from an earlier sentence plus `错了嘛`. An ASCII fuzzy query also highlights a hit inside a decomposed character.

### Performance

- Real 16,778-row snapshot, Release A–B–B–A against `v0.83.0`: fuzzy+ `这个问题` 151 → 70 ms, fuzzy+ `原文错了嘛` 20.6 → 15.6 ms, fuzzy `cmd` 10.8 → 7.1 ms, fuzzy `abc` 9.4 → 6.5 ms; two-character `数学` unchanged.

## [v0.83.0] - 2026-10-18

### Changed

- A hotkey open more than 3 minutes after the panel closed starts over, with or without a query: no query or selection, the first page, scrolled to the top. A hotkey open within 3 minutes and a status-item open keep the query, rows and position.
- Recent-order fuzzy rankings stop at the page end and continue on the next page; while a scan is unfinished the total is unknown and the footer shows "N+ results".
- Search index caches use a CRC-32 sidecar and new cache versions, so both caches are rebuilt once on the first launch after the upgrade.

### Fixed

- A capture, edit or deletion during a deep search or filter list keeps the loaded rows instead of collapsing them to the first page.
- Pinned previews no longer close on every capture once 4,096 deletions have been recorded; the first history load finishes while events keep arriving; a repeated search hit no longer crashes the list.

### Performance

- Real 16,771-row snapshot, Release A–B–B–A against `v0.82.2`: recent `e` 24.3 → 3.0 ms, recent `co` 24.9 → 3.4 ms, exact `的 是` (300 rows) 446 → 171 ms, prepared `cm` 15.4 → 7.4 ms, `cmd` 15.4 → 10.7 ms, cold `cm` 83.9 → 61.9 ms. Ten 300-row pages of `e`: 419 → 134 ms by recency, 263 → 122 ms by relevance.
- A history-list update rebuilds only changed rows: a capture with 3,380 rows loaded costs 32% less main-thread time; with the panel closed after a deep scroll, a stale reopen cuts ten captures from 0.68–0.70 s to 0.17–0.19 s of CPU.

## [v0.82.2] - 2026-10-18

### Fixed

- Capture quarantines a pending envelope whose payload is gone instead of blocking the queue, and a quarantine-name collision no longer retries forever.
- Quit waits at most 5 s for pending deletes and closes search before storage, so the WAL is truncated on quit; a failed delete cancels only a user or updater Quit, never logout, restart or shutdown.
- A new item joining a filtered list counts once, and pagination still reaches the oldest row.
- Storage reservation keys and the containment check resolve the directory instead of the file, so a file removed mid-call no longer gets two keys.
- CJK trigram queries use the FTS index again.

### Changed

- The recent history list continues from the key of its last row instead of an offset; a change between pages no longer re-reads and replaces the visible rows.
- Substring decisions go through one byte-level matcher, `LoweredTextMatcher`, which defers to `String` wherever bytes could disagree.
- About reads memory through `proc_pid_rusage`; CI compiles under Xcode 16 strict concurrency again; tests and ScopyBench no longer leave preference files behind.

### Performance

- Real 16,690-row snapshot, Release A–B–B–A against `bb9269f`: single-character non-ASCII queries 19–52% faster, cold `cm` 24% faster, forced `config` by relevance 71% faster; `co` +4% and forced `cmd` by recency +5%. Recent-list deep page at 16,000 rows: 2 ms instead of an 80 ms prefix re-read.

## [v0.82.1] - 2026-10-13

### Fixed

- Homebrew now explicitly requires macOS 14 or later instead of being interpreted as Sonoma-only by older Homebrew versions. This removes the installation block on macOS 15 and newer, without imposing an upper OS limit. Future macOS runtime compatibility still requires testing.
- Includes the post-v0.82.0 source-icon loader `@Sendable` correction and renderer-test host handling already on main.


## [v0.82.0] - 2026-09-26

### Fixed

- The history list no longer jumps when a fast scroll ends: the explicit `.id(item.id)` that `v0.80.1` removed from the rows is back, so the List keeps its measured row heights across updates.
- A failed search, load or page fetch keeps the rows on screen with a retry in the footer; pin, delete, clear, AirDrop and Reveal failures are visible.
- ⌥⌫ does not delete the item while its note is being edited; keyboard navigation, ⏎ and ⌥⌫ follow the displayed order and skip a collapsed pinned section; hover changes the selection only after real pointer movement.
- A second instance fails to start with a message instead of sharing the storage root; capture evaluates each change once, retries a failed write from cached data, replays in creation order and names TIFF captures correctly; payloads above 100 MiB can be read again.
- Export cancellation stops the detached work before releasing its slot; starred `tabular*` environments, fences indented up to three columns and character-counted brace scans render as before the renderer migration.

### Added

- Undo for a deletion (5 s window, footer Undo or ⌘Z), ⌘1–9 copying with slot hints while ⌘ is held, a status-item right-click menu, Launch at Login inside the settings transaction, and an English / Simplified Chinese interface that follows the system language.
- Export progress phases with a cancel button; About folds its metrics into a Diagnostics group.

### Changed

- Search engine, clipboard monitor and Markdown rendering chain decomposed: `SearchEngineImpl` 3,546 → 1,510 lines with `SearchReadStore`, `FullIndexRanker`, `FuzzyMatcher`, `FullIndexStore`, `ShortIndexStore`; `ClipboardMonitor` 2,728 → 671 lines with the `Services/Capture` types; one `MarkdownHTMLDocumentBuilder.document(source:context:)` document with the source repairs in the renderer bundle (`rendererVersion` 13), external base CSS and runtime, and a CSP without inline script.
- The schema is required explicitly (`SQLiteSchema.requireCurrentSchema`); the trigram fallback, `data_version` token, `COUNT(*)` fallbacks and `schema_version` table are gone. Each commit journals exactly one sequenced change; cleanup no longer rebuilds both indexes.
- Memory: `UInt32` postings, the full index is released after 60 s idle or on memory pressure, front-end caches release with the panel. Paging loads 300 rows per page in 50-row chunks. Actor renamed `ClipboardBackend`; comments are English throughout.

### Removed

- Eleven runtime performance flags and the `Runtime` directory, 82 compatibility symlinks, unused repository search queries and `SearchPlanner`, the raw-HTML `--uitesting` export entry points and their UI tests, Debug-only mock and harness views from Release builds, the duplicate `NSLock.withLock`, and dead Make targets and their test classes.

### Performance

- Real-input A/B against `v0.81.0` (Release, three A/A + three ABBA pairs): typing "markdown" at 8 keys/s runs 31% fewer List body evaluations and 42% fewer row initializations; a 12 s wheel scroll runs 32% fewer row initializations; CPU and frame times are unchanged within noise, with no regression. Snapshot search bench: `cmd` p95 0.48 ms, prepared `cm` p95 4.87 ms, cold `cm` 43.6 ms.

## [v0.81.0] - 2026-09-23

### Changed

- 内置 pngquant 改用 fork `perf2` 分支构建（CLI `624df85`，引擎 `b664d56`），并合入 9 月 5–6 日从未发布过的 phase 3/4 引擎优化；仍为通用二进制、ad-hoc 签名，来源与重建方式见 `Scopy/Resources/ThirdParty/pngquant/PROVENANCE.md`。设置、默认值和 `PngquantService` 不变。
- 抖动跳过没有误差的平坦区域：恰为调色板颜色且没有入射误差的像素、同色游程和整行纯色直接写出，结果逐字节不变。
- speed 1 的抖动改为多核分块（每块至少 256 行，先扩散 16 行），得到等价的抖动图样：参考导出页 0.14% 像素排列不同，MSE 与模糊后 MSE 持平。
- speed 2–10 解码后像素不变；高于 2,816 行的长图分块更细，接缝落在别的行（参考导出页 0.05% 像素，MSE 持平）。
- PNG 写出先比较左邻字节和上方行，长图的平坦分块用较浅的搜索；8 位图直接在扫描线缓冲区上压缩。文件大小在 −3.3% 到 +0.9% 之间。

### Performance

- 参考导出页（2160×29511）pngquant 整体耗时：默认导出设置 207 → 99 ms（2.1×），speed 1 / 16 色 861 → 159 ms（5.4×）；`chatgpt_rich_surfaces` 页 237 → 159 ms（1.5×）；4 Mpx 截图 80 → 72 ms，主要受 PNG 解码限制。

## [v0.80.7] - 2026-09-11

### Fixed

- 去掉文字、图片和文件预览顶部预留的工具栏横条，改为边角悬浮控件，让内容与窗口保持一体。
- 恢复 v0.80.6 之前的 Markdown 排版与缩放：相同缩放值保留原来的换行，窄窗口只适配显示，宽窗口居中且不额外放大。
- 保留多个独立固定预览窗口、窗口缩放和状态；PNG 导出保持原样。


## [v0.80.6] - 2026-09-11

### Fixed

- 支持多个固定预览窗口并存，固定后自动隐藏历史面板；重新打开列表仍可继续悬浮预览其他条目。
- 悬浮预览支持拖动角落调整尺寸；固定窗口保留独立的缩放、滚动和尺寸，删除一个条目只关闭对应窗口。
- 顶部统一为淡化工具栏，悬停时清晰显示；移除重复标题栏和原始 Markdown 标题，控件不再遮住正文。
- 窗口调整宽度时正文重新排版并居中，宽代码与表格局部滚动；PNG 保留固定输出布局。恢复的窗口位置适配当前屏幕。

## [v0.80.5] - 2026-09-11

### Fixed

- 网站图标改为通用来源服务：普通链接、引用、结果卡片按来源获取并缓存 favicon，不再依赖少量内置域名。
- 仅读取网站主页和图标，支持站点声明、相对地址、ICO 回退、去重、离线缓存和失败回退；新增独立的网站图标设置。
- 预览与 PNG 共用同一图标服务；修复慢图标导致 WebKit 字体就绪超时，保留图标原色与行内排版。

## [v0.80.4] - 2026-09-05

### Fixed

- 网页链接、引用与搜索结果补齐来源图标，加入大象银行和汇丰官方 favicon；冻结图标有总量限制。
- 文件、图片、音视频、Office、代码类型与 22 种应用标注采用 Codex 原始 SVG，保留形状、原色、渐变及精细间距。
- 修复 `plugin://` 品牌识别遗漏、SVG 评分与地图颜色丢失，以及 PNG 调色板压缩导致的图标偏色。
- 预览与导出共用同一渲染链；应用标注保持不可导航。汇率选择器上下箭头继续使用原有图形。

## [v0.80.3] - 2026-09-05

### Fixed

- 修复 GPT 网页双格式复制时，中文 Markdown 与 HTML 被误判为不同内容，导致表格压平、加粗丢失的问题；保留原始 Markdown 和 HTML。
- 增加中文表格、加粗、金额与公式的捕获回归覆盖。普通与严格并发配置各通过 833 项 XCTest（4 项条件跳过），实机 PNG 验证通过。已丢失格式的旧记录需重新复制。


## [v0.80.2] - 2026-09-05

### Fixed

- 中文与标点相邻的加粗、包裹公式的加粗正常渲染，例如 `这是**重点。**请注意`。
- 支持单美元公式 `$x_i+y_j$` 及中文紧邻的 `公式$x$之后`，同时保持 `$5 and $10`、`US$5 to US$10`、金额区间、代码和链接地址为字面量。公式须在同一行且定界符内侧无空白；明确配对的 `$5$` 视为数学，字面美元对可用转义或代码表示。
- KaTeX HTML 的 TeX annotation 即使只有普通变量，也能被剪贴板解析器正确识别。

### Changed

- 预览和 PNG 继续共享同一套渲染器，同步更新资源校验和并使旧渲染缓存失效。
- 剪贴板测试改用真实生产捕获链，删除重复解析器、无消费者的设置订阅、闲置辅助代码和无效断言测试，并精简重复文档及 skill 指令。
- Node 147 项通过；普通与严格并发构建各通过 830 项 XCTest（各 4 项条件跳过）；真实应用 PNG 已检查。测试调度环境限制和复现图见 [发布记录](./history/v0.80.2.md)。

## [v0.80.1] - 2026-09-05

### Fixed

- Keep Fuzzy and Fuzzy+ pagination in the calibrated full-result order instead of mixing it with prefilter ranking and replacing a large result set on the next page.
- Cancel buffered page additions after a query change or deletion refresh, retaining complete match evidence and the current selection during refinement.

### Performance And Tooling

- Mount search results in 20-row batches, prewarm each page once, append list projections incrementally, and avoid replacing an identical refined page for metadata-only changes.
- Include previously committed row-state and pointer-region optimizations without changing row appearance, button activation, or previews.
- Remove unused helpers, repair project-generation cache invalidation, isolate worktree test outputs, and add tooling self-tests to CI.
- See [the release profile](../perf/release-profiles/v0.80.1-profile.md) for repeated real-snapshot measurements and the blocked full XCUITest gate.

## [v0.80.0] - 2026-09-04

### Added

- Any hover preview can be pinned into a window of its own: draggable to any position on any screen, resizable by its edges, and floating above other apps by default with a header toggle for an ordinary window level. Position, size, and that preference are remembered. A pinned preview survives list scrolling, row recycling, hovering other rows, and the history panel closing, and closes only on an explicit action or when its item is deleted or its payload replaced. One preview is pinned at a time and hover previews are suspended while one is, because the pinned window owns the single shared Markdown WebView; pinning hands over the already-rendered content instead of preparing it again.

### Fixed

- A clipboard write that failed no longer reports success. Previously the pasteboard kept its previous content while copy returned normally, so the panel closed over an unchanged clipboard and the Codex paste path delivered the *previous* clipboard content to the frontmost app. Every write path now reports failure, usage counts and item events only advance after a write that reached the pasteboard, the panel stays open on failure, and the reason is shown in the footer instead of only logged.
- A copied folder replays as the folder again. File captures recorded directories and `.app` bundles but filtered them out on the way back, so a folder degraded to its path text and a mixed selection lost its folders. Replay, AirDrop, and Open Containing Folder now accept any existing node, in copy order; only size totals and image payloads still require a regular file.
- A publication that fails to build authoritative state returns its sequence watermark, so the publications it superseded are no longer rejected as stale as well. Losing both left the UI showing an item state the database had already moved past.
- Text containing an embedded NUL is stored and read in full instead of being truncated at the first NUL by C-string binding semantics.
- An oversized WAL is reclaimed with a truncating checkpoint. `PRAGMA incremental_vacuum` was a no-op because the database is not in incremental auto-vacuum mode.
- Temporary AirDrop PNGs are swept at startup instead of accumulating in the temporary directory.

### Changed

- `Scopy/Runtime` is compiled into `ScopyKit` only. It was also compiled into the app target, which gave `PerfFeatureFlags` two independent copies of its static state.

## [v0.79.0] - 2026-09-03

### Changed

- `HistoryItemView` no longer builds the search-evidence attributed string, its accessibility description, or the row-descriptor lookup while constructing a row. SwiftUI re-initializes every `ForEach` child on every list update, so with a search active that work was paid for every loaded row on every keystroke; it now runs in the row body, which only executes for rows that actually changed. Search typing blocks the main thread about 31% less with about 35% shorter worst-case stalls.
- The search engine releases its stored `fullIndex` / `shortQueryIndex` reference before applying an upsert, pin, or delete, so index buffers are mutated in place instead of being copy-on-written on every clipboard write. Clipboard capture costs about 12% less CPU.

### Fixed

- `scripts/perf-scroll/profile_scroll.py` used its repository path before defining it, which made every invocation fail, and it copied the superseded v4 plist index cache instead of the v5 binary caches, so every profiling run rebuilt the search index.

## [v0.78.2] - 2026-09-03

### Changed

- Concealed, transient, auto-generated, and 1Password pasteboard type markers no longer exclude otherwise supported content from history. This deliberately supersedes the marker-filtering behavior released in v0.78.1.
- Recent, pinned, and unpinned history list queries return metadata summaries without loading inline `raw_data`; an item payload is fetched only when an action actually needs it.

### Fixed

- A match-evidence failure for one search candidate degrades only that row, while query-wide matcher preparation failures remain real search failures instead of silently removing evidence from every result.

### Performance And Tooling

- On the 9,566-row release snapshot, the first 50 history rows contain 420,646 bytes of inline payload that the list query now avoids loading. The existing on-demand payload path remains authoritative.
- The macOS CI build job now runs the 106-test Markdown renderer contract before building the app.

## [v0.78.1] - 2026-09-03

### Security And Privacy

- Clipboard monitoring skips an entire pasteboard change when any item carries a standard concealed, transient, auto-generated, or 1Password marker. Mixed pasteboard transactions cannot leak an unmarked companion representation into history, and monitoring resumes with the next ordinary change.

### Fixed

- Search retains a valid candidate when differently normalized or malformed source text prevents construction of renderable match evidence. The row falls back to its ordinary metadata while the missing evidence is counted and logged; cancellation and invalid-query errors remain authoritative.

## [v0.78.0] - 2026-09-03

### Changed

- Hover previews: work starts after the pointer rests 300 ms on a row; Markdown detection, context and HTML build run off the main actor, the shared WebView loads the document offscreen at the popover width and its layout probe seeds the metrics cache, so the popover opens at its final size at the preview delay and a warm hover navigates nothing. The pipeline renders at the preview's own layout scale (`MarkdownPreviewLayoutScalePreference`). Image and file prefetch moved from 50 ms to the same 300 ms.
- Search: rows stay on screen until the new results arrive, identical refine passes are skipped, and `isLoading` / `performanceSummary` / list observers are read by leaf views instead of the List body.
- `HistoryListState` updates derived arrays incrementally; the next history page is prefetched 40 rows before the end and applied in 20-row chunks one frame apart.
- Clipboard capture processes RTF/HTML/text off the main thread and calls the main-thread-only WebKit HTML importer only when it can change the stored text (`mayContainTeXCharacters`); stored text and hashes are unchanged.
- Search index caches use `SearchIndexBinaryCodec` (`shortindex.v3.bin`, `fullindex.v5.bin`) with a header preflight that rejects stale caches before decoding; old plist caches are removed as stale.
- `HoverPreviewImageCache` per-entry cap 96 -> 256 MB and total 160 -> 320 MB so tall-screenshot previews stay cached instead of being decoded per hover.
- Tooling: `profile_search.py`, `profile_capture.py` (+ `pbwrite`, `typekeys`, `click`, `axsearch`, `axrows`), hover and capture timelines in the info log.

### Performance

- Markdown hover final content `1.33 -> 1.04 s` with final size on the first frame; search typing List body runs `56 -> 31`; 1 MB rich copy main-thread block `1.9-2.4 s -> ~0`; short-index cache load at launch `2,887 -> 55 ms`, launch CPU `3.3 -> 0.75 s`; page-load callbacks `25-33 -> 17 ms`.

## [v0.77.1] - 2026-09-02

### Fixed

- `ListLiveScrollObserverView` starts a clip-view-driven scroll only while a scroll-wheel event is current (or a live-scroll gesture is in progress), so layout-driven list movement such as thumbnail heights settling no longer counts as scrolling and cannot suppress hover.

### Notes

- Test gates for the v0.77.0 code: unit 790/0 failures, strict 790/0 failures, UI subset 29 passed with 3 failures of which one is a pointer-synthesis flake and two fail identically on v0.76.0.

## [v0.77.0] - 2026-09-02

### Changed

- `ListLiveScrollObserverView` treats the list clip view's `boundsDidChange` as scrolling alongside live-scroll notifications (120 ms settle), so mouse-wheel scrolling suppresses hover sessions, preview decodes, thumbnail priority, and the relative-time clock like trackpad scrolling; `ListProgrammaticScrollGate` masks the keyboard-selection `scrollTo`. Hover previews no longer open while the list is still moving under a mouse wheel.
- `HistoryRowSelectionFanout` delivers selection changes to the two rows they concern through `HistorySelectionAwareRow`; `HistoryListView.body` no longer reads `selectedID`, so hover-select and keyboard navigation stop re-initializing every ForEach child and diffing every loaded id.
- `loadMorePageSize` 500 -> 100; `HistoryItemView` resolves its row descriptor lazily from the presentation cache; `ClipboardItemDisplayText.prewarm` uses memoized revisions; `ListLiveScrollObserverView.layout()` resolves the scroll view only until attached.
- `scripts/perf-scroll`: `--phased` (trackpad-like gesture phases) and `--reuse-db` (steady-state warmed database); `analyze_sample.py` recognizes short `sample` captures.

### Performance

- Real wheel scrolling over the real panel (Release, 9,566-row snapshot, 12 s), mouse-like input: Scopy CPU `9.94 -> 3.03 s` (fresh DB) / `2.87 s` (steady state), main thread `5.02 -> 2.65 s` (42% -> 22%), hover sessions `322 -> 2`, callback interval p95 `16.7 -> 8.3 ms`, max `75 -> 16.7-25 ms`; trackpad-like input: CPU `4.50 -> 2.74 s`, main thread `3.37 -> 2.44 s`, callback max `83.3 -> 16.7 ms`.

## [v0.76.0] - 2026-09-02

### Changed

- `ScrollCursorSetCoalescer` drops `-[NSCursor set]` calls that re-set the already-current cursor within 100 ms; AppKit and SwiftUI issued about 70 such calls per second while scrolling, each regenerating the cursor image under an Accessibility pointer customization.
- `ClipboardItemContentRevision.resolve(item:)` memoizes per-item revisions and encodes digests without `String(format:)`; `HistoryListView` passes `selectedID`, settings, popover state, and search-match contexts into rows by value instead of reading `@Observable` state inside each ForEach child.
- New real-input scroll profiling tooling under `scripts/perf-scroll/` (`make perf-scroll-tools`, `make perf-scroll-wheel`) with `SCOPY_PROFILE_OPEN_PANEL=1` to open the real panel for harnesses; see `doc/perf/release-profiles/v0.76.0-profile.md`.

### Performance

- Real wheel scrolling over the real panel (Release, 9,566-row snapshot): Scopy CPU `14.34 -> 9.76 s` per 12 s, callback interval p95 `83.3 -> 16.7 ms`, max `91.7 -> 25.0 ms`, over-threshold `13.1% -> 0%`, GPU `42% -> 19%`; fixed 1440-command workload main run-loop busy `8,378 -> 3,931 ms` of 12,000.

## [v0.75.0] - 2026-09-02

### Changed

- Markdown/LaTeX export waits for layout with a page-side animation-frame watcher (settled = two frames since the last change and three unchanged frames, render readiness still required) instead of fixed 0.45 s / 0.2 s / 120 ms / 80 ms / 70 ms sleeps; wide-content adjustment retries three times instead of until the deadline.
- The export canvas is a preallocated, memory-mapped PAM file for every path (PDF raster, single snapshot, tiled); the bitmap is drawn once, trimmed in place, and mapped by `pngquant`. The single-snapshot path draws the scaled snapshot in parallel bands. `PngquantService.compressPAMFile` replaces the bitmap hand-off.
- Export compression defaults are speed 3, 256 colors, quality 80-95 (saved settings are untouched). UI-test auto-export can force the code defaults with `SCOPY_UITEST_PNGQUANT_EXPORT_DEFAULTS=1`; export stage transitions are logged.

### Performance

- Total export from launch on the reference fixtures: `3.57 -> 2.05 s`, `2.55 -> 1.40 s`, `2.27 -> 1.14 s`, `3.07 -> 2.02 s`, and `14.24 -> 8.73 s` for the 298-megapixel tiled page, with byte-identical outputs at the same settings. Post-load work at the new defaults: `0.45-0.86 s` on 19-64-megapixel pages.

## [v0.74.0] - 2026-09-02

### Changed

- Markdown/LaTeX export hands the rendered bitmap to the bundled `pngquant` as a memory-mapped raw RGBA (PAM) file instead of encoding an intermediate PNG with ImageIO; ImageIO encodes only when pngquant is disabled or declines the quality floor. Exports no longer pass `--skip-if-larger`.
- `PngquantService` always runs the tool in file mode (`--output`), so the no-change exits never re-encode the 24-bit original.
- The export success toast shows the final size (`pngquant 1.9 MB`) instead of a saved percentage; `ExportStats` carries `finalPNGBytes` and `pngquantApplied`.
- Bundled `pngquant` (fork `perf` `256e081`): PNG output is written by a Rust encoder with parallel zlib-rs deflate (level 9, memLevel 5, thread-count-independent bytes, `gAMA` before `sRGB`, 256 KiB IDAT chunks), PAM input is read zero-copy, `--verbose` prints stage timings, and `--skip-if-larger` writes nothing when the result is too large.

### Performance

- Reference export (2160x29511): export stage from finished bitmap to final PNG about `2.55 s -> 0.34 s`; whole tool `2.05 s -> 0.21 s` (PNG input `0.56 s`); app launch to PNG on the pasteboard `6.2 s -> 3.6 s`. Output pixel-identical to `v0.73.0` and 0.7% smaller; other palette outputs within `+0.1%/-0.6%` of libpng level 9.

## [v0.73.0] - 2026-09-02

### Changed

- The bundled `pngquant` is now built from the maintainer's fork of pngquant/libimagequant (CLI `3.0.4`, engine 4.5.0 plus the fork's `perf` branch) as a universal, ad-hoc-signed binary with the same system-only dependency footprint as the official build; provenance and rebuild commands are recorded in `Scopy/Resources/ThirdParty/pngquant/PROVENANCE.md`.
- Inherited from upstream 4.5.0: an image whose colors already fit the palette may be reduced by one color when the quality maximum is below 100; with `--skip-if-larger` an already-indexed input then stays unchanged instead of shrinking by 1-2%.

### Performance

- Quantization runs 2.5-4x faster at speed 3 on all cores (histogram 3.2-6.8x, palette selection 3.3-4.2x, dithered remap 2.4-4.2x) and 1.35-1.83x single-threaded, with output independent of thread count and CPU architecture and MSE within -4%..+0.7% of unchanged upstream. Whole-CLI time on real exports improves 4-33% because libpng encoding is unchanged.
- Defaults stay at speed 3 for captures and exports: it costs the same as speed 4 with slightly better palettes, while speed 1 doubles the time for a fraction of a percent of error.

## [v0.72.2] - 2026-08-31

### Fixed

- Prevents an older clipboard-monitor session from overwriting a restarted session, keeps large-content persistence off the main actor, and separates file identity from equal-looking plain text.
- Makes SQLite search deadlines and cancellation interrupt active queries; restores note evidence for recent short exact/regex searches; and reports incomplete or staged search coverage honestly after refresh, refinement, or pagination failures.
- Rejects stale history snapshots on every fetch attempt, coalesces one trailing reload after repeated event collisions, joins duplicate load-more requests, and advances selection only after deletion succeeds.
- Prevents an old Settings save/dismiss task from hiding a reopened window and removes About-page access to the global app delegate.

### Security And Reliability

- Bounds link-enrichment concurrency, queue depth, response sizes, redirects, cache size, and HTML/image work; validates every initial, redirected, and asset host against public-address policy while preserving named-host Clash/Mihomo Fake-IP routing.
- Reuses one bounded async permit pool for hover preview work and makes queued cancellation authoritative.

### Performance And Tooling

- Keeps first short queries on the non-blocking SQL fallback while the index loads, exposes explicit steady-state index preparation to the release benchmark, and records cold fallback separately instead of warming by guesswork.
- Removes the obsolete 315-line runtime profiler, its 246-line test suite, warning-only assertions, dead flags, compatibility defaults, and decorative performance tests; real integration and performance coverage remains in the appropriate gates.

## [v0.72.1] - 2026-08-29

### Fixed

- Link enrichment no longer forces re-renders: an empty sidecar shares the `"plain"` cache fingerprint, the enrichment notification swaps content once without covering the visible preview with the readiness shield, and Swift candidate extraction unescapes `\&` in copied destinations so fetch keys match parsed URLs. `rendererVersion` bumps v6 → v7 so stale persisted metrics cannot apply old card geometry.
- Fetched Open Graph titles/descriptions decode named and numeric HTML entities; malformed or out-of-range references stay literal.
- Promotion gates tightened: bare-link runs upgrade only when labels are degradation artifacts (all identical or source/host names), lone links only when the label is URL-ish, source-ish, or a ≥8-character prefix relation with the fetched title. Authored descriptive link text always stays an ordinary link.

### Changed

- A lone enriched article link renders one wide horizontal news card (favicon + source, title, two-line snippet; thumbnail in a 144px column after the text, text-only when there is no image) instead of a web-results row. Track cards without an image keep a centered neutral placeholder media slot so track geometry stays uniform.

## [v0.72.0] - 2026-08-29

### Complete Rich Surface Vocabulary

- Adds strict v2 `video`, `product`, `product_carousel`, `entity`, and `map` cards with the same closed validation, limits, and fail-closed fences as every other surface; three Phosphor glyphs join the closed icon set byte-identical to upstream.
- Promotes exact visible public-copy shapes — lone YouTube links, link-plus-price blocks, and name/link/address blocks — into cards through the same validator; surfaces whose copy lacks data stay prose by contract.

### Opt-In Link Enrichment And Auto-Update

- Adds a default-off setting that fetches Open Graph titles and downscaled imagery for the bare links of recognized assistant content (ChatGPT web, Codex, citation-structured markdown) in the backend only, freezing results into content-hash sidecars whose fingerprints join every render cache key; the renderer, preview, and export never perform network access.
- Integrates Sparkle 2.9.6 automatic updates: daily checks, a reminder prompt, install-and-relaunch, a manual check button in About, and a signed `appcast.xml` attached by the release workflow.

## [v0.71.0] - 2026-08-29

### Renderer Hardening

- Adds the closed safe-HTML extension: attribute-free paired `u`/`kbd`/`mark`/`sub`/`sup` and the exact `details`/`summary` block become trusted semantic nodes, complete comments disappear, and every other raw HTML form stays visible literal text.
- Groups two or more consecutive image-only paragraphs into the image-grid/lightbox presentation using only visible `src`/`alt`/`title`, and renders the two exact public ChatGPT Search image URLs from bundled local assets; the document CSP keeps every other remote image on the deterministic offline fallback.
- Locks the renderer IIFE, KaTeX 0.16.45 CSS, all 60 KaTeX fonts, sidecar, and `asset-manifest.json` into one lockfile-derived verified set gating `make build`, tests, and the release script; flat duplicate bundle resources fail the build.
- Makes preview readiness terminal only after renderer, stylesheet, fonts, local images, hydration, two paint frames, and the current layout epoch resolve; failures stay visible with the source and reason, cached metrics require the exact layout scale, and export throws on a non-terminal DOM instead of snapshotting partial output.
- Reports `mathStrictCount`/`mathRelaxedCount`/`mathErrorCount` from real KaTeX outcomes, routes failed relaxed retries to the literal `.katex-error` surface, and passes authored/ChatGPT sources to the parser byte-for-byte.

### Rich Fidelity

- Renders the 48rem desktop column at 100% scale (the wide threshold now equals the 816px output surface), so news cards, all eight weather days, the hourly chart, and three-column finance metrics match the captured ChatGPT desktop references instead of the narrow mobile-style state; zooming in still selects the 40rem reading column.
- Defines chart trend and weather-warm colors once as `--scopy-rich-*` tokens (sampled against the reference screenshots; values unchanged) with SVG gradients inheriting `currentColor`.
- Shows bundled favicons on source citations only through a closed exact-host map, orders finance metrics like the reference grid, sets currency amounts in medium-weight tabular numerals, and optically scales Codex file-link icons to full bleed.

## [v0.70.0] - 2026-08-28

### Rich Rendering And Interaction

- Adds strict `scopy-rich` v2 surfaces for web results, search-image groups, news, weather, finance, and currency using validated frozen data and a closed local asset allowlist; invalid, unknown, oversized, or older envelopes remain visible code fences instead of being guessed into UI.
- Makes supported controls interactive in hover preview while freezing the same DOM for deterministic PNG export. Preview and export continue to share one parse result, standalone HTML document, base CSS, runtime, fonts, and local assets.
- Separates ordinary HTTP(S) links, Codex absolute file links with optional line/column suffixes, and grouped source citations. Native opening occurs only after an explicit preview click and strict destination validation; export remains inert.

### Preview Stability And Real-World Coverage

- Fixes first-hover blank previews by removing the hidden premeasurement owner of the reusable `WKWebView` and enforcing an owner lease so stale SwiftUI teardown cannot detach the current popover.
- Stops repeated identical updates from restarting navigation or reattaching the script bridge, and retries scroll configuration when WebKit creates its internal scroll view after the initial update, eliminating the observed scroll flicker path.
- Adds the user's complete 2,728-line Markdown/math/table/Unicode stress fixture and copied ChatGPT visible-text fixture. Authored Markdown in related dual-MIME clipboard content is preserved, while lossy visible text never synthesizes unavailable rich-card metadata.

### Evidence And Verification

- Documents the WACZ boundary: archived runtime/resources and saved fields are evidence, but they are not a hydrated final assistant DOM, computed-style snapshot, dark-mode proof, or computed-font measurement.
- JavaScript renderer tests passed 77/77. Normal and strict Swift suites each passed 749 tests with 2 skips and no failures. App build, documentation, release validation, and the 15-case release policy passed.
- The real application exported the full user fixtures at 2160 x 141619 and 1080 x 8653 with top, middle, and tail content visually inspected. The optional hover UI harness timed out while enabling macOS automation mode and is recorded as environment-blocked, not passed.

## [v0.65.4] - 2026-08-28

### Markdown/Preview

- Replaces the legacy renderer selector, fallback, feature flags, shadow comparison, duplicated normalizers, and obsolete assets with one local CommonMark/GFM pipeline shared by hover preview and PNG export.
- Aligns completed-response typography, paragraph/list/blockquote rhythm, 640px/768px logical thread widths, overflow ownership, tables, code, tasks, citations, stable footnotes, and HTML-only KaTeX to the canonical runtime-path-derived contract; the WACZ was not treated as a hydrated final-DOM measurement.
- Handles CJK, RTL, Unicode, malformed headings, code-span pipes in tables, raw HTML as literal text, protected math-adjacent URLs/paths, and long export content through explicit regression cases.
- Hardens WebView lifecycle state with per-navigation render IDs, main-frame validation, and error-aware metric identity so stale or same-sized failed loads cannot replace current preview state.

### Architecture/Documentation

- Removes obsolete compatibility code instead of retaining alternate behavior, and updates `AGENTS.md`, `CLAUDE.md`, and canonical renderer/product/architecture/development documentation around the single long-term contract.
- Records 44 passing renderer tests, 756 passing normal and strict Swift tests with 27 skips and no failures, successful app build/docs/release policy gates, and a visually accepted 1080 x 4571 real-app PNG export. The optional include-hover UI harness remained environment-blocked and is not counted as a pass.


## [v0.65.3] - 2026-08-22

### Performance

- Search-index disk caches (full index and short-query index) now survive app restarts: invalidation is keyed by the logical `scopy_meta.mutation_seq` content stamp instead of DB/WAL/SHM file attributes, which the quit-time WAL checkpoint invalidated on every restart. Cold-start deep fuzzy refine on the real 9.5k-item database drops from `1789.7ms` (full rebuild) to `271.6ms` (cache hit) with identical result ordering.
- Typing no longer cancels the interactive full-index warm-up build. The warm-up session is no longer keyed by the query string, so one background build survives consecutive keystrokes and the post-typing refine takes `32.3ms` instead of the `1903.2ms` cold synchronous path.
- The first search after every clipboard write no longer pays a full-table aggregate: schema v9 adds the `idx_plain_text_bytes` expression index, serving the unchanged corpus-metrics query as an index-only scan (`268ms -> <1ms` on the real database).
- The history list observes a cheap `itemsRevision` token instead of deep-comparing the items array on the main thread (previously O(loaded plain-text bytes) per items change).

### Correctness/Architecture

- Cache persistence stamps the engine's own `knownDBChangeToken`, closing the old fingerprint's time-of-check/time-of-use race; a live item-count tripwire guards against sequence collisions across swapped databases.
- Cache formats bumped to `fullindex.v4` / `shortindex.v2`; stale older cache files are cleaned up at engine open. The legacy file-attribute fingerprint path is removed entirely.
- New regression tests cover cache validity under WAL-checkpoint/file-attribute churn and warm-up continuity across consecutive queries.
- No user-visible behavior, ranking, or interaction change; snapshot Release gate `cmd p95 0.612ms / 50ms`, `cm p95 5.352ms / 20ms`.

## [v0.65.2] - 2026-08-09

### Search/Readability

- Explains every non-empty text-search result with a compact, source-aware excerpt instead of relying on the thumbnail and title alone.
- Highlights the actual matched ranges and identifies whether evidence came from clipboard content, a note, a file path, or image metadata.
- Shows up to two excerpts when matches span multiple places, plus an occurrence count or lower bound when additional matches are omitted.
- Keeps exact, fuzzy, fuzzy-plus, regex, staged refinement, pagination, filtering, sorting, selection, copy, and metadata-update behavior intact.
- Represents zero-width regular-expression matches as positional evidence and never invents a highlight for text that the backend did not match.

### Correctness/Performance

- Builds FTS evidence with SQLite's own `unicode61` tokenizer so highlighted ranges follow the same token and diacritic semantics as candidate selection.
- Prepares reusable matchers once per search request, keeps evidence generation inside the search timeout and performance metric, and cooperatively cancels long scans and regular-expression enumeration.
- Rejects stale evidence across query or mode changes, preserves complete evidence through pagination, and prevents cancelled older pages from mutating the loading state of a newer query.
- Adds an active-search frontend profile scenario that does not begin scrolling until all 550 loaded rows have matching evidence.
- The cross-version backend audit records the intended evidence cost without a speedup claim: service P95 changed from `4.490ms` to `9.449ms` for `cm`, `8.307ms` to `15.174ms` for `数学`, and `0.124ms` to `0.927ms` for `cmd`; all remain below the release SLOs. Full-index warm load stayed effectively flat (`188.216ms` to `187.971ms`) and peak RSS changed from `222.391MB` to `220.391MB`.

### Tooling

- Removes the project-level Trellis runtime, task store, generated agent/command adapters, and automatic workflow-context hooks from the repository.
- Replaces the mandatory Trellis task lifecycle with a lightweight repository-native AI workflow centered on `AGENTS.md`, `CLAUDE.md`, canonical `doc/current` guidance, scoped inspection, implementation, and proportional verification.
- Keeps the independent Scopy release skill while removing Trellis-specific skills that previously triggered task creation, phase tracking, spec injection, and finish-work bookkeeping.

### Documentation

- Preserves durable engineering guidance outside `.trellis` and moves the active Markdown preview architecture proposal into the normal documentation tree before removing Trellis-owned storage.
- Defines the search-result evidence contract and records final snapshot, full frontend, cross-version backend, and unified performance evidence in the release runbook.

### Verification

- `make build` passed. Unit and strict-concurrency suites each passed with 787 tests executed, 2 skipped, and 0 failures; TSan passed with 767 tests executed, 2 skipped, 0 failures, and no race report.
- Snapshot Release passed at `cmd p95 0.947952ms` against `50ms` and `cm p95 9.274006ms` against `20ms` on the 6,421-item real snapshot.
- The three-repeat, 10-second full frontend profile completed with 550 loaded rows and 550 evidence contexts in every active-search run. Current search frame p95 was `16.667ms`, row-body p95 `0.810ms`, and display-model p95 `1.736ms`.
- The local include-hover UI smoke could not access the harness because the host application was reported as disabled in the locked accessibility session. It is recorded as an environment limitation, not as a passing UI result.
- The active-dependency scan found no remaining project-level Trellis hook, command, agent, skill, workflow, or canonical-document dependency. `make docs-validate` and `make release-validate` passed.

## [v0.65.1] - 2026-07-11

### Release/Packaging

- Makes the GitHub tag workflow execute the same `scripts/build-release.sh` packager as local releases, eliminating the divergent `.build/Release/Scopy.app` assumption after Xcode products moved to DerivedData.
- Sets CI DerivedData explicitly under `${{ runner.temp }}` while keeping only final DMG/SHA artifacts under repository `.build`.
- Makes the shared packager emit `Scopy-<version>.dmg.sha256` beside the DMG and aligns new-build, existing-release reuse, SHA resolution, and upload paths.
- Adds a 15th release-policy regression that rejects the stale app path and proves the real workflow, packager, DMG, and checksum contract stay aligned.

### Verification

- The failed [v0.65.0 tag run](https://github.com/Suehn/Scopy/actions/runs/29150976451) built successfully and failed only in the stale `Create DMG` step; `v0.65.1` supersedes it without moving the public tag.
- `bash -n scripts/build-release.sh`, `make build`, `make test-unit`, `make test-strict`, `make test-release-policy`, `make docs-validate`, and `make release-validate` passed.
- Tagged local packaging produced `Scopy-0.65.1.dmg` and its matching SHA256 sidecar from the explicit DerivedData app path before publication.

## [v0.65.0] - 2026-07-11

### Preview/Interaction

- Adds a direction-aware safe triangle between a history row and its active preview popover, supporting every placement direction, diagonal placement, and negative multi-display screen coordinates.
- Dismisses promptly when pointer intent leaves the corridor, reverses, stalls, loses its target, or reaches the bounded timeout.
- Keeps popover-to-row handoff on the existing short fixed grace and prevents row re-entry from restarting an already-presented preview.
- Adds list-level transfer ownership and parent-level presentation guards so adjacent rows cannot steal the active popover during a valid screen-edge corridor crossing.

### Architecture/Performance

- Separates pure hover-intent geometry from the bounded sampling controller and the narrow AppKit popover-window observer.
- Samples pointer position only during row-to-popover transfer, for at most `500ms`, without publishing per-sample SwiftUI state.
- Caches triangle geometry until the target window frame changes, leaving the steady-state sample path allocation-free.
- Guards popover geometry and close callbacks with preview kind/token identity and tears down observers, sampling, and list ownership on every dismissal path.
- Keeps idle history rows passive through one optional lazy interaction session instead of eager preview, note, export, and optimization controllers.
- Replaces visible-row scroll broadcasts with one tokenized active slot and suppressed-hover candidate, restores stationary hover after cooldown, and limits pointer suppression to actual scrollbar interaction.
- Carries explicit content revisions through asynchronous row work and centralizes bounded presentation/relative-time caching.
- Removes a trace-selected row-body hotspot by caching positive and negative Markdown context-menu fast signals by content revision, while keeping exact PNG-export capability separate and authoritative.
- Prewarms menu signals at utility priority with in-flight deduplication, bounded capacity, and cache-generation rejection so stale detached work cannot repopulate cleared presentation state.

### Storage/Correctness

- Makes the shared Swift `Int` SQLite adapter use SQLite's signed 64-bit bind/read APIs, preventing legitimate payload and file sizes above `Int32.max` from crashing, becoming negative, or becoming zero.
- Migrates schema v7 -> v8 with content-free ingest receipts committed atomically with item insert/dedup, making envelope replay exactly-once even after the item was later deleted.
- Moves the durable ingest spool to Application Support, retains its source through commit, safely drains legacy artifacts, and makes pending -> terminal acknowledgement restart-safe.
- Fails closed on traversal, foreign acknowledgement URLs, malformed artifacts, and symlink escape; bounded startup cleanup removes only proven-owned stale work.
- Revalidates cleanup candidate snapshots inside `BEGIN IMMEDIATE`, preserving rows that became pinned or changed payload identity, recency, size, type, or storage ownership after planning.
- Drives bounded shared-ref-safe unlink, search invalidation, stale-publication cancellation, one bulk history event, pagination-preserving removal, and authoritative totals from the exact committed deletion set.
- Makes multi-file logical-size aggregation return `nil` on integer overflow instead of trapping or publishing a wrapped value.
- Keeps public DTOs, settings, cleanup budgets, item IDs, and visible behavior unchanged. The protocol guarantees process-crash/restart consistency (D1), not power-loss durability (D2/D3).
- Adds disk-reopen, compare-and-swap, batch reconciliation, cleanup-target, sparse 5 GiB file, nullable integer, and display-format regressions.

### Tests

- Adds unit coverage for geometry, timing, malformed values, delayed/lost targets, controller cancellation and replacement, stale tokens, and list-level ownership.
- Adds real Core Graphics mouse trajectories for progressive safe-corridor retention, outside-corridor dismissal, and popover-to-row reuse.
- Adds lifecycle, content-revision, stale-token, hover restoration, scrollbar hit-testing, cache, relative-time, and metric-semantic coverage for passive rows.
- Adds deterministic ingest failure/restart, receipt replay/retention, legacy migration, containment/symlink, terminal recovery, and bounded-orphan coverage.
- Adds cleanup race and convergence coverage for post-plan pin/payload replacement, shared refs, file failures, cancellation after commit, bounded bulk delivery, stale publications, pagination, and total refresh.

### Tooling

- Removes the `main`-push auto-tag workflow so a release-document or release-script edit can validate in CI but cannot publish a tag before the maintainer completes the required gates.
- Adds a dependency-free workflow policy with 14 regression cases; it scans every workflow by content, rejects tag creation/push commands and unsafe release triggers, and is part of `make release-validate` plus ordinary CI.
- Pins all non-release workflows to top-level read-only repository permissions while keeping `Build and Release` limited to an existing `v*` tag or explicit dispatch.
- Makes the frontend profile deterministic and unattended: app-side scrolling starts from one post-launch notification, drives the production scroll view with `NSScreen CADisplayLink`, and does not depend on manual pointer movement or window activation.
- Stages profile databases and in-progress JSON under `/tmp`, copying only completed evidence back to repository logs, and loads unit-test fixtures/assets from the test bundle to avoid Documents file-coordination stalls.
- Separates Xcode app/test products into DerivedData while reserving `.build` for SwiftPM and final DMG artifacts, preventing repeat Release CodeSign failures caused by stale Finder/resource-fork metadata.
- Makes `deploy.sh` options composable, including `release --no-launch`, and prints the retained build-log tail on failure instead of hiding the compiler or signer error.

### Documentation

- Records the post-unlock Xcode 27 beta `perf-frontend-profile-standard`, `perf-frontend-profile-full`, include-hover smoke, and unified-table evidence for v0.8.8.
- Resumes the Homebrew-monotonic version line at `v0.65.0` because `0.64` compares newer than `0.8.8`.
- Adds a dedicated v0.65.0 profile that separates five-pair fixed AB/BA causal evidence from real-snapshot composite regression sampling, records the three-repeat text-biased variance without a false pass claim, and explicitly avoids FPS claims from callback intervals.

### Verification

- Release-policy suite: 14 tests, 0 failures; all three workflows parsed as YAML, the real workflow set passed the content policy, and local/remote `v0.65.0` remained absent during candidate verification.
- Fixed Release passive-row AB/BA passed all five pairs for equal work: whole-run row-body count `-66.49%`, row-body total `-61.07%`, main-run-loop total `-3.77%`, and main-run-loop p95 `-4.94%` at the medians.
- The passive/passive Markdown menu-cache AB/BA passed all five pairs with equal row-body counts: row-body total `-92.09%`, main-run-loop total `-9.61%`, and main-run-loop p95 `-12.93%`; current had cache hits with zero measurement misses/uncached scans.
- `make build`, `make test-unit` (727 executed, 1 skipped), `make test-strict` (727 executed, 1 skipped), and `make test-tsan` (707 executed, 1 skipped) passed with zero failures or race reports.
- A real 7,807-row schema-v7 snapshot migrated to schema v8 with unchanged row count, an empty receipt table, and `PRAGMA integrity_check = ok`; Snapshot Release measured `cmd p95 0.126958ms` against 50ms and `cm p95 1.860976ms` against 20ms.
- Targeted 10k cleanup passed 2/2 tests: inline p95 `213.51ms` against `500ms`; external cleanup removed 9,147 files with zero failures in `1748.44ms` against `1800ms` (narrow pass).
- Final-source three-repeat real-snapshot full profile and include-hover smoke completed. Frame p95 remained `8.333ms` across all baseline/current scenarios and both hover buckets were present; mixed long-frame/direction signals remain explicitly non-causal variance. The final backend audit and unified table remained far below SLOs and are recorded without a speedup claim.

## [v0.8.8] - 2026-06-15

### Performance

- Caches history row descriptors in the shared presentation cache, keyed by item identity and relevant display settings, so scroll rendering does not rebuild the same row display model repeatedly.
- Removes exact Markdown PNG export capability detection from row descriptor construction and makes the row context menu use a fast Markdown signal before the exact export check runs only when the action is invoked.
- Keeps text prewarm focused on file preview metadata instead of populating text Markdown capability during scroll-facing prewarm work.
- Leaves thumbnail decoding and scheduling unchanged for a later optimization pass.

### Tooling

- Replaces the hidden SwiftUI `MenuBarExtra` placeholder scene with a `Settings` scene so Xcode 27 beta UI automation no longer sees an internal `Item-0` menu-bar window while profiling.
- Skips the profile-only unbounded XCUITest list query in the frontend profile harness to avoid Xcode 27 beta recursive accessibility snapshot failures; app-side scroll metrics remain the source of profile evidence.

### Verification

- Xcode 27 beta local gates passed: `make build`, `make test-unit`, `make test-strict`, and `make test-snapshot-perf-release`.
- Frontend scroll smoke profile on the real snapshot DB shows the text-bias scenario at `frame_p95_ms=16.667`, `drop_ratio=0`, `main_runloop_active_p95_ms=11.600`, and zero long frames after the row/Markdown changes.
- `perf-frontend-profile-standard` was not rerun before tagging because the active macOS session was locked; the release uses the saved smoke profile and will refresh the standard profile after unlock.

## [v0.8.7] - 2026-06-07

### Markdown/Preview

- Realigns ordinary Markdown pipe tables with the WACZ root Markdown table path instead of the separate TableContainer component path: pipe tables now use `sm/md/lg/xl` only, root `thread-content-max-width` column fractions, root table padding rhythm, and preview-only local scrolling before PNG export applies any bitmap fitting.

### Documentation

- Expands the ChatGPT WACZ Markdown rendering contract into a source-priority, layered rendering model covering root Markdown CSS, TableContainer component behavior, Scopy preview/export boundaries, WACZ regeneration paths, completeness-audit counts, drift risks, and verification expectations.

### Tooling

- Aligns the WACZ Markdown analyzer's table column-size summary with the extracted ChatGPT Markdown pipe-table JS `sm/md/lg/xl` thresholds, extracts every assistant Markdown message plus response/resource content bodies, emits all-assistant table inventory and CSS/JS coverage counts, and renames its static wide-table summary to an inventory-only overflow hint so it is not confused with an official renderer branch.

## [v0.8.6] - 2026-06-07

### Markdown/Preview

- Applies the WACZ TableContainer column-sizing model to every Markdown table instead of only inferred-wide tables, so two-column ChatGPT-style summary tables receive the same `xs/sm/md/lg/xl` column constraints as the official renderer and avoid prematurely narrow first columns.
- Keeps preview tables on the WACZ layout path while reserving table transform fitting for PNG export only; table column widths now use the component `640px`/`768px` baseline, `md/lg` component ranges, the inner fit-content table wrapper, and the component cell padding model so browser-zoomed previews can overflow horizontally instead of being forced into extra wrapping.

### Verification

- Focused renderer regression updated: `KaTeXRenderToStringTests/testMarkdownTableUsesChatGPTStyleWithExistingOverflowSupport` now asserts that table column sizing is unconditional, the old inferred-wide heuristic is absent, preview uses the layout-only table path, and export owns the extra table scaling function.

## [v0.8.5] - 2026-05-30

### Clipboard

- Replays managed file-backed image history items as file URLs with PNG fallback data, so apps that preserve file transfers can avoid bitmap re-encoding while image-only targets still receive PNG data.

### Documentation

- Reworks the repository README around real Scopy `FloatingPanel` screenshots, a non-empty app icon, a rich fixture history, unified editorial split visuals, quick install links, a denser feature matrix, distinct capability/detail showcases, a performance evidence visual, and a constrained contributors section.

## [v0.8.4] - 2026-05-30

### Markdown/Preview

- Re-anchors heading, paragraph, list, and blockquote rhythm to the captured `markdown-new-styling` DOM instead of the older AssistantMessage class scale, keeps root text wrapping on the source `wrap-break-word` path, restores the captured 8px-inset quote bar, and keeps table-local scroll from widening the hover preview frame.
- Restores standard Markdown tables to the WACZ MarkdownContent `width: 100%` natural layout path, while reserving the TableContainer-style `fit-content` and per-column `sm/md/lg/xl` sizing for tables that the shared renderer classifies as wide.
- Updates the wide-table scroll container from the latest `ui-全面.wacz` table-components capture: tables now scroll across the full responsive render surface while remaining anchored at the normal message-column inset, and table headers/last-row spacing follow the 16px/24px `markdown-new-styling` contract.
- Preserves heading-contained inline code as the ChatGPT inline-code pill with relative sizing and normal wrapping, and aligns footnote/source pills with the 25px ChatGPT SourceItem metric.
- Promotes explicit parenthesized source-reference links such as `([AP News][1])` into ChatGPT-style 18px citation pills in both preview and PNG export, collapses grouped source references such as `([AP News][1], [Reuters][2])` to the first source plus a `+1` suffix, and leaves ordinary parenthesized links on the normal dotted-underlined link path.
- Splits ChatGPT Markdown layout scale from output size: Scopy keeps the desktop `48rem`/`768px` content column inside an `816px` visual render surface, maps the default `100%` profile to the full CSS layout viewport, maps the `125%` profile to a `surface / 1.25` internal layout viewport with WebKit layout zoom, and keeps PNG target pixels plus hover-preview shell width stable across profiles.
- Pins Markdown hover-preview width to Scopy's shared preview-frame policy, matching image/file previews, while keeping Markdown layout profiles responsible only for font metrics and line breaks; live preview fit-scales the already-laid-out ChatGPT surface into that frame without feeding the frame width back into wrapping.
- Replaces the Markdown hover-preview 100%/125% segmented switch with an 80%-200% scale slider. The slider rerenders the active preview with the chosen ChatGPT layout profile, lightly snaps near each 5% stop, remembers the last preview choice, and makes the hover export button use the same profile as the visible preview.
- Smooths Markdown preview scale dragging by keeping the previous rendered surface visible while a short debounced rerender prepares the newly selected layout profile, avoiding blank-frame flashes during continuous slider movement.
- Compacts the Markdown preview scale control into a lighter hover-expanded pill so it normally occupies less of the reading area while still exposing the full 80%-200% slider during interaction.
- Shares ATX heading normalization across legacy and unified renderers so malformed source such as `#标题` is parsed as a heading before style application, preventing path-specific paragraph fallback, gray inline-code pills, and changed line breaks.
- Normalizes unescaped `|` characters inside table-row one- or two-backtick inline code spans before GFM parsing, so examples such as `` `| A | B |` `` remain in their source cell instead of expanding into extra columns, while three-backtick fence-marker examples such as ```` ```python ```` stay literal cell text.
- Bumps Markdown render context policy/cache namespaces after the parser and bundled renderer semantics changed, forcing old hover-preview HTML for exploded table rows to be regenerated instead of reused.
- Re-anchors the ChatGPT zoom model around explicit layout profiles instead of canvas scaling: `100%` and `125%` share the same output surface, while `125%` reflows in a narrower CSS viewport before being zoomed back to the fixed preview/export width.
- Maps both preview and export `hljs` tokens onto the WACZ CodeBlock semantic color set (`#ba437a`, `#008635`, `#6b3ab4`, and related captured colors) and strengthens inline-code contrast with the captured alpha-08 inset stroke.
- Adds a dependency-free WACZ analysis script that extracts ChatGPT response bodies, assistant Markdown, CSS/JS evidence lines, and a table inventory that handles escaped pipes, inline-code pipes, and fence-marker examples correctly.
- Documents the WACZ-derived Markdown style contract in `doc/current/markdown-chatgpt-wacz-style-contract.md`, including evidence priority, responsive content width, stable output surface width, layout-scale-specific wrapping, heading rhythm, inline code, blockquotes, lists, standard tables, current table-container breakout, and wide-table behavior.

### Markdown/Export

- Keeps PNG table fitting as a transform on the same preview-equivalent responsive table layout instead of using a second export-only table style.

### Verification

- Focused renderer unit tests: `KaTeXRenderToStringTests/testMarkdownTableUsesChatGPTStyleWithExistingOverflowSupport` and `testMarkdownThemeUsesWACZChatGPTNonTableStyles` passed (2026-05-30).
- Focused table pipe normalization tests: `MarkdownTableCodeSpanPipeNormalizerTests` plus the two WACZ style assertions passed; executed 6 tests, 0 failures (2026-05-30).
- WACZ analyzer smoke: `scripts/quality/analyze-chatgpt-wacz-markdown.py /Users/ziyi/Downloads/ui-全面.wacz --out-dir /tmp/scopy-wacz-extract/ui-full-20260530-script --force` extracted 546 response bodies and 6 Markdown tables, including the 16-column/10-data-row wide table (2026-05-30).
- Focused ATX heading normalization tests: `MarkdownATXHeadingNormalizerTests`, `UnifiedMarkdownRendererTests`, and `KaTeXRenderToStringTests/testMarkdownThemeUsesWACZChatGPTNonTableStyles` passed; executed 8 tests, 0 failures (2026-05-30).
- Focused table export UI regressions: `ExportMarkdownPNGUITests/testAutoExportWideTableFitsWidthWithoutOverShrink`, `testAutoExportModeratelyWideTableScalesDownInsteadOfWrapping`, and `testAutoExportTempFixtureTablesAreNotOverScaled` passed (2026-05-30).
- Focused Scopy Markdown export smoke: generated `/tmp/scopy-heading-wrap-after.png` at 1080x1342 with 100% resolution and checked heading inline-code, blockquote, ordinary wrapping, standard table, and wide-table export surface behavior (2026-05-30).
- Focused Scopy ATX heading export smoke: generated `/tmp/scopy-atx-heading-regression.png` at 2160x1193 with 200% resolution and verified ATX heading parsing while table/paragraph inline code remains a gray pill (2026-05-30).
- Focused Scopy WACZ render export smoke: generated `/tmp/scopy-wacz-render-regression.png` at 2160x1578 with 200% resolution and verified exported syntax colors, inline-code contrast, table code-span pipes, and three-backtick fence-marker cells (2026-05-30).
- Focused Scopy exact WACZ wide-table export smoke after the 40rem/cache-namespace fix: generated `/tmp/scopy-wacz-wide-table-exact-rootfix.png` at 2160x1015 with 200% resolution and verified the 16-column table keeps code-span pipe examples in their source cells instead of exploding into extra columns (2026-05-30).
- Markdown renderer Node suite: 32 tests, 0 failures, including source-reference citation pill promotion, grouped `+N` source counts, and ordinary parenthesized link preservation (2026-05-30).
- Focused source-citation renderer regression: `UnifiedMarkdownRendererTests/testUnifiedDocumentInstallsSourceCitationNormalizer` plus the unified context resolver test passed; executed 2 tests, 0 failures (2026-05-30).
- Focused Scopy source-citation export smoke: generated `/tmp/scopy-source-citation-news.png` at 2160x1170 with 200% resolution and verified AP News/Reuters/华尔街日报 source-reference links render as gray ChatGPT-style pills without literal parentheses or external-link arrows (2026-05-30).
- Focused Scopy grouped source-citation export smoke: generated `/tmp/scopy-source-citation-count.png` at 2160x436 with 200% resolution and verified `AP News +1` renders as one gray source pill while the single-source citation remains a single pill (2026-05-30).
- Focused hover-preview layout-scale strict regression: `HistoryHoverPreviewPipelineTests` passed with `SWIFT_STRICT_CONCURRENCY=complete`; executed 13 tests, 0 failures, and no `HistoryHoverPreviewPipeline.swift` warning/error remained (2026-05-30).
- `make build`: BUILD SUCCEEDED (2026-05-30).
- `make test-unit`: Executed 499 tests, 1 skipped, 0 failures (2026-05-30).
- `make test-strict`: Executed 499 tests, 1 skipped, 0 failures (2026-05-30).
- `make docs-validate`: passed (2026-05-30).
- `make release-validate`: passed (2026-05-30).

## [v0.8.3] - 2026-05-30

### Markdown/Preview

- Aligns the shared preview/export Markdown HTML theme with the WACZ-extracted ChatGPT rendering model for typography, heading rhythm, paragraphs, inline code, fenced code cards, code language labels, syntax colors, blockquotes, lists, task lists, links, footnotes, horizontal rules, and tables.
- Keeps inline code nested directly inside headings on the same gray inline-code pill path as paragraphs, lists, tables, and quotes, with relative heading-aware sizing.
- Tightens the AssistantMessage-derived spacing and color contract for headings, paragraphs, lists, blockquotes, inline code, horizontal rules, and table borders.
- Keeps the Scopy table container contract aligned with responsive preview/export handoff: preview tables scroll inside the available content width, while export starts from the same table layout before applying fit-to-PNG scaling.
- Reworks task-list rendering to match the AssistantMessage source contract: no list bullets, baseline flex rows, an 8px marker/text gap, and one CSS-painted visual marker path for both generated checkbox inputs and raw `[x]` text markers in WKWebView.
- Aligns light-theme `hljs` syntax token colors with the WACZ root stylesheet instead of Scopy's earlier approximate palette.
- Removes export-prone table last-column special sizing and restores source-like 8px non-first-column start padding plus 40px last-column end padding while keeping the same preview/export table-scaling boundary.

### Markdown/Export

- Applies the same shared Markdown theme in export output and keeps normal text wrapping tied to the shared content width even when global export scale is needed for very tall PNGs.
- Verifies the existing export table metrics behavior with focused checks while keeping wide-table export as a transform applied to the preview-equivalent table layout.
- Keeps global export scale compatible with the injected export stylesheet by overriding `#content` width at the same CSS priority, while preserving the Scopy Markdown `#content-scale-shell` layout width before bitmap scaling.

### Tests

- Extended Markdown renderer unit coverage so the WACZ-aligned non-table style contract, footnote treatment, table visual contract, and existing overflow contract are asserted together.

### Tooling/Project

- Keeps resource-staging run script phases correctness-first, but avoids repeated full MarkdownPreview asset copies and unnecessary pngquant recopy work during no-op builds.

### Verification

- Focused renderer unit tests: Executed 3 tests, 0 failures (2026-05-30).
- Focused heading inline-code style regression: Executed 1 test, 0 failures (2026-05-30).
- Focused Scopy Markdown export smoke: generated `/tmp/scopy-chatgpt-style-regression.png` at 2160x2335 with 200% resolution and verified the shared heading/task-list/table visual contract (2026-05-30).
- Focused export UI global-scale regression: `ExportMarkdownPNGUITests/testExportResolution2xDoesNotLeaveBlankRightWhenGlobalScaleApplies` passed (2026-05-30).
- `make build`: BUILD SUCCEEDED (2026-05-30).
- `make test-unit`: Executed 486 tests, 1 skipped, 0 failures (2026-05-30).
- `make test-strict`: not run; this change does not touch concurrency, actors, or threading code.
- `make docs-validate`: passed (2026-05-30).
- `make release-validate`: passed (2026-05-30).

## [v0.8.2] - 2026-05-16

### Markdown/Preview

- Routes Markdown documents with safe HTML islands such as `<details>`, `<kbd>`, `<mark>`, `<sub>`, and `<sup>` through the unified renderer when the source has strong Markdown structure.
- Requires authored safe-HTML Markdown to retain Markdown signal outside safe HTML islands before bypassing rich-HTML fallback, so pure HTML containers with nested Markdown-like text stay on the conservative legacy path.
- Keeps non-safe raw HTML such as `<div>`, `<span>`, `<table>`, `<pre>`, `<code>`, and `<blockquote>` on the legacy path even when their inner text contains Markdown markers.
- Fixes safe-HTML placeholder replacement so absent placeholders are never rendered during nested fragment replacement, avoiding recursive details rendering and unrelated placeholder side effects.

### Markdown/Export

- Adds a safe-HTML Markdown export regression fixture covering headings, nested quotes, inline safe HTML, `<details>`, highlighted code, tables, footnotes, and KaTeX.
- Registers the safe-HTML export fixture in the Xcode project so clean checkout UI tests package the same resource used during local validation.
- Verifies the exported PNG is rendered content instead of the raw Markdown fallback previously captured after the legacy renderer stalled.

### Tests

- Added source-profile and renderer-facade coverage for authored Markdown containing safe HTML islands.
- Added source-profile and renderer-facade coverage proving HTML containers with nested Markdown stay on the legacy path.
- Added corpus coverage requiring safe-HTML Markdown to default to the unified renderer.
- Added lazy safe-HTML placeholder coverage so missing placeholders cannot trigger nested rendering work.

### Verification

- Markdown renderer Node test suite: 26 tests, 0 failures (2026-05-16).
- Focused renderer/profile/corpus tests: Executed 17 tests, 0 failures (2026-05-16).
- Focused safe-HTML Markdown export UI test: Executed 1 test, 0 failures (2026-05-16).
- `make build`: passed (2026-05-16).
- `make test-unit`: Executed 484 tests, 1 skipped, 0 failures (2026-05-16).
- `make test-strict`: Executed 484 tests, 1 skipped, 0 failures (2026-05-16).

## [v0.8.1] - 2026-05-16

### Markdown/Preview

- Restored syntax highlighting in the unified Markdown renderer by adding `rehype-highlight` to the sanitized unified pipeline, producing the same `hljs` token classes already styled by Scopy's preview/export theme.
- Kept highlighter auto-detection disabled so unlabeled fences, raw HTML examples, paths, shell variables, and prose-like code blocks remain literal instead of being rewritten by language guesses.
- Added language aliases for common user-facing fence labels such as `sh`, `zsh`, `js`, `ts`, `tsx`, `md`, `py`, `yml`, and Objective-C labels.

### Tests

- Added JavaScript renderer coverage for highlighted fenced code and explicit plain-text fences.
- Updated corpus expectations for shell code fences and Swift shell assertions for unified highlight-theme availability without reintroducing old `highlight.js` runtime scripts.

### Verification

- Markdown renderer Node test suite: 24 tests, 0 failures (2026-05-16).
- Focused renderer probe: `swift` fence emits `hljs language-swift`; unlabeled raw HTML and `text` fences remain unhighlighted (2026-05-16).
- `shasum -a 256 Scopy/Resources/MarkdownPreview/contrib/scopy-unified-renderer.iife.js`: matched `scopy-unified-renderer.iife.js.sha256` (2026-05-16).
- Focused Swift renderer/corpus tests: Executed 5 tests, 0 failures (2026-05-16).
- `make build`: passed (2026-05-16).
- `make test-unit`: Executed 478 tests, 1 skipped, 0 failures (2026-05-16).
- `make test-strict`: Executed 478 tests, 1 skipped, 0 failures (2026-05-16).
- Focused Markdown preview/export UI coverage: Executed 2 tests, 0 failures (2026-05-16).
- `make docs-validate`: Docs OK: v0.8.1 (2026-05-16).
- `make release-validate`: OK: v0.8.1 (2026-05-16).

## [v0.8.0] - 2026-05-16

### Markdown/Preview

- Hardened hover Markdown preview so the unified renderer must report successful readiness before Scopy caches or presents rendered Markdown.
- Fixed the unified sanitizer to preserve trusted `plugin://` deep links while continuing to strip unsafe local file links.
- Added render-status liveness checks so stale hover work cannot overwrite the currently hovered row or cache a failed render as valid HTML.

### Markdown/Export

- Markdown PNG export now treats unified renderer failures as explicit prepare-layout failures instead of silently exporting raw Markdown fallback content.
- Export diagnostics now include the renderer success/error state, making preview/export failures traceable to the unified renderer contract.

### Tests

- Added unit coverage for hover-preview liveness policy, long authored Chinese Markdown detection, renderer sanitizer behavior, and unified-renderer failure states.
- Added UI coverage requiring Markdown preview popovers to reach the rendered status before assertions, including a long text Markdown fixture.

### Verification

- `git diff --check`: passed (2026-05-16).
- Markdown renderer Node test suite: 22 tests, 0 failures (2026-05-16).
- `make build`: passed (2026-05-16).
- `make test-unit`: Executed 478 tests, 1 skipped, 0 failures (2026-05-16).
- `make test-strict`: Executed 478 tests, 1 skipped, 0 failures (2026-05-16).
- Focused Markdown preview UI coverage passed for Markdown file and long Markdown text popovers (2026-05-16).
- Focused Markdown export UI coverage generated a PNG export artifact (2026-05-16).
- `make release`: release build passed (2026-05-16).
- `make docs-validate`: Docs OK: v0.8.0 (2026-05-16).
- `make release-validate`: OK: v0.8.0 (2026-05-16).

## [v0.7.9] - 2026-05-09

### UX

- Restored independent search-focus and row-selection behavior: focusing the search field no longer clears selection or suppresses hover-driven row selection.
- Updated UI coverage so hovering a row while the search field is focused must still produce the selected row state.

### Tests

- Removed the obsolete unit coverage for search-focus-driven selection clearing.
- Kept the AppDelegate Codex `Control+V` shortcut assertion out of the TSan host bundle because `ScopyTSanTests` intentionally excludes `AppDelegate.swift`.

### Verification

- `git diff --check`: passed (2026-05-09).
- Focused unit coverage for panel reopen policy passed (2026-05-09).
- Focused UI coverage for search-focus hover selection passed (2026-05-09).
- `make build`: passed (2026-05-09).
- `make test-unit`: Executed 438 tests, 1 skipped, 0 failures (2026-05-09).
- `make test-strict`: Executed 438 tests, 1 skipped, 0 failures (2026-05-09).
- `make docs-validate`: Docs OK: v0.7.9 (2026-05-09).
- `make release-validate`: OK: v0.7.9 (2026-05-09).

## [v0.7.8] - 2026-05-08

### History/Actions

- History loading now fetches pinned items separately from recent unpinned items, so pinned rows no longer consume the `initialPageSize` recent-page budget.
- Recent unpinned pagination keeps a 50-item initial page and uses 500-item load-more pages, with offsets based on the loaded unpinned count.
- Image and file history rows now share a service-backed file URL resolver for system actions, keeping views out of persistence details.

### Fix/Sharing

- Send via AirDrop is available for every image row: file-backed images use their original file URL, and inline/stored images generate a temporary PNG when no original file exists.
- File rows still expose AirDrop and Open Containing Folder when real local files exist; Open Containing Folder intentionally ignores temporary AirDrop PNGs.
- Non-file text, RTF, HTML, and other rows do not expose file-system actions.

### Fix/Codex

- Paste-optimized for Codex now copies the optimized payload, closes the panel, and sends `Control+V` instead of `Command+V`.

### UX

- Reopening the panel after the stale-search interval clears old search text, while quick toggles preserve the active search.
- Focusing the search field clears row selection and prevents hover from immediately reselecting a row.

### Verification

- `make build`: passed (2026-05-08).
- `make test-unit`: Executed 439 tests, 1 skipped, 0 failures (2026-05-08).
- `make test-strict`: Executed 439 tests, 1 skipped, 0 failures (2026-05-08).
- Focused UI coverage passed for storage-backed image AirDrop/Open Folder, inline-image AirDrop without Open Folder, and file AirDrop/Open Folder context menus (2026-05-08).
- Focused unit coverage passed for inline image `fileURLs(itemID:)` temporary PNG generation (2026-05-08).

## [v0.7.7] - 2026-05-07

### Architecture/Frontend

- Hover preview preparation now routes text, Markdown file, image, and file preview planning through `HistoryHoverPreviewPipeline`, keeping row views focused on rendering, state application, and popover presentation.
- Hover preview profile smoke runs can opt into dedicated hover scenarios with `scripts/perf-frontend-profile.sh --include-hover`, requiring Markdown render and image decode hover buckets instead of treating scroll-only evidence as preview evidence.

### Fix/Search

- Exact search planning and execution now share `SearchPlanner.normalizedExactQuery(_:)`, so whitespace-only and whitespace-padded exact queries use the same trimmed intent for recent-only versus complete-history behavior.

### Storage/Tooling

- Storage cleanup paths now execute repository delete plans through a shared `applyDeletePlan` adapter, keeping database row deletion and external payload cleanup aligned across count, age, size, image-only, and external-storage cleanup.
- Added `scripts/quality/record-gate-result.py` and `make quality-manifest-self-test` for recording quality gate evidence into JSON and Markdown manifests without replacing existing build/test commands.

### Infra/Trellis

- Archived Trellis task context manifests now rewrite task-local `implement.jsonl` and `check.jsonl` file entries to the archived task directory, keeping PRD and research context paths valid after archival.

### Verification

- Quality evidence manifests passed for the quality manifest module, Storage DeletePlan executor, hover profile gate, HistoryHoverPreviewPipeline, and SearchExactQueryNormalization slices (2026-05-07).
- `make build`: passed for the final architecture slice (2026-05-07).
- `make test-unit`: passed for the final architecture slice (2026-05-07).
- `make test-strict`: passed for the final architecture slice (2026-05-07).
- Focused StorageService, HistoryHoverPreviewPipeline, hover harness, SearchPlanner, and SearchService regression tests passed for their respective slices (2026-05-07).
- `make test-snapshot-perf-release`: passed for Storage DeletePlan and SearchExactQueryNormalization slices (2026-05-07).
- `scripts/perf-frontend-profile.sh --include-hover`: passed hover profile smoke for hover-preview scenarios (2026-05-07).
- `.trellis/scripts/tests/test_task_archive_context_paths.py`: added regression coverage for archived task context path rewriting (2026-05-07).

## [v0.7.6] - 2026-05-07

### Architecture/Frontend

- History rows now build row-ready display data through `HistoryItemRowDescriptor`, keeping title, metadata, thumbnail request, and row metric boundaries in the Presentation layer.
- Visible row thumbnail loading now routes cache-hit checks, cache-miss priority, scroll-settle waits, cancellation, and path-tagged commit results through `HistoryRowThumbnailLifecycleScheduler`.
- Image and file thumbnail rows use the scheduler-owned production cache facade for render-time cache reads while keeping SwiftUI `@State` and `.task(id:)` cancellation in the row views.

### Infra/Trellis

- Codex, Claude, and Cursor Trellis hooks and exact agents now treat an explicit `TASK_DIR` with an existing `prd.md` as authoritative, even when isolated local task state reports no current task.
- Trellis meta docs and workflow guidance now document the TASK_DIR-first subagent contract and the requirement to use exact `trellis-research`, `trellis-implement`, and `trellis-check` agents for authoritative task work.

### Perf/Profiling

- `scripts/perf-frontend-profile.sh` now terminates the Scopy app bundle and leftover `Scopy` executable processes before the first run, between baseline/current variants, and on exit.
- Frontend quality guidance now records that failed profile runs without a generated summary file are not performance evidence.

### Verification

- `make build`: passed (2026-05-07)
- `make test-unit`: Executed 413 tests, 1 skipped, 0 failures (2026-05-07)
- `make test-strict`: Executed 413 tests, 1 skipped, 0 failures (2026-05-07)
- Focused scheduler, thumbnail pipeline, interaction coordinator, and scroll tests: 23 tests, 0 failures (2026-05-07)
- `xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyUITests/HistoryListUITests/testHistoryListExists`: passed (2026-05-07)
- `make perf-frontend-profile`: generated `logs/perf-frontend-profile-2026-05-07_03-18-32/frontend-scroll-profile-summary.md` (2026-05-07)
- `make perf-frontend-profile-standard`: generated `logs/perf-frontend-profile-2026-05-07_03-22-16/frontend-scroll-profile-summary.md` (2026-05-07)

## [v0.7.5] - 2026-04-30

### Perf/Internal

- History row presentation now reuses a single display-text derivation for title and metadata, and file entries share one path summary across both fields.
- File preview metadata, Markdown-export capability checks, and thumbnail eligibility now share cached preview summaries instead of reparsing clipboard file paths on every hot path.
- Full-index fuzzy search now caches a bounded first-page top-K prefix as well as deep pages, so the immediate next page can reuse the first scan without changing result ordering.
- Settings updates now use `SettingsPatch` delta checks to avoid no-op history reloads, storage cleanup, and thumbnail cache clears when unrelated preferences change.

### Verification

- `make build`: BUILD SUCCEEDED（2026-04-30）
- `make test-unit`: Executed 379 tests, 1 skipped, 0 failures（2026-04-30）
- `make test-strict`: Executed 379 tests, 1 skipped, 0 failures（2026-04-30）
- `make test-tsan`: skipped locally because macOS 26.5 (25F5058e) with Xcode 26.2 (17C52) hits the known Apple hosted TSan runtime crash guard（2026-04-30）
- `make test-snapshot-perf-release`: cmd p95 0.289ms <= 50ms；cm p95 9.187ms <= 20ms（2026-04-30）
- `bash scripts/perf-audit.sh --skip-tests --bench-db perf-db/clipboard.db --bench-metrics --out logs/perf-audit-perf-opt-2026-04-30_23-19-00`: full fuzzy `abc` p95 0.490ms and `cmd` p95 0.884ms; counters include `fuzzy_sorted_matches_cache_store_count=2051`（2026-04-30）
- `make perf-frontend-profile-standard`: generated `logs/perf-frontend-profile-2026-04-30_23-26-29/frontend-scroll-profile-summary.md`（2026-04-30）
- `make perf-unified-table`: generated `logs/perf-unified-2026-04-30_23-29-33.md` using `v0.7.4` backend baseline, current backend audit, and the standard frontend summary（2026-04-30）

## [v0.7.4] - 2026-04-30

### Perf/Frontend

- History rows now prewarm presentation-only derived values for Markdown export capability and file preview metadata, reducing repeated row-time parsing without changing copy, preview, export, or selection behavior.
- Row rendering now records `swiftui.row_body_ms`, `swiftui.row_equatable_ms`, and `row.display_model_ms`, and the row equality key includes the content fields that affect visible output.
- Scroll interaction now suppresses hover work and animation churn while scrolling, then restores the existing hover/preview behavior after scrolling settles.
- Image and file thumbnails now use scroll-aware lower-priority decode work, in-flight decode dedupe, bounded decode concurrency, and delayed main-actor image commits while scrolling.

### Observability

- Frontend profile output now includes automated scroll capture, active scrolling frame/drop metrics, main RunLoop active metrics, long-frame attribution, main-thread coverage, accessibility tree snapshots, and XCTest accessibility query timing.
- `make perf-frontend-profile-full` now produces release-grade scroll evidence across accessibility, mixed, and text-biased real snapshot scenarios.
- `make perf-unified-table` now includes the new frontend scroll, row, thumbnail, accessibility, and long-frame attribution metrics alongside backend warm-load/search metrics.

### Verification

- `make build`：BUILD SUCCEEDED（2026-04-30；pre-tag build injected nearest reachable `v0.7.3` as expected）
- `make test-unit`：Executed 374 tests, 1 skipped, 0 failures（2026-04-30）
- `make test-strict`：Executed 374 tests, 1 skipped, 0 failures（2026-04-30）
- `make test-tsan`：skipped locally because macOS 26.5 (25F5058e) with Xcode 26.2 (17C52) hits the known Apple hosted TSan runtime crash guard（2026-04-30）
- `make test-snapshot-perf-release`：cmd p95 0.249ms <= 50ms；cm p95 5.814ms <= 20ms（2026-04-30）
- `make perf-search-warm-load`：warm-load 192.177ms；peak RSS 220.66MB；reason `disk_cache_hit`；DB 6421 items / 148647936 bytes（2026-04-30）
- `make perf-frontend-profile-full`：3 repeats x 10s；active frame p95 41.667ms across real snapshot scenarios；row body p95 0.408-0.507ms；display model p95 1.050-1.291ms（2026-04-30）
- `make perf-unified-table`：generated `logs/perf-unified-2026-04-30_20-30-30.md` using backend `v0.7.3` baseline, current backend audit, and full frontend summary（2026-04-30）

## [v0.7.3] - 2026-04-26

### Markdown/Export

- Tall Markdown/HTML PNG export now bypasses multi-page PDF rasterization and uses the tiled snapshot path, preventing long notes from rendering with a large blank upper region.

### Markdown/Preview

- Math and safe-HTML placeholders now use salted per-document tokens and literal restoration, preventing user text that looks like an internal placeholder from being rewritten.
- Same-document fragment link activation is now allowed for preview footnotes and anchors, while HTTP/HTTPS, targetless, and cross-document activations remain blocked.
- Safe HTML fallback extraction now preserves multiple `<details>` blocks in order instead of drifting when earlier fallback text changes length.

### Build/Release

- Release workflow cask update steps now pass `version` and `sha256` into the Python updater explicitly, preventing post-release cask sync jobs from failing with missing shell variables.
- Auto-tag workflow now skips post-release docs/cask commits when the release metadata tag already exists on an earlier release commit, avoiding false retag failures.
- CI now reports build, unit, and strict-concurrency gates as separate jobs with uploaded logs, and the progressive prefilter tests use explicit refine delays to avoid hosted-runner timing flakes.
- Clipboard monitor restart replay and stale-search tests now wait for real test signals before advancing, avoiding hosted strict-concurrency timing flakes.
- Unit tests now declare an explicit `Scopy` app-module dependency, matching the existing `@testable import Scopy` usage under hosted Xcode 16 runners.
- Hosted TSan now builds the `Scopy` app module before compiling the TSan test bundle, keeping `@testable import Scopy` available under the dedicated test-host scheme.
- Local `make test-tsan` now skips the known-bad `macOS 26.x + Xcode 26.2 (17C52)` hosted runtime combination while keeping Hosted TSan CI on `macos-15`.
- Repository cask metadata was synced to `v0.7.2` after release publication.

## [v0.7.2] - 2026-04-24

### Fix/Concurrency

- `HistoryViewModel.load()` now guards each awaited writeback with the current search version, cancellation state, and unfiltered-list state, so stale recent-list loads no longer overwrite newer search results or loading state.

### Fix/Thumbnails

- Thumbnail settings changes now invalidate the in-memory thumbnail index before and after disk cache reset, and indexed thumbnail paths are rechecked on disk before being returned.
- `StorageService.clearThumbnailCache()` now waits for the thumbnail directory to be removed and recreated before returning, making settings-driven cache resets deterministic.

### Markdown/Preview

- Added CJK asterisk-emphasis normalization so cases like `**重要：**请注意` and `这是**《重点》**内容` render as strong emphasis in preview/export while inline code and fenced code stay untouched.
- Added focused renderer coverage for CJK emphasis normalization using the bundled local `markdown-it` runtime.

### Build/Versioning

- `scripts/version.sh` now falls back to the nearest reachable release tag instead of the highest version-sorted merged tag, so post-release commits after `v0.7.1` no longer build as older `0.64` binaries.
- `scripts/build-release.sh` now uses `scripts/version.sh --tag` as its single tag resolver and refuses packaging when the resolved marketing version disagrees with the HEAD release tag.

### Verification

- make build：BUILD SUCCEEDED（2026-04-24）
- make test-unit：Executed 367 tests, 1 skipped, 0 failures（2026-04-24）
- make test-strict：Executed 367 tests, 1 skipped, 0 failures（2026-04-24）
- xcodebuild test -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyTests/ConcurrencyTests/testLoadDoesNotOverwriteNewerSearchResults -only-testing:ScopyTests/StorageServiceTests/testClearThumbnailCacheWaitsForDirectoryReset -only-testing:ScopyTests/StorageServiceTests/testThumbnailCacheIndexDropsMissingIndexedPath：passed（2026-04-24）
- xcodebuild test -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyTests/KaTeXRenderToStringTests/testCJKEmphasisNormalizerFixesTrailingPunctuationAdjacentToCJKText -only-testing:ScopyTests/KaTeXRenderToStringTests/testCJKEmphasisNormalizerFixesBracketWrappedStrongAdjacentToCJKText -only-testing:ScopyTests/KaTeXRenderToStringTests/testCJKEmphasisNormalizerSkipsInlineCodeAndFencedCode：passed（2026-04-24）
- scripts/version.sh temp-repo resolver smoke：malformed `v0foo` and legacy `v0.18.1` ignored, valid `v0.7.1` resolved（2026-04-24）
- make docs-validate：passed（2026-04-24）
- make release-validate：passed（2026-04-24）

## [v0.7.1] - 2026-03-26

### Markdown/Footnotes

- `MathNormalizer` no longer mistakes markdown footnote syntax like `[^1]` and `[^1]: ...` for loose math, so release builds and exports preserve real footnote parsing.
- Footnote references now render as blue superscript digits instead of plain bracket text, and the footnote renderer emits numeric captions directly to keep preview and export output aligned.

### Markdown/Export

- Markdown export no longer depends on external highlight theme timing alone; inline highlight token colors now keep code blocks colored in release builds and PNG output.
- Export readiness checks now tolerate HTML-only harnesses while still waiting for markdown render completion when available, reducing false-zero height measurements in export preparation.

### Verification

- make build：BUILD SUCCEEDED（2026-03-26）
- make test-unit：Executed 361 tests, 1 skipped, 0 failures（2026-03-26）
- make test-strict：Executed 361 tests, 1 skipped, 0 failures（2026-03-26）
- xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyTests/MarkdownMathRenderingTests/testMathNormalizerPreservesMarkdownFootnoteSyntax -only-testing:ScopyTests/KaTeXRenderToStringTests/testMarkdownRendererHighlightsFootnoteRefsAndExposesRenderReadyState -only-testing:ScopyUITests/ExportMarkdownPNGUITests/testAutoExportMarkdownFixtureRendersStandardCase：passed（2026-03-26）
- make docs-validate：passed（2026-03-26）
- make release-validate：passed（2026-03-26）

## [v0.7.0] - 2026-03-26

### Markdown/Preview

- Markdown preview and PNG export now share a single feature-set driven renderer with `CommonMark + GFM + footnotes + math`, local `highlight.js`, and a safe HTML subset for `details/summary`, `u`, `kbd`, `mark`, `sub`, and `sup`.
- GFM task lists are rendered by a local runtime instead of a remote/runtime dependency; autolink literals, tables, strikethrough, definition lists, footnotes, and math now ship as first-class supported syntax.
- Preview navigation policy is centralized so `http/https`, `target=_blank`, and `linkActivated` remain blocked while in-document safe navigation stays allowed.

### Export/Long Content

- Markdown export now aligns layout width with preview, uses a light high-contrast surface for readability, and preserves code-block readability with preview horizontal scroll plus export-only wrap for overwide code.
- Ultra-tall export paths gained stronger height reconciliation, tile interval stitching, and top/middle/bottom regression coverage to reduce clipping, blank seams, and missing leading content in long PNG exports.
- Forced PDF export now preflights real PDF page-box raster size and can shrink export scale inside the PDF branch itself, avoiding the historical viewport-vs-page-box mismatch captured by `SCOPY_EXPORT_PDF_GLOBAL_SCALE_MISMATCH`.

### Verification

- make build：BUILD SUCCEEDED（2026-03-26）
- make test-unit：Executed 359 tests, 1 skipped, 0 failures（2026-03-26）
- make test-strict：Executed 359 tests, 1 skipped, 0 failures（2026-03-26）
- xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyUITests/ExportMarkdownPNGUITests：Executed 20 tests, 0 failures（2026-03-26）
- xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyUITests/HistoryItemViewUITests：Executed 4 tests, 0 failures（2026-03-26）
- make docs-validate：passed（2026-03-26）
- make release-validate：passed（2026-03-26）

## [v0.64] - 2026-03-25

### Perf/Search

- full-index warm-load 的磁盘缓存路径补上 sidecar metadata preflight、failure reason 归因和更轻的 payload decode；warm-load 从上一轮基线 3049.715ms 收敛到 612.389ms，reason 固化为 disk_cache_hit。
- SearchEngineImpl 内部新增 full-index builder、disk-cache codec、warm-load metrics 边界，保留现有 Exact <= 2 recent-only、Regex recent-only、Fuzzy/Fuzzy+ staged-refine 和 SearchCoverage 契约不变。
- staged-refine 的后台 full-index build 改成按查询会话去重且可取消，避免查询切换或清空后继续做无意义的 warm-load 成本。

### Refactor/Preview

- HistoryItemView 的 hover、popover、dismiss 生命周期抽到 HistoryItemPreviewCoordinator，统一 image、text、file preview 的 observer、token 与 task 清理。
- 修复 UITest tap-open preview 场景下滚动不关闭的真实回归，保证 scroll dismiss、hover exit、system dismiss 三条路径的最终状态一致。
- HistoryItemRowController 移除多余 preview 状态持有，row 层继续只保留布局与轻量交互入口。

### Infra/Observability

- 新增 AsyncPermitPool，收口文件大小计算与缩略图生成的 permit/waiter 队列实现。
- 新增 BestEffortFileOps，为 ClipboardService、ClipboardMonitor、StorageService 里的 cleanup、restore、pending payload 辅助路径补可检索日志上下文。
- Tools/ScopyBench 和 scripts/perf-search-warm-load.sh 现在会稳定输出 phase、counter、reason 证据，便于直接定位 warm-load 是 cache hit 还是 fallback rebuild。

### Verification

- make test-unit：Executed 349 tests, 1 skipped, 0 failures（2026-03-25）
- make test-strict：Executed 349 tests, 1 skipped, 0 failures（2026-03-25）
- xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyTests/FullIndexDiskCacheHardeningTests：Executed 7 tests, 0 failures（2026-03-25）
- xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyUITests/HistoryItemViewUITests：Executed 4 tests, 0 failures（2026-03-25）
- xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyUITests/HistoryListUITests/testHoverPreviewDismissesOnScroll：passed（2026-03-25）
- make perf-search-warm-load：warm-load=612.389ms、peak RSS=219.05MB、reason=disk_cache_hit（2026-03-25）
- make build：BUILD SUCCEEDED（2026-03-25）
- make docs-validate：passed（2026-03-25）
- make release-validate：passed（2026-03-25）

## [v0.60.3] - 2026-03-13

### Fix/Clipboard

- 为图片历史项增加显式的 “Paste-optimized for Codex” 动作；普通历史回放继续保持标准 PNG 语义，仅显式优化路径才会给窄读取链路补兼容表示。
- 普通图片历史回放和 Codex 优化回放的边界拆开，避免为了单一目标应用破坏日常回放语义。

### Fix/Export

- Markdown/LaTeX 导出 PNG 的默认高度预算提升到原始值的 10 倍；导出宽度与布局逻辑保持不变，减少超长内容触发 `exportLimitExceeded` 的概率。
- 超长导出在必要时改走 file-backed tiled snapshot，并对极长内容跳过脆弱的 PDF 路径。
- 修复 tiled snapshot 在最后一片被 WebKit clamp 后仍从视口顶部取图，导致底部轻微截断的问题；现在会按实际 scroll 偏移截取最后一片。

### Fix/Preview

- 超长图片 preview 不再因为超大固定高度布局而白屏。
- 超长图片 preview 的降采样策略放宽：不再围绕超过原图宽度的目标做预算，并提高长边/总像素阈值，减少超长图预览发糊。

### Verification

- `make build`：BUILD SUCCEEDED（2026-03-13）
- `make test-unit`：Executed 300 tests, 1 skipped, 0 failures（2026-03-13）
- `make test-strict`：Executed 300 tests, 1 skipped, 0 failures（2026-03-13）
- `xcodebuild test -project Scopy.xcodeproj -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyUITests/ExportMarkdownPNGUITests/testAutoExportTallContentKeepsBottomContentVisible`：passed（2026-03-13）
- `make docs-validate`：passed（2026-03-13）
- `make release-validate`：passed（2026-03-13）

## [v0.60.2] - 2026-03-07

### Fix/Clipboard

- 历史图片回放不再为了兼容 Codex 直接重写 palette PNG：标准 PNG 保留原始 `public.png` bytes；高风险 palette/indexed PNG 保留原始 `public.png`，并额外补一份 rasterized `public.tiff` fallback 给窄读取链路使用。
- 修复“图片先进历史后再回放给 Codex 失败”的边界，同时保留普通应用对原始 PNG 表示的可见性，避免“刚复制立即粘贴”和“从历史回放粘贴”在 PNG bytes 上被无差别改写。
- 文件回放语义继续收紧在正确边界：临时/误分类图片文件 URL 回放为图片；普通 Finder 图片文件和普通文本文件仍按 file URL 回放，不被错误降级成图片复制。

### Tooling/Test

- `project.yml` 排除 `ScopyTests/Fixtures/**`，避免 `xcodegen` / `make build` 把回归 fixture 和说明文件重新加入测试资源阶段，保证 release 验证后工作树保持干净。
- 新增安全真实截图 fixture `ScopyTests/Fixtures/history-replay-real-screenshot-paletted.png`，锁定 Codex/macOS 剪贴板回放回归；同时补充 `ClipboardMonitorTests`、`ClipboardServiceCopyToClipboardTests`、`MarkdownExportServiceTests` 覆盖历史图片回放、临时图片文件 URL、旧类型清理等边界。

### Verification

- `make build`：BUILD SUCCEEDED（2026-03-07）
- `make test-unit`：Executed 290 tests, 1 skipped, 0 failures（2026-03-07）
- `make test-strict`：Executed 290 tests, 1 skipped, 0 failures（2026-03-07）
- `make docs-validate`：passed（2026-03-07）
- `make release-validate`：passed（2026-03-07）


## [v0.60.1] - 2026-02-28

### Perf/Backend

- Cleanup 组合路径优化：count-plan 释放空间估算改为 DB 聚合（`sumExternalBytes(ids:)`），移除 10k 清理场景下逐文件 `stat` 扫描。
- Cleanup 组合路径去重修复：`planCleanupExternalStorage(..., excludingIDs:)` 排除已选 count-plan，减少重复规划与二次清理。
- Makefile release perf 门禁修复：`test-snapshot-perf-release` 对 p95 解析做数值校验，避免解析失败假绿。

### Perf/Frontend

- 新增真实场景 UI profile 基准链路：`make perf-frontend-profile`（snapshot DB、accessibility/mixed/text-bias、baseline/current 对照）。
- 前端 profile 分层：`make perf-frontend-profile`（smoke，默认）/ `make perf-frontend-profile-standard`（提交前）/ `make perf-frontend-profile-full`（发布前）。
- 新增前后端统一同表：`make perf-unified-table`（合并 backend perf-audit 与 frontend profile）。
- UI profile 滚动驱动稳定性修复：改为窗口坐标拖拽，规避 AX 失效导致的偶发用例失败。
- UI profile 在权限缺失时给出明确提示（Automation/Accessibility），减少排障时间。

### Tooling/Project

- `project.yml` 相关脚本阶段设置 `basedOnDependencyAnalysis: false`，确保资源 staging 与权限修复不被增量构建漏执行。

### Verification

- `make build`：BUILD SUCCEEDED（2026-02-28）
- `make test-unit`：Executed 276 tests, 1 skipped, 0 failures（2026-02-28）
- `make test-strict`：Executed 276 tests, 1 skipped, 0 failures（2026-02-28）
- `make test-perf-heavy`：Executed 25 tests, 0 failures；`External Cleanup Performance (10k items): 1170.10ms`（2026-02-28）
- `make test-snapshot-perf-release`：cmd p95=0.115ms（target 50）、cm p95=5.274ms（target 20）（2026-02-28）
- 前端 profile（smoke）产物：`logs/perf-frontend-profile-2026-02-28_19-38-53`（2026-02-28）

## [v0.60] - 2026-01-30

### Refactor/Settings

- 设置保存改为“字段级 patch merge 到 latest”后再写回，避免并发更新时被旧快照覆盖（hotkey 字段保持“录制后立即生效 + 独立持久化”，不会走 Save/Cancel 事务）。
- 修复设置页 `恢复默认` 与 hotkey 独立持久化语义不一致导致的 UI 误导（Reset 会保留当前 hotkey）。

### Fix/Storage

- 删除路径改为 DB-first：DB 删除成功后再 best-effort 删除外部文件；并将批量文件删除改为有界并发，避免 I/O 风暴与主线程卡顿。
- 强化 `storageRef` 校验：拒绝越界/目录/软链接；并让单条删除的 `storageRef` 读取与行删除在同一事务内完成，减少极端竞态孤儿文件窗口。
- 新增确定性回归：DB busy 时不应删除外部文件。

### Fix/HotKey

- `currentHotKeyID` lock-isolated，并在进入共享状态锁前 snapshot，降低潜在 data race/锁顺序风险。

### Fix/Concurrency

- 移除 `nonisolated(unsafe)` timer 存储热点，改为显式锁盒子托管，提升 Strict Concurrency/TSan 稳定性。

### Tooling/CI

- 新增 CI（build + unit + strict），并对齐 `project.yml` 的 Xcode 基线为 16.0。

### Test

- `make build`：**BUILD SUCCEEDED**（2026-01-30）
- `make test-unit`：Executed 276 tests, 1 skipped, 0 failures（2026-01-30）
- `make test-strict`：Executed 276 tests, 1 skipped, 0 failures（2026-01-30）
- `make test-tsan`：Executed 266 tests, 1 skipped, 0 failures（2026-01-30）
- `make test-perf`：Executed 25 tests, 7 skipped, 0 failures（2026-01-30）

## [v0.59.fix3] - 2026-01-29

### Perf/Search

- `computeCorpusMetrics` 刷新从“时间驱动”改为“仅 stale/force 刷新”，消除周期性 O(n) 聚合抖动（保持搜索语义不变）。
- 短词（≤2 chars）候选分页：用 top‑K heap 取 `offset+limit+1` 替代全量排序，避免 O(k log k)（保持排序 comparator 不变），并新增深分页一致性回归测试。

### Perf/UI

- hover Markdown 渲染移出 MainActor，减少滚动/hover 卡顿。
- 滚动期间缩略图 decode 降优先级，减少主线程竞争。

### Infra/SQLite

- DB user_version bump 到 `6`：在 `scopy_meta` 增量维护 `item_count/unpinned_count/total_size_bytes` 并通过 trigger 保持精确一致；统计读侧从 O(n) 收敛到 O(1)（旧库自动 fallback 到原 SQL）。
- 新增索引 `idx_recent_order` / `idx_app_last_used`，降低常见排序与 recent apps 分组查询的常数开销（语义不变）。

### Tooling/Perf

- 修复 `scripts/perf-audit.sh` 在 `set -u` 下空数组展开崩溃，便于稳定输出基准日志。

### Test

- `make build`：**BUILD SUCCEEDED**（2026-01-29）
- `make test-unit`：Executed 272 tests, 1 skipped, 0 failures（2026-01-29）
- `make test-strict`：Executed 272 tests, 1 skipped, 0 failures（2026-01-29）
- `make test-tsan`：Executed 262 tests, 1 skipped, 0 failures（2026-01-29）
- `make test-perf`：Executed 25 tests, 7 skipped, 0 failures（2026-01-29）

## [v0.59.fix2] - 2026-01-27

### Tooling/Test

- 修复 `make test*` 系列目标的“假绿”：为所有 `xcodebuild … | tee …` pipeline 启用 `pipefail`，确保测试失败会正确让 `make` 返回非 0。

### Fix/Swift 6 Concurrency

- 收敛 Swift 6 Strict Concurrency 阻塞级告警：为 Markdown/WKWebView 渲染与导出路径补齐 MainActor/Sendable 语义并修正 WebKit delegate 签名，避免 Swift 6 language mode error 类诊断。
- Settings 热键录制：以有界轮询等待 Settings 持久化回写，避免跨并发边界传递非 Sendable 值导致的诊断与潜在不稳定。

### Fix/TSan

- 修复 TSan 下的测试 data race：将测试轮询 helper 迁移到 MainActor 访问 UI state，并在 `SCOPY_TSAN_TESTS` 下放宽一处性能断言，提升 `make test-tsan` 稳定性。

### Fix/AVFoundation

- 替换弃用的同步 track 属性访问：使用 `loadTracks(withMediaType:)` 与 `load(.naturalSize/.preferredTransform)` 异步加载，兼容新版 SDK 并避免主线程阻塞。

### Test

- `make build`：**BUILD SUCCEEDED**（2026-01-27）
- `make test-unit`：Executed 266 tests, 1 skipped, 0 failures（2026-01-27）
- `make test-strict`：Executed 266 tests, 1 skipped, 0 failures（2026-01-27）
- `make test-tsan`：Executed 256 tests, 1 skipped, 0 failures（2026-01-27）

## [v0.59.fix1] - 2026-01-19

### Perf/Search

- **fullIndex 磁盘缓存 hardening（best-effort）**：缓存升级到 v3（DB/WAL/SHM fingerprint + `*.sha256` 旁路校验）；校验失败自动回退 DB 重建，保证准确性优先。
- **full-history correctness 兜底（外部写入/漏回调）**：引入 `scopy_meta.mutation_seq`（commit counter）作为 change token；检测到未观测提交时丢弃内存索引并回退 SQL 扫描/重建，避免 full-history 不完整。
- **tombstone 衰退兜底**：upsert（文本/备注）产生 tombstone 同样纳入 stale 判定，达到阈值触发后台重建，避免 postings 膨胀导致 refine 逐步变慢。
- **深分页成本收敛**：deep paging 采用 bounded top-K 缓存，避免大 offset 反复扫描或无界内存增长。
- **close/pending 体验**：写盘改为后台任务 + time budget 等待；build 取消/失败也清理 pending 队列。

### DB/Migration

- 新增 `scopy_meta`（`mutation_seq` commit counter）；DB user_version bump 到 `5`。

### Test

- `make test-unit`：Executed 266 tests, 1 skipped, 0 failures（2026-01-19）
- `make test-strict`：Executed 266 tests, 1 skipped, 0 failures（2026-01-19）
- `make test-real-db`：Executed 2 tests, 0 failures（2026-01-19）

## [v0.59] - 2026-01-13

### Perf/Search

- **冷启动首次 refine（forceFullFuzzy）大幅收敛（不减搜索范围）**：prefilter 命中后后台预热 fullIndex，并新增 fullIndex 磁盘冷启动缓存（best-effort，fingerprint 校验不匹配则放弃加载）。  
  - 真实 DB 对照（`make test-real-db`，`~/Library/Application Support/Scopy/clipboard.db` ≈ 148.6MB）：prefilter ~1.30ms；prefilter+预热 refine ~16.33ms；冷启动直接 refine ~2305.90ms；磁盘缓存加载 refine ~861.03ms；缓存文件 ~38.8MB。
- **低风险热路径收敛**：query 预处理（避免 per-item 分配）、ASCII postings 快路径（减少 Character 字典开销）、statement cache LRU、`json_each` 固定 SQL shape + 保序 fetch 等，保持语义与排序一致。

### Tooling/Test

- 新增真实 DB 对照回归：验证 “prefilter+prewarm 的 refine” 与 “冷启动直接 refine” 结果集合 + 排序一致；验证磁盘缓存加载与重建结果一致。
- 新增 `make test-real-db` 入口（可选，需 `-DSCOPY_REAL_DB_TESTS`）。

### Test

- `make test-unit`：Executed 259 tests, 1 skipped, 0 failures（2026-01-13）
- `make test-strict`：Executed 259 tests, 1 skipped, 0 failures（2026-01-13）

## [v0.58.fix2] - 2026-01-12

### Perf/Search

- **2 字中文/非 ASCII 短词提速（不减搜索范围）**：`ShortQueryIndex` 新增非 ASCII UTF16 bigram postings；短词（≤2）在 index 就绪后优先走“候选集 + SQL instr 排序”路径，避免对全表执行 `instr(...)` substring 扫描；语义与排序保持一致，且候选集不会漏项（必要时仍会回退到全表扫描）。  
  - 真实 143MB / 6k+ 项快照库（`perf-db/clipboard.db`，release `ScopyBench`，warmup 20/iters 30）：`数学` avg ~10ms，P95 ~13ms（此前 ~31ms avg）。

### Test

- `make test-unit`：Executed 256 tests, 1 skipped, 0 failures（2026-01-12）
- `make test-strict`：Executed 256 tests, 1 skipped, 0 failures（2026-01-12）

## [v0.58.fix1] - 2026-01-11

### Perf/Search

- **2 字短词进一步提速**：为 ASCII 1/2 字符短词引入内存 `ShortQueryIndex`（char/bigram 稀疏 postings），用候选集快速定位并以 Swift UTF-8 bytes 扫描计算 matchPos，避免 SQLite `lower(...)`/`instr(...)` 全表扫描的高开销（覆盖不漏项，排序语义保持一致）。

### Infra/SQLite

- `SQLiteStatement.columnTextBytes(_:)`：支持零拷贝读取 UTF-8 字节，供高性能扫描使用。

### Test

- 新增短词 pinned 命中回归测试（SearchServiceTests）。
- `make test-unit`：Executed 255 tests, 1 skipped, 0 failures（2026-01-11）
- `make test-strict`：Executed 255 tests, 1 skipped, 0 failures（2026-01-11）

## [v0.58] - 2026-01-11

### Perf/Search

- **Fuzzy（ASCII 长词）大幅提速**：将 ASCII 子序列匹配从 `Character` 遍历改为 UTF16 单次扫描，显著降低 6k+ 大文本历史下的全量 fuzzy 延迟（稳定性/语义保持不变，排序仍由 score + lastUsedAt 决定）。
- **渐进式全量校准（不减搜索范围）**：长文本语料优先返回 FTS 预筛首屏，并在后台自动触发全量校准（UI 提示“正在全量校准”，排序/漏项会更新）。
- **短词（≤2）全量覆盖**：Fuzzy/Fuzzy+ 的短词不再依赖 cache-limited prefilter；在未预热全量索引时使用 SQL substring 扫描保障全量匹配，索引已存在时优先走内存索引以进一步降低延迟。

### Fix/UX

- **搜索时显示 Pinned 命中结果**：Pinned 区域不再仅在空搜索时展示；搜索状态下如有 pinned 命中会稳定显示。

### Perf/UI

- **缩略图路径判断降载**：DTO 转换避免对每条结果重复触盘检查缩略图文件；启动时异步建立 thumbnail cache 文件名索引，并在生成缩略图时增量更新索引，降低端到端搜索/滚动抖动。

### Tooling/Perf

- **真实性能基准**：新增 `make snapshot-perf-db`（从 `~/Library/Application Support/Scopy/clipboard.db` 复制最新快照到仓库目录，文件不提交）与 `make bench-snapshot-search`（release 级基准）。
- **可选端到端快照测试**：新增 `make test-snapshot-perf`（需先准备 `perf-db/clipboard.db`）。

### DB/Migration

- **可选 Trigram FTS**：在 SQLite 支持 trigram tokenizer 时创建 `clipboard_fts_trigram`（不支持则跳过，保持数据库可用）。

### Test

- `make test-unit`：Executed 254 tests, 1 skipped, 0 failures（2026-01-11）
- `make test-strict`：Executed 254 tests, 1 skipped, 0 failures（2026-01-11）

## [v0.57.fix2] - 2026-01-03

### Fix/Clipboard

- **Excel 复制单元格误识别为图片**：当剪贴板同时包含“图片预览 + Office 表格类富文本/文本”时，优先存储 HTML/RTF/文本语义，图片降级为兜底，避免历史记录变成图片并影响粘贴行为。

### Test

- `xcodebuild test -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyTests`：Executed 283 tests, 25 skipped, 0 failures（2026-01-03）

## [v0.57.fix1] - 2026-01-02

### Fix/Clipboard

- **ChatGPT 网页复制公式纯文本错乱**：当网页使用 KaTeX/MathML 渲染公式且剪贴板 `.string` 发生“拆字/换行”时，从 HTML 的 `<annotation encoding="application/x-tex">` 提取 LaTeX，并生成 `$...$`/`$$...$$` 形式的可粘贴文本。
- **RTF + HTML 共存择优**：当剪贴板同时包含 RTF/HTML 时，优先采用 HTML 提取的 TeX 纯文本（而非碎片化 plain text），避免历史内容被污染。

### Dev/Release

- **Homebrew cask 不再被同步回滚**：发布后保持 `Casks/scopy.rb` 与 release 版本/sha 一致（作为 `Suehn/homebrew-scopy` 的同步源），避免 Homebrew 长期停留在旧版本。

### Test

- `xcodebuild test -scheme Scopy -destination 'platform=macOS' -only-testing:ScopyTests`：Executed 280 tests, 25 skipped, 0 failures

> 2025 entries moved to doc/archive/changelog/2025.md.
