# ALAS macOS 加速适配与性能优化研究（2026-12-29）

- **状态**：研究阶段——两轮 grilling 共识已拍板；S0 待跑；未改 `Sources/`、`bridge/`、`patches/`
- **对象**：alas-launcher（Swift 壳 + bridge + patches）与 macOS 上的 Android emulator / ALAS payload 的端到端加速与功耗
- **证据来源**：2026-10-27 功耗基线（`probe/`）、2026-12-29 headless 对照（仓库外 `~/Codehub/_lab/headless-vs-windowed/`）、2026-12-29 ANE/QoS 调研（`docs/FACTS.md`、`docs/DECISIONS.md`）、2026-10-29 债务台账 P1-1（`reports/debt-ledger-2026-10-29.md`）
- **决策方式**：grilling 两轮（R1 Q1–Q9 / R2 Q1–Q8）全部按推荐落定

## 1. 共识决策

### 1.1 目标与口径

- **主指标**：端到端关键路径时延（每步与每任务 p50/p95）。关键路径 = 屏幕变化 → screencap → 模板/OCR → 决策 → adb 输入 → guest 生效。
- **约束指标**：整机功耗底噪（powermetrics `Combined Power (CPU + GPU + ANE)`，中位数）。
- **门槛**：稳定性（gfxstream GPU timeout / VkDevice lost、MaaEnd vid probe 崩溃、自愈触发）——不能变坏即可，不占主线。
- **排序依据**：Amdahl 占比（实测杠杆表，见 §2.2）。

### 1.2 杠杆与执行顺序

1. **P0** headless 默认化（已有一键切回窗口）
2. **P1** guest 渲染降压（硬约束：不改 guest 逻辑分辨率）
3. **P2** 截图 raw 路径
4. **关闭** ANE/CoreML 支线：保留 `ALAS_OCR_BACKEND=ane` 可选开关（默认 `cpu`），不再投入

### 1.3 变更边界

- 研究阶段允许：`probe/` 脚本与 `probe/out/` 产物、`reports/`、`docs/`。
- 研究阶段不动：`Sources/`、`bridge/`、`patches/`；P2 只做可行性判定 + 补丁草案设计，批准后再开 019 号补丁。
- 允许试验：emulator 启动参数/环境、AVD 配置非分辨率项、adb 可改的 guest 设置。
- 禁止：改 guest 逻辑分辨率（AVD `hw.lcd.width=720` / `hw.lcd.height=1280`，横屏 1280×720 是 ALAS 模板坐标系）；手改 `upstream/`（上游改动只走 `patches/` + `patches/manifest.json`，并过 `scripts/verify_patches.sh`）。
- 默认值翻转（实施期）：`emulatorDefaultHeadless=true`、`emulatorQuickSwitch=true`；存量显式保存值不覆盖（当前默认均为 `false`，`Sources/AlasCore/Settings/AppSettings.swift:81-82`）。
- 第二梯队：bridge/launcher 空闲轮询只进本报告清单（§3.5），本轮不实施。

### 1.4 验收门槛（初版；S0 噪声底后只收紧不放宽）

| 项 | 门槛 | 现状（单次、仅 AC） |
|---|---|---|
| P0 headless 默认化 | 系统功耗中位降 ≥0.5W；截图 p50 不劣于 windowed | 整场 Combined 中位 14.55 vs 15.08W（−0.53W）；P0/P4 稳定相位 ΔCPU+ΔGPU −1.07 / −1.14W；截图 p50 356 vs 417ms |
| P1 guest 渲染降压 | 整机功耗降 ≥1W（杠杆估算区间 1–4W） | 未测（机制待 S2） |
| P2 截图 raw | 截图 p50 ≤220ms | 现状 389ms；raw 实测 182ms |
| 通用 | Δ 必须超过 S0 测出的噪声底；单次运行结果不进结论 | 噪声底未测 |

### 1.5 测量协议与场景

