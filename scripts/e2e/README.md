# Real-app differential verification

This driver launches production Scopy bundles directly and reads their real Accessibility trees, private pasteboards, SQLite records, and ingest artifacts. It does not use XCUITest or install an app. Coordinate an exclusive desktop-input period before running it; builds can run separately, but functional results are not performance measurements.

## Capture, quit and restart

`capture-quit-restart` captures Unicode text and Markdown through the real monitor, asserts that each committed item reaches the real list, writes an 8.65 MB deterministic text capture, waits for durable acceptance, requests normal AppKit termination, then restarts the same isolated app. It verifies content, identity, usage count, database integrity, and final spool cleanup. It records whether the large capture was still pending or already committed when quit was requested. A remaining envelope after quit is reported separately from the SQLite commit: an acknowledged receipt can make replay a no-op.

```sh
bash scripts/e2e/build-tools.sh
python3 scripts/e2e/run.py \
  --baseline /absolute/path/to/baseline/Scopy.app \
  --candidate /absolute/path/to/candidate/Scopy.app \
  --output /absolute/path/to/a/new/evidence-directory
```

Omit `--candidate` to validate the baseline and driver. Every run requires a new output directory. `result.json` reports the outcome; raw AX trees, per-stage database records, spool manifests, input fixtures, settings, build hashes, and app logs remain under each side. Fixture bodies are synthetic. Database text is represented by byte count, SHA-256 and a bounded prefix in observations; payload and envelope files remain in the isolated storage root.

`--seed /absolute/path/to/offline/storage-root` copies a complete stopped Scopy storage root to both sides. The source must already contain `.scopy-writer.lock`; the driver holds its exclusive lock while copying and refuses symlinks, absolute `storage_ref` values and references that escape the root. A legacy database with absolute payload references needs a separately prepared portable seed: copying its directory alone would retain access to the original payloads. Copying the whole directory preserves `clipboard.db`, WAL state, `content/`, `ingest/`, thumbnails and search caches. Never pass a live production root. Without a seed, both sides start with the same empty storage state and empty home caches.

`--scenario crash-kill9` captures Unicode text and an 8.65 MB durable payload, waits for durable acceptance, terminates the app with `SIGKILL` (`kill -9`), and restarts it to verify D1 crash-recovery exact-once convergence, database integrity, and clean spool state.

`--scenario live-large-recopy` keeps the app running after an 8,650,772-byte capture. It pins a different preview, filters that item out of the list, deletes the large row into the Undo window, and recopies the same large input within that window. The row must retain its identity, increment usage once, cancel pending deletion and survive the old timer. Recent/search results must converge; Clear All then removes the off-list preview, and Quit/restart must keep history empty. On a candidate whose journal has an 8 MiB bound, the input's size and the journal's atomic trimming rule establish the gap path by inference. The driver records live UI and database outcomes directly; it does not claim an unavailable runtime gap counter.

## Interaction matrix

The `interaction` scenario starts empty and captures eight synthetic inputs across text, HTML, RTF, image and file records. It checks deduplication, all four search modes, type and app filters, arrow selection, Enter and Command-1 copy, the isolated global hotkey, pin/unpin, deletion and undo, settings Cancel/Save, a searchable file note, hover-to-pinned preview transfer, scrolling and pagination order, and deletion committed by normal Quit and restart.

```sh
python3 scripts/e2e/run.py --scenario interaction \
  --baseline /absolute/path/to/baseline/Scopy.app \
  --candidate /absolute/path/to/candidate/Scopy.app \
  --output /absolute/path/to/a/new/interaction-directory
```

For driver diagnosis, `--checks settings file_note preview paging delete_quit` runs only those checks after preparing the synthetic captures. A successful subset is `passed-scoped`; it does not pass the complete matrix. Each side's `checks.json` distinguishes passed, blocked, not-run and not-requested checks. Observation timeouts carry the `unobserved-postcondition` category: they require diagnosis, rather than establishing a product regression.

Menu actions wait for the real menu and its completion. Search replacement first establishes keyboard focus, observes Command-A selection and clearing, then types the new query. Physical clicks use system-wide Accessibility hit-testing to confirm the recipient PID; a transparent system window's bounding rectangle alone is not an input recipient. Keys require the isolated app to be foreground, except for its validated fixed global test hotkey. Clipboard copy waits for both a new change count and the expected representation, since clearing and writing are separate pasteboard operations.

## Markdown PNG comparison

The exporter uses the real app's existing `--uitesting` auto-export entry point with a separate private export pasteboard. It defaults to `user_markdown_stress.md` and `chatgpt_rich_copy_sample.md` at 100% resolution. Each output must match the PNG on its private pasteboard, then the two versions must produce byte-identical files.

```sh
python3 scripts/e2e/export.py \
  --baseline /absolute/path/to/baseline/Scopy.app \
  --candidate /absolute/path/to/candidate/Scopy.app \
  --output /absolute/path/to/a/new/export-directory
```

`--fixture` and `--resolution` may be repeated for a specifically required comparison. A byte difference fails for pixel comparison and review; dimensions alone are not equivalence. PNG and lifecycle outcomes are reported independently.

Each export records the app's existing `export` log category, stage transitions, observed snapshot/tiled/PDF route and PNG IHDR color type. `--expect-route snapshot|tiled|pdf` makes that route a required observation. The short `resolution_scale.md` fixture covers a single snapshot at 100% and PDF rasterization at 200%; `user_markdown_stress.md` covers long tiled output at 100%.

