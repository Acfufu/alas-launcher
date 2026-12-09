// macOS system tray: template icon + native menu with a three-state backend
// lifecycle toggle (BackendState shared with main.rs).
//
// This file is the tauri ADAPTER: it is the ONLY place `tauri::menu::*`
// types appear. All menu CONTENT (grouping, labels, section classification,
// change detection) lives in the pure `menu_model` module; this file only
// turns its rows into native items and orchestrates (build_tray, handle_toggle,
// poll_once, rebuild_menu, navigation).
// Module is cfg-gated to macOS by `mod tray;` in main.rs, so this file never
// participates in win/linux builds.

use std::{
    net::TcpStream,
    sync::{
        atomic::{AtomicBool, AtomicU8, Ordering},
        mpsc, Arc, Mutex,
    },
    time::Duration,
};

use base64::{prelude::BASE64_STANDARD, Engine};
use tauri::{
    menu::{IsMenuItem, Menu, MenuItem, PredefinedMenuItem},
    tray::TrayIconBuilder,
    AppHandle, Manager, Url,
};
use tauri_plugin_notification::NotificationExt;
use tracing::{info, warn};

use crate::{
    alas_tasks::{self, Task},
    backend::{
        scheduler_alive, toggle_decision, BackendLifecycle, BackendStateSnapshot,
        BackendStatus, SchedulerIntent, ToggleAction,
    },
    menu_model::{
        control_labels, poll_decision, poll_needs_rebuild,
        status_line_for, task_section, task_section_items,
        toggle_enabled, toggle_label_for_control,
        ControlLabels, TaskMenuItem, TaskSection,
    },
    operation::{try_acquire_in_flight, InFlightGuard},
};

/// Poll cadence for the task section; also bounds each idle wait of the poll
/// thread (a refresh signal wakes it early, never later than this).
const TRAY_POLL_INTERVAL_SECS: Duration = Duration::from_secs(3);

/// Scheduler-control availability — the ONE predicate every consumer shares:
/// the toggle decision (`handle_toggle`, `spawn_restart_worker`), the status
/// line's degraded hint (`rebuild_menu`, the initial build) and the toggle
/// label (`build_menu`). R2 审计（B3）：状态行此前漏了 `!patch_failed()` 合取，
/// d0d5fc8 把置位面扩到"git 瞬断"后，状态行会显示正常而点击走进程级停止。
fn scheduler_control_available() -> bool {
    // Only a confirmed wrong version disables protocol control. A later
    // matching handshake recovers it; transport errors preserve the result.
    crate::deploy_config::ws_control_available()
        && !crate::patch::patch_failed()
        && !crate::control_api::protocol_mismatch()
}

/// Everything the tray menu needs beyond the AppHandle: the backend state
/// (shared with main.rs), the cached task list, the shared shell settings
/// (todo 4 — the effective UI language is re-resolved from it on every menu
/// build / poll so a live language switch re-renders the tray), the stop
/// flag (shared with main.rs so ExitRequested can halt the poll thread),
/// the refresh signal channel (manual Refresh menu item, and the todo-4
/// language-switch wake) and the shared operation permit (operation.rs — one
/// in-flight backend operation at a time across startup, menu controls and
/// update-restart; the low-level stop used by exit cleanup stays exempt).
/// `port_fail_count`
/// is the poll thread's CONSECUTIVE failed-probe streak (MINOR-5): two
/// misses mark the backend crashed, a success resets it.
/// `icon_running` mirrors the icon currently shown (true = filled 实心 /
/// scheduler alive, false = outlined 描边) so `rebuild_menu` only calls
/// `set_icon` on a flip instead of every poll cycle.
#[derive(Clone)]
struct TrayShared {
    backend: Arc<BackendLifecycle>,
    tasks: Arc<Mutex<Vec<Task>>>,
    settings: Arc<Mutex<crate::shell_settings::ShellSettings>>,
    stop: Arc<AtomicBool>,
    refresh: mpsc::Sender<()>,
    in_flight: Arc<AtomicBool>,
    port_fail_count: Arc<AtomicU8>,
    icon_running: Arc<AtomicBool>,
}

/// Poll-thread-only notification baseline state (NOT shared across threads).
/// TrayShared is Arc/Mutex shared, so a notification baseline stored there
/// would be polluted by concurrent writers — this state is created inside the
/// poll-thread closure and passed to poll_once as `&mut` (task cache diff,
/// scheduler-instance-state baseline, and the death persistence streak).
#[derive(Default)]
struct PollNotifState {
    last_tasks: Option<Vec<Task>>,
    last_instance_state: Option<u8>,
    dead_streak: u8, // 存活翻转持久化计数（Round-2：2 次连续判死才触发）
    // 剧集锁存（Round-1 F-MEDIUM）：同一次死亡只通知一次——state 1→3 与
    // liveness streak=2 落在相邻两个 poll 周期时，第二个通道不再补发；
    // 复活（now_alive == Some(true)）或后端停止运行才复位。
    death_notified: bool,
    // R2 审计（A3）：上轮任务显示语言指纹。menu_diff 刻意不比 name（防
    // webui 侧语言切换误报），这里显式检测 launcher 侧语言切换并把新语言
    // 的任务名冲进缓存，否则切换后任务行无限期停留旧语言。
    last_task_language: Option<String>,
}

