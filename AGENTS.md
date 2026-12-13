# Repository Guidelines

## Working Agreement

- Choose the simplest implementation that fully meets current requirements. Remove obsolete code and document paths instead of adding compatibility layers, aliases, speculative abstractions, or temporary replacements. Keep concerns modular and each increment working end to end.
- Do not merge code whose only consumer is a test (other than a `#if DEBUG` `…ForTesting` seam), an environment variable that nothing sets, or a finished experiment; experiments and A/B switches stay on branches. Tests must be able to fail on a real regression: no print-only, timing-only, or assertion-free tests.
- Use existing dependencies before reimplementing common functionality; verify their capabilities rather than guessing. Prefer maintained libraries when they reduce total complexity.
- Preserve user changes. Inspect the worktree before editing; use an isolated checkout when other work is active. Search with `rg`; avoid destructive Git commands.
- Small tasks need inspection, implementation, and verification. For cross-module or risky work, state the intended outcome, scope, and completion evidence in a short plan. Create a proposal only for decisions requiring durable review; no mandatory task files or sub-agent ceremony.
- Make routine, reversible implementation decisions within the request and continue through verification. Ask only when missing information materially changes the outcome or a consequential action lacks authorization; use existing session authorization. Prepare a concrete, reviewable result before any remaining approval. If a repository rule blocks work, cite its exact file and wording and explain why it applies.
- For broad audits with independent surfaces, use a small set of bounded sub-agents when the runtime permits; give each a question, ownership boundary, and evidence to return. Keep serial work local and verify integrated results in the primary task.
- Report the outcome, validation, and material limits concisely in the user's language. Compilation, an unstarted test host, archived evidence, and diagnostic simplifications are not proof of runtime behavior or performance gains.

## Sources Of Truth

- Read [release-current.yml](doc/meta/release-current.yml) for canonical document entrypoints, then only the current documents relevant to the task. Historical notes, proposals, and archives are evidence, not active requirements.
- [product-spec.md](doc/current/product-spec.md) owns product behavior; [architecture.md](doc/current/architecture.md) owns module boundaries and data-safety invariants; [development-guide.md](doc/current/development-guide.md) maps changes to runtime entrypoints and owns the code conventions, glossary, performance evidence protocol, and local UI verification path.
- `project.yml` owns Swift, deployment-target, and Xcode baselines, and `Package.swift` must stay its complement. Do not change them without an explicit requirement. Newer system APIs need availability handling encapsulated at the component boundary.
- Before adding Apple/Swift API calls, verify exact signatures and availability using Cupertino documentation/sample lookup. Compile immediately; the compiler adjudicates discrepancies.
- Ordinary development updates only affected canonical docs. Release metadata, notes, indexes, and changelog change only for a release, a changed release fact, or an explicit request.

## Product Boundaries That Must Survive Refactoring

- Views use state and backend protocols, not direct persistence access. Heavy capture, search, cleanup, and media work remains bounded and off the UI thread.
- Settings use explicit Save/Cancel transactions. Hotkey application goes through `AppDelegate.applyHotKey` for registration and persistence, with `.settingsChanged` reapplication; only `kEventHotKeyPressed` triggers actions, with repeat throttling.
- Before renderer work, read [markdown-chatgpt-wacz-style-contract.md](doc/current/markdown-chatgpt-wacz-style-contract.md). It alone owns syntax, safe HTML, typography, layout, navigation, and rendering evidence requirements.
- Keep one `MarkdownHTMLDocumentBuilder.document(source:context:)` document: preview and PNG load the same document (source and policy payload, base CSS, document runtime, local assets) and parse it with the same renderer bundle. Do not introduce a second parser, selector, or shadow renderer.
- Preserve current-owner/render-ID readiness, logical-viewport layout, local overflow, and atomic renderer/KaTeX asset validation. Archived source/fonts alone do not prove computed styles or visual parity. Correct conflicting active documentation instead of preserving obsolete semantics.

## Validation By Change Scope