`--pngquant` enables the bundled compressor through the existing UI-test setting. `--expect-color palette` requires both a palette PNG and the app's successful-pngquant log. `--expect-color true-color` requires RGB/RGBA output. To claim that rich artwork deliberately bypassed quantization, pair `chatgpt_rich_surfaces.md` with a successful ordinary-fixture pngquant control; a true-color image alone cannot distinguish bypass from compressor failure.

`run.py --scenario cancel-export` uses the existing `--uitesting` ContentView window with the real backend. It captures the long Markdown fixture, waits for a rendered hover preview, pins it, cancels while the production UI reports tiled capture, and exports again from that preview. The first export must leave the private pasteboard unchanged; the replacement must commit exactly once and match its PNG dump. Both sides then compare the final PNG. This scene uses a regular test window because the existing private export-pasteboard override is available only under `--uitesting`; it does not establish floating-panel behavior, which belongs to `interaction`.

## Isolation

- Each run copies the bundles and gives them one new `com.scopy.e2e.<random>` identity, reused sequentially across sides. The source bundles stay untouched. Staging changes only bundle identity, automatic-updater settings and the outer ad-hoc signature; embedded frameworks remain unchanged. Source and staged executable hashes are recorded.
- `CFFIXED_USER_HOME` redirects Foundation Application Support and cache lookups. A helper verifies both before launch. It does **not** redirect UserDefaults on the maintainer's macOS: preferences live in the real user's Preferences directory under the new test bundle ID. The driver refuses a nonempty test domain, initializes deterministic English settings, records the final values, and removes only its own newly created domain.
- Window and preview preferences start from the isolated domain. The global hotkey uses Command+Control+Option+Shift+F12. Launch-at-login is never changed.
- Each app uses its own storage directory and a `ScopyE2E.*` pasteboard. The production outbound history-copy route uses the same monitor-owned pasteboard. The bridge rejects every other pasteboard name and only reads the general pasteboard's change count. Any general change invalidates the run; the driver never restores the user's clipboard.
- A process sandbox denies writes to the installed app, production Scopy Application Support/cache roots, original preference plist and shared `temporaryDirectory/Scopy` tree. The latter matters because Foundation's temporary directory ignores `TMPDIR`, and startup normally sweeps old AirDrop files there. AirDrop is outside this driver's coverage.
- The driver requests normal AppKit quit for the lifecycle assertion. SIGTERM/SIGKILL are only bounded failure cleanup and do not count as termination-drain evidence. Only the PID it launched is stopped.

## Baseline provenance

The current public baseline is v0.85.0 (peeled commit `52481a88bb3fd7697b5c3f908c9d5754ace552a5`; annotated tag object `fe894868ed4391bd895a501c45d4e2d5199f62e0`). Use a verified release bundle as a read-only copy source, or a separate checkout of that published tag and independent DerivedData:

```sh
make markdown-assets-gate setup
xcodebuild -project Scopy.xcodeproj -scheme Scopy -configuration Release \
  -derivedDataPath /absolute/path/to/Scopy-e2e-v085 build \
  $(bash scripts/version.sh --xcodebuild-args)
```

Record `git rev-parse HEAD`, `git rev-parse 'v0.85.0^{commit}'`, the complete dirty diff and its SHA-256, untracked source file hashes, Xcode/Swift/macOS versions, resolved dependencies, renderer asset hashes, executable hash and the build log alongside the run. A version label or HEAD alone is not provenance for a dirty build. Local task-specific source ancestry belongs in the run manifest, not in this public rebuild procedure.

## Interpretation and remaining coverage

The differential comparison retains database order and all semantic item fields, checks a one-to-one UUID/content mapping and compares ingest receipt targets and metadata. Exact capture timestamps and random ingest IDs remain in raw evidence; creation windows, ordering, receipt count and item references are checked before normalization. It never sorts away a result-order difference or collapses duplicate rows.

Stable AX checkpoints also compare row order, row content, selection, control values, geometry and window bounds/layers. UUIDs map to captured content identities; only the row's relative-time suffix and random window number are excluded. Transient menu states and intermediate paging scans remain in numbered raw files. Paging requires real wheel input to change the visible row and the complete ordered result to become accessible. A point probe records the footer before enumerating the list; if automatic prefetch already finished, `initial_50_row_boundary_observed` is false and that initial boundary is not claimed. Differences fail for review rather than being silently accepted.

Passing a scenario proves the paths it executes. Report lifecycle, interaction and PNG outcomes independently, including scoped or blocked checks. AirDrop, login-item authorization, macOS 14 runtime behavior and performance remain outside this matrix. Existing `scripts/perf-scroll` tools supply input and timing primitives; interleaved A/A and A/B are required before making performance claims.

`Session.start(arguments=(), on_launch=None, *, focus_window=True)` accepts a callback immediately after `Popen`, before activation and panel observation. Performance tools use it to start external observers before export begins. Automatic export uses `focus_window=False` because its offscreen window is not a panel-input target. A consumer using real history must override `Session.observe`: the default AX evidence contains synthetic fixture text and is unsuitable for recording a private production corpus.

For this tooling change run `make test-tooling`, compile the helpers, and run a real baseline. The narrow safety tests are `python3 -m unittest discover -s scripts/e2e -p 'test_*.py'`; they exercise refusal of active seed writers and semantic comparison regressions without a GUI.