/// Build the macOS menu-bar tray icon with its native menu.
///
/// `backend` is the shared lifecycle object (also owned by main.rs); `port`
/// is the ALAS webui port used for the main-page URL and the task fetch;
/// `stop` is the shared poll-thread stop flag (also owned by main.rs, set in
/// ExitRequested); `settings` is the shared shell settings (todo 4) whose
/// effective language selects every label — re-read per menu build, so a
/// language switch re-renders the tray. A returned `Err` is warn-and-continue
/// at the call site — a tray failure must never abort app startup.
///
/// Returns the tray icon PLUS the poll-thread refresh channel (todo 4 wake
/// mechanism): main.rs keeps the sender so the app-level language handler can
/// force a tray rebuild (`refresh.send(())` wakes the poll thread, which
/// always rebuilds on a wake — the force_rebuild path below).
pub fn build_tray(
    app: &tauri::App,
    backend: Arc<BackendLifecycle>,
    port: u16,
    stop: Arc<AtomicBool>,
    settings: Arc<Mutex<crate::shell_settings::ShellSettings>>,
    // MAJOR-4: the poll thread's JoinHandle lands here; cleanup_for_exit
    // (child_process.rs) takes and joins it before tauri tears down the tray,
    // so set_menu can never race cleanup_before_exit (issue #1, #12534).
    poll_handle: Arc<std::sync::Mutex<Option<std::thread::JoinHandle<()>>>>,
) -> tauri::Result<(tauri::tray::TrayIcon, mpsc::Sender<()>)> {
    let (refresh_tx, refresh_rx) = mpsc::channel::<()>();
    let in_flight = backend.operation_flag().clone();
    let shared = TrayShared {
        backend,
        tasks: Arc::new(Mutex::new(Vec::new())),
        settings,
        stop,
        refresh: refresh_tx.clone(),
        in_flight,
        port_fail_count: Arc::new(AtomicU8::new(0)),
        // Startup state is Stopped (the initial snapshot below), so the
        // outlined icon matches — filled only once the scheduler scan
        // confirms alive.
        icon_running: Arc::new(AtomicBool::new(false)),
    };

    let labels = load_control_labels(&shared.settings);
    let initial = BackendStateSnapshot {
        status: BackendStatus::Stopped,
        start_failed: false,
        crashed: false,
        scheduler_intent: SchedulerIntent::None,
    };
    let control_available = scheduler_control_available();
    let menu = build_menu(
        app.handle(),
        &initial,
        &[],
        TaskSection::Empty,
        &labels,
        // No scheduler scan at startup: a fresh Stopped snapshot renders the
        // stopped label regardless (toggle_label/status_line_for ignore the
        // discriminator outside Running).
        None,
        &status_line_for(
            &initial,
            None,
            &labels,
            control_available,
        ),
        // No click in flight at startup.
        false,
        control_available,
    )?;

    let thread_shared = shared.clone();
    let tray = TrayIconBuilder::with_id("main-tray")
        // Outlined 描边 icon: the startup snapshot is Stopped. `rebuild_menu`
        // swaps to the filled 实心 icon when the scheduler scan confirms alive.
        .icon(tauri::include_image!("icons/tray-icon-outline.png"))
        .icon_as_template(true)
        .menu(&menu)
        .show_menu_on_left_click(true)
        .on_menu_event(move |app, event| match event.id().as_ref() {
            "tray-toggle" => handle_toggle(app, &shared, port),
            "tray-refresh" => {
                // Wake the poll thread; a woken poll ALWAYS rebuilds (manual
                // refresh = explicit user intent to see current state), unlike
                // a timed poll which only rebuilds on detected change.
                let _ = shared.refresh.send(());
            }
            "tray-show" => {
                if let Some(window) = app.get_webview_window("main") {
                    // R5 审计（A4）：非 Running 时主窗可能仍是初始 about:blank
                    // （setup 长耗期间从未被导航）——直接 show 是一块纯白空白，
                    // 观感即"卡死"。先导航到本地化停止页再 show。
                    if shared.backend.status() != BackendStatus::Running {
                        let labels = load_control_labels(&shared.settings);
                        navigate_main(app, main_page_url(BackendStatus::Stopped, port, &labels));
                    }
                    let _ = window.unminimize();
                    let _ = window.show();
                    let _ = window.set_focus();
                }
            }
            "tray-quit" => {
                // Triggers the existing ExitRequested -> backend terminate path.
                app.exit(0);
            }
            _ => {}
        })
        .build(app)?;

    // Poll thread: 3s cadence (or on-demand via refresh), diff-based rebuild
    // of the task section, degraded fallback while the backend is down or the
    // fetch fails. TrayIcon is Send + Sync, so set_menu from here is safe;
    // the thread owns a clone so the tray stays alive for its whole lifetime
    // (rebuild_menu reaches it through the app handle).
    let app_handle = app.handle().clone();
    let _thread_tray = tray.clone();
    let handle = std::thread::spawn(move || {
        let mut last_section = TaskSection::Empty;
        // Last rendered scheduler-liveness (None = unknown / backend not
        // running); a flip forces a status-line rebuild even when the task
        // section is unchanged (manual webui stop/start must reflect).
    let mut last_scheduler_alive: Option<bool> = None;
    let mut notif = PollNotifState::default();
    while !thread_shared.stop.load(Ordering::Relaxed) {
        match refresh_rx.recv_timeout(TRAY_POLL_INTERVAL_SECS) {
            // Woken (manual Refresh, or the worker-complete wake after an
            // in-flight toggle): ALWAYS rebuild so the 处理中… toggle from
            // the tail rebuild is replaced by the real state — the
            // scheduler-liveness edge detector may have already consumed
            // its flip while processing was still true, and a dead scan
            // would otherwise skip the gate forever.
            Ok(()) => poll_once(
                &app_handle,
                &thread_shared,
                port,
                &mut last_section,
                &mut last_scheduler_alive,
                true,
                &mut notif,
            ),
            // Timed poll: keep the diff-based gate (rebuild only on
            // detected change) to avoid needless menu flicker.
            Err(mpsc::RecvTimeoutError::Timeout) => poll_once(
                &app_handle,
                &thread_shared,
                port,
                &mut last_section,
                &mut last_scheduler_alive,
                false,
                &mut notif,
            ),
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
        }
    }
    });
    // MAJOR-4: hand the handle to cleanup_for_exit (via the main.rs slot) —
    // it joins this thread before tauri's cleanup_before_exit tears down the
    // tray, making the set_menu-vs-teardown race deterministic (issue #1).
    *poll_handle.lock().unwrap() = Some(handle);

    Ok((tray, refresh_tx))
}

/// (Re)build the whole menu from the current backend state, task cache and
/// task-section rendering. The status item is always disabled; the toggle
/// item's text/enabled follow the state machine (Initializing disables it
/// entirely; `processing` — a scheduler-control click in flight — shows the
/// localized 处理中… label and disables the item; the toggle text otherwise
/// follows the scheduler scan, or degrades to 停止 when `control_available`
/// is false — R2 审计：降级 Running 的行为是进程级停止，标签必须一致).
/// Task items are read-only (disabled): group headers id
/// `group-running|queued|waiting`, task rows id `task-{i}`.
#[allow(clippy::too_many_arguments)] // 9 orthogonal render inputs; a struct would obscure the call sites
fn build_menu(
    app: &AppHandle,
    snapshot: &BackendStateSnapshot,
    tasks: &[Task],
    section: TaskSection,
    labels: &ControlLabels,
    scheduler_alive: Option<bool>,
    status_line: &str,
    processing: bool,
    control_available: bool,
) -> tauri::Result<Menu<tauri::Wry>> {
    let status = MenuItem::with_id(app, "tray-status", status_line, false, None::<&str>)?;
    let toggle_text = if processing {
        labels.processing.clone()
    } else {
        toggle_label_for_control(snapshot.status, scheduler_alive, labels, control_available)
    };
    let toggle = MenuItem::with_id(
        app,
        "tray-toggle",
        toggle_text,
        toggle_enabled(snapshot.status, processing),
        None::<&str>,
    )?;
    let separator_after_toggle = PredefinedMenuItem::separator(app)?;

    let mut section_items: Vec<Box<dyn IsMenuItem<tauri::Wry>>> = Vec::new();
    match section {
        TaskSection::Degraded => {
            push_row(app, &mut section_items, "tasks-degraded".into(), &labels.tasks_degraded)?
        }
        TaskSection::Empty => {
            push_row(app, &mut section_items, "tasks-empty".into(), &labels.tasks_empty)?
        }
        TaskSection::Tasks => {
            for item in task_section_items(tasks, labels) {
                match item {
                    TaskMenuItem::GroupHeader { id, text } => {
                        push_row(app, &mut section_items, id, &text)?
                    }
                    TaskMenuItem::TaskItem { id, text } => {
                        push_row(app, &mut section_items, id, &text)?
                    }
                    TaskMenuItem::Separator => {
                        section_items.push(Box::new(PredefinedMenuItem::separator(app)?));
                    }
                }
            }
        }
    }

    let refresh = MenuItem::with_id(app, "tray-refresh", &labels.refresh, true, None::<&str>)?;
    let separator_after_refresh = PredefinedMenuItem::separator(app)?;
    let show = MenuItem::with_id(app, "tray-show", &labels.show_window, true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "tray-quit", &labels.quit, true, None::<&str>)?;

    let mut items: Vec<&dyn IsMenuItem<tauri::Wry>> = vec![&status, &toggle, &separator_after_toggle];
    items.extend(
        section_items
            .iter()
            .map(|i| i.as_ref() as &dyn IsMenuItem<tauri::Wry>),
    );
    items.push(&refresh);
    items.push(&separator_after_refresh);
    items.push(&show);
    items.push(&quit);

    Menu::with_items(app, &items)
}

/// Push one disabled text row. Group headers, task rows and the degraded /
/// empty rows all render identically (disabled `MenuItem::with_id`) — the
/// only difference is the text's type (`&'static str` vs `String`), so every
/// text row routes through this single construction site.
fn push_row(
    app: &AppHandle,
    items: &mut Vec<Box<dyn IsMenuItem<tauri::Wry>>>,
    id: String,
    text: &str,
) -> tauri::Result<()> {
    items.push(Box::new(MenuItem::with_id(app, id, text, false, None::<&str>)?));
    Ok(())
}

