use super::{history::Update, Job, Query};
use rusqlite::{
    limits::Limit, params, params_from_iter, Connection, OptionalExtension, TransactionBehavior,
};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, Receiver, RecvTimeoutError, Sender},
        Arc, OnceLock,
    },
    thread,
    time::{Duration, Instant},
};

const BATCH: usize = 5000;
const POLL: Duration = Duration::from_millis(80);
static QUEUE: OnceLock<Sender<Message>> = OnceLock::new();
type Times = HashMap<String, i64>;

#[derive(Clone, PartialEq, Eq, Hash)]
struct Snapshot {
    root: String,
    head: String,
}

struct Reader {
    paths: Option<Vec<String>>,
    stop: Option<Arc<AtomicBool>>,
    deadline: Instant,
    reply: Sender<Times>,
}

impl Reader {
    fn active(&self) -> bool {
        Instant::now() < self.deadline
            && self
                .stop
                .as_ref()
                .is_none_or(|s| !s.load(Ordering::Relaxed))
    }
}

struct Pending {
    stop: Arc<AtomicBool>,
    readers: Vec<Reader>,
    previous: Option<Snapshot>,
}

enum Message {
    Read {
        target: Snapshot,
        git: PathBuf,
        reader: Reader,
    },
    Ready {
        target: Snapshot,
        stop: Arc<AtomicBool>,
        update: Update,
    },
}

// 单线程持有连接并按入队顺序处理指令。首次收到请求才打开独立的 Git 缓存。
pub fn init_cache(dir: Option<PathBuf>) {
    let (tx, rx) = mpsc::channel();
    if QUEUE.set(tx).is_ok() {
        thread::spawn(move || serve(dir, rx));
    }
}

pub(super) fn lookup(
    query: &Query<'_>,
    head: &str,
    paths: Option<Vec<String>>,
    job: Option<&Job>,
) -> Option<Times> {
    let target = Snapshot {
        root: query.root.to_str()?.to_owned(),
        head: head.to_owned(),
    };
    let (reply, result) = mpsc::channel();
    let reader = Reader {
        paths,
        stop: job.map(|j| j.stop.clone()),
        deadline: query.deadline,
        reply,
    };
    QUEUE
        .get()?
        .send(Message::Read {
            target,
            git: query.git.to_owned(),
            reader,
        })
        .ok()?;
    loop {
        match result.recv_timeout(POLL) {
            Ok(times) => return Some(times),
            Err(RecvTimeoutError::Timeout)
                if Instant::now() < query.deadline && job.is_none_or(|j| j.check().is_ok()) => {}
            Err(_) => return None,
        }
    }
}

