# Draft 3 — MaaEnd（九/十号：设备扫描开 vid 探测杀 AVD）

**目标**: https://github.com/MaaEnd/MaaEnd （已定位；建议抄送 https://github.com/MaaXYZ/MaaFramework —— vid probe 行为在 MaaFramework 的 AVDExtras 控制器里，`AdbDevice::request_avd_config()` 于设备枚举阶段自动开启）
**状态**: 草稿，未发送。2026-12-29 已按当日复发更新证据（见文末「2026-12-29 复发」）。提交前需用户过目。

---

## 标题

MaaEnd 设备枚举/连接会自动对 AVD 开启 AVDExtras vid 探测，触发 Android emulator (macOS) 宿主侧崩溃，杀死正在运行的 AVD

## 正文

### 环境

- macOS（Apple Silicon, arm64）
- 2026-10-27 现场：Android emulator **37.2.12.0 (build_id 16428233, 37.2.12)**，gfxstream 后端；MaaEnd 内置 **MaaFramework 5.15.0-beta.1** 的 AVDExtras 控制器；三台 AVD：Azurelane（`-feature GuestAngle`，guest ANGLE→Metal）、Arknight（原生 guest GL）、Endfield
- 2026-12-29 复发现场：macOS 27.3.1 (26C91)，Android emulator **37.3.10.0 (build_id 16970787, 37.3.10)**，gfxstream 后端；MaaFramework **v6.0.0-beta.3**（MXU 前端）；Azurelane **windowed 模式**（`-avd Azurelane -netdelay none -netspeed full -no-snapstorage -port 5554`，无 `-feature GuestAngle`）

### 现象

MaaEnd 的设备列表刷新（扫描）会对**它并未连接**的 AVD 开启 vid 探测（AVDExtras 的视频流句柄）。在 macOS 模拟器上，这条宿主侧捕获路径本身有崩溃缺陷（已另行报给 Google issuetracker），结果是"扫一眼设备列表，别的 AVD 死了"：

- 2026-10-27 **05:40:40** 与 **13:23:35**：扫描对 Azurelane（GuestAngle）开 vid → qemu `EXC_BAD_ACCESS` 于 `FrameBuffer::Impl::sendReadbackWorkerCmd`（readback worker 线程），模拟器整进程死亡。该 AVD 此前运行正常、与 MaaEnd 无连接。
- 2026-10-27 **13:45:43** 扫描对仅剩的 Arknight（原生 GL）开 vid → 15 秒后（**13:46:01**）qemu 崩于 compose teardown（`rcCompose → postImpl → teardownContext → eglMakeCurrent → GLRResourceList::addFence` SEGV）。原生 GL 路径同样不免疫。
- 同日 Endfield 吃过同款 vid 探测两次而幸存（与其余两台同版本模拟器）——说明崩溃依赖 guest 渲染配置，但"扫描即开 vid"是把所有 AVD 暴露在这个风险下的行为。
- 2026-12-29 **09:11:31**：MaaEnd（MaaFramework v6.0.0-beta.3）打开后自动连接唯一在线设备 Azurelane（此前该 AVD 已正常运行，不含 `-feature GuestAngle`）→ 连接控制器时发 `adb -s <serial> emu screenrecord webrtc start` → **~370 ms 后** qemu 崩于同一条 `FrameBuffer::Impl::sendReadbackWorkerCmd`（readback worker 线程），AVD 整进程死亡。这次触发的不是"扫描未连接 AVD"，而是"**连接时**自动开 vid 探测"：枚举阶段只把 `extras.avd.enable=true` 写进设备配置，真正的 `screenrecord webrtc start` 发生在随后 connect 的 `ScreencapAgent::init()`。

崩溃栈（.ips faulting thread 原帧）：

```
# GuestAngle AVD（readback 路径）
0  gfxstream::host::FrameBuffer::Impl::sendReadbackWorkerCmd(...)
1  gfxstream::base::WorkerThread<FrameBuffer::Impl::Readback>::ThreadLoop()

# 原生 GL AVD（compose teardown 路径）
0  AppleMetalOpenGLRenderer  GLRResourceList::addFence(GLRResource*)
1  AppleMetalOpenGLRenderer  GLDContextRec::flushContext(bool)
2  libgfxstream_backend.dylib  translator::egl::eglMakeCurrent(...)
3  … DisplaySurfaceGlContextHelper::teardownContext()
4  … FrameBuffer::Impl::postImpl(...) ← compose ← rcCompose
```

### 请求