/// Where the main window should point for a given backend status.
pub(crate) fn main_page_url(status: BackendStatus, port: u16, labels: &ControlLabels) -> Url {
    match status {
        BackendStatus::Running => Url::parse(&crate::backend::webui_url(port)).unwrap(),
        BackendStatus::Stopped | BackendStatus::Initializing => stopped_page_url(labels),
    }
}

/// Minimal inline page shown while the backend is not running; the copy is
/// localized via the labels table (sep "：" → zh template, else en template).
fn stopped_page_url(labels: &ControlLabels) -> Url {
    let text = if labels.sep == "：" {
        format!(
            "{}{}{}。点击菜单栏「{}」。",
            labels.scheduler, labels.sep, labels.stopped, labels.start
        )
    } else {
        format!(
            "{}{}{}. Click \"{}\" in the menu bar.",
            labels.scheduler, labels.sep, labels.stopped, labels.start
        )
    };
    let html = format!("<!doctype html><html><head><meta charset=\"utf-8\"><style>html,body{{height:100%;margin:0;display:flex;align-items:center;justify-content:center;background:#fff;color:#111;font-family:system-ui,-apple-system,Segoe UI,Roboto,sans-serif;}}p{{font-size:15px;}}</style></head><body><p>{text}</p></body></html>");
    let b64 = BASE64_STANDARD.encode(html.as_bytes());
    Url::parse(&format!("data:text/html;charset=utf-8;base64,{}", b64)).unwrap()
}

/// Full Start/Stop toggle.
///
/// Since todo 5 the toggle controls the ALAS SCHEDULER through the control
/// API (a short HTTP call on a worker thread, never a long-lived
/// connection):
/// - `StartScheduler` / `StopScheduler`: scheduler-only call, NO window
///   navigation — the webui stays alive.
/// - `StartBackend`: backend down — bring the whole backend up (existing
///   ordering contract inside [`BackendLifecycle::start`]) on a worker
///   thread so the UI thread never blocks (MAJOR-2), navigate to the
///   webui, then start the scheduler via the control API from the SAME
///   worker.
/// - `StopBackend` (degraded: control channel unavailable — webui
///   password/SSL or control patch failure): legacy process-level stop.
///
/// All control-API I/O happens on a worker thread, outside every lock; the
/// decision inputs (`scheduler_alive`, `ws_available`) are computed
/// lock-free here.
fn handle_toggle(app: &AppHandle, shared: &TrayShared, port: u16) {
    // In-flight dedup (plan todo 6f): one scheduler session at a time. The
    // guard is created IMMEDIATELY after the successful compare_exchange and
    // moved into the worker closure below, so the flag clears on every exit
    // path (worker finish, spawn failure, early return, panic).
    let Some(guard) = try_acquire_in_flight(&shared.in_flight) else {
        warn!("Toggle ignored: a previous toggle is still in flight");
        return;
    };

    // 密码/SSL 或控制补丁未应用 → 控制 API 不可用，退回进程级控制。
    let ws_available = scheduler_control_available();
    if !ws_available {
        warn!("scheduler control unavailable (webui password/SSL configured or control API patch failed); falling back to process-level toggle");
    }

    // Click-time scheduler liveness — a lock-free re-scan (never the poll
    // cache), plus a port probe: a dead port while the snapshot still
    // says Running means the backend itself is gone (todo 3d), so fold to
    // Stopped and let the decision take the StartBackend path.
    // R2 审计（A2）：探测与轮询同用双击判定（间隔 100ms 复测）——单次
    // connect 失败可能是 uvicorn accept 积压的瞬时抖动，单发判定会把健康
    // 后端折成 crashed、把这次点击变成一次全量重启。
    let mut snapshot = shared.backend.snapshot();
    let port_alive = if snapshot.status == BackendStatus::Running {
        backend_port_alive(port) || {
            std::thread::sleep(Duration::from_millis(100));
            backend_port_alive(port)
        }
    } else {
        false
    };
    let scheduler_alive = if snapshot.status == BackendStatus::Running && port_alive {
        shared
            .backend
            .backend_pid()
            .map(|pid| scheduler_alive(uvicorn_alive_child_count(pid, crate::deploy_config::enable_reload())))
            .unwrap_or(false)
    } else if snapshot.status == BackendStatus::Running {
        // Backend died on its own (dead port twice despite a Running snapshot) —
        // mark the abnormal stop so the status line shows 异常停止, not a
        // plain stop.
        shared.backend.mark_stopped_crashed();
        snapshot = shared.backend.snapshot();
        false
    } else {
        false
    };

    let action = toggle_decision(&snapshot, scheduler_alive, ws_available);
    let labels = load_control_labels(&shared.settings);
    // R3 审计（B2）：StopBackend 臂跳过尾部重建——worker 提前释放 guard 后，
    // 「事件线程尾部 rebuild vs wake-poll rebuild」的 set_menu 落序是竞态，
    // 败者会把托盘钉死在 处理中…/Running（diff 门控对 stale 渲染永不再触发，
    // 无法自愈）。跳过后标签滞后 ≤1 个 poll 周期，由 worker 的 wake 强制
    // 重绘真实状态。
    // R4 审计（R3-B2 同根因收尾）：尾部重建只保留给 StartBackend 臂——
    // StopBackend 与调度器两臂的 worker 都是「drop(guard) 后 refresh.send」，
    // 事件线程尾部 rebuild 若被拖延（load_control_labels 磁盘 I/O），wake-poll
    // 的 set_menu 先入队、尾部 rebuild（此刻 guard 未释放 → 渲染 处理中…）
    // 后落，败者钉死且 diff 门控不再自愈。worker wake 已保证 ≤1 poll 周期
    // 重绘真实状态。StartBackend 臂无此窗口：worker 要跑满整个 spawn 窗口
    // （秒级），尾部 rebuild 远早于 guard 释放。
    let tail_rebuild = matches!(action, ToggleAction::StartBackend);
    match action {
        // Initializing -> NoOp (the item is disabled anyway; this also makes
        // a second click during a 60s start window a no-op — BLOCKER-3:
        // never two backends).
        ToggleAction::NoOp => return,
        ToggleAction::StopBackend => {
            // Degraded fallback: legacy process-level stop. R2 审计（A5）：
            // stop() 可阻塞 ~1s（SIGTERM 宽限 + Drop 残留清扫）——与 start
            // 同一 MAJOR-2 理由挪到 worker；结束 wake 让轮询重绘真实状态。
            // 注：stop_labels 是点击时刻的语言快照——~1s worker 窗口内恰好
            // 切语言的话停止页会定格旧语言，属可接受的一帧滞后（R3 审计附注）。
            let backend = Arc::clone(&shared.backend);
            let app_handle = app.clone();
            let refresh = shared.refresh.clone();
            let stop_labels = labels.clone();
            std::thread::spawn(move || {
                backend.stop();
                drop(guard);
                let _ = refresh.send(());
                navigate_main(&app_handle, main_page_url(BackendStatus::Stopped, port, &stop_labels));
            });
        }
        ToggleAction::StartBackend => {
            // Show "initializing…" (and make re-entry a no-op) for the whole
            // spawn window, which may take up to 60s. The spawn itself runs
            // on a worker thread (MAJOR-2): the menu-event thread must never
            // block on the readiness wait.
            shared.backend.begin_start();
            spawn_start_worker(
                app.clone(),
                Arc::clone(&shared.backend),
                port,
                labels.clone(),
                guard,
                Some(shared.refresh.clone()),
                false,
            );
        }
        ToggleAction::StopScheduler | ToggleAction::StartScheduler => {
            // Scheduler-only control via the control API (HTTP): same ProcessManager
            // the webui button drives. Intent arms BEFORE the call so a scheduler-
            // dead window never flashes 异常停止 while the user's own stop/start is
            // in flight. A failed call only warns — the poll thread self-heals.
            let scheduler_action = match action {
                ToggleAction::StopScheduler => {
                    shared.backend.set_scheduler_intent(SchedulerIntent::Stop);
                    crate::control_api::SchedulerAction::Stop
                }
                _ => {
                    shared.backend.set_scheduler_intent(SchedulerIntent::Start);
                    crate::control_api::SchedulerAction::Start
                }
            };
            spawn_scheduler_call(
                port,
                scheduler_action,
                guard,
                shared.refresh.clone(),
                Arc::clone(&shared.backend),
            );
        }
    }
    // Rebuild must include the task section so a toggle never wipes it. The
    // section derives from the POST-action state (fresh snapshot + cached
    // tasks): a Stop shows the degraded section, a Start shows the cache.
    // The toggle label uses the click-time scheduler scan computed above:
    // a Stop click (scheduler still alive at click time) shows 停止 until
    // the worker's click lands, a Start shows 启动 — the poll thread
    // corrects within one cycle.
    if tail_rebuild {
        let tasks = shared.tasks.lock().unwrap().clone();
        rebuild_menu(
            app,
            shared,
            task_section(shared.backend.snapshot().status, Ok(tasks)),
            Some(scheduler_alive),
        );
    }
}

