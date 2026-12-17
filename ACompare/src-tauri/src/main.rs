mod cache;
mod folder;
mod git;
mod store;
mod text;

use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::HashMap,
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
};
use tauri::{
    ipc::Channel, AppHandle, Emitter, Manager, RunEvent, WebviewUrl, WebviewWindowBuilder, WindowEvent,
};

type Jobs = Mutex<HashMap<u32, Arc<AtomicBool>>>;
type OpenRequests = Mutex<Vec<(String, Vec<String>)>>;

// Finder 或终端可能早于前端监听器就绪。先排队，前端完成订阅后一次取走。
#[tauri::command]
fn take_requests(app: AppHandle) -> Vec<(String, Vec<String>)> {
    std::mem::take(&mut *app.state::<OpenRequests>().lock().unwrap())
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "camelCase")]
enum Task {
    GitBenchmark {
        dir: PathBuf,
        limit: usize,
    },
    Scan {
        paths: [String; 2],
        ignore: bool,
        group: Option<store::Group>,
        rules: text::Rules,
    },
    Text {
        paths: [String; 2],
        approved: bool,
        rules: text::Rules,
    },
    Align {
        content: [String; 2],
        encodings_differ: bool,
        rules: text::Rules,
    },
}

#[derive(Serialize)]
#[serde(tag = "type", content = "data", rename_all = "camelCase")]
enum Output {
    GitBenchmark(git::Benchmark),
    Entries(Vec<folder::Row>),
    Attributes(Vec<folder::ResultRow>),
    GitTimes {
        updates: Vec<(usize, [Option<f64>; 2])>,
        done: bool,
    },
    Folder,
    Text(text::Comparison),
    Error(String),
}

pub struct Job {
    git: Option<PathBuf>,
    stop: Arc<AtomicBool>,
    output: Channel<Output>,
}

impl Job {
    fn check(&self) -> Result<(), String> {
        if self.stop.load(Ordering::Relaxed) {
            Err("已取消".into())
        } else {
            Ok(())
        }
    }
    fn send(&self, output: Output) -> Result<(), String> {
        self.check()?;
        self.output.send(output).map_err(|e| e.to_string())
    }
    fn execute(&self, task: Task, app: &AppHandle) -> Result<Output, String> {
        match task {
            Task::GitBenchmark { dir, limit } => {
                git::benchmark(self, &dir, limit).map(Output::GitBenchmark)
            }
            Task::Scan {
                paths,
                ignore,
                group,
                rules,
            } => {
                let cache = cache::Cache::new(app.path().app_cache_dir().ok(), &rules);
                folder::scan(paths, ignore, group, cache, self)?;
                Ok(Output::Folder)
            }
            Task::Text {
                paths,
                approved,
                rules,
            } => text::compare(paths, approved, rules, self).map(Output::Text),
            Task::Align {
                content,
                encodings_differ,
                rules,
            } => text::align([&content[0], &content[1]], encodings_differ, rules, self)
                .map(Output::Text),
        }
    }
}

// 同一标签的重载替换旧任务，其他标签继续比较。
#[tauri::command]
fn cancel(app: AppHandle, tab: u32) {
    if let Some(flag) = app.state::<Jobs>().lock().unwrap().remove(&tab) {
        flag.store(true, Ordering::Relaxed);
    }
}

#[tauri::command]
fn start(app: AppHandle, tab: u32, task: Task, git: Option<PathBuf>, output: Channel<Output>) {
    let job = Job {
        git: git.filter(|path| path.is_absolute()),
        stop: Arc::default(),
        output,
    };
    if let Some(old) = app
        .state::<Jobs>()
        .lock()
        .unwrap()
        .insert(tab, job.stop.clone())
    {
        old.store(true, Ordering::Relaxed);
    }
    tauri::async_runtime::spawn_blocking(move || {
        let result = job.execute(task, &app).unwrap_or_else(Output::Error);
        if job.check().is_ok() {
            let _ = job.output.send(result);
        }
        let state = app.state::<Jobs>();
        let mut jobs = state.lock().unwrap();
        if jobs
            .get(&tab)
            .is_some_and(|active| Arc::ptr_eq(active, &job.stop))
        {
            jobs.remove(&tab);
        }
    });
}