fn open(dir: &Path) -> Option<Connection> {
    fs::create_dir_all(dir).ok()?;
    let db = Connection::open(dir.join("git-v2.sqlite")).ok()?;
    db.busy_timeout(Duration::from_millis(150)).ok()?;
    db.execute_batch(
        "PRAGMA journal_mode=WAL;
         PRAGMA synchronous=NORMAL;
         CREATE TABLE IF NOT EXISTS git_repositories (
             id INTEGER PRIMARY KEY, root TEXT NOT NULL UNIQUE,
             head TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS git_files (
             repo_id INTEGER NOT NULL, path TEXT NOT NULL, commit_time INTEGER NOT NULL,
             PRIMARY KEY(repo_id, path)
         ) WITHOUT ROWID;",
    )
    .ok()?;
    Some(db)
}

fn snapshot(db: &Connection, root: &str) -> rusqlite::Result<Option<(i64, Snapshot)>> {
    db.query_row(
        "SELECT id, head FROM git_repositories WHERE root=?1",
        [root],
        |row| {
            Ok((
                row.get(0)?,
                Snapshot {
                    root: root.to_owned(),
                    head: row.get(1)?,
                },
            ))
        },
    )
    .optional()
}

// 同一读事务覆盖所有分块，仓库 ID 占用一个绑定参数。
fn read(db: &mut Connection, target: &Snapshot, reader: &Reader) -> Option<Times> {
    let limit = db.limit(Limit::SQLITE_LIMIT_VARIABLE_NUMBER);
    if limit < 2 {
        return None;
    }
    let tx = db.transaction().ok()?;
    let (id, current) = snapshot(&tx, &target.root).ok()??;
    if &current != target {
        return None;
    }
    let mut times = Times::new();
    if let Some(paths) = &reader.paths {
        for chunk in paths.chunks(BATCH.min(limit as usize - 1)) {
            if !reader.active() {
                return None;
            }
            let placeholders = std::iter::repeat_n("?", chunk.len())
                .collect::<Vec<_>>()
                .join(",");
            let sql = format!(
                "SELECT path, commit_time FROM git_files WHERE repo_id=? AND path IN ({placeholders})"
            );
            let mut stmt = tx.prepare_cached(&sql).ok()?;
            let args = std::iter::once(&id as &dyn rusqlite::ToSql)
                .chain(chunk.iter().map(|path| path as &dyn rusqlite::ToSql));
            let mut rows = stmt.query(params_from_iter(args)).ok()?;
            while let Some(row) = rows.next().ok()? {
                times.insert(row.get(0).ok()?, row.get(1).ok()?);
            }
        }
    } else {
        let mut stmt = tx
            .prepare_cached("SELECT path, commit_time FROM git_files WHERE repo_id=?1")
            .ok()?;
        let mut rows = stmt.query([id]).ok()?;
        while let Some(row) = rows.next().ok()? {
            if times.len() % BATCH == 0 && !reader.active() {
                return None;
            }
            times.insert(row.get(0).ok()?, row.get(1).ok()?);
        }
    }
    tx.commit().ok()?;
    Some(times)
}

fn publish(
    db: &mut Connection,
    target: &Snapshot,
    pending: &Pending,
    update: &Update,
) -> rusqlite::Result<()> {
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let before = snapshot(&tx, &target.root)?;
    if before.as_ref().map(|(_, snap)| snap) != pending.previous.as_ref() {
        return Ok(());
    }
    let id = match before {
        Some((id, _)) => id,
        None => {
            tx.execute(
                "INSERT INTO git_repositories(root, head) VALUES(?1, ?2)",
                params![target.root, target.head],
            )?;
            tx.last_insert_rowid()
        }
    };
    if update.replace {
        tx.execute("DELETE FROM git_files WHERE repo_id=?1", [id])?;
    }
    {
        let mut save = tx.prepare_cached(
            "INSERT OR REPLACE INTO git_files(repo_id, path, commit_time) VALUES(?1, ?2, ?3)",
        )?;
        let mut delete = tx.prepare_cached("DELETE FROM git_files WHERE repo_id=?1 AND path=?2")?;
        for (i, (path, time)) in update.files.iter().enumerate() {
            if i % BATCH == 0 && !pending.readers.iter().any(Reader::active) {
                return Ok(());
            }
            if let Some(seconds) = time {
                save.execute(params![id, path, seconds])?;
            } else {
                delete.execute(params![id, path])?;
            }
        }
    }
    tx.execute(
        "UPDATE git_repositories SET head=?1 WHERE id=?2",
        params![target.head, id],
    )?;
    if pending.readers.iter().any(Reader::active) {
        tx.commit()?;
    }
    Ok(())
}

fn serve(mut dir: Option<PathBuf>, rx: Receiver<Message>) {
    let mut db = None;
    let mut active = HashMap::<Snapshot, Pending>::new();
    loop {
        let message = if active.is_empty() {
            let Ok(message) = rx.recv() else { return };
            message
        } else {
            // 取消一个标签只移除它的请求。最后一个调用方离开后才停止共享查询。
            active.retain(|_, task| {
                task.readers.retain(Reader::active);
                if task.readers.is_empty() {
                    task.stop.store(true, Ordering::Relaxed);
                    return false;
                }
                true
            });
            match rx.recv_timeout(POLL) {
                Ok(message) => message,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(_) => return,
            }
        };
        if let Some(path) = dir.take() {
            db = open(&path);
        }
        match message {
            Message::Read { target, git, reader } => {
                if !reader.active() {
                    continue;
                }
                if let Some(task) = active.get_mut(&target) {
                    task.readers.push(reader);
                    continue;
                }
                if let Some(times) = db.as_mut().and_then(|db| read(db, &target, &reader)) {
                    let _ = reader.reply.send(times);
                    continue;
                }
                let previous = db
                    .as_ref()
                    .and_then(|db| snapshot(db, &target.root).ok()?)
                    .map(|(_, snap)| snap);
                let old = previous.as_ref().map(|s| s.head.clone());
                let stop = Arc::new(AtomicBool::new(false));
                let deadline = reader.deadline;
                active.insert(
                    target.clone(),
                    Pending {
                        stop: stop.clone(),
                        readers: vec![reader],
                        previous,
                    },
                );
                thread::spawn(move || {
                    // 为事务和调用方的工作区复查留出时间。Git I/O 不占用数据库线程。
                    let reserve = if deadline.saturating_duration_since(Instant::now())
                        > Duration::from_secs(5)
                    {
                        Duration::from_secs(2)
                    } else {
                        Duration::from_millis(500)
                    };
                    let query = Query {
                        git: &git,
                        root: PathBuf::from(&target.root),
                        scope: PathBuf::from("."),
                        stop: Some(&stop),
                        deadline: deadline - reserve,
                    };
                    let mut update = query.collect_history(&target.head, old.as_deref());
                    if update.complete && query.head().as_ref() != Some(&target.head) {
                        update.complete = false;
                    }
                    let _ = QUEUE.get().unwrap().send(Message::Ready {
                        target,
                        stop,
                        update,
                    });
                });
            }
            Message::Ready {
                target,
                stop,
                update,
            } => {
                if stop.load(Ordering::Relaxed) {
                    continue;
                }
                let Some(task) = active.remove(&target) else {
                    continue;
                };
                if let Some(db) = db.as_mut().filter(|_| update.complete) {
                    if let Err(err) = publish(db, &target, &task, &update) {
                        eprintln!("Failed to update Git cache: {err}");
                    }
                }
                for reader in task.readers.iter().filter(|r| r.active()) {
                    // 全量构建直接复用内存结果。增量更新还需要读取未变化的路径。
                    let cached = if update.complete && !update.replace {
                        db.as_mut().and_then(|db| read(db, &target, reader))
                    } else {
                        None
                    };
                    let times = cached.unwrap_or_else(|| match &reader.paths {
                        Some(paths) => paths
                            .iter()
                            .filter_map(|path| {
                                let seconds = update.files.get(path).copied().flatten()?;
                                Some((path.clone(), seconds))
                            })
                            .collect(),
                        None => update
                            .files
                            .iter()
                            .filter_map(|(path, time)| Some((path.clone(), (*time)?)))
                            .collect(),
                    });
                    let _ = reader.reply.send(times);
                }
            }
        }
    }
}