/// Worker-thread scheduler control via the control API. The in-flight guard
/// moves into the closure; the refresh wake forces a poll rebuild so the
/// 处理中… toggle is replaced by the real state (same contract as the old
/// control-API click worker).
fn spawn_scheduler_call(port: u16, action: crate::control_api::SchedulerAction, guard: InFlightGuard, refresh: mpsc::Sender<()>, backend: Arc<BackendLifecycle>) {
    std::thread::spawn(move || {
        let result = match action {
            crate::control_api::SchedulerAction::Start => crate::control_api::api_scheduler_start(port, "alas"),
            crate::control_api::SchedulerAction::Stop => crate::control_api::api_scheduler_stop(port, "alas"),
        };
        match result {
            Ok(state) => info!(target: "control_api", "scheduler {action:?} ok, state={}", state.state),
            Err(e) => {
                warn!("control API scheduler {action:?} failed: {e}");
                // R4 审计：调用失败回滚意图——陈旧的 Stop 意图会永久压制
                // 「调度器异常死亡」通知的主通道（gates_ok 要求 intent==None，
                // 而 Stop 不参与 TTL/扫描解除）。失败即调用未生效，None 的
                // 渲染语义两侧都恰好正确：Start 失败 → 调度器没起来（异常
                // 停止）；Stop 失败 → 调度器还在跑（运行中）。
                backend.set_scheduler_intent(SchedulerIntent::None);
            }
        }
        drop(guard);
        let _ = refresh.send(());
    });
}

/// Spawn the backend start on a dedicated worker thread (MAJOR-2): the
/// up-to-60s spawn window must never block the menu-event (UI) thread.
///
/// The worker owns ONE in-flight guard for the whole start → navigate →
/// scheduler-start sequence. On exit (Ok or Err) the guard clears first,
/// then `refresh` wakes the poll thread: the tail rebuild runs before the
/// worker finishes and renders Initializing, and a failed start trips none
/// of the timed poll's diff gates (Degraded == Degraded, scheduler
/// None → None), so without the wake the tray would stay on 启动中… with
/// the toggle disabled forever. When control is available, a bounded retry
/// loop starts the scheduler through the control API after the backend is
/// ready, on the same worker with the permit still held. This prevents a
/// delayed retry from controlling a backend started by a later operation.
fn spawn_start_worker(
    app: AppHandle,
    backend: Arc<BackendLifecycle>,
    port: u16,
    labels: ControlLabels,
    guard: InFlightGuard,
    refresh: Option<mpsc::Sender<()>>,
    // R4 审计（P1）：true = 重启语义——stop()（epoch bump）与 begin_start()
    // 都在 worker 内做（stop 可阻塞 ~1s，不能冻结菜单事件线程，与 StopBackend
    // 臂同一 MAJOR-2 理由）；false = 托盘 start 语义——调用方已在事件线程
    // begin_start（即时 Initializing 渲染）。
    stop_first: bool,
) {
    // Clones for the spawn-failure arm below: the closure moves the originals,
    // so the arm cannot reference them.
    let fail_backend = Arc::clone(&backend);
    let fail_refresh = refresh.clone();
    if let Err(e) = std::thread::Builder::new()
        .name("backend-start".into())
        .spawn(move || {
            let guard = guard;
            if stop_first {
                backend.stop();
                backend.begin_start();
            }
            match backend.start(port, &|_| {}) {
                Ok(()) => {
                    // Re-handshake the control API after (re)start — the patch
                    // is reapplied by setup on this path only when the repo
                    // updated. Keep the permit until the result is recorded,
                    // so an old handshake cannot overwrite a newer session.
                    crate::control_api::run_protocol_handshake(port);
                    navigate_main(&app, main_page_url(BackendStatus::Running, port, &labels));
                    // R4 审计（P1）：重启场景的成功路径必须自己收拾 UI——
                    // splash 可能停在 setup 失败错误页（main 从未 show），只
                    // navigate 不 show 等于「点了没反应」。窗口已就绪的常规
                    // 路径下两者皆 no-op（splash 已不存在、show 幂等）。
                    if let Some(splash) = app.get_webview_window("splash") {
                        let _ = splash.destroy();
                    }
                    if let Some(window) = app.get_webview_window("main") {
                        let _ = window.show();
                        let _ = window.set_focus();
                    }
                    // 后端就绪后，经控制 API 启动调度器（控制可用时）。有界重试（10×1.5s，
                    // 镜像旧 SCHEDULER_CLICK_TIMEOUT 15s 预算；deadline 在单次调用后
                    // 检查，单次 api_scheduler_start 最长 ~10s，故许可实际持有上界
                    // ~25s）；耗尽仅 warn——用户可再点托盘开关。
                    if scheduler_control_available() {
                        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(15);
                        loop {
                            match crate::control_api::api_scheduler_start(port, "alas") {
                                Ok(state) => {
                                    info!(target: "control_api", "scheduler start-after-backend ok, state={}", state.state);
                                    break;
                                }
                                Err(e) if std::time::Instant::now() < deadline => {
                                    warn!("control API start-after-backend retry: {e}");
                                    std::thread::sleep(std::time::Duration::from_millis(1500));
                                }
                                Err(e) => {
                                    warn!("control API start-after-backend failed after retries: {e}");
                                    break;
                                }
                            }
                        }
                    }
                }
                Err(e) => {
                    warn!("Failed to start backend: {e:#}");
                    // R5 审计（A3）：托盘启动失败也渲染 FR3 详情页——kill -9 后
                    // 最自然的恢复入口是托盘，ForeignPortOwner 的 pid/换端口指引
                    // 此前 log-only。splash 已被销毁（常规路径）时自然 no-op。
                    if let Some(splash) = app.get_webview_window("splash") {
                        let _ = splash.navigate(crate::start_error_url(&e));
                    }
                    // Status is now Stopped (+ start_failed unless a stop
                    // intervened — set inside the module); the wake below
                    // re-renders the retryable toggle.
                }
            }
            // Clear the in-flight flag BEFORE the wake, so the rebuild the
            // poll thread runs on this signal already sees the finished
            // state (spawn_scheduler_call ordering).
            drop(guard);
            if let Some(sender) = refresh {
                let _ = sender.send(());
            }
        })
    {
        warn!("Failed to spawn backend-start worker: {e}");
        // The closure dropped without running: the guard released itself, but
        // for the tray-start path begin_start already ran on the event thread
        // and nothing will ever move the state out of Initializing. Release
        // the toggle again. (Restart path: nothing ran, state is untouched.)
        if !stop_first {
            fail_backend.mark_stopped();
        }
        if let Some(sender) = fail_refresh {
            let _ = sender.send(());
        }
    }
}

