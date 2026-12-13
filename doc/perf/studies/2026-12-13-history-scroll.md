# History scrolling with incremental table updates

On 2026-12-13 a local Release comparison of the history panel found that long gaps accumulated deep into a continuous scroll. In the last six seconds, the mean of the four per-run P95 window-change intervals was 109.17 ms with the old list and 25.70 ms with the incremental table. In the first six seconds it was 26.33 and 26.46 ms, respectively.

## What changed

- The list publishes counts and a generation for edits that can replace previous rows. A normal page appends a suffix of IDs, inserts the corresponding AppKit range once and leaves earlier row heights and mounted SwiftUI hosts alone.
- The model stores the item and section indices for each UUID. A valid thumbnail event updates both projections and refreshes only an existing host for that UUID. A missing host is left unmounted.
- A decoded thumbnail can be displayed during scrolling. The loading task still checks cancellation and the requested path. Search retains cancellation points between chunks and replays a thumbnail that finished before a buffered row appeared.

For a pure append the application visits O(k) new IDs for a page of k items. With the 300-item bound, this is amortized constant with respect to previously loaded rows. Array growth and hash-table resizing can still cost more on a single append. The claim excludes edits that reorder old rows, full search reranking, the database and system rendering internals. The regression test in `HistoryListRowUpdateTests` records every requested suffix through 40 pages and checks the replacement path separately.

## Paired local measurement

A was the source at `f4b02358315a78b86511da319a466050ce3cebe1`. B contained all three scrolling changes. Source Release executable SHA-256 values before test re-signing were `f6cda219d74d72656bd1271259a25501e102e07d762ed33a2fb6726c7e0866ec` (A) and `60a82a96526628b319d1b8db0a60993b0352228d030b5f1745bb59ea6c6392be` (B). The final Release `eb10a93a611e433c3162c091cf44e0c511edbc5bcd6b0b15280514211a8e8bb7` also makes the startup failure copy destination explicit so the native diagnostic test can use its own pasteboard.

Apple M3 Pro, 36 GB, AC power, macOS 15.7.3 (24G419), Xcode 26.1.1. The same 480×640 foreground panel received 2,160 phased pixel-scroll events in 36 seconds at 100 px per event. Each process received a fresh copy of the same synthetic 10,675-item SQLite file (SHA-256 `7321117a36299a18f5e15d61a6696f369abf6bc6a71587042adff6ebce0a7c04`), 17 pinned items, and 1,274 cached thumbnails for 2,328 images. All runs reached 3,967 items in 13 page requests and ended with 1,442 thumbnails.

ScreenCaptureKit sampled the isolated window. A change required at least 120 sampled points in the central list area to differ by at least nine green-channel levels. Intervals use display timestamps on complete frames after trimming 100 ms at each end. These intervals measure visible content changes and cannot establish physical display FPS. The app profiler verified activity and supplied list counters.

One warm-up per side was excluded. Six A/A runs gave P95 values of 58.39–62.19 ms and 100–105 gaps above 50 ms. The target was at least a 50% reduction in gaps with equal progress. In the following ABBAABBA runs the P95 means ± sample standard deviations were **58.60 ± 0.43 ms** and **25.94 ± 0.46 ms**. Gaps above 50 ms averaged **103.25 ± 0.50** and **0**. Changing the sampling threshold to 60 or 240 points kept the same direction. Peak memory ranges overlapped.

| Run | Build | P95 (ms) | P99 (ms) | Gaps >50 ms | List bodies | Row initializations | Peak MiB |
|---:|:---:|---:|---:|---:|---:|---:|---:|
| 1 | A | 58.19 | 83.28 | 103 | 171 | 5451 | 132.75 |
| 2 | B | 25.30 | 31.40 | 0 | 14 | 3878 | 134.99 |
| 3 | B | 26.34 | 31.03 | 0 | 14 | 3878 | 129.88 |
| 4 | A | 58.52 | 75.53 | 103 | 171 | 5498 | 134.32 |
| 5 | A | 59.20 | 83.50 | 103 | 174 | 5491 | 130.50 |
| 6 | B | 26.20 | 31.90 | 0 | 14 | 3851 | 129.47 |
| 7 | B | 25.91 | 31.19 | 0 | 14 | 3847 | 126.96 |
| 8 | A | 58.48 | 83.47 | 104 | 174 | 5450 | 130.10 |

B made 3,870–3,970 height queries in total while loading 3,967 items. The table also contains two headers and a paging trigger. The mean of the per-run P95s was 3.07 ms to apply a recent page in the model and 0.33 ms inside the table update. These timers exclude the fetch and deferred drawing.

A separate ABBA check used a disk-warm, process-cold gallery of 850 synthetic color images. At 22 px/event, 60 Hz for 8 seconds, a strip through the thumbnail column had 52.34% colored samples before motion. The medians during seconds 1.5–7.8 were 0%, 53.31%, 53.29% and 0%. This measures colored area. It cannot determine individual image latency or a cache hit rate.

The test used isolated signed copies, synthetic data and injected events. The installed app stayed open and idle. The working copy was checked against the local index, and B was uncommitted. This is a local result for the combined change. It cannot assign the full improvement to one component or predict performance on other machines.
