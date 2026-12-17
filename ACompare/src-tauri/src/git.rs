mod history;
mod storage;

use crate::Job;
use serde::Serialize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::{
    borrow::Cow,
    collections::{HashMap, HashSet},
    env, fs,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc::{self, RecvTimeoutError},
    thread,
    time::{Duration, Instant},
};
pub use storage::init_cache;
use unicode_normalization::UnicodeNormalization;

fn executable(path: &Path) -> Command {
    let mut cmd = Command::new(path);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
    }
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env_remove("GIT_DIR")
        .env_remove("GIT_WORK_TREE")
        .env_remove("GIT_INDEX_FILE");
    cmd
}

// 按 NUL 分隔读取，文件名可以包含换行。等待读取期间也能取消无输出的 Git 进程。
fn run(
    cmd: &mut Command,
    stop: Option<&AtomicBool>,
    deadline: Instant,
    mut consume: impl FnMut(&[u8]) -> bool + Send,
) -> Option<()> {
    if Instant::now() >= deadline || stop.is_some_and(|s| s.load(Ordering::Relaxed)) {
        return None;
    }
    let nul_terminated = cmd.get_args().any(|arg| arg == "-z");
    let mut child = cmd.spawn().ok()?;
    let out = child.stdout.take()?;
    thread::scope(|scope| {
        let (tx, rx) = mpsc::channel();
        scope.spawn(move || {
            let mut reader = BufReader::new(out);
            let mut field = Vec::new();
            loop {
                field.clear();
                match reader.read_until(0, &mut field) {
                    Ok(0) => break,
                    Err(_) => return,
                    Ok(_) => {}
                }
                if field.last() == Some(&0) {
                    field.pop();
                } else if nul_terminated {
                    // 超时终止进程时，最后半段路径不能当成另一个文件名。
                    return;
                }
                if !consume(&field) {
                    let _ = tx.send(true);
                    return;
                }
            }
            let _ = tx.send(false);
        });
        loop {
            match rx.recv_timeout(Duration::from_millis(80)) {
                Ok(false) => return child.wait().ok()?.success().then_some(()),
                Ok(true) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Some(());
                }
                Err(RecvTimeoutError::Timeout)
                    if Instant::now() < deadline
                        && stop.is_none_or(|s| !s.load(Ordering::Relaxed)) => {}
                Err(_) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
            }
        }
    })
}

fn available(path: &Path) -> bool {
    if !path.is_absolute() || !path.is_file() {
        return false;
    }
    // macOS 未安装开发工具时，直接执行系统占位程序会弹出安装提示。
    #[cfg(target_os = "macos")]
    if path == Path::new("/usr/bin/git")
        && !Command::new("/usr/bin/xcode-select")
            .arg("-p")
            .output()
            .is_ok_and(|out| out.status.success())
    {
        return false;
    }
    let mut valid = false;
    let deadline = Instant::now() + Duration::from_secs(3);
    run(executable(path).arg("--version"), None, deadline, |line| {
        valid = line.starts_with(b"git version ");
        true
    })
    .is_some()
        && valid
}

fn locate(path: String) -> Option<String> {
    if !path.is_empty() {
        return available(Path::new(&path)).then_some(path);
    }
    let mut dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default()).collect();
    #[cfg(target_os = "macos")]
    dirs.extend(
        [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/opt/local/bin",
            "/usr/bin",
        ]
        .map(PathBuf::from),
    );
    #[cfg(target_os = "linux")]
    dirs.extend(["/usr/local/bin", "/usr/bin", "/bin", "/snap/bin"].map(PathBuf::from));
    #[cfg(windows)]
    for key in ["ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA"] {
        if let Some(dir) = env::var_os(key) {
            let base = PathBuf::from(dir);
            let base = if key == "LOCALAPPDATA" {
                base.join("Programs")
            } else {
                base
            };
            dirs.extend([base.join("Git/cmd"), base.join("Git/bin")]);
        }
    }
    let mut seen = HashSet::new();
    dirs.into_iter()
        .filter(|dir| dir.is_absolute() && seen.insert(dir.clone()))
        .map(|dir| dir.join(if cfg!(windows) { "git.exe" } else { "git" }))
        .find(|path| available(path))
        .and_then(|path| path.into_os_string().into_string().ok())
}

#[tauri::command]
pub async fn resolve_git(path: String) -> Option<String> {
    tauri::async_runtime::spawn_blocking(move || locate(path))
        .await
        .ok()
        .flatten()
}