/// Restart the backend: stop the current instance (if any), then run the
/// standard start sequence on the worker thread (BLOCKER-3: never two
/// backends — stop() bumps the epoch BEFORE begin_start, so an in-flight
/// start's readiness tail detects STOP_INTERVENED and disposes its child).
/// Menu-driven (settings-restart-backend, wired in main.rs), so it resolves
/// its own labels and in-flight guard instead of borrowing TrayShared.
pub(crate) fn spawn_restart_worker(
    app: AppHandle,
    backend: Arc<BackendLifecycle>,
    port: u16,
    settings: &Arc<Mutex<crate::shell_settings::ShellSettings>>,
    refresh: Option<mpsc::Sender<()>>,
) {
    let labels = load_control_labels(settings);
    let Some(guard) = try_acquire_in_flight(backend.operation_flag()) else {
        warn!("restart skipped: in-flight guard busy");
        return;
    };
    // Control availability is checked after the worker's handshake so a
    // recovered protocol mismatch immediately enables scheduler control.
    // R4 审计（P1）：stop+begin_start 挪进 worker（stop_first=true）——原先
    // 同步跑在菜单事件线程，stop 的 ~1s SIGTERM 宽限直接冻结 UI，与
    // StopBackend 臂双标准；成功路径另有 splash.destroy + main.show 收拾
    // setup 失败后的卡死画面（见 spawn_start_worker）。
    spawn_start_worker(app, backend, port, labels, guard, refresh, true);
}

/// Rebuild the menu from the current state + task cache and re-attach it to
/// the tray. The single set_menu site: the toggle handler and the poll thread
/// both route through here (never build-then-set inline).
///
/// This is ALSO the single intent-transition site: every rebuild runs the
/// scan result through [`BackendLifecycle::advance_intent_if_changed`] before
/// rendering, so NO status-reporting path (poll thread OR toggle rebuild) can
/// ever show 异常停止 with a stale Start/Stop intent. `scheduler_alive` is
/// None when the backend is not Running; the transition is a no-op then.
fn rebuild_menu(app: &AppHandle, shared: &TrayShared, section: TaskSection, scheduler_alive: Option<bool>) {
    // MINOR-1: the read-compute-write transition runs under ONE lock inside
    // BackendLifecycle — the old snapshot → scheduler_intent_after_scan →
    // set_scheduler_intent sequence took three separate locks, leaving a
    // window a concurrent toggle could slip into.
    shared.backend.advance_intent_if_changed(scheduler_alive);
    let snapshot = shared.backend.snapshot();
    let tasks = shared.tasks.lock().unwrap().clone();
    let labels = load_control_labels(&shared.settings);
    let control_available = scheduler_control_available();
    let status_line = status_line_for(
        &snapshot,
        scheduler_alive,
        &labels,
        control_available,
    );
    // Processing = a scheduler-control click is in flight; rebuilds during
    // that window render the disabled 处理中… toggle instead of the real one.
    let processing = shared.in_flight.load(Ordering::Relaxed);
    let Ok(menu) = build_menu(
        app,
        &snapshot,
        &tasks,
        section,
        &labels,
        scheduler_alive,
        &status_line,
        processing,
        control_available,
    )
    else {
        return;
    };
    if let Some(tray) = app.tray_by_id("main-tray") {
        let _ = tray.set_menu(Some(menu));
        // 状态语义图标：实心 = 调度器确认存活（scheduler_alive == Some(true)），
        // 描边 = 已停止 / 未知（后端未 Running、启动中、扫描无结果均归描边，
        // 与状态行的保守判停一致）。AtomicBool 去重：只在翻转时调 set_icon，
        // 不让每个 poll 周期都重设像素。
        let running = scheduler_alive == Some(true);
        if shared.icon_running.swap(running, Ordering::Relaxed) != running {
            let icon = if running {
                tauri::include_image!("icons/tray-icon.png")
            } else {
                tauri::include_image!("icons/tray-icon-outline.png")
            };
            let _ = tray.set_icon(Some(icon));
            // tray-icon 0.20.1 hardcodes is_template=false inside set_icon
            // (platform_impl/macos/mod.rs:117), so every swap wipes the
            // template flag and the glyph renders raw black in dark mode.
            // Re-assert the flag after each swap or the tint never comes back.
            let _ = tray.set_icon_as_template(true);
            info!(running, "tray icon switched (filled=alive / outlined=stopped)");
        }
    }
}