#[tauri::command]
fn check_paths(paths: Vec<String>) -> Result<String, String> {
    if paths.is_empty() || paths.len() > 2 {
        return Err("请选择一个或两个文件或目录".into());
    }
    let mut kind = None;
    for path in paths {
        let m = fs::metadata(&path).map_err(|e| format!("{path}：{e}"))?;
        let page = if m.is_file() {
            "text"
        } else if m.is_dir() {
            "folder"
        } else {
            return Err(format!("不支持该路径：{path}"));
        };
        if kind.is_some_and(|v| v != page) {
            return Err("请选择同一类型的两个对象".into());
        }
        kind = Some(page);
    }
    Ok(kind.unwrap().into())
}

#[tauri::command]
async fn choose(folder: bool) -> Option<String> {
    let dialog = rfd::AsyncFileDialog::new();
    let selected = if folder {
        dialog.pick_folder().await
    } else {
        dialog.pick_file().await
    };
    selected.map(|file| file.path().to_string_lossy().into_owned())
}

#[tauri::command]
async fn inspect(
    paths: [String; 2],
    git: Option<PathBuf>,
) -> Result<Vec<Result<text::FileInfo, String>>, String> {
    tauri::async_runtime::spawn_blocking(move || {
        let git = git.as_deref().filter(|p| p.is_absolute());
        paths
            .iter()
            .map(|p| text::inspect(p).map(|stamp| text::FileInfo::new(p, stamp, git, None)))
            .collect()
    })
    .await
    .map_err(|e| e.to_string())
}

#[tauri::command]
async fn external(action: String, path: String) -> Result<(), String> {
    if action == "copy" {
        let mut cmd = Command::new("/usr/bin/pbcopy")
            .stdin(Stdio::piped())
            .spawn()
            .map_err(|e| e.to_string())?;
        cmd.stdin
            .take()
            .unwrap()
            .write_all(path.as_bytes())
            .map_err(|e| e.to_string())?;
        if !cmd.wait().map_err(|e| e.to_string())?.success() {
            return Err("复制失败".into());
        }
    } else {
        if !Path::new(&path).is_absolute() {
            return Err("需要绝对路径".into());
        }
        let mut cmd = Command::new("/usr/bin/open");
        if action == "reveal" {
            cmd.arg("-R");
        } else if action != "open" {
            return Err("未知操作".into());
        }
        let result = cmd.arg(&path).output().map_err(|e| e.to_string())?;
        if !result.status.success() {
            return Err(String::from_utf8_lossy(&result.stderr).into_owned());
        }
    }
    Ok(())
}

fn open_main(app: &AppHandle) -> Result<(), String> {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.unminimize();
        return window.set_focus().map_err(|e| e.to_string());
    }
    let cfg = store::load(app)?;
    app.set_theme(cfg.theme());
    let frame = cfg.frame("main");
    let value = |key: &str| frame.and_then(|f| f[key].as_f64());
    let width = value("width").unwrap_or(1200.).max(850.);
    let height = value("height").unwrap_or(780.).max(520.);
    let maximized = frame.is_some_and(|f| f["maximized"] == true);
    let mut builder = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
        .title("ACompare")
        .min_inner_size(850., 520.)
        .inner_size(width, height)
        .prevent_overflow()
        .maximized(maximized);
    // 旧屏幕已断开时仍沿用原尺寸，只把窗口移回可见区域。
    let position = value("x").zip(value("y")).filter(|&(x, y)| {
        app.available_monitors().unwrap_or_default().iter().any(|m| {
            let area = m.work_area();
            let pos = area.position.to_logical::<f64>(m.scale_factor());
            let size = area.size.to_logical::<f64>(m.scale_factor());
            x >= pos.x
                && y >= pos.y
                && x + width <= pos.x + size.width
                && y + height <= pos.y + size.height
        })
    });
    builder = match position {
        Some((x, y)) => builder.position(x, y),
        None => builder.center(),
    };
    builder.build().map_err(|e| e.to_string())?;
    Ok(())
}