fn command(git: &Path, dir: &Path) -> Command {
    let mut cmd = executable(git);
    cmd.args([
        "--no-optional-locks",
        "--literal-pathspecs",
        "-c",
        "core.fsmonitor=false",
        "-C",
    ])
    .arg(dir);
    cmd
}

pub type Times = HashMap<PathBuf, f64>;

// 历史中同一路径会反复出现，ASCII 路径可直接借用读取缓冲区。
fn path_key(bytes: &[u8]) -> Option<Cow<'_, str>> {
    let path = std::str::from_utf8(bytes).ok()?;
    Some(if path.is_ascii() {
        Cow::Borrowed(path)
    } else {
        Cow::Owned(path.nfc().collect())
    })
}

// 普通比较和开发者计时共用仓库范围、超时预算和历史解析逻辑。
struct Query<'a> {
    git: &'a Path,
    stop: Option<&'a AtomicBool>,
    root: PathBuf,
    scope: PathBuf,
    deadline: Instant,
}

impl<'a> Query<'a> {
    fn new(git: &'a Path, job: Option<&'a Job>, dir: &Path, scope: &Path) -> Option<Self> {
        let deadline = Instant::now() + Duration::from_secs(if job.is_some() { 30 } else { 3 });
        let stop = job.map(|j| j.stop.as_ref());
        let mut root = Vec::new();
        let mut repo = command(git, dir);
        repo.args(["rev-parse", "--show-toplevel"]);
        run(&mut repo, stop, deadline, |line| {
            root.extend_from_slice(line);
            true
        })?;
        let root = fs::canonicalize(std::str::from_utf8(&root).ok()?.strip_suffix('\n')?).ok()?;
        let mut scope = scope.strip_prefix(&root).ok()?.to_owned();
        if scope.as_os_str().is_empty() {
            scope.push(".");
        }
        Some(Self {
            git,
            stop,
            root,
            scope,
            deadline,
        })
    }

    fn run(&self, args: &[&str], consume: impl FnMut(&[u8]) -> bool + Send) -> Option<()> {
        let mut cmd = command(self.git, &self.root);
        cmd.args(args).arg("--").arg(&self.scope);
        run(&mut cmd, self.stop, self.deadline, consume)
    }

    fn head(&self) -> Option<String> {
        let mut cmd = command(self.git, &self.root);
        cmd.args(["rev-parse", "--verify", "HEAD^{commit}"]);
        let mut head = String::new();
        run(&mut cmd, self.stop, self.deadline, |line| {
            if let Ok(hash) = std::str::from_utf8(line) {
                head = hash.trim().to_owned();
            }
            true
        })?;
        (!head.is_empty()).then_some(head)
    }

    // 禁用重命名配对后，每条记录只含一个路径。
    fn changes(&self, mut visit: impl FnMut(&str) + Send) -> Option<()> {
        let args = [
            "status",
            "--porcelain=v1",
            "-z",
            "-uno",
            "--no-renames",
            "--ignore-submodules=all",
        ];
        self.run(&args, |field| {
            if let Some(name) = field.get(3..).and_then(path_key) {
                visit(&name);
            }
            true
        })
    }

    // 每笔提交以空字段和提交时间开头，首个路径前有一个换行。收齐后立即停止遍历。
    fn history(
        &self,
        revision: &str,
        mut visit: impl FnMut(&str, i64) -> bool + Send,
    ) -> Option<()> {
        let args = [
            "log",
            "--format=%x00%ct",
            "--name-only",
            "-z",
            "-c",
            "--no-renames",
            "--no-show-signature",
            "--no-ext-diff",
            "--no-textconv",
            revision,
        ];
        let mut header = false;
        let mut first = false;
        let mut time = None;
        self.run(&args, |field| {
            if field.is_empty() {
                header = true;
            } else if header {
                header = false;
                first = true;
                time = std::str::from_utf8(field)
                    .ok()
                    .and_then(|s| s.parse::<i64>().ok());
            } else if let Some(seconds) = time {
                let path = if first {
                    field.strip_prefix(b"\n").unwrap_or(field)
                } else {
                    field
                };
                first = false;
                if let Some(name) = path_key(path) {
                    return visit(&name, seconds);
                }
            }
            true
        })
    }
}

