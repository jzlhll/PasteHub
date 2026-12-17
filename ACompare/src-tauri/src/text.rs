use crate::{folder, git, Job};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use similar::{capture_diff_slices_deadline, Algorithm, DiffTag};
use std::{
    borrow::Cow,
    fs::{self, OpenOptions},
    io::Read,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
    time::{Duration, Instant},
};
use unicode_segmentation::UnicodeSegmentation;

pub const AUTO: u64 = 10_000_000;
const MAX_BYTES: u64 = 64_000_000;
const MAX_LINES: usize = 500_000;

#[derive(Serialize, Clone, PartialEq)]
pub struct Stamp {
    pub size: u64,
    modified: String,
    changed: String,
    time: f64,
    inode: String,
}

pub fn stamp(m: &fs::Metadata) -> Stamp {
    Stamp {
        size: m.len(),
        modified: format!("{}:{}", m.mtime(), m.mtime_nsec()),
        changed: format!("{}:{}", m.ctime(), m.ctime_nsec()),
        time: m.mtime() as f64 * 1000. + m.mtime_nsec() as f64 / 1e6,
        inode: format!("{}:{}", m.dev(), m.ino()),
    }
}

pub fn inspect(path: &str) -> Result<Stamp, String> {
    let m = fs::metadata(path).map_err(|e| format!("{path}：{e}"))?;
    if !m.is_file() {
        return Err(format!("请选择普通文件：{path}"));
    }
    Ok(stamp(&m))
}

#[derive(Serialize)]
pub struct FileInfo {
    stamp: Stamp,
    time: f64,
}

impl FileInfo {
    pub fn new(path: &str, stamp: Stamp, git: Option<&Path>, job: Option<&Job>) -> Self {
        let time = git
            .and_then(|cmd| git::file_time(cmd, path, job))
            .unwrap_or(stamp.time);
        Self { stamp, time }
    }
}

#[derive(Serialize)]
pub struct Source {
    #[serde(flatten)]
    info: FileInfo,
    encoding: &'static str,
    content: String,
}

pub enum ReadMode {
    Probe,
    Auto,
    Approved,
}

// UTF-16 正文可以包含零字节，交给解码器判断。其他支持的编码中，
// 除常用空白外的 ASCII 控制字节不会是多字节字符的一部分。
fn binary_header(bytes: &[u8]) -> bool {
    if bytes.starts_with(&[0xff, 0xfe]) || bytes.starts_with(&[0xfe, 0xff]) {
        return false;
    }
    bytes.starts_with(b"%PDF-")
        || bytes.starts_with(b"PK\x03\x04")
        || bytes.starts_with(b"\x1f\x8b")
        || bytes.iter().any(|b| matches!(*b, 0..=8 | 11 | 14..=31 | 127))
}

// None 表示已识别的二进制文件。读取失败和编码不明不能当作二进制静默跳过。
pub fn read_bytes(
    path: &str,
    before: &Stamp,
    mode: ReadMode,
    job: &Job,
) -> Result<Option<Vec<u8>>, String> {
    if !matches!(mode, ReadMode::Approved) && before.size > AUTO {
        return Err("超过 10 MB，未自动读取".into());
    }
    let limit = match mode {
        ReadMode::Probe => before.size.min(8192),
        _ => before.size,
    };
    job.check()?;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(path)
        .map_err(|e| e.to_string())?;
    let check = || -> Result<(), String> {
        let current = file.metadata().map_err(|e| e.to_string())?;
        if !current.is_file() || stamp(&current) != *before {
            return Err("读取时文件已变化，请重载".into());
        }
        Ok(())
    };
    check()?;
    let mut bytes = Vec::new();
    let mut buf = [0u8; 65536];
    let mut stream = (&file).take(limit);
    let mut binary = false;
    while stream.limit() > 0 {
        job.check()?;
        let len = stream.read(&mut buf).map_err(|e| e.to_string())?;
        if len == 0 {
            return Err("读取时文件已变化，请重载".into());
        }
        if bytes.is_empty() {
            if binary_header(&buf[..len]) {
                binary = true;
                break;
            }
            bytes.reserve_exact(limit as usize);
        }
        bytes.extend_from_slice(&buf[..len]);
    }
    check()?;
    if inspect(path)? != *before {
        return Err("文件已被替换，请重载".into());
    }
    Ok((!binary).then_some(bytes))
}