- **固定场景**：沿用 2026-10-27 baseline 相位协议 P0–P6（Azurelane 5554 + 游戏前台 + ALAS webui 空闲；`probe/phase_driver.sh`）。真任务跑图另开一组，不混进门槛。
- **方法**：每一测点 AC 与电池各 ≥3 次；报 p50/p95；噪声底落附录后锁定门槛。
- **遥测**：低开销手段（powermetrics 低频采样、logcat、adb ping、ShellLog）；任务运行时禁止叠加高频 screencap/高频轮询（"位移效应" + 单帧 389ms，见 §2.1/§2.2）。
- **P1-1**：独立脚本（`probe/`），整夜低开销遥测定性（logcat 时间窗切片 + 60s adb ping RTT；严禁高频 screencap）。

### 1.6 交付与落盘

- 本报告：`reports/perf-research-2026-12-29.md`（研究产物，随变更提交）。
- 定论性条目补 `docs/DECISIONS.md`：本次新增 ANE/CoreML 支线关闭条（`docs/FACTS.md` 已有 2026-12-29 CoreML/QoS 三条，不重复）。

## 2. 证据基线（已实测）

### 2.1 功耗底座与位移效应（2026-10-27，M5 Air / Azurelane 5554）

- 游戏前台渲染时：CPU Power 稳态 ~7.0W（开场瞬时 12.9W），GPU ~1.2–1.5W，ANE 0（`probe/out/baseline_report.md`）。
- E-Cluster 驻留 99%+ @2.3–2.6GHz；S-Cluster ~100% @3.9–4.1GHz；GPU 驻留 58–68% @613–723MHz。
- qemu 稳态 ~101% CPU（≈1 整核）；screencap 突发 178%；P6 combined 214%。
- **位移效应**：探针负载不增加净功耗，而是抢走 qemu 周期（游戏降帧）——功耗地板在 emulator 本身，ALAS 侧管线是零头。
- 分相位（mW median）P0_idle CPU 7029 / GPU 1360；P1_screencap 7702 / 1264（qemu 178%）；P2_ocr_cpu 6016 / 1315；P3_ocr_coreml_mixed 5832 / 1380；P4_ocr_coreml_bucket 6103 / 1333；P5_template 6520 / 1220；P6_combined 6256 / 1263（qemu 214%）。

### 2.2 关键路径分段微基准（2026-10-27）

| 段 | 实测 | 备注 | 来源 |
|---|---|---|---|
| `screencap -p` | avg 388.6ms / p50 383.9ms / max 509.2ms；2.574 fps 持续；1.39MB/帧 | 部署默认 | `bench_P1_screencap_png.json` |
| screencap raw | 182ms/帧（1.9–2.1×） | 免设备端 PNG 编码 + 宿主解码；改 payload 调用层 | `baseline_report.md` |
| OCR CPU (mixed) | p50 4.078ms / avg 7.968ms / 124.1 ops/s | 基准 | `bench_P2_ocr_cpu.json` |
| OCR CoreML mixed | p50 5.368ms / avg 9.495ms / 104.2 ops/s | parity 全 true；比 CPU 慢；ANE 0 | `bench_P3_ocr_coreml_mixed.json` |
| OCR CoreML bucket | p50 5.025ms / avg 9.286ms / 106.6 ops/s | 仍慢；ANE 0 | `bench_P4_ocr_coreml_bucket.json` |
| OCR static-N + bucket | p50 4.644ms / avg 8.449ms / 117.2 ops/s | 仅静态 N 不够，ANE 0 | `bench_P4s_staticn.json` |
| OCR static-N + W640 | p50 8.016ms / avg 8.096ms / 122.2 ops/s；ANE ~311mW；ΔCPU +1.14W vs +1.60W（省 ~450mW） | pad 浪费 5–30×；真实节奏收益 ≤0.3W | `bench_P4s_static640.json`、附录 B |
| cv2 模板匹配 | avg 94.68ms / p50 97.93ms（2 线程）；P6 117.96ms | 非 NN，无 ANE 路径；杠杆在 ROI/降频 | `bench_P5/P6_template.json` |
| scrcpy 1.20 | 判死：① 剪贴板监听 `NoSuchMethodException`；② 双连接握手；③ API 36 移除 `SurfaceControl.createDisplay` | 需 scrcpy 2.x / droidcast，超补丁范畴 | 附录 A |

杠杆排序（10-27）：① guest 渲染降压（FPS/分辨率，估算 1–4W）；② 截图链路 raw（每帧省 ~200ms，延迟减半）；③ ANE 化 OCR（≤0.3W，已关闭）。

