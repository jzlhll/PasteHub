use crate::{cache::Cache, git, store::Group, text, Job, Output};
use serde::Serialize;
use std::{
    collections::BTreeMap,
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    thread,
    time::{Duration, Instant},
};
use unicode_normalization::UnicodeNormalization;

pub fn category(path: &Path) -> &'static str {
    let name = path
        .file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .to_lowercase();
    let suffix = name.rsplit('.').next().unwrap_or_default();
    match suffix {
        "png" | "jpg" | "jpeg" | "gif" | "bmp" | "webp" | "heic" | "ico" | "icns" | "psd"
        | "tiff" | "avif" | "mp4" | "mov" | "avi" | "mkv" | "mp3" | "aac" | "flac" | "wav"
        | "ogg" | "pdf" | "doc" | "docx" | "ppt" | "pptx" | "xls" | "xlsx" | "pages"
        | "numbers" | "zip" | "gz" | "tar" | "7z" | "bz2" | "xz" | "rar" | "dmg" | "pkg"
        | "jar" | "apk" | "class" | "dex" | "aar" | "o" | "a" | "so" | "dylib" | "exe" | "dll"
        | "wasm" | "bin" | "db" | "sqlite" | "ttf" | "otf" | "woff" | "woff2" | "pyc"
        | "ds_store" => "binary",
        "txt" | "md" | "markdown" | "rst" | "log" | "csv" | "tsv" | "kt" | "kts" | "java"
        | "gradle" | "scala" | "groovy" | "xml" | "html" | "htm" | "svg" | "css" | "scss"
        | "less" | "vue" | "svelte" | "rs" | "go" | "mod" | "sum" | "m" | "mm" | "swift" | "h"
        | "hpp" | "c" | "cc" | "cpp" | "cs" | "csproj" | "py" | "rb" | "php" | "sh" | "zsh"
        | "bash" | "fish" | "js" | "jsx" | "ts" | "tsx" | "mjs" | "cjs" | "sql" | "lua" | "pl"
        | "dart" | "r" | "ex" | "erl" | "fs" | "clj" | "hs" | "zig" | "bat" | "ps1" | "yaml"
        | "yml" | "json" | "jsonl" | "json5" | "toml" | "ini" | "conf" | "config" | "cfg"
        | "env" | "editorconfig" | "gitignore" | "gitattributes" | "lock" | "properties"
        | "proto" | "graphql" | "cmake" | "makefile" | "dockerfile" | "readme" | "license"
        | "podfile" | "gemfile" | "pbxproj" | "strings" | "plist" | "xcconfig"
        | "xcworkspacedata" | "xcscheme" => "text",
        _ => "unknown",
    }
}

fn key(name: &str, ignore: bool) -> String {
    let s: String = name.nfc().collect();
    if ignore {
        s.to_lowercase()
    } else {
        s
    }
}

// 仅星号有特殊含义，按名称整体匹配。
fn matches(pattern: &str, name: &str) -> bool {
    let mut rest = name;
    let mut parts = pattern.split('*');
    let first = parts.next().unwrap();
    let Some(last) = parts.next_back() else {
        return first == name;
    };
    let Some(mid) = rest.strip_prefix(first).and_then(|s| s.strip_suffix(last)) else {
        return false;
    };
    rest = mid;
    for part in parts {
        let Some((_, tail)) = rest.split_once(part) else {
            return false;
        };
        rest = tail;
    }
    true
}

// path 保留用户看到的路径。跨过链接后，扫描和摘要缓存使用解析后的目标路径。
#[derive(Clone, Serialize)]
struct Entry {
    path: PathBuf,
    #[serde(skip_serializing_if = "Option::is_none")]
    target: Option<PathBuf>,
    name: String,
    kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[derive(Serialize, Default)]
struct Attributes {
    #[serde(skip)]
    stamp: Option<text::Stamp>,
    bytes: u64,
    time: f64,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    git: bool,
    error: Option<String>,
}

impl Entry {
    fn root(path: String) -> Result<Self, String> {
        let path = PathBuf::from(path);
        let target = fs::canonicalize(&path).map_err(|e| format!("{}：{e}", path.display()))?;
        Ok(Self {
            target: (target != path).then_some(target),
            path,
            name: String::new(),
            kind: "folder",
            error: None,
        })
    }

    fn source(&self) -> &Path {
        self.target.as_deref().unwrap_or(&self.path)
    }