/// One poll cycle: snapshot the status (no network under the lock), fetch
/// outside any lock when Running, then let the pure decision in
/// [`poll_decision`] pick the section / rebuild / cache replacement.
/// `last_section` tracks what the menu currently renders; `last_scheduler`
/// tracks the last rendered scheduler liveness so a flip rebuilds the status
/// line even when the task section is unchanged.
///
/// `force_rebuild` (a channel-woken poll) skips the diff gate: the worker
/// completes, refresh.send wakes this poll, and the 处理中… toggle rendered by
/// the tail rebuild must be replaced by the real state even when scheduler
/// liveness did not change since the previous poll (see
/// `menu_model::poll_needs_rebuild` for the full rationale).
///
/// `notif` is the poll-thread-exclusive notification baseline (see
/// [`PollNotifState`]): this cycle's task cache diff and scheduler-death
/// detection run here, and their baselines update here too.
fn poll_once(
    app: &AppHandle,
    shared: &TrayShared,
    port: u16,
    last_section: &mut TaskSection,
    last_scheduler: &mut Option<bool>,
    force_rebuild: bool,
    notif: &mut PollNotifState,
) {
    // R4 审计（P0）：退出置位后立即放弃本轮——loop 顶的 stop 检查挡不住
    // 「已排队 refresh 唤醒的这拍」，而菜单 API 会同步汇合主线程（退出处理
    // 期间事件循环不泵消息 → 与 join 成环死锁）。入口 + 重建前双重复查。
    if shared.stop.load(Ordering::Relaxed) {
        return;
    }
    // (a) status snapshot — no I/O under the backend lock (the lock is
    // internal to BackendLifecycle; status() takes it briefly).
    let mut status = shared.backend.status();

    // (a2) Backend-liveness re-check: Running but the webui port is dead
    // (the backend crashed or was killed outside the launcher) -> abnormal
    // Stopped via mark_stopped_crashed(), so the toggle recovers to
    // StartBackend instead of showing a stuck Running state. The probe is
    // lock-free. MINOR-5: the marking needs TWO CONSECUTIVE failures — one
    // missed connect can be transient (bind races, packet loss); a success in
    // between resets the streak. The click-time toggle probe applies the
    // same two-strike rule (one probe + one 100ms-later recheck, R2 审计 A2).
    if status == BackendStatus::Running && !backend_port_alive(port) {
        let streak = shared.port_fail_count.fetch_add(1, Ordering::Relaxed) + 1;
        if should_mark_crashed(streak) {
            shared.backend.mark_stopped_crashed();
            status = BackendStatus::Stopped;
        }
    } else {
        // Successful probe — or no probe this cycle (not Running): the streak
        // only ever counts consecutive failures.
        shared.port_fail_count.store(0, Ordering::Relaxed);
    }

    // (b/c) Running -> fetch outside any lock; anything else -> degraded.
    // A failed clock (now_str Err) also degrades — never a silent
    // all-Waiting menu (the 9999-12-31 sentinel bug). Tasks are read from the
    // payload files (config/alas.json + i18n — the ALAS webui has no JSON
    // API, see alas_tasks module doc).
    let mut language_changed = false;
    let mut task_language_opt: Option<String> = None;
    let fetched: Result<Vec<Task>, ()> = if status == BackendStatus::Running {
        let alas_dir = std::env::current_dir().unwrap_or_default();
        // Effective UI language for task display names: resolved under a
        // brief settings lock (deploy.yaml read BEFORE the lock — no file
        // I/O under the lock), cloned, and the lock released before the
        // fetch below.
        let deploy_lang = crate::deploy_config::language();
        let task_language = shared
            .settings
            .lock()
            .unwrap()
            .resolved_language(deploy_lang.as_deref());
        // R2 审计（A3）：语言指纹变化 → 强制缓存替换（见 PollNotifState）。
        // R3 审计（B3）：指纹只在冲刷成功后提交（见下方 if language_changed），
        // 否则「切换当拍 fetch 失败」会把指纹吞掉、恢复后旧语言名永久残留。
        language_changed = notif.last_task_language.as_deref() != Some(task_language.as_str());
        task_language_opt = Some(task_language);
        match alas_tasks::now_str() {
            // Clock failure -> Err(()) like a fetch failure (now_str already
            // logged the real error); poll_decision degrades the section.
            Ok(now) => {
                let lang = task_language_opt.clone().unwrap_or_default();
                alas_tasks::fetch_tasks(&alas_dir, &now, &lang).map_err(|_| ())
            }
            Err(_) => Err(()),
        }
    } else {
        notif.last_task_language = None;
        Err(())
    };

    // (d) Scheduler liveness for the status line: process-tree scan rooted at
    // the backend pid (lock-free; sysinfo reads the OS process table). No
    // handle / no scan result -> None -> conservative stopped. The intent
    // transition (disarm Start on confirmed alive) runs inside rebuild_menu —
    // the single render choke point — so every status-reporting path shares it.
    let scheduler = if status == BackendStatus::Running {
        shared.backend.backend_pid().map(|pid| {
            scheduler_alive(uvicorn_alive_child_count(pid, crate::deploy_config::enable_reload()))
        })
    } else {
        None
    };

    // ---- 通知检测（macOS-only，随 poll 线程） ----
    let settings = shared.settings.lock().unwrap().clone();
    // 通知文案模板：来自 menu_model::shell_menu_labels 纯函数表，非硬编码。
    let nlabels = crate::menu_model::shell_menu_labels(
        &settings.resolved_language(crate::deploy_config::language().as_deref()),
    );
    // ① 任务完成：NextRun 前移（默认静默，开关控制）。
    let tasks = shared.tasks.lock().unwrap().clone();
    if let Some(prev) = &notif.last_tasks {
        for ev in crate::notify::diff_tasks(prev, &tasks) {
            if crate::notify::should_notify(&ev, &settings) {
                let body = match &ev {
                    crate::notify::NotifyEvent::TaskComplete { name, next_time, .. } =>
                        nlabels.notify_task_done.replace("{name}", name).replace("{next_time}", next_time),
                    crate::notify::NotifyEvent::SchedulerDeath { name } =>
                        nlabels.notify_death_body.replace("{name}", name),
                    // Emulator incidents never arrive here — the emu poller
                    // dispatches them via shell_menu::dispatch_emu_incident.
                    crate::notify::NotifyEvent::EmulatorIncident { .. } => continue,
                };
                // R2 审计（A6）：发送失败（典型：macOS 通知权限被拒后从此
                // 静默 no-op）至少落日志，否则设置里开关勾着而通知永不出现、
                // 零诊断。
                if let Err(e) = app.notification().builder().title("ALAS").body(body).show() {
                    warn!("notification send failed: {e}");
                }
            }
        }
    }
    notif.last_tasks = Some(tasks);

    // ② 调度器异常死亡：liveness 翻转为主信号，state 1→3 为附加信号。
    //    prev 读更新前的 *last_scheduler（本块位于既有扫描之后、写回之前）；
    //    dead_streak 连续 2 次判死才触发（滤掉更新/重启瞬断）。
    let prev_alive = *last_scheduler;
    let now_alive: Option<bool> = scheduler;
    // 闸门须为 intent==None——`!= Stop` 会放行用户自己的 Start 引导窗口
    // （死亡 streak=1 时点 Start → 下一拍 streak=2 → 误报）。异常死亡时
    // intent 必为 None（Start 在确认存活时已被 advance_intent_if_changed
    // 解除）；Stop 时调度器已死无意义。
    let gates_ok = shared.backend.status() == BackendStatus::Running
        && matches!(shared.backend.snapshot().scheduler_intent, SchedulerIntent::None);
    // 附加信号：API 可用时 state 1→3（renderables 无残留污染时也权威）。仅更新基线。
    // state 通道有意不加 gates——1→3 语义无歧义（用户 Stop → 追加 Manual stop → 2，
    // 后端下线 → api 调用失败 → false），加闸反而会漏掉 Start 引导期的真实崩溃。
    let state_died = if let Ok(list) = crate::control_api::api_instances(port) {
        let state = list.iter().find(|i| i.name == "alas").map(|i| i.state);
        let died = crate::notify::death_by_state(notif.last_instance_state, state);
        notif.last_instance_state = state;
        died
    } else {
        false
    };
    // 纯决策（notify::death_notify_decision）：双通道 + 闸门 + 剧集锁存
    // （Round-1 F-MEDIUM：state 1→3 与 liveness streak=2 相邻周期各自触发时
    // 只发一次；复活或后端停止运行才复位）。
    let died = crate::notify::death_notify_decision(
        prev_alive,
        now_alive,
        gates_ok,
        status == BackendStatus::Running,
        state_died,
        &mut notif.dead_streak,
        &mut notif.death_notified,
    );
    if died {
        let ev = crate::notify::NotifyEvent::SchedulerDeath { name: "alas".into() };
        if crate::notify::should_notify(&ev, &settings) {
            if let Err(e) = app.notification().builder()
                .title("ALAS")
                .body(nlabels.notify_death_body.replace("{name}", "alas"))
                .show()
            {
                warn!("death notification send failed: {e}");
            }
            // Direction-2: scheduler death is a crash-class incident — relay
            // to the payload's onepush channel too (unset provider = harmless
            // "skip sending" log). Fire-and-forget on its own thread: this
            // poll loop must not stall on HTTP.
            let body = nlabels.notify_death_body.replace("{name}", "alas");
            let relay_port = port;
            let spawned = std::thread::Builder::new().name("death-notify-relay".into()).spawn(move || {
                if let Err(e) = crate::control_api::api_notify(relay_port, "ALAS", &body) {
                    tracing::debug!("death notify relay skipped: {e}");
                }
            });
            if let Err(e) = spawned {
                warn!("death notify relay thread spawn failed: {e}");
            }
        }
    }

    // Decision is pure (menu_model::poll_decision): the clock string and the
    // fetch result are injected, so this call site carries no decision logic.
    let mut outcome = poll_decision(status, fetched.clone(), *last_section, &shared.tasks.lock().unwrap());
    // R2 审计（A3）：语言切换唤醒的这轮 poll，把新语言任务名冲进缓存并强制
    // 重建——diff 门控不比 name，否则这里算出 changed=false、菜单以旧缓存
    // 重绘，任务行停留旧语言直到下次数据变化。
    // R3 审计（B3）：冲刷成功才提交指纹；fetch 失败的拍保留旧指纹，恢复后
    // 第一拍重检语言变化。
    if language_changed {
        if let Ok(tasks) = &fetched {
            outcome.replace_cache = Some(tasks.clone());
            outcome.changed = true;
            notif.last_task_language = task_language_opt.clone();
        }
    }
    if let Some(tasks) = outcome.replace_cache {
        *shared.tasks.lock().unwrap() = tasks;
    }
    let status_line_changed = scheduler != *last_scheduler;
    *last_scheduler = scheduler;
    if poll_needs_rebuild(force_rebuild, outcome.changed, status_line_changed) {
        // 重建前最后一道 stop 复查（见函数入口注释）：把「退出 vs 重建中的
        // 主线程汇合」窗口从整轮 poll 的 I/O 时长压到菜单调用本身。
        if shared.stop.load(Ordering::Relaxed) {
            return;
        }
        rebuild_menu(app, shared, outcome.section, scheduler);
        *last_section = outcome.section;
    }
}

/// Whether the webui port answers within 100ms — the backend-liveness probe.
/// Lock-free: a plain connect_timeout, no backend lock held. Used by poll now
/// (dead port -> mark_stopped) and by the toggle decision later (todo 6).
fn backend_port_alive(port: u16) -> bool {
    let address = format!("127.0.0.1:{port}").parse().unwrap();
    TcpStream::connect_timeout(&address, Duration::from_millis(100)).is_ok()
}