// 原生事件循环持有尚未落盘的尺寸。最大化、最小化和全屏期间保留普通窗口的几何信息。
fn track_frame(app: &AppHandle, frame: &mut serde_json::Value) -> tauri::Result<()> {
    let Some(window) = app.get_webview_window("main") else {
        return Ok(());
    };
    if window.is_minimized()? || window.is_fullscreen()? {
        return Ok(());
    }
    if window.is_maximized()? {
        frame["maximized"] = json!(true);
    } else {
        let scale = window.scale_factor()?;
        let pos = window.outer_position()?.to_logical::<f64>(scale);
        let size = window.inner_size()?.to_logical::<f64>(scale);
        if size.width > 0. && size.height > 0. {
            *frame = json!({
                "x": pos.x, "y": pos.y, "width": size.width, "height": size.height,
                "maximized": false
            });
        }
    }
    Ok(())
}

// macOS 的文件选择框也会切换窗口焦点，只有应用重新激活才通知前端检查磁盘。
#[cfg(target_os = "macos")]
fn observe_activation(app: AppHandle) -> impl Fn() {
    use objc2_app_kit::NSApplicationDidBecomeActiveNotification;
    use objc2_foundation::{NSNotification, NSNotificationCenter};

    let center = NSNotificationCenter::defaultCenter();
    let notify = block2::RcBlock::new(move |_: std::ptr::NonNull<NSNotification>| {
        let _ = app.emit("app-activated", ());
    });
    // 回调只捕获可跨线程的 AppHandle，在通知发出线程执行。退出时用原令牌移除。
    let observer = unsafe {
        center.addObserverForName_object_queue_usingBlock(
            Some(NSApplicationDidBecomeActiveNotification),
            None,
            None,
            &notify,
        )
    };
    move || unsafe { center.removeObserver(observer.as_ref()) }
}

fn main() {
    let app = tauri::Builder::default()
        .manage(Jobs::default())
        .manage(OpenRequests::default())
        .invoke_handler(tauri::generate_handler![
            store::config,
            git::resolve_git,
            take_requests,
            check_paths,
            choose,
            inspect,
            external,
            start,
            cancel
        ])
        .build(tauri::generate_context!())
        .expect("failed to initialize ACompare");
    git::init_cache(app.path().app_cache_dir().ok());
    #[cfg(target_os = "macos")]
    let stop_observing = observe_activation(app.handle().clone());
    let mut pending = serde_json::Value::Null;
    app.run(move |app, event| {
        #[cfg(target_os = "macos")]
        if matches!(event, RunEvent::Exit) {
            stop_observing();
        }
        let result = match event {
            RunEvent::Ready if app.webview_windows().is_empty() => open_main(app),
            RunEvent::Reopen { .. } => open_main(app),
            RunEvent::Opened { urls } => {
                let paths: Vec<_> = urls
                    .iter()
                    .filter_map(|u| u.to_file_path().ok())
                    .map(|p| p.to_string_lossy().into_owned())
                    .collect();
                check_paths(paths.clone()).and_then(|page| {
                    open_main(app)?;
                    app.state::<OpenRequests>()
                        .lock()
                        .unwrap()
                        .push((page, paths));
                    app.emit("open-requests", ()).map_err(|e| e.to_string())
                })
            }
            RunEvent::WindowEvent {
                event: WindowEvent::Moved(_) | WindowEvent::Resized(_),
                ..
            } => {
                if let Err(err) = track_frame(app, &mut pending) {
                    eprintln!("Failed to read window frame: {err}");
                }
                return;
            }
            RunEvent::WindowEvent {
                event: WindowEvent::Destroyed,
                ..
            } => {
                for (_, flag) in app.state::<Jobs>().lock().unwrap().drain() {
                    flag.store(true, Ordering::Relaxed);
                }
                return;
            }
            RunEvent::WindowEvent {
                event: WindowEvent::CloseRequested { .. } | WindowEvent::Focused(false),
                ..
            }
            | RunEvent::ExitRequested { .. }
            | RunEvent::Exit => {
                if !pending.is_null() {
                    let change = store::Action::Frame {
                        page: "main".into(),
                        frame: pending.clone(),
                    };
                    match store::config(app.clone(), change) {
                        Ok(_) => pending = serde_json::Value::Null,
                        Err(err) => eprintln!("Failed to save window frame: {err}"),
                    }
                }
                return;
            }
            _ => return,
        };
        if let Err(err) = result {
            rfd::MessageDialog::new()
                .set_title("ACompare")
                .set_description(&err)
                .show();
        }
    });
}