    fn new(file: fs::DirEntry, parent: &Entry, root: &Path) -> Result<Self, String> {
        let name = file
            .file_name()
            .into_string()
            .map_err(|_| "无法识别路径编码")?;
        let path = parent.path.join(&name);
        let mut target = parent.target.as_ref().map(|dir| dir.join(&name));
        let (kind, error) = match file.file_type() {
            Ok(t) if t.is_dir() => ("folder", None),
            Ok(t) if t.is_file() => (category(&path), None),
            // 配对、目录过滤和逐层遍历都需要先知道链接指向的类型。
            Ok(t) if t.is_symlink() => match Self::link_target(&file.path(), root) {
                Ok((resolved, kind)) => {
                    target = Some(resolved);
                    (kind, None)
                }
                Err(error) => ("link", Some(error)),
            },
            Ok(_) => ("unknown", Some("特殊文件，未比较".into())),
            Err(e) => ("unknown", Some(e.to_string())),
        };
        Ok(Self {
            path,
            target,
            name,
            kind,
            error,
        })
    }

    fn link_target(path: &Path, root: &Path) -> Result<(PathBuf, &'static str), String> {
        let target = fs::canonicalize(path).map_err(|e| match e.kind() {
            std::io::ErrorKind::NotFound => "链接目标不存在".to_owned(),
            _ if e.raw_os_error() == Some(libc::ELOOP) => "链接循环或层级过深".to_owned(),
            _ => format!("无法解析链接：{e}"),
        })?;
        if !target.starts_with(root) {
            return Err("链接目标在比较目录外，未自动比较".into());
        }
        if target.to_str().is_none() {
            return Err("无法识别链接目标路径编码".into());
        }
        let metadata = fs::symlink_metadata(&target).map_err(|e| e.to_string())?;
        if metadata.is_dir() {
            return Ok((target, "folder"));
        }
        if !metadata.is_file() {
            return Err("链接目标不是可用的普通文件或目录".into());
        }
        if category(path) == "binary" || category(&target) == "binary" {
            return Err("链接指向不支持的文件类型".into());
        }
        Ok((target, "link"))
    }

    fn check_target(&self) -> Result<(), String> {
        if let Some(target) = &self.target {
            if fs::canonicalize(&self.path).as_ref().ok() != Some(target) {
                return Err("扫描期间链接目标已变化，请重载".into());
            }
        }
        Ok(())
    }

    fn attributes(&self, times: &git::Times) -> Attributes {
        let mut attrs = Attributes::default();
        if let Some(error) = &self.error {
            attrs.error = Some(error.clone());
            return attrs;
        }
        if self.kind == "folder" || self.kind == "link" {
            if let Err(error) = self.check_target() {
                attrs.error = Some(error);
                return attrs;
            }
        }
        match fs::symlink_metadata(self.source()).map_err(|e| e.to_string()) {
            Ok(m) if (self.kind == "folder" && m.is_dir())
                || (self.kind != "folder" && m.is_file()) =>
            {
                if let Some(&time) = times.get(self.source()) {
                    attrs.time = time;
                    attrs.git = true;
                } else {
                    attrs.time = m.mtime() as f64 * 1000. + m.mtime_nsec() as f64 / 1e6;
                }
                if m.is_file() {
                    attrs.bytes = m.len();
                    attrs.stamp = Some(text::stamp(&m));
                }
            }
            Ok(_) => attrs.error = Some("扫描期间类型已变化，请重载".into()),
            Err(e) => attrs.error = Some(e),
        }
        attrs
    }
}

#[derive(Clone, Serialize)]
pub struct Row {
    sides: [Option<Entry>; 2],
    parent: Option<usize>,
    conflict: bool,
    // 仅显示模式下，为了查找匹配项而暂时保留的祖先目录。
    context: bool,
}

type Pairs = BTreeMap<String, [Vec<Entry>; 2]>;
struct Scanner<'a> {
    roots: [Entry; 2],
    job: &'a Job,
    ignore: bool,
    include: bool,
    masks: Vec<(bool, String)>,
}

const BATCH: usize = 512;
const INTERVAL: Duration = Duration::from_millis(40);