pub fn is_text(path: &str, before: &Stamp, job: &Job) -> Result<bool, String> {
    let Some(bytes) = read_bytes(path, before, ReadMode::Probe, job)? else {
        return Ok(false);
    };
    // 采样边界可能落在 UTF-8、UTF-16 代理对或 GB18030 字符中间。
    let result = decode(&bytes).map(|_| true);
    if result.is_err() && (bytes.len() as u64) < before.size {
        for trim in 1..=3 {
            if decode(&bytes[..bytes.len() - trim]).is_ok() {
                return Ok(true);
            }
        }
    }
    result
}

// 不用替换字符吞掉解码错误，避免损坏的文件被判为相同。
pub fn decode(bytes: &[u8]) -> Result<(&'static str, Cow<'_, str>), String> {
    use encoding_rs::{GB18030, UTF_16BE, UTF_16LE, UTF_8};
    let invalid = "二进制内容或无法识别的文本编码";
    let (name, codec, body) = if let Some(body) = bytes.strip_prefix(&[0xff, 0xfe]) {
        ("UTF-16 LE", UTF_16LE, body)
    } else if let Some(body) = bytes.strip_prefix(&[0xfe, 0xff]) {
        ("UTF-16 BE", UTF_16BE, body)
    } else if let Some(body) = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]) {
        ("UTF-8 BOM", UTF_8, body)
    } else {
        if bytes.contains(&0) || bytes.starts_with(b"%PDF-") || bytes.starts_with(b"PK\x03\x04") {
            return Err(invalid.into());
        }
        if std::str::from_utf8(bytes).is_ok() {
            ("UTF-8", UTF_8, bytes)
        } else {
            ("GBK / GB18030", GB18030, bytes)
        }
    };
    let content = codec
        .decode_without_bom_handling_and_without_replacement(body)
        .ok_or(invalid)?;
    if content.chars().any(|c| c.is_control() && !matches!(c, '\t' | '\r' | '\n' | '\x0c')) {
        return Err(invalid.into());
    }
    Ok((name, content))
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Rules {
    pub encoding: bool,
    eol: bool,
    final_newline: bool,
    leading: bool,
    trailing: bool,
    icase: bool,
    blank: bool,
}

impl Rules {
    fn trim<'a>(&self, s: &'a str) -> &'a str {
        let s = if self.leading { s.trim_start() } else { s };
        if self.trailing {
            s.trim_end()
        } else {
            s
        }
    }

    pub fn ending_diff(&self, a: u8, b: u8) -> bool {
        if a == 0 || b == 0 {
            !self.final_newline && a != b
        } else {
            !self.eol && a != b
        }
    }

    // 目录摘要和逐行对齐共用一套行拆分与规范化逻辑。
    // 最后一行的终止符单独比较，以区分换行风格和末尾换行两个选项。
    fn visit<'a>(
        &self,
        mut text: &'a str,
        job: &Job,
        mut emit: impl FnMut(usize, &'a str, &str, u8),
    ) -> Result<(usize, u8), String> {
        let mut count = 0;
        let mut previous = None;
        let mut last = 0;
        let mut push = |index, raw, end| {
            let key = self.trim(raw);
            let style = if self.eol { 0 } else { end };
            if self.icase {
                emit(index, raw, &key.to_lowercase(), style);
            } else {
                emit(index, raw, key, style);
            }
        };
        while !text.is_empty() {
            if count >= MAX_LINES {
                return Err("单侧超过 50 万行，无法完整比较".into());
            }
            if count % 4096 == 0 {
                job.check()?;
            }
            let i = text.find(['\r', '\n']).unwrap_or(text.len());
            let (raw, tail) = text.split_at(i);
            let (end, skip) = match tail.as_bytes() {
                [b'\r', b'\n', ..] => (2, 2),
                [b'\r', ..] => (3, 1),
                [b'\n', ..] => (1, 1),
                _ => (0, 0),
            };
            text = &tail[skip..];
            if !self.blank || !raw.trim().is_empty() {
                if let Some((index, line, style)) = previous.replace((count, raw, end)) {
                    push(index, line, style);
                }
            }
            count += 1;
        }
        if let Some((index, line, end)) = previous {
            push(index, line, 0);
            last = end;
        }
        Ok((count, last))
    }

    pub fn fingerprint(&self, bytes: &[u8], job: &Job) -> Result<Fingerprint, String> {
        let (encoding, content) = decode(bytes)?;
        let mut hash = Sha256::new();
        if !self.encoding {
            hash.update(encoding.as_bytes());
        }
        hash.update([0]);
        let (_, ending) = self.visit(&content, job, |_, _, key, style| {
            hash.update((key.len() as u64).to_le_bytes());
            hash.update(key.as_bytes());
            hash.update([style]);
        })?;
        Ok(Fingerprint {
            digest: hash.finalize().into(),
            ending,
        })
    }
}