| Change | Local gate (must pass before commit) | CI (pull requests, main pushes, manual runs) | Extra evidence when claiming a behaviour or performance change |
| --- | --- | --- | --- |
| Documentation/metadata only | `make docs-validate`, `make release-validate` | release_policy | — |
| Swift code outside views | `make build` + `make test-unit` (run the focused tests first) | build, unit_tests, tsan | — |
| Concurrency, actors, lifecycle | `make test-unit` already includes strict concurrency and fails on Swift warnings | unit_tests, hosted TSan | Local `make test-tsan` optional |
| List updates, search typing, hover, keyboard | Unit tests, then the local UI path in the development guide (direct launch + Accessibility + window list + private pasteboard + log counts) | unit_tests | Interleaved A/B on a Release build with `make perf-search-type`, `scripts/perf-scroll/build/hoverstall`, and the profile counters (`list.body`, `row.init`); see the development guide's performance evidence protocol |
| Backend search or cleanup performance | `make test-snapshot-perf-release` on one `make snapshot-perf-db` copy shared by both sides; record the copy's SHA-256 | — | Interleaved ScopyBench A/B under the same protocol |
| Memory | Unit tests plus `make perf-search-warm-load` A/B | unit_tests | `footprint` session readings on the real app (idle, after a search session, after idle) |
| Capture semantics | Unit tests (capture matrix, content-filter settings) | unit_tests, tsan | `make perf-capture` for main-thread cost |
| Renderer or export | `npm test`, `npm run build`, `npm run verify:assets` in `Tools/MarkdownRenderer` (the last runs inside `make build`); app build and the strict native gate; a real-app PNG export comparison (`--uitesting` auto-export, byte or pixel diff against the previous build); keep the Swift/Node contracts and fixtures together | build (npm test + verify), unit_tests | Hosted XCUITest export suite once the CI trial is green |
| UI behaviour (views, panel) | Unit tests plus the local UI path | unit_tests | — |
| Hotkeys | `/tmp/scopy_hotkey.log` includes `updateHotKey()` and one action per press | — | — |
| Build/test/release tooling | `make test-tooling`, plus `make test-release-policy` for release workflows/scripts/targets | release_policy | — |

Complete the applicable gates above; broaden or repeat them only for changed inputs, failures, or unresolved risks. Prefer the smallest set of tests through real production entrypoints that detects independent regressions. Remove superseded tests and test-only interfaces in the same change; do not duplicate a production implementation or introduce an abstraction solely to test it. `make test-unit` is the single strict native correctness run; do not repeat the suite under ordinary flags. A host that never enters the requested scene is environment-blocked, not passed; on this machine XCUITest is blocked by system authentication and hangs `testmanagerd`, so UI evidence comes from the local UI path, never from `make test`-style scheme runs. Narrow failures before repeating broad suites. Build/test setup may install missing `xcodegen` or the renderer's npm dependencies; check availability and applicable network/installation authorization first. A performance claim needs an interleaved A/B with an A/A noise floor; a single run or a flag toggle inside one binary is exploratory, not evidence.

### Native Test Rules

| Rule | Enforcement |
| --- | --- |
| Give each test its own pasteboard and stop consumers before releasing it. | Service and monitor initializers require a destination. `RealStack` and `makeTestPasteboard()` use UUID names. `make test-tooling` flags shared boards and names known to collide across processes. |
| A missing fixture must fail the case. Check an observable outcome that would change under a real regression. | `make test-tooling` flags silent guard exits and missing assertions. For meaning, replay a relevant failure during review. A harmless reformat or private cache rename should still pass. |
| Keep the quick selection inside the full strict run. Every requested test must run and pass once. | `QUICK_SUITES` in the Makefile selects the development subset. `scripts/verify-native-tests.py` compares individual XCTest results with the source inventory in both targets. |

## Build And Release Entry Points

- `make build` compiles Debug; `make release` compiles Release. `./deploy.sh` builds, installs into `/Applications`, and launches; `--no-launch` skips only launch and still replaces the installed app. Use `make build` / `make release` for compilation without installation. Generate the project with `bash scripts/xcodegen-generate-if-needed.sh` when needed.
- Swift sources live in `Scopy/` (app and ScopyKit), `ScopyUISupport/`, `ScopyTests/`, `ScopyTestHost/`, and `Tools/ScopyBench/`; the Node renderer lives in `Tools/MarkdownRenderer/`. `Package.swift` and `project.yml` define module ownership. Use four-space indentation and the development guide's code conventions (one primary type per file, `public` only on ScopyKit API, English comments).
- Use `ScopyLog` categories and private metadata; never log clipboard bodies, image bytes, notes, or file contents. See the development guide for logging boundaries.
- Commit messages are short imperative summaries. PRs explain behavior, verification, and material limits; include UI evidence for UI changes.
- For an authorized release, follow [release-runbook.md](doc/current/release-runbook.md); the `scopy-release-homebrew` skill (`.agents/skills/scopy-release-homebrew/SKILL.md`) only points to it. Version authority is an explicit Git tag, never commit count. Do not overwrite published tags/assets. Completion requires matching DMG/checksum, both casks, Homebrew installation, and installed bundle verification.