impl Scanner<'_> {
    fn hit(&self, folder: bool, name: &str) -> bool {
        self.masks
            .iter()
            .any(|(dir, mask)| *dir == folder && matches(mask, name))
    }

    fn list(
        &self,
        dir: &Entry,
        side: usize,
        matched: bool,
        pairs: &mut Pairs,
    ) -> Result<(), String> {
        dir.check_target()?;
        let root = self.roots[side].source();
        let items = fs::read_dir(dir.source()).map_err(|e| e.to_string())?;
        for file in items {
            self.job.check()?;
            let entry = Entry::new(file.map_err(|e| e.to_string())?, dir, root)?;
            if entry.kind == "binary" {
                continue;
            }
            let folder = entry.kind == "folder";
            let name = key(&entry.name, self.ignore);
            let hit = self.hit(folder, &name);
            if entry.error.is_none()
                && (if self.include {
                    !matched && !folder && !hit
                } else {
                    hit
                })
            {
                continue;
            }
            pairs.entry(name).or_default()[side].push(entry);
        }
        Ok(())
    }

    fn children(
        &self,
        parent: Option<usize>,
        rows: &mut Vec<Row>,
    ) -> Result<(), (usize, String)> {
        let mut pairs = Pairs::new();
        let matched = parent.is_some_and(|i| !rows[i].context);
        for (side, root) in self.roots.iter().enumerate() {
            let dir = match parent {
                None => Some(root),
                Some(i) => rows[i].sides[side].as_ref(),
            };
            let Some(dir) = dir else { continue };
            self.list(dir, side, matched, &mut pairs)
                .map_err(|e| (side, e))?;
        }
        let mut pending = vec![];
        for (_, [mut left, mut right]) in pairs {
            self.job.check().map_err(|e| (0, e))?;
            if left.len() > 1 || right.len() > 1 {
                let mut i = 0;
                while i < left.len() {
                    if let Some(j) = right.iter().position(|e| e.name == left[i].name) {
                        pending.push(([Some(left.remove(i)), Some(right.remove(j))], false));
                    } else {
                        i += 1;
                    }
                }
            }
            let conflict = left.len() > 1 || right.len() > 1;
            if conflict {
                for e in left {
                    pending.push(([Some(e), None], true));
                }
                for e in right {
                    pending.push(([None, Some(e)], true));
                }
            } else if !left.is_empty() || !right.is_empty() {
                pending.push(([left.pop(), right.pop()], false));
            }
        }
        pending.sort_by_cached_key(|(s, _)| {
            let name = &s.iter().flatten().next().unwrap().name;
            (
                !s.iter().flatten().any(|e| e.kind == "folder"),
                key(name, true),
                name.clone(),
            )
        });
        for (mut sides, ambiguous) in pending {
            self.job.check().map_err(|e| (0, e))?;
            // 只检查本侧当前分支的祖先，其他入口指向同一目录时仍需独立配对。
            for (side, entry) in sides.iter_mut().enumerate() {
                let Some(entry) = entry else { continue };
                if entry.kind != "folder" || entry.target.is_none() {
                    continue;
                }
                let mut ancestors = std::iter::successors(parent, |&i| rows[i].parent);
                if entry.source() == self.roots[side].source()
                    || ancestors.any(|i| {
                        rows[i].sides[side]
                            .as_ref()
                            .is_some_and(|e| e.source() == entry.source())
                    })
                {
                    entry.error = Some("目录链接形成循环，已停止递归".into());
                }
            }
            let dir = sides.iter().flatten().any(|e| e.kind == "folder");
            let conflict = ambiguous || (dir && sides.iter().flatten().any(|e| e.kind != "folder"));
            let context = self.include
                && dir
                && !conflict
                && !matched
                && !sides
                    .iter()
                    .flatten()
                    .any(|e| self.hit(true, &key(&e.name, self.ignore)));
            rows.push(Row {
                sides,
                parent,
                conflict,
                context,
            });
        }
        Ok(())
    }

    fn send_entries(&self, rows: &[Row]) -> Result<(), String> {
        for entries in rows.chunks(BATCH) {
            self.job.send(Output::Entries(entries.to_vec()))?;
        }
        Ok(())
    }

    // 按层追加，行号在两个阶段保持一致。根目录单独发送，后续合并小目录。
    fn discover(&self) -> Result<Vec<Row>, String> {
        let mut rows = Vec::new();
        self.children(None, &mut rows)
            .map_err(|(side, e)| format!("{}：{e}", self.roots[side].path.display()))?;
        let mut sent = 0;
        let mut level = 0..rows.len();
        let mut depth = 0;
        let mut last = Instant::now();
        while !level.is_empty() {
            self.send_entries(&rows[sent..])?;
            sent = rows.len();
            let start = rows.len();
            for i in level {
                self.job.check()?;
                let row = &rows[i];
                if row.conflict
                    || row.sides.iter().flatten().any(|e| e.error.is_some())
                    || !row.sides.iter().flatten().any(|e| e.kind == "folder")
                {
                    continue;
                }
                let result = if depth >= 256 {
                    Err((usize::from(row.sides[0].is_none()), "目录层级过深".into()))
                } else {
                    self.children(Some(i), &mut rows)
                };
                if let Err((side, error)) = result {
                    self.job.check()?;
                    if let Some(e) = &mut rows[i].sides[side] {
                        e.error = Some(error);
                    }
                }
                if rows.len() - sent >= BATCH || last.elapsed() >= INTERVAL {
                    self.send_entries(&rows[sent..])?;
                    sent = rows.len();
                    last = Instant::now();
                }
            }
            level = start..rows.len();
            depth += 1;
        }
        Ok(rows)
    }
}