/// Pure two-strike decision (MINOR-5): mark the backend crashed only after
/// TWO CONSECUTIVE failed port probes. `fail_count` is the caller's current
/// consecutive-failure streak (incremented BEFORE the call); a success in
/// between resets it to 0, so one transient miss never kills a Running
/// backend. The click-time toggle probe mirrors the rule with an immediate
/// probe plus one 100ms-later recheck (R2 审计 A2).
fn should_mark_crashed(fail_count: u8) -> bool {
    fail_count >= 2
}

/// The multiprocessing resource_tracker child of the gui.py wrapper; excluded
/// from the scheduler count (it is present in BOTH tree shapes and would make
/// the reload=false baseline look like 2 children).
fn is_resource_tracker(p: &sysinfo::Process) -> bool {
    p.cmd()
        .iter()
        .any(|c| c.to_string_lossy().contains("multiprocessing.resource_tracker"))
}

fn scheduler_process_snapshot() -> sysinfo::System {
    sysinfo::System::new_with_specifics(
        sysinfo::RefreshKind::nothing().with_processes(
            sysinfo::ProcessRefreshKind::nothing().with_cmd(sysinfo::UpdateKind::OnlyIfNotSet),
        ),
    )
}

/// Count of the uvicorn process's alive, non-zombie, non-resource-tracker
/// children — the pinned scheduler discriminator (evidence task-3). The
/// uvicorn is `backend_pid` itself when EnableReload=false (func runs
/// in-process), or its reload-wrapper child (the `spawn_main` process) when
/// EnableReload=true. Lock-free: reads only sysinfo; no backend lock held.
/// A missing/dead process yields 0 (conservative — scheduler shown stopped).
fn uvicorn_alive_child_count(backend_pid: u32, enable_reload: bool) -> usize {
    let sys = scheduler_process_snapshot();
    let uvicorn_pid = if enable_reload {
        sys.processes()
            .values()
            .find(|p| {
                p.parent().map(|q| q.as_u32()) == Some(backend_pid) && !is_resource_tracker(p)
            })
            .map(|p| p.pid())
    } else {
        Some(sysinfo::Pid::from_u32(backend_pid))
    };
    let Some(uvicorn_pid) = uvicorn_pid else {
        return 0;
    };
    sys.processes()
        .values()
        .filter(|p| p.parent() == Some(uvicorn_pid))
        .filter(|p| p.status() != sysinfo::ProcessStatus::Zombie)
        .filter(|p| !is_resource_tracker(p))
        .count()
}

/// Tray control labels resolved from the shared shell settings' effective
/// language (todo 4: settings override → deploy.yaml → zh-CN) + the ALAS
/// i18n file (current dir); missing payload → built-in zh-CN table, never
/// panic. Called per menu build/poll, so a live language switch re-renders
/// the tray without a restart.
fn load_control_labels(settings: &Arc<Mutex<crate::shell_settings::ShellSettings>>) -> ControlLabels {
    // deploy.yaml is file I/O — read it BEFORE taking the settings lock.
    let deploy_lang = crate::deploy_config::language();
    let lang = settings
        .lock()
        .unwrap()
        .resolved_language(deploy_lang.as_deref());
    let alas_dir = std::env::current_dir().unwrap_or_default();
    let i18n = alas_tasks::load_i18n(&alas_dir, &lang);
    control_labels(&lang, &i18n)
}

/// Re-navigate the main window to a freshly localized stopped page after a
/// language switch (todo 4). The stopped-page copy is baked into its data:
/// URL at build time, so a language change must rebuild it; the webui URL
/// (backend Running) is language-independent and needs no refresh. Called by
/// the main.rs menu-event orchestration; a no-op while the backend runs.
pub(crate) fn refresh_stopped_page(
    app: &AppHandle,
    backend: &BackendLifecycle,
    settings: &Arc<Mutex<crate::shell_settings::ShellSettings>>,
    port: u16,
) {
    if backend.snapshot().status == BackendStatus::Running {
        return;
    }
    let labels = load_control_labels(settings);
    navigate_main(app, main_page_url(BackendStatus::Stopped, port, &labels));
}

