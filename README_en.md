**[简体中文](README.md) | English**

# ALAS Launcher — a native macOS Swift launcher for AzurLaneAutoScript

[![CI](https://github.com/Acfufu/alas-launcher/actions/workflows/ci.yml/badge.svg)](https://github.com/Acfufu/alas-launcher/actions/workflows/ci.yml) [![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE) [![macOS 26+](https://img.shields.io/badge/macOS-26%2B-lightgrey.svg)](#quick-start)

![ALAS Launcher overview window: Bento status cards, scheduler queue and adaptive emulator card (native SwiftUI)](assets/readme/swift-overview-en.webp)

For people running ALAS on macOS 26: a native SwiftUI + AppKit app replaces the old Tauri/WebView shell and automates the whole chain — prepare the Python environment → sync upstream with a minimal patch series → start the local bridge → native controls. The interface follows a macOS 26 optical design system (`Liquid Glass` / `Frosted Glass` / `Solid` materials with translucency control) and adds a 1/2/3/4 split workspace, multi-instance tabs, a fixed-sidebar settings window, a menu-bar popover, three opt-in desktop companions, and emulator fleet management. This repository is the macOS-native rewrite (GPLv3 derivative) of the cross-platform launcher [swordfeng/alas-launcher](https://github.com/swordfeng/alas-launcher): all upstream changes live in `patches/` with atomic rollback on a failed sync. macOS 26+ only (verified on Apple Silicon / macOS 27.3); prebuilt packages (ad-hoc signed, not notarized, arm64 only) are on [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases), or build locally with Xcode and uv.

## Screenshots

**Task settings** — ALAS configuration driven by native forms, with per-task category search, revert, and save.

![Task settings: Commission options](assets/readme/swift-task-en.webp)

**Emulator fleet** — lists every AVD with mode, port, PID, and serial; supports headless/windowed switching, external emulator takeover, and self-heal tiers.

![Emulators: AVD list, mode toggles and self-heal controls](assets/readme/swift-emulators-en.webp)

**Log terminal** — live ALAS and shell logs (`ALAS | Shell` switch) with level filters, search, pause, and follow.

![Log terminal: live ALAS log stream](assets/readme/swift-logs-en.webp)

**Updates and rollback** — shows upstream status, patch-series adoption states, and the current patch bundle snapshot.

![Updates page: patch series and sync status](assets/readme/swift-updates-en.webp)

**Dedicated settings window** — fixed 215pt sidebar navigation with search and `Cmd+,` shortcut.

![Settings window: General options](assets/readme/swift-settings-en.webp)

**Menu-bar popover** — check scheduler status and task progress, and start or stop runs after closing the main window.

<p align="center"><img src="assets/readme/swift-tray-en.webp" width="40%" alt="Menu-bar popover: scheduler status, task list and start/stop toggle"></p>

**Desktop companions (off by default)** — floating status pill, notch Dynamic Island HUD, and desktop glass widget, enabled from the Control Center or Settings.

<p align="center"><img src="assets/readme/swift-widget-en.webp" width="55%" alt="Desktop companions: floating status pill, notch Dynamic Island HUD and desktop glass widget"></p>

Prebuilt packages are on [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases); to build locally, run `scripts/build_install_mac.sh --release` to install `/Applications/Alas.app` (see [Quick start](#quick-start)).

## Features

- **macOS 26 native UI**: SwiftUI + AppKit main window built on the optical design system (`Liquid Glass` / `Frosted Glass` / `Solid` materials with translucency control, automatic `Solid` fallback under Reduce Transparency, WCAG ≥4.5:1 calibrated inks, and pointer rim highlight); 1/2/3/4 split workspace with a multi-instance tab bar and an adaptive `Emulators` card on Overview; a dedicated settings window with a fixed 215pt sidebar (820×600, dynamic title bar, keeps `Cmd+,`); and a `MenuBarExtra` popover. Hiding the main window switches the app to a menu-bar-only process (Dock icon hidden), `ProcessInfo` activity suppresses App Nap while the bridge or scheduler is active, and the menu-bar icon can be hidden or restored from Settings.
- **Desktop companions (off by default)**: three opt-in non-activating companions — a floating status pill, a notch Dynamic Island HUD for built-in-notch Macs (L0/L1 dual-slot states plus a detached 364pt L2 Control Center Bento panel with hover-open and in-place task/emulator actions), and a desktop glass widget. Toggle the menu-bar icon and companions from the Control Center or Settings.
- **Managed runtime**: the `.app` bundle is read-only. At first launch the app creates a `uv`-managed venv from `python-env/uv.lock`, clones `LmeSzinc/master`, applies the patch queue, and projects a `runtime/` directory of symlinks for ALAS. Updates run from inside the app.
- **Patch series with seamless rollback**: all upstream changes converge into a patch series pinned to a base commit; each sync applies it with 3-way merge onto the unmodified upstream source and runs an import smoke test; a daily upstream canary detects drift; any failure seamlessly rolls back to the last-good bundle snapshot; each patch records its upstream adoption status (Forwarded / Applied-Upstream).
- **Emulator fleet control**: scans AVDs, starts/stops/restarts them (windowed or headless, optional quick switch), pins the MoltenVK ICD, detects the MaaEnd mutex, and keeps passive crash/stuck detection active across all tiers; persists Alas-managed PIDs, flags externally-started emulators (with one-click takeover restart and quiet-window auto-takeover), and offers an optional self-heal tier (auto-revive crashes, halt on crash loops within 300 seconds, and auto-restart ALAS schedulers that died alongside the emulator once boot completes). An idle auto-restart tier selector (Off / Conservative / Standard / Aggressive, Standard by default) restarts headless AVDs in quiet windows: Conservative after 6 hours of uptime, Standard after 60 minutes of accumulated ALAS activity, Aggressive after 30 minutes; the active tiers keep the 6-hour uptime fallback.
- **Notifications, MCP, and OCR**: local system notifications plus OnePush relay; a local stdio MCP server (12 tools: 8 bridge tools plus 4 emulator tools executed by `Alas.app` over an authenticated local Unix socket); OCR backend selectable between CPU (default) and ANE/CoreML.
- **Operations and diagnostics**: log terminal (`ALAS | Shell` switch) with day/size retention, multi-instance configuration, adaptive `Emulators` overview card, update and rollback status, and a diagnostics page with one-click diagnostic bundles.

## Quick start

**Download a prebuilt package**

Download `Alas-<version>.zip` (Apple Silicon / arm64) from [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases), unzip it, and move `Alas.app` into `/Applications`. The package is ad-hoc signed and not notarized by Apple: on first launch open System Settings → Privacy & Security → Open Anyway, or run `xattr -dr com.apple.quarantine /Applications/Alas.app`. Running the prebuilt package still requires [uv](https://docs.astral.sh/uv/) and git (Xcode Command Line Tools) on your Mac.

**Requirements**

- macOS 26 or later (verified on Apple Silicon / macOS 27.3 only)
- Local build: Xcode and command line tools (Swift 6 toolchain), [xcodegen](https://github.com/yonaskolb/XcodeGen), [uv](https://docs.astral.sh/uv/), git
- Optional: Android SDK (`emulator` and `adb`; defaults to `~/Library/Android/sdk`, override with `ANDROID_HOME` / `ANDROID_SDK_ROOT`)

**Build and install**

```bash
scripts/build_install_mac.sh --release   # build, sign, and install /Applications/Alas.app
scripts/build_install_mac.sh --dev       # dev profile: AlasDev.app (moe.taiho.alas.dev, port 22367)
```

The script generates `Alas.xcodeproj` with `xcodegen`, builds with `xcodebuild`, auto-selects an `Apple Development` identity from the keychain to sign and verify, and installs into `/Applications`. Pass `--identity NAME` or set `SIGN_IDENTITY` to choose an identity; `--no-install` stops after signing.

The first launch downloads the upstream repository and installs Python dependencies, which can take a few minutes; once ready, the bridge listens on `127.0.0.1:22267` and the UI shows the engine status.

## How it works

1. **Prepare**: on first launch the app creates `venv/`, `upstream/`, `config/`, `models/`, `state/`, and `runtime/` under `~/Library/Application Support/Alas/`, installing locked dependencies with `uv sync --frozen`.
2. **Sync**: fetches `LmeSzinc/AzurLaneAutoScript` `master` and applies the patches listed in `patches/manifest.json` with `git apply --3way` on a clean upstream checkout; on failure it rolls back to `last_good_sha` and `state/last_good_patch_bundle/`.
3. **Start bridge**: launches `python -m alas_bridge` with `runtime/` as its working directory, bound to `127.0.0.1` only, with a bearer token stored in `state/runtime.json`.
4. **Interact**: the Swift side uses the local HTTP + SSE API to inspect and control ALAS and the emulator fleet; emulator start/stop runs inside `Alas.app` and is exposed to MCP clients over a local Unix socket; configuration, logs, instances, and updates are driven from the native UI.

The bridge, patches, and dependency manifest are fixed inside the `.app`; mutable configuration, models, logs, venv, and the upstream clone live in the user data directory. Rebuilding or re-signing the app does not reset system permissions such as notification authorization.

## Architecture and layout

```text
Sources/AlasCore/         Swift domain core: paths/settings, upstream sync and patches,
                          runtime projection, bridge client, process control, emulator
                          fleet, shell control socket, log retention, notifications
Sources/AlasApp/          SwiftUI + AppKit UI: DesignSystem optics, Workspace panes,
                          Companions overlays, settings window, menu bar,
                          App Nap/activation policy
Tests/AlasCoreTests/      Swift unit tests
bridge/alas_bridge/       Local FastAPI + SSE bridge, BridgedAlas adapter, MCP stdio server
bridge/tests/             Python bridge tests (pytest)
patches/                  manifest.json, minimal upstream patches, assets_overlay/
python-env/               pyproject.toml + uv.lock (no venv committed)
Support/                  entitlements, copy_resources.sh, xcodegen-generated Info.plist config
scripts/                  build_install_mac.sh, verify_patches.sh,
                          check_patch_adoption.sh, phase0_gate.sh
.github/workflows/        ci.yml (Swift + bridge + docs), upstream-canary.yml, release.yml
```

The legacy Tauri shell files (`src/`, `ui/`, `assets/patches/`, `Cargo.toml`, etc.) and the legacy CI job were removed on 2026-12-30; the legacy `/Applications/AzurLaneAutoScript.app` and its data were retired on 2026-12-31.

**Runtime layout** (production profile; the dev profile replaces `Alas` with `Alas-Dev`, uses port `22367` and bundle ID `moe.taiho.alas.dev`)

| Path | Contents |
| --- | --- |
| `~/Library/Application Support/Alas/upstream/` | `LmeSzinc/AzurLaneAutoScript` clone with patches applied |
| `~/Library/Application Support/Alas/venv/` | `uv`-managed Python environment |
| `~/Library/Application Support/Alas/config/` | `alas.json` and multi-instance configs |
| `~/Library/Application Support/Alas/models/` | OCR weights (64 MB ONNX + ANE) |
| `~/Library/Application Support/Alas/state/` | `settings.json`, `runtime.json`, `shell_control.json` / `shell_control.sock`, `emulator_ownership.json`, `sync_state.json`, `last_failure.json`, `last_good_patch_bundle/` |
| `~/Library/Application Support/Alas/runtime/` | bridge working-directory projection (config/logs/upstream symlinks) |
| `~/Library/Logs/Alas/` | `YYYY-MM-DD_<instance>.txt`, `error/<ts>/`, `bridge.log`, and `shell.log` (shell logs, 5 MB × 3 rotation) |

## FAQ

### How does this differ from upstream swordfeng/alas-launcher and from official ALAS?
Official ALAS (LmeSzinc/AzurLaneAutoScript) asks you to set up the Python environment yourself; upstream [swordfeng/alas-launcher](https://github.com/swordfeng/alas-launcher) is a Tauri 2-based cross-platform shell (Windows / macOS / Linux). This repository is a native Swift rewrite for macOS 26: SwiftUI + AppKit UI, a managed `uv` venv, a minimal patch series (`patches/`) with atomic rollback, a split workspace and desktop companions, a menu-bar popover and emulator fleet management — Windows / Linux are no longer supported (see [Limitations and troubleshooting](#limitations-and-troubleshooting)).

### Are Intel Macs or older macOS versions supported?
macOS 26 or later only, currently verified only on Apple Silicon / macOS 27.3; [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases) ships an arm64 prebuilt package, and you can also build locally with Xcode and uv. On older systems use upstream swordfeng/alas-launcher or official ALAS.

### Do I need Docker?
No. The first launch creates a venv in the user data directory with `uv` and installs locked dependencies from `python-env/uv.lock`; Docker and a system Python are not required.

### What is downloaded on first launch, and how long does it take?
The app clones the `LmeSzinc/AzurLaneAutoScript` upstream repository and installs Python dependencies with `uv sync --frozen`, which can take several minutes. OCR weights (ONNX/ANE) are not shipped with the repository; place them in the data directory `models/`. Once ready, the bridge listens on `127.0.0.1:22267`.

### What if a sync or patch fails?
A failed upstream sync or patch apply rolls back atomically to `last_good_sha` and the patch snapshot; see the [Rollback manual](#rollback-manual).

### How much power does headless mode save over windowed?
Measured (2026-12-29, M5 Air, AC power, game main screen, 300 samples per mode, phase medians): headless mode saves about 0.6–1.1 W of whole-system power (4–8% of a 14–15 W total, mostly from the GPU presentation pipeline) and screenshot throughput is about 7% higher. Single run, no repeat-run variance — treat the numbers as order-of-magnitude only.

## Development and tests

```bash
swift test

cd python-env && uv sync --frozen
uv run --project python-env --frozen ruff check bridge/
uv run --project python-env --frozen pyright bridge/
uv run --project python-env --frozen pytest bridge/tests/ -q

scripts/verify_patches.sh                 # prove patches apply and import on clean upstream
scripts/check_patch_adoption.sh <upstream-checkout-dir>  # reverse-apply probe: flag patches upstream already adopted (canary runs it daily)
bash scripts/phase0_gate.sh               # full Phase 0 gate (clone upstream + patches + smoke + bridge tests)
scripts/dev_run.sh                        # symlink resource dir and launch AlasDev (bridge edits reload on Restart Engine)
```

CI (`.github/workflows/ci.yml`) runs `bridge-and-patches` (ruff / pyright / pytest / manifest check), `swift-macos` (`swift test` + `xcodegen`/`xcodebuild`), and `docs` (`scripts/check_readmes.py` + cspell over both READMEs and `AGENTS.md`) on push / PR. `.github/workflows/upstream-canary.yml` verifies the patches and critical imports against the latest upstream daily at 03:00 UTC, maintains a single `upstream-canary` issue on failure, and closes it once green again. Pushing a `vX.Y.Z` tag triggers `.github/workflows/release.yml`: it verifies the tag against the in-repo version sources, builds the Release app with ad-hoc signing, and publishes a GitHub Release with `Alas-<version>.zip` and its `.sha256`, plus `Alas-<version>.dSYM.zip` and its `.sha256` for crash symbolication; release notes come from `.github/release-notes/<tag>.md` when present, otherwise GitHub generates them.

### Dev loop (bridge changes without reinstalling)

The app bundle embeds the bridge, so regular edits need a rebuild and reinstall; while developing, the app can load its resources straight from the source tree. `scripts/dev_run.sh` builds a symlink directory at `~/Library/Application Support/Alas-Dev/dev_resources` pointing into this repository (`alas_bridge/`, `patches/`, `python-env/`, `mcp/mcp_server.py`) and launches `/Applications/AlasDev.app` with `ALAS_PROFILE=dev` and `ALAS_RESOURCES_DIR` (build it first with `scripts/build_install_mac.sh --dev`; `--prepare-only` only prepares the directory). After editing `bridge/alas_bridge`, press "Restart Engine" in the app to load the new code without reinstalling or re-signing.

The equivalent in-app switch lives under Settings → "MCP & Diagnostics" → "Developer": enable "Use development resources directory" and point it at a directory containing `alas_bridge/__main__.py` (the symlink directory above is prefilled as the default). The toggle is off by default and applies on the next app launch; the resource root precedence is `ALAS_RESOURCES_DIR` environment variable > enabled developer setting (when the directory is valid) > the bundle's `Contents/Resources`, while the data directory (settings, logs, profiles) is unaffected.

The bridge's OpenAPI contract is pinned by `bridge/tests/test_openapi_contract.py` against `bridge/tests/openapi_snapshot.json` (`info.version` is ignored); after changing routes or models, regenerate the snapshot with `UPDATE_OPENAPI=1 uv run --project python-env --frozen pytest bridge/tests/test_openapi_contract.py -q` and commit it with the change.

## Patch maintenance

- **Single source of truth**: all upstream changes live in `patches/`. `patches/manifest.json` records `upstream_base` and each patch's `id`, `file`, `summary`, `source_commit`, `upstream_status`, `assets_overlay`, and `hotfix_refs`.
- **Adding or changing a patch**: generate a minimal patch from clean upstream as `patches/NNN-topic.patch`, register it in `manifest.json` with its source commit and whether it waits for upstream, then run `scripts/verify_patches.sh` and `pytest bridge/tests/ -q`; keep CI green.
- **Retiring patches**: once upstream merges a fix, remove it from the manifest and directory and keep only the hotfixes still needed. Prefer upstream PRs to avoid fork growth. The daily canary reverse-applies each pending-upstream patch (Applied-Upstream probe, `scripts/check_patch_adoption.sh`) and flags retirement candidates; removal still needs manual confirmation. On a green canary run, hits open or refresh a `patch-adoption`-labeled maintenance issue (a reminder only; the probe never edits the manifest).
- **Runtime behavior**: the app reapplies patches onto a clean upstream checkout on launch or manual update. Do not edit `upstream/` by hand — changes are reset by the next sync.
- **Weights**: ONNX/ANE weights are not committed; they live in the data directory `models/` and are passed via `ALAS_OCR_MODEL_DIR` and `ALAS_OCR_BACKEND` (`cpu` / `ane`).

### Patch terminology

Every part of this mechanism has an established industry name; this repo's primary term is "patch series", "patch queue" in older copy is a synonym, and `patch_bundle` in code state refers to a snapshot of the applied patch bundle.

| Industry term | In this repo | Notes |
| --- | --- | --- |
| [Patch series](https://stacked-git.github.io/) | `patches/` as a whole | An ordered set of patches applied in sequence as one unit of work; StGit's generalization of Quilt and Mercurial mq is "a stack (or "queue" or "series") of patches" |
| [Base commit](https://git-scm.com/docs/git-format-patch) | `upstream_base` in `manifest.json` | The known upstream commit the series applies to (git format-patch `--base` semantics) |
| [3-way apply](https://git-scm.com/docs/git-apply) | The sync engine's ordered application | Conflicts leave markers for diagnosis instead of failing the whole batch (`git apply --3way`) |
| [Forwarded / Applied-Upstream](https://dep-team.pages.debian.net/deps/dep3/) | `upstream_status` in `manifest.json` | DEP-3 patch header semantics: sent upstream, already adopted (maps to `hotfix-pending-upstream` / `permanent-runtime`) |
| [Canary](https://sre.google/workbook/canarying-releases/) | `.github/workflows/upstream-canary.yml` | Daily time-limited first-run validation against unmodified upstream HEAD |
| [Seamless rollback](https://source.android.com/docs/core/ota/ab) | `state/last_good_patch_bundle/` + `sync_state.json` | Fall back to the last known-good state and stay usable (Android A/B seamless updates) |
| [Smoke test](https://en.wikipedia.org/wiki/Smoke_testing_(software)) | Import check after patch application | A few shallow tests over critical paths; failure rejects the whole sync |
| [Vendoring](https://go.dev/ref/mod) | The `upstream/` runtime tree | A read-only local copy of an external project (Go vendor); hand edits are reset by the next sync |
| [Overlay](https://docs.kernel.org/filesystems/overlayfs.html) | `assets_overlay` in `manifest.json` | A resource layer applied on top of the patches, not part of their diff |
| [Series file](https://manpages.debian.org/unstable/dpkg-dev/dpkg-source.1.en.html) | `manifest.json` | An ordered patch list with per-entry metadata (Debian `debian/patches/series`) |

## MCP server

The local stdio MCP server lives at `/Applications/Alas.app/Contents/Resources/mcp/mcp_server.py` (no third-party dependencies, Python 3.11+). Copy the client JSON configuration from Settings → MCP & Diagnostics; the server reads the port and bearer token from `state/runtime.json` to call the loopback `127.0.0.1/api/v1` bridge, and automatically discovers the sibling `state/shell_control.json` / `shell_control.sock` (mode 0600, same-UID peer check, bearer token) to route emulator control through `Alas.app`. Tools (12): `alas_health`, `alas_instances`, `alas_scheduler_status`, `alas_scheduler_start`, `alas_scheduler_stop`, `alas_notify`, `alas_logs`, `alas_schema`, `alas_emulators`, `alas_emulator_start`, `alas_emulator_stop`, `alas_emulator_restart`.

## Rollback manual

### Migration and retirement status (migrated 2026-12-27; observation window closed early on 2026-12-30; legacy shell retired 2026-12-31)

This repository has moved from the legacy Tauri 2 (Rust) cross-platform shell to the pure Swift native shell. The active code is `Sources/`, `bridge/`, `patches/`, and `python-env/`. The old Rust/Tauri files (`src/`, `ui/`, `assets/patches/`, `Cargo.toml`, etc.) and the legacy CI job were removed on 2026-12-30. The legacy `/Applications/AzurLaneAutoScript.app`, its data, and the old fork (`Acfufu/AzurLaneAutoScript`, archived read-only) were retired on 2026-12-31; rollback no longer depends on the legacy app.

### 1. Upstream sync or patch failure

- Updates are atomic: if any step after touching the working tree fails (fetch, patch apply, import check), the app runs `git reset --hard` to `last_good_sha` and restores the patch snapshot in `state/last_good_patch_bundle/`. The Updates page reports the failure and rollback outcome.
- Check `~/Library/Logs/Alas/bridge.log` and the error on the Updates page. If upstream changed, update the patch per [Patch maintenance](#patch-maintenance), verify it, then trigger the update again.
- Do not edit `~/Library/Application Support/Alas/upstream/` directly: manual edits are overwritten or fail validation on the next sync.

### 2. App binary or data recovery

- **Binary rollback**: download the previous version's `Alas.app` from an older GitHub Release, or check out the historical tag and re-run `scripts/build_install_mac.sh --release` to overwrite `/Applications/Alas.app`.
- **Config and state backups**: back up `~/Library/Application Support/Alas/config/` and `state/settings.json` before manual edits. `state/runtime.json` is rewritten when the engine starts.
- **Full runtime rebuild**: quit the app, rename `~/Library/Application Support/Alas/` (keep a copy of `config/`) and `~/Library/Logs/Alas/` to a backup location, then relaunch. The app re-clones upstream, builds the venv, and writes default state; delete the old backup once verified.

## Limitations and troubleshooting

- macOS 26+ only (the prebuilt package is Apple Silicon / arm64 only); no Windows / Linux support, and no automatic app-binary updates (upstream content updates automatically).
- System permissions such as notification authorization live in TCC; rebuilding or re-signing the same bundle ID does not reset them. Re-enable a denied permission in System Settings.
- The menu-bar icon stays active after the main window is closed; hide or restore it from Settings → General → Background or the Control Center (if hidden, reopen the Settings window, the Dynamic Island Control Center, or Alas itself to restore it). If both the menu-bar icon and Dynamic Island are off, reopen Alas to reach the main window and Settings. To quit completely, restore the menu-bar icon and use the menu-bar menu, or quit from the main window.
- The emulator tier defaults to `manual`; `selfheal` auto-revives crashed emulators and halts for manual start if they crash repeatedly within 300 seconds. Starting emulators is blocked while `MaaEnd.app` is running.
- Slow first launch or waiting UI: check `~/Library/Logs/Alas/bridge.log`; it is usually `uv sync` or the upstream clone.
- Shell self-diagnostics: switch the log terminal between `ALAS | Shell`; shell logs go to `~/Library/Logs/Alas/shell.log` (5 MB × 3 rotation). In Settings → MCP & Diagnostics you can change the log level (DEBUG/INFO/WARNING/ERROR), reveal the shell log file, and inspect the latest failure snapshot (`state/last_failure.json`, including the last 2 KB of `bridge.log`). One click **exports a diagnostic bundle (zip)**: app/profile/paths summary, `shell.log`, a `bridge.log` tail, the last-failure snapshot, sync state, patch manifest, an error-capture index and a crash-report index; tokens and secrets are redacted and home paths rewritten to `~`. The Diagnostics page also reveals the crash report folder (`~/Library/Logs/DiagnosticReports`).
- No AVDs listed: confirm `~/.android/avd/*.ini` exists (or set `ANDROID_AVD_HOME`) and the Android SDK path is correct, then rescan from the Emulators page.
- Port conflict: change the port in Settings → General (applies on next engine start), or quit whatever else occupies `22267`.

### Crash report symbolication

Release builds produce a dSYM at `build/dSYM/Alas-<version>/Alas.app.dSYM` locally, and every GitHub Release also ships `Alas-<version>.dSYM.zip`. For a crash report, read the binary UUID with `dwarfdump --uuid /Applications/Alas.app/Contents/MacOS/Alas`, unzip the dSYM and confirm the UUID matches `dwarfdump --uuid Alas.app.dSYM`, then resolve addresses with `atos -o Alas.app.dSYM/Contents/Resources/DWARF/Alas -arch arm64 -l <load-address>`.

## License

This project is licensed under GPLv3, with thanks to [swordfeng/alas-launcher](https://github.com/swordfeng/alas-launcher) and [LmeSzinc/AzurLaneAutoScript](https://github.com/LmeSzinc/AzurLaneAutoScript).
