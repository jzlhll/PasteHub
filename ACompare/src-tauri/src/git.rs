use crate::Job;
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
    job: Option<&Job>,
    deadline: Instant,
    mut consume: impl FnMut(&[u8]) -> bool + Send,
) -> Option<()> {
    if Instant::now() >= deadline || job.is_some_and(|j| j.check().is_err()) {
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
                    if Instant::now() < deadline && job.is_none_or(|j| j.check().is_ok()) => {}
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
    .is_some() && valid
}

fn locate(path: String) -> Option<String> {
    if !path.is_empty() {
        return available(Path::new(&path)).then_some(path);
    }
    let mut dirs: Vec<_> = env::split_paths(&env::var_os("PATH").unwrap_or_default()).collect();
    #[cfg(target_os = "macos")]
    dirs.extend(
        ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"].map(PathBuf::from),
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

// 只为本次实际列出的文件查询历史。普通目录、未跟踪文件及查询失败的路径沿用磁盘时间。
fn times<'a>(
    git: &Path,
    job: Option<&Job>,
    dir: &Path,
    scope: &Path,
    files: impl Iterator<Item = &'a Path>,
) -> Option<Times> {
    // 同一侧的仓库识别、状态和历史查询共用等待时间。
    let deadline = Instant::now() + Duration::from_secs(if job.is_some() { 30 } else { 3 });
    let mut root = Vec::new();
    let mut repo = command(git, dir);
    repo.args(["rev-parse", "--show-toplevel"]);
    run(&mut repo, job, deadline, |line| {
        root.extend_from_slice(line);
        true
    })?;
    let root = fs::canonicalize(std::str::from_utf8(&root).ok()?.strip_suffix('\n')?).ok()?;
    let scope = scope.strip_prefix(&root).ok()?;
    let scope = if scope.as_os_str().is_empty() {
        Path::new(".")
    } else {
        scope
    };
    let query = |args: &[&str]| {
        let mut cmd = command(git, &root);
        cmd.args(args).arg("--").arg(scope);
        cmd
    };
    let mut wanted: HashMap<_, _> = files
        .filter_map(|file| {
            let name = file.strip_prefix(&root).ok()?.to_str()?;
            #[cfg(windows)]
            let name = name.replace('\\', "/");
            Some((name.nfc().collect::<String>(), file))
        })
        .collect();
    if wanted.is_empty() {
        return None;
    }
    let mut clean = HashMap::new();
    let mut tracked = query(&["ls-files", "-z", "--cached"]);
    run(&mut tracked, job, deadline, |field| {
        if let Some(name) = path_key(field) {
            if let Some((key, file)) = wanted.remove_entry(name.as_ref()) {
                clean.insert(key, file);
            }
        }
        !wanted.is_empty()
    })?;
    drop(wanted);
    if clean.is_empty() {
        return None;
    }
    // 同时排除暂存区和工作区变更。禁用重命名配对后，每条记录只含一个路径。
    let mut status = query(&[
        "status",
        "--porcelain=v1",
        "-z",
        "-uno",
        "--no-renames",
        "--ignore-submodules=all",
    ]);
    run(&mut status, job, deadline, |field| {
        if let Some(name) = field.get(3..).and_then(path_key) {
            clean.remove(name.as_ref());
        }
        true
    })?;
    if clean.is_empty() {
        return None;
    }

    // 每笔提交以空字段和提交时间开头，首个路径前有一个换行。收齐后立即停止遍历。
    let mut log = query(&[
        "log",
        "--format=%x00%ct",
        "--name-only",
        "-z",
        "-c",
        "--no-renames",
        "--no-show-signature",
        "--no-ext-diff",
        "--no-textconv",
    ]);
    let mut times = Times::new();
    let mut header = false;
    let mut first = false;
    let mut time = None;
    // 跟踪状态必须完整。历史按从新到旧遍历，中途停止仍可保留已确认的时间。
    let _ = run(&mut log, job, deadline, |field| {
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
                if let Some(file) = clean.remove(name.as_ref()) {
                    times.insert(file.to_owned(), seconds as f64 * 1000.);
                }
            }
        }
        !clean.is_empty()
    });
    Some(times)
}

pub fn folder_times<'a>(
    job: &Job,
    root: &Path,
    files: impl Iterator<Item = &'a Path>,
) -> Option<Times> {
    times(job.git.as_deref()?, Some(job), root, root, files)
}

pub fn file_time(git: &Path, path: &str, job: Option<&Job>) -> Option<f64> {
    let file = fs::canonicalize(path).ok()?;
    let files = std::iter::once(file.as_path());
    times(git, job, file.parent()?, &file, files)?.remove(&file)
}