### 2.3 headless vs windowed（2026-12-29，AC，M5 Air，单次）

来源：`~/Codehub/_lab/headless-vs-windowed/`，合并表 `out/report_final_run1h_run2w.md`（headless=run1、windowed=run2；run1-windowed 因后台任务污染已弃用）。

- **整场 Combined 中位**：14.55W（headless）vs 15.08W（windowed）→ −0.53W（−3.5%）。
- **分相位 ΔCPU+ΔGPU（mW）**：P0_idle −1066、P4_loop −1138（稳定省）；P1_screencap −47、P2_ocr +319（打平/噪声内）；P3_template −2133（与另一轮不一致，不采信）。
- **GPU 呈现**：headless 238–402 vs windowed 576–763mW（WindowServer 不合成模拟器窗口）。
- **qemu CPU%**：P0/P1/P4 为 45/140/142 vs 57/152/153 → −11~13pp；P2/P3 −1~−3.6pp。
- **截图吞吐**：headless 2.369 fps / p50 356.3ms / avg 422.1ms vs windowed(run2) 2.214 fps / p50 417.0ms / avg 451.7ms → fps +7%，p50 −61ms。
- **qemu RSS**：1.2–2.5GB，无差异。
- **可信度边界**：单次、仅 AC、无重复；只 P0/P1/P2/P4 方向可信；ANE rail 被环境流量污染（见 §2.4），不据此下结论。

### 2.4 ANE / CoreML / QoS（2026-12-29 终审）

- **ANE 可达份额 ≈ 仅 OCR**：只有 cnocr OCR 推理是 CoreML/ANE 可达通道（`patches/001` 的 `ALAS_OCR_BACKEND=ane`，w640 静态模型）。实测 ANE 会话 ~3.7–4.6ms/call vs CPU 3.9–4.3ms → **零增益**。大头（qemu 87–214% CPU、cv2 模板 94.7ms/call、adb screencap 388ms/帧）都不可上 ANE。
- **CoreML EP 选项坑（ORT 1.29.0）**：`MLComputeUnits` 只认 CamelCase `CPUAndNeuralEngine`（小写会报错后静默退回 CPU-only）；`ModelFormat: MLProgram` 编译 ALAS 静态模型失败；`ModelFormat: NeuralNetwork` + `MLComputeUnits: CPUAndNeuralEngine` 才建出 ANE-eligible 会话。
- **ANE rail 归因不可靠**：本机环境底流 idle 282–364mW、36–41% 非零采样（疑似 emulator NNAPI + 其他 CoreML 应用）；10-27 的 311mW 落在该区间内，不能单凭 rail 证明净收益；每算子归因需 Xcode Instruments/xctrace（未跑）。
- **QoS 抬升 no-op**：ALAS 树（Alas.app → bridge → engine → adb）已通过 LaunchServices 继承 `USER_INTERACTIVE` 0x21（最高带）；0x20/0x10 self-raise 全 EINVAL；`posix_spawnattr_set_qos_class_np` 全值 EINVAL；`taskpolicy` 只能压低；同带无法仲裁（0x21 对 16× UTILITY 竞争者得 88–96%，同带对半 33/33）。
- 来源：`docs/FACTS.md` 2026-12-29 条目 1–3、`docs/DECISIONS.md`、`probe/out/ane_q1/`。

### 2.5 Tail latency：P1-1 夜间卡顿（2026-10-29）

- 现象：00:56–01:02 岛屿订单页 UI 响应 21–38s（正常 2s）→ GameStuck / 连点超限；04:30 NetworkDown（adb offline 属排查连拍自伤，别归因）；06:09–06:11 复发（submit 后 33s 无响应、ACCEPT 持续可见被点 11 次 → 连点超限 exit(1)）。
- 假设（待证）：模拟器用户态网络栈（slirp）间歇停顿 / guest DNS / 宿主 Wi-Fi 省电 / 游戏频道 SDK 后台行为。
- 推进（已拍板）：logcat 时间窗切片；宿主侧 Wi-Fi 省电/VPN/`log show`；60s `adb shell ping` RTT 记录脚本（`probe/` 下新增）；**严禁高频 screencap**。
- 来源：`reports/debt-ledger-2026-10-29.md` P1-1。