#[derive(Clone)]
pub struct Fingerprint {
    pub digest: [u8; 32],
    pub ending: u8,
}

#[derive(Serialize)]
pub struct Comparison {
    pub files: Option<[Source; 2]>,
    pub confirmation: Option<[Stamp; 2]>,
    rows: Vec<Line>,
    newline: bool,
    encoding_diff: bool,
}

pub fn compare(
    paths: [String; 2],
    approved: bool,
    rules: Rules,
    job: &Job,
) -> Result<Comparison, String> {
    let stamps = [inspect(&paths[0])?, inspect(&paths[1])?];
    for path in &paths {
        if folder::category(Path::new(path)) == "binary" {
            return Err(format!("不支持此文件类型：{path}"));
        }
    }
    if !approved && stamps.iter().any(|s| s.size > AUTO) {
        return Ok(Comparison {
            files: None,
            confirmation: Some(stamps),
            rows: vec![],
            newline: false,
            encoding_diff: false,
        });
    }
    if stamps.iter().any(|s| s.size > MAX_BYTES) {
        return Err("单个文件超过 64 MB，无法完整比较".into());
    }
    let load = |i: usize| -> Result<Source, String> {
        let path = &paths[i];
        let mode = if approved {
            ReadMode::Approved
        } else {
            ReadMode::Auto
        };
        let bytes = read_bytes(path, &stamps[i], mode, job)
            .map_err(|e| format!("{path}：{e}"))?
            .ok_or_else(|| format!("{path}：二进制文件，无法比较文本"))?;
        let (encoding, content) = decode(&bytes).map_err(|e| format!("{path}：{e}"))?;
        Ok(Source {
            info: FileInfo::new(path, stamps[i].clone(), job.git.as_deref(), Some(job)),
            encoding,
            content: content.into_owned(),
        })
    };
    let files = [load(0)?, load(1)?];
    let mut result = align(
        [&files[0].content, &files[1].content],
        files[0].encoding != files[1].encoding,
        rules,
        job,
    )?;
    result.files = Some(files);
    Ok(result)
}

// 行号从 0 开始。高亮区间使用 WebView 的 UTF-16 偏移。
type Spans = Vec<(usize, usize)>;
#[derive(Serialize)]
struct Line(Option<usize>, Option<usize>, bool, Option<[Spans; 2]>);
struct Lines<'a> {
    raw: Vec<&'a str>,
    kept: Vec<usize>,
    keys: Vec<(String, u8)>,
    count: usize,
    ending: u8,
}

