**简体中文 | [English](README_en.md)**

# ALAS Launcher — AzurLaneAutoScript 的 macOS 原生 Swift 启动器

[![CI](https://github.com/Acfufu/alas-launcher/actions/workflows/ci.yml/badge.svg)](https://github.com/Acfufu/alas-launcher/actions/workflows/ci.yml) [![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue.svg)](LICENSE) [![macOS 26+](https://img.shields.io/badge/macOS-26%2B-lightgrey.svg)](#快速开始)

![ALAS Launcher 概览主窗口：Bento 状态卡、调度器队列与自适应模拟器卡片（SwiftUI 原生界面）](assets/readme/swift-overview-zh.webp)

给在 macOS 26 上运行 ALAS 的人：原生 SwiftUI + AppKit 界面替代旧 Tauri/WebView 壳，自动完成「准备 Python 环境 → 同步上游并应用最小补丁 → 启动本地桥接 → 原生控制」整条链路。界面采用 macOS 26 光学设计语言（`Liquid Glass` / `Frosted Glass` / `Solid` 三档材质与透明度调节），提供 1/2/3/4 分栏工作区、多实例标签条、固定侧栏独立设置窗、菜单栏浮窗、三款默认关闭的桌面伴侣组件与模拟器舰队管理。本仓库是上游多平台启动器 [swordfeng/alas-launcher](https://github.com/swordfeng/alas-launcher) 的 macOS 原生重写（GPLv3 衍生）：所有上游改动收敛在 `patches/`（最小补丁序列），同步失败可原子回滚。当前仅支持 macOS 26+（已在 Apple Silicon / macOS 27.3 验证）；预编译包见 [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases)（ad-hoc 签名、未公证，仅 arm64），也可用 Xcode 与 uv 本机构建。

## 界面预览

**任务设置** — 原生表单驱动的 ALAS 配置，按任务分类筛选、还原与保存。

![任务设置：委托（Commission）配置项](assets/readme/swift-task-zh.webp)

**模拟器舰队** — 列出全部 AVD 与模式、端口、PID、序列号；支持无头/窗口切换、外部模拟器接管与自愈档位。

![模拟器页：AVD 列表、模式切换与自愈控制](assets/readme/swift-emulators-zh.webp)

**日志终端** — 实时输出 ALAS 与壳日志（`ALAS | 壳` 切换），支持级别过滤、搜索、暂停与跟随。

![日志终端：ALAS 实时日志流](assets/readme/swift-logs-zh.webp)

**更新与回滚** — 展示上游状态、补丁序列采纳状态与当前补丁束快照。

![更新页：补丁序列与同步状态](assets/readme/swift-updates-zh.webp)

**独立设置窗** — 固定 215pt 侧栏分类导航，支持搜索与 `Cmd+,` 唤起。

![设置窗：通用设置](assets/readme/swift-settings-zh.webp)

**菜单栏浮窗** — 主窗口收起后从菜单栏查看调度器状态、任务进度并启停。

<p align="center"><img src="assets/readme/swift-tray-zh.webp" width="40%" alt="菜单栏浮窗：调度器状态、任务列表与启停开关"></p>

**桌面伴侣组件（默认关闭）** — 悬浮状态胶囊、刘海灵动岛 HUD 与桌面玻璃小组件，可在控制中心或设置中按需启用。

<p align="center"><img src="assets/readme/swift-widget-zh.webp" width="55%" alt="桌面伴侣：悬浮状态胶囊、刘海灵动岛 HUD 与桌面玻璃小组件"></p>

预编译包见 [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases)；本机构建运行 `scripts/build_install_mac.sh --release` 安装 `/Applications/Alas.app`（详见[快速开始](#快速开始)）。

## 特性

- **macOS 26 原生界面**：SwiftUI + AppKit 主窗口采用光学设计系统（`Liquid Glass` / `Frosted Glass` / `Solid` 三档材质与透明度调节，开启「减少透明度」自动降级为实色，WCAG ≥4.5:1 校色文字与指针边缘高光）；支持 1/2/3/4 分栏工作区与多实例标签条，总览提供自适应 `Emulators` 卡片；独立设置窗采用固定 215pt 侧栏（820×600，动态标题栏，保留 `Cmd+,`）；`MenuBarExtra` 菜单栏浮窗可随时收起主窗口退为纯菜单栏进程（隐藏 Dock 图标，桥接或调度器活跃时通过 `ProcessInfo` 活动抑制 App Nap），并可在设置中隐藏或恢复菜单栏图标。
- **桌面伴侣组件（默认关闭）**：三款非激活伴侣按需启用——悬浮状态胶囊、内置刘海屏专用的刘海灵动岛 HUD（L0/L1 双槽位状态 + 独立 364pt L2 控制中心 Bento 面板，支持悬停展开与就地钻取任务/模拟器）与桌面玻璃小组件；可在控制中心或设置中切换菜单栏图标与伴侣开关。
- **受管运行环境**：`.app` 包只读；按 `python-env/uv.lock` 用 `uv` 在用户数据目录创建 venv，自动克隆 `LmeSzinc/master` 并叠加补丁队列，通过 `runtime/` 符号链接投影提供 ALAS 运行环境，应用内可更新。
- **补丁序列（patch series）与无缝回滚**：上游改动收敛为一个带钉住基线提交（base commit）的补丁序列，每次同步在未修改的上游源码上按序三方合并应用（3-way apply）并跑导入冒烟（smoke test）；每日上游金丝雀（canary）探测漂移；任一步失败按最后好补丁束快照无缝回滚（seamless rollback）；每个补丁在清单中记录上游采纳状态（Forwarded / Applied-Upstream）。
- **模拟器舰队管理**：扫描 AVD、查看/启停/重启模拟器（窗口 / 无头、可选快捷模式切换）、固定 MoltenVK ICD、检测 MaaEnd 互斥，并在全档位持续被动监测模拟器异常退出/卡死；持久化记录 Alas 托管 PID，标出外部启动的模拟器（支持一键接管重启与空闲窗自动接管）。可选自愈档位（崩溃自动重启、300 秒内连续崩溃熔断，并在模拟器启动就绪后自动拉回同期异常退出的 ALAS 调度器）。另有空闲自动重启档位（关闭 / 保守 / 标准 / 积极，默认标准）：无头 AVD 在静默窗内按档位自动重启（保守＝运行满 6 小时；标准＝累计 ALAS 活跃满 60 分钟；积极＝累计活跃满 30 分钟；标准与积极均保留 6 小时兜底）。
- **通知、MCP 与 OCR**：本地系统通知 + OnePush 中继；本地 stdio MCP Server（12 个工具：8 个桥接工具 + 4 个由 `Alas.app` 本地认证 Unix socket 托管的模拟器控制工具）；OCR 后端可选 CPU（默认）或 ANE/CoreML。
- **运维与诊断**：日志终端（`ALAS | 壳` 切换）与按天/容量清理策略、多实例配置管理、自适应 `Emulators` 总览卡、更新与回滚状态展示、诊断信息页与一键诊断包。

## 快速开始

**下载预编译包**

从 [GitHub Releases](https://github.com/Acfufu/alas-launcher/releases) 下载 `Alas-<版本>.zip`（Apple Silicon / arm64），解压后把 `Alas.app` 移入 `/Applications`。发布包为 ad-hoc 签名、未经 Apple 公证：首次打开需到「系统设置 → 隐私与安全性 → 仍要打开」，或执行 `xattr -dr com.apple.quarantine /Applications/Alas.app`。预编译包运行需要本机有 [uv](https://docs.astral.sh/uv/) 与 git（Xcode Command Line Tools）。

**环境要求**

- macOS 26 及以上（仅在 Apple Silicon / macOS 27.3 上验证）
- 本机构建：Xcode 与命令行工具（含 Swift 6 工具链）、[xcodegen](https://github.com/yonaskolb/XcodeGen)、[uv](https://docs.astral.sh/uv/)、git
- 可选：Android SDK（`emulator` 与 `adb`，默认查找 `~/Library/Android/sdk`，可用 `ANDROID_HOME` / `ANDROID_SDK_ROOT` 覆盖）

**构建并安装**

```bash
scripts/build_install_mac.sh --release   # 构建、签名并安装 /Applications/Alas.app
scripts/build_install_mac.sh --dev       # 开发档：AlasDev.app（moe.taiho.alas.dev，端口 22367）
```

脚本会用 `xcodegen` 生成 `Alas.xcodeproj`，以 `xcodebuild` 构建，自动选择钥匙串中的 `Apple Development` 证书签名并校验，再安装到 `/Applications`。可用 `--identity NAME` 或环境变量 `SIGN_IDENTITY` 指定签名身份，`--no-install` 只构建签名不安装。

首次启动需要下载上游仓库并安装 Python 依赖，可能耗时数分钟；完成后本地桥接监听 `127.0.0.1:22267`，界面显示引擎状态。

## 它怎么工作

1. **准备**：首次启动时在 `~/Library/Application Support/Alas/` 下创建 `venv/`、`upstream/`、`config/`、`models/`、`state/` 与 `runtime/`；由 `uv sync --frozen` 安装锁定依赖。
2. **同步**：拉取 `LmeSzinc/AzurLaneAutoScript` 的 `master`，在干净上游上依次 `git apply --3way` 应用 `patches/manifest.json` 列出的补丁；失败则回滚到 `last_good_sha` 与 `state/last_good_patch_bundle/`。
3. **启动桥接**：以 `runtime/` 为工作目录启动 `python -m alas_bridge`，只监听 `127.0.0.1`，bearer token 写入 `state/runtime.json`。
4. **交互**：Swift 端通过本地 HTTP + SSE 读取/控制 ALAS 与模拟器；模拟器启停在 `Alas.app` 内执行并通过本地 Unix socket 供 MCP 客户端调用；配置、日志、实例与更新均由原生界面驱动。

`.app` 内的桥接、补丁和依赖清单随构建固定；配置、模型、日志、venv 与上游克隆全部放在可变的用户目录，重签/重装不会重置通知授权等系统权限。

## 架构与目录

```text
Sources/AlasCore/         Swift 核心域：路径/设置、上游同步与补丁、运行时投影、
                          bridge 客户端、进程管理、模拟器舰队、shell 控制 socket、
                          日志清理、通知
Sources/AlasApp/          SwiftUI + AppKit 界面：DesignSystem 光学设计、Workspace 分栏、
                          Companions 桌面伴侣、设置窗、菜单栏、App Nap/激活策略
Tests/AlasCoreTests/      Swift 单元测试
bridge/alas_bridge/       本地 FastAPI + SSE 桥接、BridgedAlas 适配层、MCP stdio Server
bridge/tests/             bridge Python 测试（pytest）
patches/                  manifest.json、最小上游补丁与 assets_overlay/
python-env/               pyproject.toml + uv.lock（不提交 venv）
Support/                  entitlements、copy_resources.sh、xcodegen 生成的 Info.plist 配置
scripts/                  build_install_mac.sh、verify_patches.sh、
                          check_patch_adoption.sh、phase0_gate.sh
.github/workflows/        ci.yml（Swift + bridge + docs）、upstream-canary.yml、release.yml
```

旧 Tauri 壳目录（`src/`、`ui/`、`assets/patches/`、`Cargo.toml` 等）与旧 CI 任务已于 2026-12-30 移除；旧 `/Applications/AzurLaneAutoScript.app` 及旧数据已于 2026-12-31 退役清理。

**运行时布局**（生产档；开发档把 `Alas` 换成 `Alas-Dev`，端口 `22367`，bundle ID `moe.taiho.alas.dev`）

| 路径 | 内容 |
| --- | --- |
| `~/Library/Application Support/Alas/upstream/` | `LmeSzinc/AzurLaneAutoScript` 克隆（含已应用补丁） |
| `~/Library/Application Support/Alas/venv/` | `uv` 管理的 Python 环境 |
| `~/Library/Application Support/Alas/config/` | `alas.json` 与多实例配置 |
| `~/Library/Application Support/Alas/models/` | OCR 权重（64 MB ONNX + ANE） |
| `~/Library/Application Support/Alas/state/` | `settings.json`、`runtime.json`、`shell_control.json` / `shell_control.sock`、`emulator_ownership.json`、`sync_state.json`、`last_failure.json`、`last_good_patch_bundle/` |
| `~/Library/Application Support/Alas/runtime/` | 桥接工作目录投影（config/logs/upstream 符号链接） |
| `~/Library/Logs/Alas/` | 日期日志 `YYYY-MM-DD_<instance>.txt`、`error/<ts>/`、`bridge.log` 与 `shell.log`（壳日志，5 MB × 3 轮转） |

## 常见问题

### 它和上游 swordfeng/alas-launcher、官方 ALAS 有什么区别？
官方 ALAS（LmeSzinc/AzurLaneAutoScript）需要自己准备 Python 环境；上游 [swordfeng/alas-launcher](https://github.com/swordfeng/alas-launcher) 是基于 Tauri 2 的跨平台壳（Windows / macOS / Linux）。本仓库是面向 macOS 26 的原生 Swift 重写：SwiftUI + AppKit 界面、受管 `uv` venv、最小补丁序列（`patches/`）+ 原子回滚、分栏工作区与桌面伴侣组件、菜单栏浮窗与模拟器舰队管理，不再支持 Windows / Linux（见[限制与故障排查](#限制与故障排查)）。

### 支持 Intel Mac 或较旧的 macOS 吗？
仅支持 macOS 26 及以上，目前只在 Apple Silicon / macOS 27.3 上验证；[GitHub Releases](https://github.com/Acfufu/alas-launcher/releases) 提供 arm64 预编译包，也可用 Xcode 与 uv 本机构建。旧系统请用上游 swordfeng/alas-launcher 或官方 ALAS。

### 需要 Docker 吗？
不需要。首次启动用 `uv` 在用户数据目录创建 venv，并按 `python-env/uv.lock` 安装锁定依赖，不依赖 Docker 或系统 Python。

### 首次启动会下载什么、要多久？
会克隆 `LmeSzinc/AzurLaneAutoScript` 上游仓库并用 `uv sync --frozen` 安装 Python 依赖，可能耗时数分钟；OCR 权重（ONNX/ANE）不随仓库分发，放在数据目录 `models/`。就绪后桥接监听 `127.0.0.1:22267`。

### 同步或补丁失败怎么办？
上游同步或打补丁失败会自动原子回滚到 `last_good_sha` 与补丁快照，详见[回滚手册](#回滚手册)。

### 无头模式和窗口模式功耗差多少？
实测（2026-12-29，M5 Air、AC 供电、游戏主界面，每模式 300 个样本、按相位取中位数）：无头模式比窗口模式整机省电约 0.6–1.1 W（整机 14–15 W 的 4–8%，主要来自 GPU 呈现管线），截图吞吐快约 7%。单轮实验、未做重复轮方差，数字仅供量级参考。

## 开发与测试

```bash
swift test

cd python-env && uv sync --frozen
uv run --project python-env --frozen ruff check bridge/
uv run --project python-env --frozen pyright bridge/
uv run --project python-env --frozen pytest bridge/tests/ -q

scripts/verify_patches.sh                 # 在干净上游上验证补丁可应用且可导入
scripts/check_patch_adoption.sh <上游检出目录>  # 反向试应用：探测已被上游采纳的补丁（金丝雀每日自动跑）
bash scripts/phase0_gate.sh               # Phase 0 全量门禁（克隆上游 + 补丁 + 冒烟 + bridge 测试）
scripts/dev_run.sh                        # 软链资源目录并启动 AlasDev（改 bridge 后重启引擎即生效）
```

CI（`.github/workflows/ci.yml`）在 push / PR 上运行 `bridge-and-patches`（ruff / pyright / pytest / manifest 校验）、`swift-macos`（`swift test` + `xcodegen`/`xcodebuild`）与 `docs`（`scripts/check_readmes.py` + cspell 校验双语 README 与 `AGENTS.md`）。`.github/workflows/upstream-canary.yml` 每日 03:00 UTC 用最新上游验证补丁与关键导入，失败时维护单条 `upstream-canary` Issue，恢复后自动关闭。推送 `vX.Y.Z` 标签会触发 `.github/workflows/release.yml`：校验标签与仓库内版本号一致后以 ad-hoc 签名构建 Release 应用并发布 GitHub Release（`Alas-<版本>.zip` + `.sha256`，以及用于崩溃符号化的 `Alas-<版本>.dSYM.zip` + `.sha256`）；发布说明取自 `.github/release-notes/<标签>.md`，缺省由 GitHub 自动生成。

### 开发热循环（bridge 改动免重装）

应用包内置桥接代码，常规改动需要重新构建安装；开发时可让应用直接从源码树加载资源：`scripts/dev_run.sh` 在 `~/Library/Application Support/Alas-Dev/dev_resources` 建立指向本仓库的软链目录（`alas_bridge/`、`patches/`、`python-env/`、`mcp/mcp_server.py`），并以 `ALAS_PROFILE=dev` + `ALAS_RESOURCES_DIR` 启动 `/Applications/AlasDev.app`（先 `scripts/build_install_mac.sh --dev` 构建；`--prepare-only` 只准备目录）。修改 `bridge/alas_bridge` 后在应用内点「重启引擎」即加载新代码，无需重装或重新签名。

等效的界面开关位于设置 →「MCP 与诊断」→「开发者」：打开「使用开发资源目录」并填写包含 `alas_bridge/__main__.py` 的目录（默认预填上述软链目录）。开关默认关闭、下次启动应用生效；资源根优先级为 `ALAS_RESOURCES_DIR` 环境变量 > 已启用的开发者设置（目录有效时）> 应用包内 `Contents/Resources`，数据目录（设置、日志、档案）不受影响。

Bridge 的 OpenAPI 契约由 `bridge/tests/test_openapi_contract.py` 对照 `bridge/tests/openapi_snapshot.json` 固定（忽略 `info.version`）；改动路由或模型后运行 `UPDATE_OPENAPI=1 uv run --project python-env --frozen pytest bridge/tests/test_openapi_contract.py -q` 重生成快照，并随改动一起提交。

## 补丁维护

- **唯一入口**：所有对上游的修改都放在 `patches/`；`patches/manifest.json` 记录 `upstream_base`、每个补丁的 `id` / `file` / `summary` / `source_commit` / `upstream_status` / `assets_overlay` / `hotfix_refs`。
- **新增或修改补丁**：从干净上游生成最小补丁 `patches/NNN-topic.patch`，在 `manifest.json` 登记并写明来源提交与是否等待上游合并；运行 `scripts/verify_patches.sh` 与 `pytest bridge/tests/ -q`，提交时保持 CI 全绿。
- **精简**：上游已合并的修复应从 manifest 与目录中移除，只保留仍需要的热修；优先向上游提 PR，避免分叉膨胀。每日金丝雀会对等待上游的补丁做反向试应用（Applied-Upstream 探测，`scripts/check_patch_adoption.sh`），命中即提示可退役，移除前仍需人工确认；绿色金丝雀命中时自动开启并保持更新一条 `patch-adoption` 标签 Issue（仅提醒，探针不会改动 manifest）。
- **运行时行为**：应用启动或手动更新时会把补丁重新应用到干净上游检出；不要在 `upstream/` 中手工改代码，改动会在下次同步时被重置。
- **权重资产**：ONNX/ANE 权重不进仓库，放在数据目录 `models/`；通过 `ALAS_OCR_MODEL_DIR` 与 `ALAS_OCR_BACKEND`（`cpu` / `ane`）传给桥接。

### 术语对照

这套机制的所有零件都有成熟的行业名字；本仓库主词用「补丁序列 / patch series」，旧文案中的「补丁队列 / patch queue」为同义词，代码状态里的 `patch_bundle` 指已应用补丁束的快照。

| 行业术语 | 本仓库对应 | 说明 |
| --- | --- | --- |
| [补丁序列 / patch series](https://stacked-git.github.io/) | `patches/` 整体 | 按序应用、构成一个整体工作单元的一组补丁；StGit 对 Quilt 与 Mercurial mq 的概括是 "a stack (or "queue" or "series") of patches" |
| [钉住基线提交 / base commit](https://git-scm.com/docs/git-format-patch) | `manifest.json` 的 `upstream_base` | 记录补丁序列应用到的已知上游提交（git format-patch `--base` 同义） |
| [三方合并应用 / 3-way apply](https://git-scm.com/docs/git-apply) | 同步引擎的按序应用 | 冲突时留标记可诊断，而非整批失败（`git apply --3way`） |
| [上游采纳状态 / Forwarded / Applied-Upstream](https://dep-team.pages.debian.net/deps/dep3/) | `manifest.json` 的 `upstream_status` | DEP-3 补丁头语义：是否已送上游、是否已被上游采纳（对应 `hotfix-pending-upstream` / `permanent-runtime`） |
| [金丝雀 / canary](https://sre.google/workbook/canarying-releases/) | `.github/workflows/upstream-canary.yml` | 每日对未修改上游 HEAD 的限时先行验证 |
| [无缝回滚 / seamless rollback](https://source.android.com/docs/core/ota/ab) | `state/last_good_patch_bundle/` + `sync_state.json` | 失败即回上一个已知好状态，保持可用（Android A/B 无缝更新同义） |
| [冒烟测试 / smoke test](https://en.wikipedia.org/wiki/Smoke_testing_(software)) | 补丁应用后的导入检查 | 少而浅的关键路径测试，坏即拒收整个同步 |
| [供应商树 / vendoring](https://go.dev/ref/mod) | `upstream/` 运行树 | 外部项目在本地的只读副本（Go vendor 同义）；手改会在下次同步被重置 |
| [叠加层 / overlay](https://docs.kernel.org/filesystems/overlayfs.html) | `manifest.json` 的 `assets_overlay` | 不进补丁 diff、在补丁之上覆盖的资源层 |
| [系列文件 / series file](https://manpages.debian.org/unstable/dpkg-dev/dpkg-source.1.en.html) | `manifest.json` | 有序补丁清单 + 每项元数据（Debian `debian/patches/series` 同义） |

## MCP Server

本地 stdio MCP Server 位于 `/Applications/Alas.app/Contents/Resources/mcp/mcp_server.py`（无第三方依赖，Python 3.11+）。在「设置 → MCP 与诊断」可复制客户端 JSON 配置；服务端从 `state/runtime.json` 读取端口与 bearer token 调用本机 `127.0.0.1/api/v1`，并自动发现同目录的 `state/shell_control.json` / `shell_control.sock`（0600 权限 + 同 UID + bearer token 校验）将模拟器控制转发给 `Alas.app` 执行。提供 12 个工具：`alas_health`、`alas_instances`、`alas_scheduler_status`、`alas_scheduler_start`、`alas_scheduler_stop`、`alas_notify`、`alas_logs`、`alas_schema`、`alas_emulators`、`alas_emulator_start`、`alas_emulator_stop`、`alas_emulator_restart`。

## 回滚手册

### 迁移与退役状态（2026-12-27 迁移；观察期 2026-12-30 提前结束；旧版 2026-12-31 退役）

本仓库已从旧 Tauri 2（Rust）跨平台壳迁移到纯 Swift 原生壳。当前主线是 `Sources/`、`bridge/`、`patches/` 与 `python-env/`；旧 Rust/Tauri 目录（`src/`、`ui/`、`assets/patches/`、`Cargo.toml` 等）及旧 CI 任务已于 2026-12-30 移除。旧 `/Applications/AzurLaneAutoScript.app`、旧数据与旧 fork（`Acfufu/AzurLaneAutoScript` 已归档只读）已于 2026-12-31 退役清理，回退不再依赖旧应用。

### 1. 上游同步或补丁失败

- 应用更新是原子的：只要改动过运行树后任一步失败（拉取、应用补丁、导入校验），会自动 `git reset --hard` 回 `last_good_sha` 并恢复 `state/last_good_patch_bundle/` 中的补丁快照；更新页会显示失败原因与回滚结果。
- 查看 `~/Library/Logs/Alas/bridge.log` 与「Updates」页的错误信息；确认是上游变更后，按[补丁维护](#补丁维护)更新补丁并验证，再手动触发更新。
- 不要直接编辑 `~/Library/Application Support/Alas/upstream/`：任何手工修改都会在下次同步时被覆盖或触发校验失败。

### 2. 应用本体或数据恢复

- **应用本体回滚**：从历史 GitHub Release 下载上一版本的 `Alas.app`，或检出历史 tag 重新执行 `scripts/build_install_mac.sh --release` 覆盖安装 `/Applications/Alas.app`。
- **配置与状态备份**：手动改动前备份 `~/Library/Application Support/Alas/config/` 与 `state/settings.json`。`state/runtime.json` 在引擎启动时自动重写。
- **彻底重建运行环境**：退出应用后，把 `~/Library/Application Support/Alas/`（保留 `config/` 备份）与 `~/Library/Logs/Alas/` 重命名到备份位置，重新启动应用即可重新克隆上游、构建 venv 并写入默认状态；确认无误后再删除旧备份。

## 限制与故障排查

- 仅面向 macOS 26+（预编译包仅支持 Apple Silicon / arm64），当前无 Windows / Linux 支持，也不提供应用二进制自动更新（上游内容会自动更新）。
- 通知权限等系统授权保存在 TCC 中，重构建/重签同一 bundle ID 不会重置；被拒绝后需到系统设置手动重新允许。
- 菜单栏图标在关闭主窗口后保持运行；可在「设置 → 通用 → 后台」或控制中心隐藏菜单栏图标，隐藏后可从设置窗、灵动岛控制中心或重新打开 Alas 恢复；若菜单栏图标与灵动岛同时关闭，需重新打开 Alas 访问主窗口与设置；如需彻底退出，可先恢复菜单栏图标再使用菜单栏菜单，或在主窗口 / 应用菜单中退出。
- 模拟器控制默认档位为 `manual`；`selfheal` 档位会对崩溃的模拟器自动重启，并在 300 秒内连续崩溃时熔断等待手动启动。`MaaEnd.app` 运行时阻止启动模拟器。
- 首次启动慢或界面等待：查看 `~/Library/Logs/Alas/bridge.log`，通常是 `uv sync` 或上游克隆耗时。
- 壳自身排障：日志终端可在 `ALAS | 壳` 之间切换，壳日志写入 `~/Library/Logs/Alas/shell.log`（5 MB × 3 轮转）；在「设置 → MCP 与诊断」可调整日志级别（DEBUG/INFO/WARNING/ERROR）、定位壳日志文件并查看最近一次失败快照（`state/last_failure.json`，含 `bridge.log` 末尾 2 KB）。一键**导出诊断包（zip）**：版本/profile/路径摘要、`shell.log`、`bridge.log` 尾部、最近失败快照、同步状态、补丁清单、错误目录索引与崩溃报告索引；token 等凭据统一脱敏，家目录改写为 `~`。诊断页同时可直接打开崩溃报告目录（`~/Library/Logs/DiagnosticReports`）。
- 模拟器列表为空：确认 `~/.android/avd/*.ini` 存在（或设置 `ANDROID_AVD_HOME`）且 Android SDK 路径正确，然后点击模拟器页的重新扫描按钮。
- 端口冲突：在「设置 → General」修改端口（下次引擎启动生效），或退出占用 `22267` 的其他实例。

### 崩溃报告符号化

Release 构建会产出 dSYM，本地路径在 `build/dSYM/Alas-<版本>/Alas.app.dSYM`；每个 GitHub Release 也附带 `Alas-<版本>.dSYM.zip`。拿到崩溃报告后，先用 `dwarfdump --uuid /Applications/Alas.app/Contents/MacOS/Alas` 查出二进制的 UUID，解压 dSYM 并用 `dwarfdump --uuid Alas.app.dSYM` 确认 UUID 一致，再用 `atos -o Alas.app.dSYM/Contents/Resources/DWARF/Alas -arch arm64 -l <加载地址>` 把报告中的地址还原成函数名与行号。

## 许可

本项目沿用 GPLv3 许可，参考并感谢 [swordfeng/alas-launcher](https://github.com/swordfeng/alas-launcher) 与 [LmeSzinc/AzurLaneAutoScript](https://github.com/LmeSzinc/AzurLaneAutoScript)。