### 2.6 稳定性门槛（issue 草稿，未发）

- gfxstream AGX GPU timeout / `kIOGPUCommandBufferCallbackErrorTimeout` / VkDevice lost / SEGV（`reports/issues/draft-1-gfxstream-device-lost.md`）。
- MaaEnd / MaaFramework vid probe 崩溃（`reports/issues/draft-3-maaend-vid-probe.md`）。
- 与 headless / MoltenVK ICD pinning（`ANDROID_EMU_VK_SELECT_ICD=moltenvk`） / GuestAngle 组合的风险面同向；**稳定性作为门槛**，不达标即回退（含 P0 默认化失败时切回窗口）。
- 注意：以上草稿未获授权发送，保持草稿状态。

## 3. 分阶段实施计划

### S0 方法学与遥测（先决；只动 `probe/` 与文档）

- 目标：锁定噪声底与门槛数字；建 P1-1 遥测脚本；采集 wakeups 基线。
- 工作项
  1. 固定协议 P0–P6 × AC/电池 × ≥3 次基线；报 p50/p95 与噪声底（写入本报告附录）。
  2. 写 `probe/` P1-1 遥测脚本：60s `adb shell ping <游戏服务器>` RTT 记录 + logcat 时间窗切片；整夜窗口一次。
  3. powermetrics wakeups 基线（支撑 §3.5 清单定量，不改代码）。
- 退出条件：噪声底数字落附录；§1.4 三项门槛按噪声底复核（只收紧不放宽）；P1-1 遥测脚本可一键跑。
- 边界：不改 `Sources/`、`bridge/`、`patches/`。

### S1 P0 headless 默认化（报告批准后）

- 改动：`emulatorDefaultHeadless` → `true`、`emulatorQuickSwitch` → `true`（`Sources/AlasCore/Settings/AppSettings.swift:81-82`）；存量显式保存值不覆盖；现有 `-no-window -feature GuestAngle` 启动参数逻辑不动（`Sources/AlasCore/Emulators/EmulatorFleetModels.swift:401`）。
- 验收：系统功耗中位降 ≥0.5W 且截图 p50 不劣于 windowed（AC+电池各 ≥3，超噪声底）。
- 风险/回退：稳定性门槛不达标或崩溃率上升 → 恢复默认 `false`；一键切回窗口保留（`EmulatorFleet.swift:226` `switchMode`）。
- 注：headless 现有单次 lab 结果为 −1.07/−1.14W（P0/P4）与 356 vs 417ms，需 S0 重复验证后才算成立。

### S2 P1 guest 渲染降压（研究 + 试验）

- 机制候选顺序（硬约束：不动 720×1280 逻辑分辨率）
  1. emulator 层启动参数/环境（窗口状态、GPU 模式、feature 开关）——emulator 无现成 FPS 旋钮，先查证。
  2. adb 可改的 guest 内游戏画质/帧率设置。
  3. AVD config 非分辨率项（density、ram、gpu.mode 等；现 `hw.gpu.mode=host`、density 320、ram 6144）。
- 否决条件：任何改变截图尺寸/坐标（1280×720 模板）的机制；任何需要手改 upstream 的机制。
- 验收：整机功耗中位降 ≥1W（杠杆估算 1–4W）且关键路径时延不劣化；超噪声底。
- 待测：机制是否存在/可逆/对 ALAS 模板与 OCR 的影响；风险面与崩溃暴露面是否同向恶化。

### S3 P2 截图 raw 路径

- 研究阶段：可行性判定 + 补丁草案设计——确认上游 ALAS 的 `screencap` 调用点与 raw 变体改法、与现有 payload/patch 的关系（`patches/001` 已改 OCR 后端，截图链路改动另立补丁）。
- 批准后：新建 `patches/019-*.patch`、登记 `patches/manifest.json`、过 `scripts/verify_patches.sh`。
- 验收：截图 p50 ≤220ms（当前 389ms；raw 实测 182ms）。
- 备选（本轮不做）：scrcpy 2.x / droidcast(MJPEG)（超出补丁范畴）。