// 工作区状态只影响本次结果，提交时间缓存始终按仓库和目标提交构建。
fn times<'a>(
    git: &Path,
    job: Option<&Job>,
    dir: &Path,
    scope: &Path,
    files: impl Iterator<Item = &'a Path>,
    whole: bool,
) -> Option<Times> {
    let mut files = files.peekable();
    if files.peek().is_none() {
        return Some(Times::new());
    }
    let query = Query::new(git, job, dir, scope)?;
    let head = query.head()?;
    let mut wanted: HashMap<_, _> = files
        .filter_map(|file| {
            let name = file.strip_prefix(&query.root).ok()?.to_str()?;
            #[cfg(windows)]
            let name = name.replace('\\', "/");
            Some((name.nfc().collect::<String>(), file))
        })
        .collect();
    if wanted.is_empty() {
        return Some(Times::new());
    }
    let paths = if whole && query.scope == Path::new(".") {
        None
    } else {
        Some(wanted.keys().cloned().collect())
    };
    let cached = storage::lookup(&query, &head, paths, job)?;
    query.changes(|name| {
        wanted.remove(name);
    })?;
    if query.head()? != head {
        return None;
    }
    Some(
        cached
            .into_iter()
            .filter_map(|(name, seconds)| {
                let file = wanted.remove(&name)?;
                Some((file.to_owned(), seconds as f64 * 1000.))
            })
            .collect(),
    )
}

pub fn folder_times<'a>(
    job: &Job,
    root: &Path,
    files: impl Iterator<Item = &'a Path>,
    whole: bool,
) -> Option<Times> {
    times(job.git.as_deref()?, Some(job), root, root, files, whole)
}

pub fn file_time(git: &Path, path: &str, job: Option<&Job>) -> Option<f64> {
    let file = fs::canonicalize(path).ok()?;
    let files = std::iter::once(file.as_path());
    times(git, job, file.parent()?, &file, files, false)?.remove(&file)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Benchmark {
    sampled: usize,
    resolved: usize,
    setup_ms: f64,
    history_ms: f64,
    total_ms: f64,
    timed_out: bool,
}

// 固定按索引顺序取样，便于在同一目录重复测量。用户选择目录的时间不计入结果。
pub fn benchmark(job: &Job, dir: &Path, limit: usize) -> Result<Benchmark, String> {
    let git = job.git.as_deref().ok_or("请先在设置中配置 Git 路径")?;
    if limit == 0 {
        return Err("文件数必须大于零".into());
    }
    let dir = fs::canonicalize(dir).map_err(|e| format!("无法访问目录：{e}"))?;
    let start = Instant::now();
    let query = Query::new(git, Some(job), &dir, &dir)
        .ok_or("无法识别 Git 工作区，请检查所选目录和 Git 路径")?;
    let mut changed = HashSet::new();
    query
        .changes(|name| {
            changed.insert(name.to_owned());
        })
        .ok_or("检查 Git 工作区状态失败或超时")?;

    let mut sample = HashSet::new();
    query
        .run(&["ls-files", "--stage", "-z"], |entry| {
            // 仅选择普通文件，跳过符号链接、子模块和冲突记录。
            let Some(tab) = entry.iter().position(|&b| b == b'\t') else {
                return true;
            };
            if !entry.starts_with(b"100") || !entry[..tab].ends_with(b" 0") {
                return true;
            }
            if let Some(name) = path_key(&entry[tab + 1..]) {
                if !changed.contains(name.as_ref()) {
                    sample.insert(name.into_owned());
                }
            }
            sample.len() < limit
        })
        .ok_or("读取 Git 文件列表失败或超时")?;
    let sampled = sample.len();
    if sampled == 0 {
        return Err("所选目录没有已跟踪且无本地改动的普通文件".into());
    }
    let history_start = Instant::now();
    let result = query.history("HEAD", |name, _| {
        sample.remove(name);
        !sample.is_empty()
    });
    let end = Instant::now();
    job.check()?;
    let timed_out = result.is_none() && end >= query.deadline;
    if result.is_none() && !timed_out {
        return Err("读取 Git 提交历史失败，请检查仓库状态".into());
    }
    Ok(Benchmark {
        sampled,
        resolved: sampled - sample.len(),
        setup_ms: (history_start - start).as_secs_f64() * 1000.,
        history_ms: (end - history_start).as_secs_f64() * 1000.,
        total_ms: (end - start).as_secs_f64() * 1000.,
        timed_out,
    })
}