#[derive(Serialize)]
pub struct ResultRow {
    sides: [Option<Attributes>; 2],
    content: Option<Result<bool, String>>,
    binary: bool,
}

impl Row {
    fn compare(&self, cache: &mut Cache, job: &Job, times: &[git::Times; 2]) -> ResultRow {
        let mut result = ResultRow {
            sides: std::array::from_fn(|i| {
                self.sides[i].as_ref().map(|entry| entry.attributes(&times[i]))
            }),
            content: None,
            binary: false,
        };
        if self.conflict || result.sides.iter().flatten().any(|a| a.error.is_some()) {
            return result;
        }
        let file = |i: usize| {
            let entry = self.sides[i].as_ref()?;
            let attrs = result.sides[i].as_ref()?;
            Some((entry.source().to_str()?, attrs.stamp.as_ref()?))
        };
        match [file(0), file(1)] {
            [Some(left), Some(right)] => {
                match cache.compare([left, right], job) {
                    Ok(None) => result.binary = true,
                    Ok(Some(equal)) => result.content = Some(Ok(equal)),
                    Err(error) => result.content = Some(Err(error)),
                }
            }
            [Some((path, stamp)), None] | [None, Some((path, stamp))] => {
                // 单侧独有文件只需排除二进制内容。
                if stamp.size <= text::AUTO && category(Path::new(path)) == "unknown" {
                    match text::is_text(path, stamp, job) {
                        Ok(is_text) => result.binary = !is_text,
                        Err(error) => result.content = Some(Err(format!("{path}：{error}"))),
                    }
                }
            }
            [None, None] => {}
        }
        result
    }
}

// 只补发已比较行的 Git 时间，沿用目录扫描的行号和批次大小。
fn send_git_times(job: &Job, rows: &[Row], times: &[git::Times; 2]) -> Result<(), String> {
    let mut updates = Vec::new();
    if times.iter().any(|map| !map.is_empty()) {
        for (index, row) in rows.iter().enumerate() {
            let values = std::array::from_fn(|side| {
                times[side].get(row.sides[side].as_ref()?.source()).copied()
            });
            if values.iter().any(Option::is_some) {
                updates.push((index, values));
            }
            if updates.len() == BATCH {
                job.send(Output::GitTimes {
                    updates: std::mem::take(&mut updates),
                    done: false,
                })?;
            }
        }
    }
    job.send(Output::GitTimes { updates, done: true })
}

pub fn scan(
    paths: [String; 2],
    ignore: bool,
    group: Option<Group>,
    mut cache: Cache,
    job: &Job,
) -> Result<(), String> {
    let [left, right] = paths;
    let mut scanner = Scanner {
        roots: [Entry::root(left)?, Entry::root(right)?],
        job,
        ignore,
        include: false,
        masks: vec![],
    };
    if let Some(g) = group {
        scanner.include = g.mode == "include";
        scanner.masks = g
            .entries
            .into_iter()
            .map(|p| (p.kind == "folder", key(&p.name, ignore)))
            .collect();
    }
    let rows = scanner.discover()?;
    if rows.is_empty() {
        return Ok(());
    }
    let unfiltered = scanner.masks.is_empty();
    let root_len = rows.partition_point(|row| row.parent.is_none());
    thread::scope(|scope| {
        // 两侧各查一次，当前线程继续分批比较文件，所有消息仍按扫描顺序发送。
        let mut queries = job.git.as_ref().map(|_| {
            [0, 1].map(|side| {
                let root = scanner.roots[side].source();
                let files = rows
                    .iter()
                    .filter_map(move |row| row.sides[side].as_ref())
                    .filter(|entry| entry.kind != "folder" && entry.error.is_none())
                    .map(Entry::source);
                scope.spawn(move || {
                    git::folder_times(job, root, files, unfiltered).unwrap_or_default()
                })
            })
        });
        let mut times = [git::Times::new(), git::Times::new()];
        let mut batch = Vec::new();
        let mut last = Instant::now();
        for (i, row) in rows.iter().enumerate() {
            job.check()?;
            batch.push(row.compare(&mut cache, job, &times));
            let end = i + 1;
            let done = end == rows.len();
            if !done && end != root_len && batch.len() < BATCH && last.elapsed() < INTERVAL {
                continue;
            }
            job.send(Output::Attributes(std::mem::take(&mut batch)))?;
            last = Instant::now();
            if done {
                cache.flush();
            }
            let ready = queries.take_if(|pair| done || pair.iter().all(|q| q.is_finished()));
            if let Some(workers) = ready {
                times = workers.map(|worker| worker.join().unwrap_or_default());
                job.check()?;
                send_git_times(job, &rows[..end], &times)?;
            }
        }
        Ok(())
    })
}
