use chrono::{Local, TimeZone};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{fs, io::ErrorKind, path::PathBuf};
use tauri::{AppHandle, Emitter, Manager, Theme};
use uuid::Uuid;

#[derive(Clone, Serialize, Deserialize, PartialEq)]
pub struct Pattern {
    pub name: String,
    pub kind: String,
}

#[derive(Clone, Serialize, Deserialize, PartialEq)]
pub struct Group {
    #[serde(default)]
    pub id: String,
    pub name: String,
    pub mode: String,
    pub entries: Vec<Pattern>,
}

#[derive(Serialize, Deserialize, PartialEq)]
pub struct HistoryRecord {
    page: String,
    paths: [PathBuf; 2],
    time: i64,
}

#[derive(Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Config {
    #[serde(rename = "gitPath")]
    git_path: String,
    #[serde(rename = "gitSearchFailed")]
    git_search_failed: bool,
    #[serde(rename = "dismissedHomeBanners")]
    dismissed_home_banners: std::collections::BTreeSet<String>,
    groups: Vec<Group>,
    selected: Option<String>,
    prefs: Value,
    rules: Value,
    history: Vec<HistoryRecord>,
    frames: std::collections::HashMap<String, Value>,
}

impl Config {
    pub fn theme(&self) -> Option<Theme> {
        match self.prefs["display"]["theme"].as_str() {
            Some("light") => Some(Theme::Light),
            Some("dark") => Some(Theme::Dark),
            _ => None,
        }
    }

    fn active(&self) -> Option<&Group> {
        self.groups
            .iter()
            .find(|g| Some(&g.id) == self.selected.as_ref())
    }

    pub fn frame(&self, page: &str) -> Option<&Value> {
        self.frames.get(page)
    }

    fn trim_history(&mut self) {
        self.history
            .truncate(self.prefs["display"]["amount"].as_u64().unwrap_or(30) as usize);
    }
}

pub fn load(app: &AppHandle) -> Result<Config, String> {
    let path = app
        .path()
        .app_data_dir()
        .map_err(|e| e.to_string())?
        .join("preferences.json");
    match fs::read(path) {
        Ok(bytes) => {
            let mut data: Config =
                serde_json::from_slice(&bytes).map_err(|e| format!("无法读取配置：{e}"))?;
            data.history.retain(|row| row.paths[0] != row.paths[1]);
            Ok(data)
        }
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(Config::default()),
        Err(e) => Err(e.to_string()),
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum Action {
    Read,
    Select {
        id: Option<String>,
    },
    Save {
        group: Group,
        original: Option<Group>,
    },
    Delete {
        original: Group,
    },
    Preferences {
        prefs: Value,
    },
    DismissHomeBanner {
        id: String,
    },
    GitPath {
        path: String,
        automatic: bool,
    },
    Rules {
        rules: Value,
    },
    Record {
        page: String,
        paths: [PathBuf; 2],
    },
    Forget {
        record: Option<HistoryRecord>,
    },
    Frame {
        page: String,
        frame: Value,
    },
}

// 同步命令在应用主线程串行执行。每次只变更目标字段，避免旧窗口回写整份配置。
#[tauri::command]
pub fn config(app: AppHandle, change: Action) -> Result<Config, String> {
    let mut data = load(&app)?;
    let previous_theme = data.theme();
    let mut event = None;
    let stale = "组合已在其他窗口修改或删除，请重新打开列表";
    match change {
        Action::Read => return Ok(data),
        Action::Select { id } => {
            data.selected = id;
            if data.selected.is_some() && data.active().is_none() {
                return Err(stale.into());
            }
        }
        Action::Save {
            mut group,
            original,
        } => {
            group.name = group.name.trim().to_owned();
            if group.name.is_empty()
                || data.groups.iter().any(|g| {
                    g.name == group.name && original.as_ref().map(|old| &old.id) != Some(&g.id)
                })
            {
                return Err("请输入唯一的组合名称".into());
            }
            if !matches!(group.mode.as_str(), "exclude" | "include") {
                return Err("请选择过滤方式".into());
            }
            if group.entries.is_empty() {
                return Err("请至少添加一条过滤规则".into());
            }
            if let Some(old) = original {
                let slot = data.groups.iter_mut().find(|g| **g == old).ok_or(stale)?;
                group.id = old.id;
                *slot = group;
            } else {
                group.id = Uuid::new_v4().to_string();
                data.selected = Some(group.id.clone());
                data.groups.push(group);
            }
        }
        Action::Delete { original } => {
            let pos = data
                .groups
                .iter()
                .position(|g| *g == original)
                .ok_or(stale)?;
            data.groups.remove(pos);
            if data.selected.as_ref() == Some(&original.id) {
                data.selected = None;
            }
        }
        Action::Preferences { prefs } => {
            // 首页可单独开启 Git 时间，只更新调用方提交的设置项。
            if let Some(fields) = prefs.as_object() {
                for (key, value) in fields {
                    data.prefs[key.as_str()] = value.clone();
                }
            }
            data.trim_history();
            event = Some("preferences-changed");
        }
        Action::DismissHomeBanner { id } => {
            data.dismissed_home_banners.insert(id);
        }
        Action::GitPath { path, automatic } => {
            // 自动查找期间用户可能已经在设置中指定了路径。
            if automatic && (!data.git_path.is_empty() || data.git_search_failed) {
                return Ok(data);
            }
            if automatic {
                data.git_search_failed = path.is_empty();
            }
            data.git_path = path;
            event = Some("preferences-changed");
        }
        Action::Rules { rules } => {
            data.rules = rules;
            event = Some("preferences-changed");
        }
        Action::Record { page, paths } => {
            if data.prefs["display"]["history"] == false || paths[0] == paths[1] {
                return Ok(data);
            }
            let now = Local::now();
            // 同一天只更新同方向的路径对。按本地日期判断，跨夏令时也以午夜为界。
            data.history.retain(|r| {
                r.page != page
                    || r.paths != paths
                    || !Local
                        .timestamp_millis_opt(r.time)
                        .single()
                        .is_some_and(|t| t.date_naive() == now.date_naive())
            });
            let row = HistoryRecord {
                page,
                paths,
                time: now.timestamp_millis(),
            };
            data.history.insert(0, row);
            data.trim_history();
            event = Some("history-changed");
        }
        Action::Forget { record } => {
            if let Some(row) = record {
                data.history.retain(|r| r != &row);
            } else {
                data.history.clear();
            }
            event = Some("history-changed");
        }
        Action::Frame { page, frame } => {
            let saved = data.frames.entry(page).or_insert_with(|| json!({}));
            if let Some(fields) = frame.as_object() {
                for (key, value) in fields {
                    saved[key.as_str()] = value.clone();
                }
            }
        }
    }
    let dir = app.path().app_data_dir().map_err(|e| e.to_string())?;
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let temp = dir.join("preferences.tmp");
    let bytes = serde_json::to_vec(&data).map_err(|e| e.to_string())?;
    fs::write(&temp, bytes)
        .and_then(|_| fs::rename(temp, dir.join("preferences.json")))
        .map_err(|e| format!("无法保存配置：{e}"))?;
    if data.theme() != previous_theme {
        app.set_theme(data.theme());
    }
    if let Some(name) = event {
        let _ = app.emit(name, ());
    }
    Ok(data)
}
