use super::{command, path_key, run, Query};
use std::collections::{HashMap, HashSet};

// None 表示该路径已删除或已经不再是普通文件。
#[derive(Default)]
pub(super) struct Update {
    pub replace: bool,
    pub complete: bool,
    pub files: HashMap<String, Option<i64>>,
}

impl Query<'_> {
    // 沿第一父提交回溯，必须恰好接到旧提交，且途中没有合并提交。
    fn linear(&self, old: &str, range: &str) -> bool {
        let mut cmd = command(self.git, &self.root);
        cmd.args(["rev-list", "--first-parent", "--parents", range]);
        let mut linear = false;
        let ok = run(&mut cmd, self.stop, self.deadline, |bytes| {
            let Ok(text) = std::str::from_utf8(bytes) else {
                return true;
            };
            for line in text.lines() {
                let mut fields = line.split_whitespace();
                fields.next();
                let Some(parent) = fields.next() else {
                    return true;
                };
                if fields.next().is_some() {
                    return true;
                }
                linear = parent == old;
            }
            true
        });
        ok.is_some() && linear
    }

    // 从指定提交的树取候选文件，不能用工作区或索引代替，避免漏掉本地修改和暂存删除。
    fn full(&self, head: &str) -> Update {
        let mut update = Update {
            replace: true,
            ..Update::default()
        };
        let mut wanted = HashSet::new();
        let listed = self.run(&["ls-tree", "-r", "-z", "--full-tree", head], |entry| {
            if entry.starts_with(b"100") {
                if let Some(name) = entry.splitn(2, |&b| b == b'\t').nth(1).and_then(path_key) {
                    wanted.insert(name.into_owned());
                }
            }
            true
        });
        if listed.is_none() {
            return update;
        }
        if !wanted.is_empty() {
            let result = self.history(head, |name, time| {
                if let Some(path) = wanted.take(name) {
                    update.files.insert(path, Some(time));
                }
                !wanted.is_empty()
            });
            if result.is_none() {
                return update;
            }
        }
        update.complete = wanted.is_empty();
        update
    }

    // 逐提交读取新文件模式，重命名按删除和新增处理。回滚到旧内容也有新的提交时间。
    fn incremental(&self, range: &str) -> Update {
        let mut update = Update::default();
        let mut header = false;
        let mut stamp = None;
        let mut regular = None;
        let mut valid = true;
        let result = self.run(
            &[
                "log",
                "--format=%x00%ct",
                "--raw",
                "-z",
                "--no-renames",
                "--no-show-signature",
                "--no-ext-diff",
                "--no-textconv",
                range,
            ],
            |field| {
                if let Some(keep) = regular.take() {
                    if field.is_empty() {
                        valid = false;
                    } else if let Some(name) = path_key(field) {
                        update
                            .files
                            .entry(name.into_owned())
                            .or_insert(if keep { stamp } else { None });
                    }
                } else if field.is_empty() {
                    header = true;
                } else if header {
                    header = false;
                    stamp = std::str::from_utf8(field)
                        .ok()
                        .and_then(|s| s.parse::<i64>().ok());
                    valid = stamp.is_some();
                } else {
                    let raw = field.strip_prefix(b"\n").unwrap_or(field);
                    if stamp.is_none() || !raw.starts_with(b":") || raw.len() < 15 {
                        valid = false;
                    } else {
                        regular = Some(raw[8..14].starts_with(b"100"));
                    }
                }
                valid
            },
        );
        update.complete = result.is_some() && valid && !header && regular.is_none();
        update
    }

    pub(super) fn collect_history(&self, head: &str, previous: Option<&str>) -> Update {
        if let Some(old) = previous {
            let range = format!("{old}..{head}");
            if self.linear(old, &range) {
                return self.incremental(&range);
            }
        }
        self.full(head)
    }
}
