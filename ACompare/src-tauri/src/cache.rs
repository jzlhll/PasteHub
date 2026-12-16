use crate::{
    text::{self, Fingerprint, Rules, Stamp},
    Job,
};
use rusqlite::{params, Connection};
use sha2::{Digest, Sha256};
use std::{fs, path::PathBuf, time::Duration};

type Hash = [u8; 32];

struct Entry {
    path: Hash,
    token: Hash,
    value: Fingerprint,
}

// 每个扫描任务独立读取摘要。只在批量落盘时开启短事务，缓存不可用时直接比较。
pub struct Cache<'a> {
    db: Option<Connection>,
    rules: &'a Rules,
    rule_key: Vec<u8>,
    pending: Vec<Entry>,
}

impl<'a> Cache<'a> {
    pub fn new(dir: Option<PathBuf>, rules: &'a Rules) -> Self {
        let db = dir.and_then(|dir| {
            fs::create_dir_all(&dir).ok()?;
            let db = Connection::open(dir.join("text-v1.sqlite")).ok()?;
            db.busy_timeout(Duration::from_millis(40)).ok()?;
            db.execute_batch(
                "PRAGMA journal_mode=WAL;
                 PRAGMA synchronous=NORMAL;
                 CREATE TABLE IF NOT EXISTS fingerprints (
                    path BLOB PRIMARY KEY, token BLOB NOT NULL,
                    digest BLOB NOT NULL, ending INTEGER NOT NULL
                 );"
            ).ok()?;
            Some(db)
        });
        Self {
            db,
            rules,
            rule_key: serde_json::to_vec(rules).unwrap(),
            pending: Vec::new(),
        }
    }

    fn lookup(&self, path: &Hash, token: &Hash) -> Option<Fingerprint> {
        let mut select = self.db.as_ref()?.prepare_cached(
            "SELECT digest, ending FROM fingerprints WHERE path=?1 AND token=?2",
        ).ok()?;
        select.query_row(params![path, token], |row| {
            Ok(Fingerprint {
                digest: row.get(0)?,
                ending: row.get(1)?,
            })
        }).ok()
    }

    // 只有两侧都确认为二进制时才忽略整行。
    pub fn compare(
        &mut self,
        files: [(&str, &Stamp); 2],
        job: &Job,
    ) -> Result<Option<bool>, String> {
        if files.iter().any(|(_, stamp)| stamp.size > text::AUTO) {
            return Err("超过 10 MB，仅显示属性，未校验内容".into());
        }
        let mut values = [None, None];
        let mut first_bytes = None;
        for (i, (path, stamp)) in files.into_iter().enumerate() {
            job.check()?;
            let path_key: Hash = Sha256::digest(path.as_bytes()).into();
            let token: Hash = Sha256::new()
                .chain_update(&self.rule_key)
                .chain_update(serde_json::to_vec(stamp).unwrap())
                .finalize()
                .into();
            if let Some(value) = self.lookup(&path_key, &token) {
                values[i] = Some(value);
                continue;
            }
            let Some(bytes) = text::read_bytes(path, stamp, text::ReadMode::Auto, job)
                .map_err(|e| format!("{path}：{e}"))?
            else {
                continue;
            };
            // 字节相同时复用首侧已验证的解码和摘要。
            let value = if first_bytes.as_ref() == Some(&bytes) {
                values[0].as_ref().unwrap().clone()
            } else {
                self.rules.fingerprint(&bytes, job).map_err(|e| format!("{path}：{e}"))?
            };
            if i == 0 {
                first_bytes = Some(bytes);
            }
            if self.db.is_some() {
                self.pending.push(Entry {
                    path: path_key,
                    token,
                    value: value.clone(),
                });
                if self.pending.len() >= 256 {
                    self.flush();
                }
            }
            values[i] = Some(value);
        }
        match values {
            [Some(left), Some(right)] => Ok(Some(
                left.digest == right.digest && !self.rules.ending_diff(left.ending, right.ending),
            )),
            [None, None] => Ok(None),
            _ => Err("一侧为文本，另一侧为二进制文件".into()),
        }
    }

    pub fn flush(&mut self) {
        if self.pending.is_empty() {
            return;
        }
        if let Some(db) = &mut self.db {
            if let Err(e) = Self::write(db, &self.pending) {
                eprintln!("Failed to save comparison cache: {e}");
                self.db = None;
            }
        }
        self.pending.clear();
    }

    fn write(db: &mut Connection, entries: &[Entry]) -> rusqlite::Result<()> {
        let tx = db.transaction()?;
        {
            let mut insert = tx.prepare_cached(
                "INSERT OR REPLACE INTO fingerprints(path,token,digest,ending) VALUES(?1,?2,?3,?4)"
            )?;
            for e in entries {
                insert.execute(params![e.path, e.token, e.value.digest, e.value.ending])?;
            }
        }
        tx.execute(
            "DELETE FROM fingerprints WHERE rowid <= (SELECT max(rowid) FROM fingerprints) - 250000",
            [],
        )?;
        tx.commit()
    }
}