### 3.5 第二梯队清单（只记录，本轮不实施）

待量 wakeups 的轮询/定时器（初筛，以 S0 powermetrics wakeups 实测为准）：

| 位置 | 周期 | 性质 |
|---|---|---|
| `Sources/AlasApp/AppModel+Phase2.swift:156` | 15s | fleet refresh loop（常驻） |
| `Sources/AlasCore/Emulators/EmulatorFleet.swift:258` | `policy.pollInterval` 默认 15s（`EmulatorFleetModels.swift:197`） | self-heal poll loop（常驻） |
| `bridge/alas_bridge/app.py:112-121` | 0.5s | bridge watcher loop（bridge 运行期间） |
| `bridge/alas_bridge/__main__.py:19`（`ALAS_BRIDGE_HEARTBEAT_SECONDS`） | 默认 15s | SSE heartbeat |
| `Sources/AlasCore/Runtime/BridgeSupervisor.swift:354-362` | 250ms | bridge exit monitor（bridge 运行期间） |
| `Sources/AlasCore/BridgeClient/BridgeClient.swift:411` | 退避 | reconnect backoff（仅断连时） |

非轮询（一次性定时器/瞬态，不计底噪）：`AppModel.swift:1416/1431`、`AppModel+Phase2.swift:552`（2s 剪贴板复位）、`AppDelegate.swift:85`（6s 退出超时）、`AppModel.swift:723`（250ms shutdown retry）、`BridgeSupervisor.swift:280`（启动就绪轮询）。

## 4. 未测 / Not run 清单

- 电池供电态、热节流（thermal state）下的全部数字（现有 lab 均 AC）。
- 重复测量与噪声底（现有全部单次）——S0。
- headless 长跑稳定性/自愈触发率。
- P1 机制可行性：emulator 层 FPS 旋钮、adb 可改 guest 设置、AVD 非分辨率项。
- raw 截屏的上游调用点与补丁草案（S3 之前不做）。
- 冷启动/首装耗时（patch 001 的 ONNX 权重不随补丁分发，首次下载/初始化未量）。
- ANE 每算子归因（Xcode Instruments/xctrace，未跑）。
- bridge/launcher wakeups 实测（§3.5 仅静态清单）。
- scrcpy 2.x / droidcast 路线。
- 真任务跑图端到端 p50/p99 基线。

## 5. 约束与风险

- **逻辑分辨率耦合**：1280×720 是 ALAS 模板坐标系；禁改 `hw.lcd.width/height` / `wm size`。
- **遥测污染**："位移效应" + screencap 389ms/帧 → 只允许低开销遥测。
- **稳定性门槛**：gfxstream GPU timeout / VkDevice lost / MaaEnd vid probe 崩溃；headless + MoltenVK pinning + GuestAngle 组合是风险面。
- **上游约束**：上游改动只走 `patches/`；`scripts/verify_patches.sh` 必须过；不手改 `upstream/` 或 runtime 树。
- **issue 草稿**：draft-1/2/3 未授权发送，保持草稿。

## 6. 参考与复现

- `probe/README.md`：探针清单与复跑命令（`bench_ocr.py`、`bench_screencap.py`、`bench_template.py`、`phase_driver.sh`、`run_baseline_admin.sh`、`run_p4_admin.sh`、`parse_power.py`）。
- `probe/out/baseline_report.md`、`probe/baseline-2026-10-27.md`（含附录 A scrcpy、附录 B P4 ANE 复验）。
- `~/Codehub/_lab/headless-vs-windowed/`：headless/windowed 对照 harness（`scripts/`、`out/report_final_run1h_run2w.md`）。
- `docs/FACTS.md`（2026-12-29 QoS / CoreML EP / live band 三条）、`docs/DECISIONS.md`。
- `reports/debt-ledger-2026-10-29.md` P1-1。
- 外部术语参考：Dapper（critical path）、Amdahl's law、Google SRE Book ch.4（tail latency）、Barroso & Hölzle（energy proportionality）、Android Frame Pacing、Apple Energy Efficiency Guide: Minimize Timer Usage、ONNX Runtime CoreML EP、Prometheus configuration、Brendan Gregg（flame graphs / off-CPU）。