1. 设备**枚举/扫描**阶段不要自动为 AVD 打 `extras.avd.enable`。当前 `MaaToolkit` 的 `AdbDevice::request_avd_config()` 对任何 `emulator-*` 且 `ro.product.model` 为 `android sdk*`/`sdk_*` 的设备无条件开启（v6.1.0-rc.1 `source/MaaToolkit/AdbDevice/AdbDeviceFinder.cpp` L325-345，L343 写入）。
2. **连接**阶段也不要默认启动 vid 视频流：`ScreencapAgent::init()` → `AVDExtras::init()` → `AVDExtras::start()` 发 `adb emu screenrecord webrtc start`（v6.1.0-rc.1 `source/MaaAdbControlUnit/EmulatorExtras/AVDExtras.cpp` L29-41、L70）。vid 流建议改为用户显式开启（默认关，或按平台白名单——macOS 当前两版模拟器均复现），在真正需要 AVD 截图方式时再起，断开后关闭，失败时优雅降级回其他 screencap 方式。

如果 MaaEnd / MaaFramework 侧短期改不了，希望提供一个关闭 AVD vid 探测的开关。

我们侧目前的规避：MaaEnd 运行期间禁止非豁免 AVD 启动（互斥规则）；但这挡不住反序——AVD 已在运行时打开 MaaEnd（2026-12-29 正是这种顺序）。两套工具本该可以同机共存。

### 时间线（取证）

- 13:45:43 MaaEnd 刷新设备列表（进程活动与 adb 调用序列）
- 13:45:58 前后 对 5556（Arknight）开 vid 探测
- 13:46:01 qemu-system-aarch64 SIGSEGV（.ips 134601）

（另有 05:40:40 / 13:23:35 两次同签名崩溃，均落在被扫描但未连接的 Azurelane 上。）

### 2026-12-29 复发（取证）

- 03:10:37 Azurelane 启动（windowed；`-avd Azurelane -netdelay none -netspeed full -no-snapstorage -port 5554`），运行正常
- 09:11:29–30 MaaEnd/MXU 打开；MaaToolkit `AdbDeviceFinder::find()` → `try_device` → `request_avd_config`：`serial` 为 `emulator-*` 且 `ro.product.model` = `android sdk*` → 写入 `config["extras"]["avd"]["enable"]=true`（maafw.log 09:11:30.910 `AVDExtras enabled for ...`）
- 09:11:31.106 自动连接已保存实例（唯一在线 ADB 设备）：Adb controller `config={"extras":{"avd":{"enable":true}}}`，`screencap_methods` 含 `AVDExtras`
- 09:11:31.110 `adb -s emulator-5554 emu screenrecord webrtc start`（`AVDExtras::start()`）
- 09:11:31.394 `AVDExtras::start()` 未拿到 OK（`Expected OK but got [status=]`），随后 adb 命令全部 exit 1/255（设备已死）
- 09:11:31.4779 qemu `EXC_BAD_ACCESS` @ `gfxstream::host::FrameBuffer::Impl::sendReadbackWorkerCmd`（同 10-27 Azurelane 崩溃栈）
- 09:12:44 MaaEnd 自动更新到 v3.8.0-beta.4（MaaFramework 6.1.0-rc.1）并安装；新 bundle 的 `libMaaToolkit`/`libMaaAdbControlUnit` 仍含 `AVDExtras` 符号（是否仍触发尚未复测）

本机证据：`~/Library/Logs/DiagnosticReports/qemu-system-aarch64-2026-12-29-091159.ips`、`/tmp/android-acfufu/emu-crash-37.3.10.db/completed/*.dmp`（command_line 确认 `-avd Azurelane`）、`~/Library/Application Support/MXU/debug/maafw.log`（L230/L232）与 `mxu-tauri.log`、`2026-12-29-1.log`。

---

## 附：提交前用户过目点

- 版本号：10-27 现场草稿只写了内置 MaaFramework 5.15.0-beta.1；12-29 复发时 MaaFramework 为 v6.0.0-beta.3（MXU 更新检查显示 MaaEnd_exec 当前 v3.2.0），崩溃后自动更新到 v3.8.0-beta.4（MaaFramework 6.1.0-rc.1）。是否写进正文由你定。
- 关键源码定位（供维护者直接看）：MaaFramework tag v6.1.0-rc.1（`166dad1d`）`source/MaaToolkit/AdbDevice/AdbDeviceFinder.cpp` L325-345 `AdbDevice::request_avd_config()`（L343 自动写 `config["extras"]["avd"]["enable"]=true`）；`source/MaaAdbControlUnit/EmulatorExtras/AVDExtras.cpp` L29-41 `parse()` 读该开关、L70 `start()` 发 `emu screenrecord webrtc start`；v6.0.0-beta.3 同为 `AdbDeviceFinder.cpp` L333-355（L355 写入）。
- 措辞已对齐"报事实、不指摘"（崩溃根因在模拟器宿主侧捕获路径，MaaEnd 的行为是触发器）。
- 是否同时抄送 MaaXYZ/MaaFramework（AVDExtras 实现在 maafw 侧）——建议：先发 MaaEnd，看维护者引导。