/// Point the main window at `url` (errors are non-fatal).
fn navigate_main(app: &AppHandle, url: Url) {
    if let Some(window) = app.get_webview_window("main") {
        if let Err(e) = window.navigate(url) {
            warn!("Failed to navigate main window: {e}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::{Child, Command};

    /// zh-CN builtin labels (no payload present) for the URL tests.
    fn zh_labels() -> ControlLabels {
        control_labels("zh-CN", &serde_json::json!({}))
    }

    #[test]
    fn main_page_url_running_is_webui() {
        let labels = zh_labels();
        assert_eq!(
            main_page_url(BackendStatus::Running, 22267, &labels),
            Url::parse("http://127.0.0.1:22267/").unwrap()
        );
    }

    #[test]
    fn main_page_url_stopped_and_initializing_are_data_pages() {
        let labels = zh_labels();
        let stopped = main_page_url(BackendStatus::Stopped, 22267, &labels);
        assert!(stopped.as_str().starts_with("data:text/html"));
        let initializing = main_page_url(BackendStatus::Initializing, 22267, &labels);
        assert!(initializing.as_str().starts_with("data:text/html"));
    }

    #[test]
    fn stopped_page_url_localizes_template_by_sep() {
        let decode = |url: &Url| {
            let b64 = url.as_str().split(',').nth(1).unwrap();
            String::from_utf8(BASE64_STANDARD.decode(b64).unwrap()).unwrap()
        };
        // Full-width "：" → zh template with 「」quotes.
        let zh = decode(&stopped_page_url(&control_labels("zh-CN", &serde_json::json!({}))));
        assert!(zh.contains("调度器：已停止。点击菜单栏「启动」。"));
        // Half-width ": " → en template (en-US and ja-JP share it).
        let en = decode(&stopped_page_url(&control_labels("en-US", &serde_json::json!({}))));
        assert!(en.contains("Scheduler: stopped. Click \"Start\" in the menu bar."));
        let ja = decode(&stopped_page_url(&control_labels("ja-JP", &serde_json::json!({}))));
        assert!(ja.contains("スケジューラー: 停止済み. Click \"実行\" in the menu bar."));
    }

    #[test]
    fn load_control_labels_missing_payload_falls_back_to_zh_cn() {
        // Empty dir: load_i18n → empty object and no deploy.yaml → zh-CN;
        // the full chain yields builtin zh-CN labels, never panicking.
        let empty_dir =
            std::env::temp_dir().join(format!("tray-behavior-align-{}", std::process::id()));
        let i18n = alas_tasks::load_i18n(&empty_dir, "zh-CN");
        assert_eq!(i18n, serde_json::json!({}));
        let labels = control_labels("zh-CN", &i18n);
        assert_eq!(labels.scheduler, "调度器");
        assert_eq!(labels.failed, "启动失败");
        assert_eq!(labels.sep, "：");
        // Live call must not panic regardless of ambient cwd; the language
        // now resolves from the shared settings (None → deploy.yaml → zh-CN).
        let settings = Arc::new(Mutex::new(crate::shell_settings::ShellSettings::default()));
        let live = load_control_labels(&settings);
        assert!(!live.scheduler.is_empty());
    }

    // ---- in-flight dedup -----------------------------------------------------

    #[test]
    fn in_flight_acquire_rejects_second_toggle_until_released() {
        let flag = Arc::new(AtomicBool::new(false));
        let g1 = try_acquire_in_flight(&flag).expect("first toggle acquires");
        assert!(try_acquire_in_flight(&flag).is_none(), "second toggle ignored");
        assert!(flag.load(Ordering::Relaxed), "flag set while held");
        drop(g1);
        assert!(!flag.load(Ordering::Relaxed), "drop clears the flag");
        let g2 = try_acquire_in_flight(&flag).expect("re-acquire after release");
        drop(g2);
    }

    // ---- backend_port_alive --------------------------------------------------

    #[test]
    fn backend_port_alive_refuses_a_closed_port() {
        assert!(!backend_port_alive(1), "port 1 is never listening");
    }

    #[test]
    fn backend_port_alive_accepts_a_listening_port() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        assert!(backend_port_alive(port));
    }

    // ---- MINOR-5 two-strike port probe ---------------------------------------

    #[test]
    fn should_mark_crashed_requires_two_consecutive_failures() {
        // A single probe failure must NOT kill a Running backend (a transient
        // miss — port bind race, packet loss); only >= 2 consecutive failures
        // earn the abnormal-stop marking.
        assert!(!should_mark_crashed(0), "no failures -> healthy");
        assert!(!should_mark_crashed(1), "one failure -> keep Running");
        assert!(should_mark_crashed(2), "two failures -> crashed");
        assert!(should_mark_crashed(3), "more failures stay crashed");
    }

    #[test]
    fn port_fail_counter_state_machine() {
        // The caller protocol replicated: failed probe -> fetch_add(1), any
        // successful probe (or a non-Running status) -> store(0). The counter
        // only ever counts CONSECUTIVE failures, so the decision sees the
        // current streak, not a lifetime total.
        let counter = Arc::new(AtomicU8::new(0));
        let probe_fail = |c: &AtomicU8| c.fetch_add(1, Ordering::Relaxed) + 1;
        let probe_ok = |c: &AtomicU8| c.store(0, Ordering::Relaxed);

        // fail once -> not crashed
        assert!(!should_mark_crashed(probe_fail(&counter)));
        // success in between -> reset
        probe_ok(&counter);
        assert_eq!(counter.load(Ordering::Relaxed), 0, "success resets the streak");
        // fail twice consecutively -> crashed on the second
        assert!(!should_mark_crashed(probe_fail(&counter)));
        assert!(should_mark_crashed(probe_fail(&counter)));
    }

    // ---- uvicorn_alive_child_count (real processes, pinned rule) -------------
    //
    // Fake-backend isolation: every scenario owns a dedicated root process
    // (plain `sleep` or a `sh -c` script whose backgrounded sleeps ARE its
    // children), so parallel tests never see each other's processes. sysinfo
    // may lag a spawn by a few ms, so expected counts are polled with a
    // retry loop. Leftover orphans die by themselves (sleep 30).

    fn spawn_sleep() -> Child {
        Command::new("sleep").arg("30").spawn().expect("spawn sleep")
    }

    fn spawn_sh(script: &str) -> Child {
        Command::new("sh").arg("-c").arg(script).spawn().expect("spawn sh")
    }

    fn kill_all(children: &mut [Child]) {
        for c in children.iter_mut() {
            let _ = c.kill();
        }
        for c in children.iter_mut() {
            let _ = c.wait();
        }
    }

    fn child_pids(pid: u32) -> Vec<u32> {
        let sys = scheduler_process_snapshot();
        sys.processes()
            .values()
            .filter(|p| p.parent().map(|q| q.as_u32()) == Some(pid))
            .map(|p| p.pid().as_u32())
            .collect()
    }

    fn wait_count(fake_backend: u32, enable_reload: bool, want: usize) {
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        loop {
            let got = uvicorn_alive_child_count(fake_backend, enable_reload);
            if got == want || std::time::Instant::now() > deadline {
                assert_eq!(got, want, "count for backend {fake_backend}");
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    #[test]
    fn scheduler_snapshot_reads_identity_without_system_metrics() {
        let sys = scheduler_process_snapshot();
        let process = sys
            .process(sysinfo::Pid::from_u32(std::process::id()))
            .unwrap();
        assert!(process.parent().is_some());
        assert!(!process.cmd().is_empty(), "resource-tracker filtering needs argv");
        assert_ne!(process.status(), sysinfo::ProcessStatus::Zombie);
        assert!(sys.cpus().is_empty(), "scheduler probes must not collect CPU metrics");
        assert_eq!(sys.total_memory(), 0, "scheduler probes must not collect system memory");
        assert!(process.environ().is_empty(), "scheduler probes do not need environment data");
    }

    #[test]
    #[ignore = "local process-scan benchmark"]
    fn scheduler_snapshot_benchmark() {
        const ITERATIONS: u32 = 20;
        let start = std::time::Instant::now();
        for _ in 0..ITERATIONS {
            let mut sys = sysinfo::System::new_all();
            sys.refresh_processes(sysinfo::ProcessesToUpdate::All, true);
            std::hint::black_box(sys);
        }
        let baseline = start.elapsed();
        let start = std::time::Instant::now();
        for _ in 0..ITERATIONS {
            std::hint::black_box(scheduler_process_snapshot());
        }
        let optimized = start.elapsed();
        println!("scheduler snapshot ({ITERATIONS} iterations): full={baseline:?}, targeted={optimized:?}, per-scan full={:?}, targeted={:?}", baseline / ITERATIONS, optimized / ITERATIONS);
    }

    #[test]
    fn uvicorn_count_reload_off_baseline_and_scheduler() {
        let empty = spawn_sleep();
        wait_count(empty.id(), false, 0);
        kill_all(&mut [empty]);
        // Manager baseline: 1 child -> scheduler NOT alive (rule: >1).
        let baseline = spawn_sh("sleep 30 & wait");
        wait_count(baseline.id(), false, 1);
        kill_all(&mut [baseline]);
        // Scheduler joins: 2 children -> alive.
        let running = spawn_sh("sleep 30 & sleep 30 & wait");
        wait_count(running.id(), false, 2);
        kill_all(&mut [running]);
    }

    #[test]
    fn uvicorn_count_reload_off_excludes_tracker_and_unreaped_children() {
        // resource_tracker lookalike child: 2 children, one is the tracker
        // -> count 1 (would be 2 without the exclusion).
        let tracked = spawn_sh(
            "python3 -c 'from multiprocessing.resource_tracker import main; import time; time.sleep(60)' & sleep 30 & wait",
        );
        wait_count(tracked.id(), false, 1);
        kill_all(&mut [tracked]);
        // Killed child (SIGKILLed, never reaped: sh only waits the foreground
        // sleep) must not count: 3 children -> 2.
        let with_dead = spawn_sh("sleep 30 & sleep 30 & sleep 30");
        let backend = with_dead.id();
        wait_count(backend, false, 3);
        let victim = child_pids(backend).into_iter().min().unwrap();
        Command::new("kill")
            .arg("-9")
            .arg(victim.to_string())
            .status()
            .unwrap();
        wait_count(backend, false, 2);
        kill_all(&mut [with_dead]);
    }

    #[test]
    fn uvicorn_count_reload_on_uses_wrapper_child() {
        // No wrapper child -> no uvicorn -> 0.
        let empty = spawn_sleep();
        wait_count(empty.id(), true, 0);
        kill_all(&mut [empty]);
        // Wrapper (the reload P1) with its Manager baseline: 1 -> not alive.
        let baseline = spawn_sh("sh -c 'sleep 30 & wait' & wait");
        wait_count(baseline.id(), true, 1);
        kill_all(&mut [baseline]);
        // Wrapper with Manager + scheduler: 2 -> alive.
        let running = spawn_sh("sh -c 'sleep 30 & sleep 30 & wait' & wait");
        wait_count(running.id(), true, 2);
        kill_all(&mut [running]);
    }

    #[test]
    fn uvicorn_count_reload_on_ignores_tracker_sibling_of_wrapper() {
        // P0 children = [python3 tracker, inner-sh wrapper]; the wrapper must
        // be selected as uvicorn (count 1 — picking the tracker would give 0).
        let root = spawn_sh(
            "python3 -c 'from multiprocessing.resource_tracker import main; import time; time.sleep(60)' & sh -c 'sleep 30 & wait' & wait",
        );
        wait_count(root.id(), true, 1);
        kill_all(&mut [root]);
    }
}
