# AGENTS.md

Guidance for coding agents working in this repository.

## Project

A native macOS 26+ Swift launcher (SwiftUI + AppKit) for AzurLaneAutoScript (ALAS).
Swift sources live in `Sources/AlasCore` and `Sources/AlasApp`; the local FastAPI +
SSE bridge lives in `bridge/alas_bridge`; every change to upstream ALAS ships as a
patch in `patches/` listed in `patches/manifest.json`. The legacy Tauri shell
(`src/`, `ui/`, `assets/patches/`, `Cargo.toml`) and its CI job were removed on
2026-12-30 when the observation window closed early — do not reintroduce them.
The legacy `/Applications/AzurLaneAutoScript.app`, its data, and the old fork
were retired on 2026-12-31.

## Commands

```bash
# Swift
swift test

# Bridge + patches (Python via uv)
cd python-env && uv sync --frozen
uv run --project python-env --frozen ruff check bridge/
uv run --project python-env --frozen pyright bridge/
uv run --project python-env --frozen pytest bridge/tests/ -q
UPDATE_OPENAPI=1 uv run --project python-env --frozen pytest bridge/tests/test_openapi_contract.py -q  # regenerate openapi_snapshot.json

# Gates
scripts/verify_patches.sh                                 # patches apply & import on clean upstream
bash scripts/phase0_gate.sh                               # full Phase 0 gate (clone upstream + patches + smoke + bridge tests)
python3 scripts/check_readmes.py                          # README links, anchors, bilingual alignment
python3 scripts/check_localization.py <derived-data-dir>  # string catalog drift (CI: build/ci-derived)

# Build / install
scripts/build_install_mac.sh --dev --no-install
scripts/build_install_mac.sh --release
scripts/dev_run.sh                                        # AlasDev against the working tree (symlink resources dir + ALAS_RESOURCES_DIR)
```

## Rules

- **Upstream changes only through `patches/`**: add `patches/NNN-topic.patch`,
  register it in `patches/manifest.json`, and never hand-edit `upstream/` or the
  runtime tree — sync resets them. Run `scripts/verify_patches.sh` after any patch change.
- **Keep the READMEs aligned**: `README.md` and `README_en.md` must keep a
  heading-for-heading structure; update both in the same change and run
  `python3 scripts/check_readmes.py`. The CI `docs` job also runs cspell over both
  READMEs and this file — add new project names to `.cspell.json` if needed.
- **Localization is gated**: user-visible SwiftUI strings are keyed in
  `Sources/AlasApp/Localizable.xcstrings` (zh-Hans / zh-Hant / ja). When adding
  interface text, update the catalog and keep `scripts/check_localization.py` green.

<!-- GOV:START -->
> Governed with [repo-governance-kit](https://github.com/Acfufu/repo-governance-kit) (Apache-2.0) · upgrade via `bootstrap.mjs --upgrade`.

## Pre-Change Mandatory Actions

1. **Read before editing**: Always `read_file` [LESSONS.md](LESSONS.md) before modifying code or running acceptance checks (do not rely on memory). Also check [docs/DECISIONS.md](docs/DECISIONS.md) before changing architecture or UX.
2. **Domain lookup table** (read the targeted reference before touching that domain):
  - Source & architecture changes -> `LESSONS.md` + `docs/DECISIONS.md`
  - Testing & anti-false-green checks -> `tests/` + `tools/gov/gov-ratchet.mjs`
  - External runtime/dependency quirks -> `docs/FACTS.md`

## Engineering Governance & Commands

```bash
# 1. Sub-second static, hygiene & governance gate
node tools/gov/check-runner.mjs --fast

# 2. Full offline test suite
node tools/gov/check-runner.mjs

# 3. Read-only retrospective digest (rework clusters, hotspots, Not-run audit, LESSONS promotion queue)
node tools/gov/retro-digest.mjs

# 4. Enable repository pre-commit hook (once per clone)
git config core.hooksPath .githooks
```

## Verification & Anti-False-Green Discipline

- **Symmetric `Ran:` / `Not run:` reporting**: Every task summary, commit modifying `Sources/, bridge/, patches/`, and PR must list both `Ran:` and `Not run:` (`None` if fully covered). Never report green checks while omitting untested surfaces.
- **Red check for every `fix`**: Verify new or strengthened assertions fail precisely on the unfixed behavior (not due to syntax/skip errors) and sweep sibling entry points for the same bug class.
- **Break check for high-risk `feat` guards**: When adding security/path filters, isolation/lifecycle locks, or cache-invalidation guards, temporarily break the guard branch to confirm assertions fail as intended.
- **Dual-axis `LESSONS.md` funnel**: Track recurring failure modes as `Seen N× / Dd (YYYY-MM-DD, ...)` within the hard line cap; promote chronic (`D >= 3`) patterns here or into automated ratchet checks (`tools/gov/gov-ratchet.mjs`) and remove them from `LESSONS.md`.
<!-- GOV:END -->

## Governance upgrade

Upgrades re-render the GOV block from CLI flags, so re-run with the pinned flags:

```bash
node <repo-governance-kit>/scripts/bootstrap.mjs --target . --upgrade \
  --profile standard --lang en --stack swift \
  --source-roots 'Sources/,bridge/,patches/' \
  --generated-paths '.build/**,build/**,target/**,DerivedData/**'
```