impl<'a> Lines<'a> {
    fn parse(text: &'a str, r: &Rules, job: &Job) -> Result<Self, String> {
        let mut raw = Vec::new();
        let mut kept = Vec::new();
        let mut keys = Vec::new();
        let (count, ending) = r.visit(text, job, |i, line, key, style| {
            kept.push(i);
            raw.push(line);
            keys.push((key.to_owned(), style));
        })?;
        Ok(Self {
            raw,
            kept,
            keys,
            count,
            ending,
        })
    }
}

fn inline(a: &str, b: &str, r: &Rules, deadline: Instant) -> Option<[Spans; 2]> {
    if a.len() + b.len() > 8192 || Instant::now() > deadline {
        return None;
    }
    let mut offsets = [vec![], vec![]];
    let mut keys = [vec![], vec![]];
    for (side, s) in [a, b].into_iter().enumerate() {
        let inner = r.trim(s);
        let mut pos = if r.leading {
            s[..s.len() - s.trim_start().len()].encode_utf16().count()
        } else {
            0
        };
        offsets[side].push(pos);
        for part in inner.graphemes(true) {
            keys[side].push(if r.icase {
                part.to_lowercase()
            } else {
                part.to_owned()
            });
            pos += part.encode_utf16().count();
            offsets[side].push(pos);
        }
    }
    let mut spans = [vec![], vec![]];
    let until = deadline.min(Instant::now() + Duration::from_millis(16));
    for op in capture_diff_slices_deadline(Algorithm::Myers, &keys[0], &keys[1], Some(until)) {
        let (tag, left, right) = op.as_tag_tuple();
        if tag == DiffTag::Equal {
            continue;
        }
        for (i, range) in [left, right].into_iter().enumerate() {
            if !range.is_empty() {
                spans[i].push((offsets[i][range.start], offsets[i][range.end]));
            }
        }
    }
    Some(spans)
}

pub fn align(
    text: [&str; 2],
    encodings_differ: bool,
    rules: Rules,
    job: &Job,
) -> Result<Comparison, String> {
    let a = Lines::parse(text[0], &rules, job)?;
    let b = Lines::parse(text[1], &rules, job)?;
    let deadline = Instant::now() + Duration::from_secs(3);
    let ops = capture_diff_slices_deadline(Algorithm::Myers, &a.keys, &b.keys, Some(deadline));
    job.check()?;
    if Instant::now() >= deadline {
        return Err("差异计算超时，未能完成全文比较".into());
    }
    let mut rows = vec![];
    let mut cursor = [0, 0];
    let mark_until = Instant::now() + Duration::from_secs(2);
    // 忽略的空行保留原位置、行号和复制内容，不计为修改。
    let mut blanks = |targets: [Option<usize>; 2], rows: &mut Vec<Line>| {
        let mut remaining =
            std::array::from_fn::<_, 2, _>(|i| cursor[i]..targets[i].unwrap_or(cursor[i]));
        while !remaining[0].is_empty() || !remaining[1].is_empty() {
            rows.push(Line(remaining[0].next(), remaining[1].next(), false, None));
        }
        for i in 0..2 {
            if let Some(n) = targets[i] {
                cursor[i] = n + 1;
            }
        }
    };
    for op in ops {
        let (tag, mut left, mut right) = op.as_tag_tuple();
        let changed = tag != DiffTag::Equal;
        while !left.is_empty() || !right.is_empty() {
            job.check()?;
            let (li, ri) = (left.next(), right.next());
            let x = li.map(|i| a.kept[i]);
            let y = ri.map(|i| b.kept[i]);
            blanks([x, y], &mut rows);
            let spans = match (changed, li, ri) {
                (true, Some(i), Some(j)) => inline(a.raw[i], b.raw[j], &rules, mark_until),
                _ => None,
            };
            rows.push(Line(x, y, changed, spans));
        }
    }
    blanks([Some(a.count), Some(b.count)], &mut rows);
    Ok(Comparison {
        files: None,
        confirmation: None,
        rows,
        newline: rules.ending_diff(a.ending, b.ending),
        encoding_diff: !rules.encoding && encodings_differ,
    })
}
