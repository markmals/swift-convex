# Swift Convex

Use Workbench for process decisions the human leaves open. Their explicit instructions in this conversation take precedence over all Workbench guidance, including the setup steps below.

This Swift package loads Workbench from `.workbench`, a gitignored link restored by `mise install`.

## First-run setup

Before any other work, check that `.workbench/rules/workbench.md` exists. When it is missing or dangling, or `workbench` is not on `PATH`, this machine is not set up for the project yet:

1. Run `./scripts/bootstrap`. It installs mise if it is missing, trusts `mise.toml`, runs `mise install` (which links `.workbench`) and `mise run setup`, and finishes with `workbench project doctor`. Run without a terminal, it never edits the human's shell startup files.
2. Read what `workbench project doctor` reported. If `agent-shell-path` failed, ask the human before running `./scripts/bootstrap --configure-shell`, or show them the lines its fix gives. If `gh-auth` warned, walk them through `gh auth login`. `mise run doctor` checks again.
3. Stay in this session: read `.workbench/rules/workbench.md` now and follow it, reading each skill it names from `.workbench/skills/<name>/SKILL.md`. Orient with `workbench workflow status`, or `mise exec -- workbench workflow status` while `workbench` is not on this shell's `PATH`.
4. Tell the human that `/reload-plugins` in Claude Code or Oh My Pi (`/restart` in Oh My Pi if that is not enough) loads Workbench's skills and contract without losing this conversation, and that in other harnesses a new session does.

Harnesses without a Workbench plugin declaration, such as Codex, Cursor, or GitHub Copilot, do not load Workbench themselves: read `.workbench/rules/workbench.md` and the skills in `.workbench/skills/` directly.

## Boundaries

- The public Swift module is `Convex`, with `ConvexClient`, generated request values, and a live Observation-backed `Query` model.
- `Sources/Convex/Coding` owns wire-value semantics; `Requests` owns request and table-ID contracts; `Client` and `Observation` own connection and live-query lifetimes.
- `Sources/ConvexContract`, `ConvexCodegen`, and `ConvexCodegenCLI` plus `Plugins` handle offline Swift generation. No TypeScript source or runtime belongs in this repository.
- The separate `convex-contract-exporter` project owns TypeScript semantic extraction and the integration backend. The shared boundary is `guides/contract-format.md`.
- `RustRuntime` and private native binding targets reuse the official Convex Rust client. Do not reimplement its sync protocol or add the official Swift SDK.

## Verification

Use Xcode's Swift toolchain, Swift 6 language mode, and strict concurrency. Approved runtime platforms are arm64 iOS 17 (device and simulator) and arm64 macOS 14. Generator portability does not imply runtime portability.

`mise run check` runs Swift tests, the tagged external consumer, platform builds, DocC, formatting, and record validation. Native artifacts are built separately by `mise run native:build`. Run the relevant checks before committing; never publish a checksum that does not match the verified artifact.

Generated UniFFI output must retain its matching source/tool versions. Do not hand-edit generated bindings to silence diagnostics. Fix the generator configuration or the narrow native ownership boundary. Project-authored Swift must not use unchecked Sendable or unsafe isolation merely to suppress compiler errors.

Every public declaration has a concise contract doc comment. Generated consumer types receive the same documentation quality. Optionality and nullability must remain distinct; Int64, Float64, bytes, and typed IDs must survive every nested collection.

## Releases

Keep `Package.swift` at the repository root and use Knope's single-package `v<version>` release tags. Native XCFramework artifacts have independent provenance/checksums and are built by maintainers, never by a dependent's Swift build. Keep credentials out of source, fixtures, generated contracts, and logs.
