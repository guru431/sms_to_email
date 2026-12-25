//! Native controls and GDI. All HWND and GDI ownership stays on the message thread.
#![allow(unsafe_op_in_unsafe_fn)]
mod draw;
mod language;
mod tray;
use crate::{
    config,
    gateway::{self, Worker},
    modem, storage,
};
use anyhow::{Context, Result, bail, ensure};
use chrono::{DateTime, Utc};
use draw::{AMBER, Fonts, GREEN, IDLE, RED};
use language::Language;
use serde_json::{Value, json};
use std::{
    cell::RefCell,
    collections::VecDeque,
    env,
    path::{Path, PathBuf},
    ptr::{null, null_mut},
};
use windows_sys::{
    Win32::{
        Foundation::*,
        Graphics::Gdi::*,
        System::{Com::*, LibraryLoader::GetModuleHandleW, Threading::CreateMutexW},
        UI::{
            Controls::*, HiDpi::GetDpiForSystem, Input::KeyboardAndMouse::*, Shell::*,
            WindowsAndMessaging::*,
        },
    },
    core::w,
};
use winreg::{RegKey, enums::HKEY_CURRENT_USER};

const WIDTH: i32 = 860;
const HEIGHT: i32 = 560;
const WINDOW_NAME: windows_sys::core::PCWSTR = w!("SmsToEmail.MainWindow");
const ACTION: u32 = WM_APP + 2;
const HOME: u32 = 10;
const SETTINGS: u32 = 11;
const EVENTS: u32 = 12;
const DATA: u32 = 13;
const OPEN_ARCHIVE: u32 = 14;
const TOGGLE: u32 = 15;
const QUIT: u32 = 16;
const SAVE: u32 = 17;
const ARCHIVE_ONLY: u32 = 18;
const OPEN_FOLDER: u32 = 19;
const AUTORUN: u32 = 20;
const PICK_DIR: u32 = 21;
const APPLY_DIR: u32 = 22;
const CHECK: u32 = 23;
const PORTS: u32 = 24;
const USB: u32 = 25;
const LANGUAGE: u32 = 26;
const DIRECTORY: u32 = 39;
const MODEM: u32 = 40;
const FIELDS: [&str; 8] = [
    "modemFriendlyName",
    "mail_srv",
    "mail_port",
    "login",
    "pass",
    "email",
    "telegram_bot_token",
    "telegram_chat_id",
];
const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_NAME: &str = "SmsToEmail";

#[derive(Clone, Copy)]
struct Scale(i32);
impl Scale {
    fn px(self, n: i32) -> i32 {
        (n * self.0 + 48) / 96
    }
    fn units(self, n: i32) -> i32 {
        (n * 96 + self.0 / 2) / self.0
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}
unsafe fn app_icon() -> HICON {
    LoadIconW(GetModuleHandleW(null()), 1usize as _)
}
unsafe fn control_text(h: HWND) -> String {
    let mut buf = vec![0; GetWindowTextLengthW(h) as usize + 1];
    let len = GetWindowTextW(h, buf.as_mut_ptr(), buf.len() as i32);
    String::from_utf16_lossy(&buf[..len as usize])
}
fn alert(hwnd: HWND, text: &str, flags: u32) -> i32 {
    unsafe { MessageBoxW(hwnd, wide(text).as_ptr(), w!("SMS to Email"), flags) }
}
pub fn error(text: &str) {
    let language = if env::args_os().any(|arg| arg == "--data-dir") {
        Language::default()
    } else {
        profile_path()
            .and_then(|path| read_profile(&path))
            .map(|profile| Language::from_code(profile["language"].as_str()))
            .unwrap_or_default()
    };
    alert(null_mut(), &language.diagnostic(text), MB_ICONERROR);
}
fn profile_path() -> Result<PathBuf> {
    Ok(
        PathBuf::from(env::var_os("LOCALAPPDATA").context("Нет LOCALAPPDATA")?)
            .join("SmsToEmail/profile.json"),
    )
}
fn read_profile(path: &Path) -> Result<Value> {
    if path.try_exists()? {
        storage::json_file(path)
    } else {
        Ok(json!({}))
    }
}
fn update_profile(path: &Path, update: impl FnOnce(&mut Value)) -> Result<()> {
    let mut profile = read_profile(path)?;
    ensure!(profile.is_object(), "Проверьте формат profile.json");
    update(&mut profile);
    std::fs::create_dir_all(path.parent().unwrap())?;
    storage::atomic(path, &serde_json::to_vec(&profile)?, None)
}
fn run_value() -> Result<String> {
    Ok(format!("\"{}\" --tray", env::current_exe()?.display()))
}
fn get_autorun() -> Option<String> {
    RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey(RUN_KEY)
        .ok()?
        .get_value(RUN_NAME)
        .ok()
}
fn set_autorun(enabled: bool, language: Language) -> Result<()> {
    let cmd = run_value()?;
    ensure!(
        get_autorun().is_none_or(|v| v == cmd),
        "{}",
        language.text(
            "В автозапуске уже зарегистрирована другая копия программы",
            "Another copy of the application is already registered for startup",
        )
    );
    let (key, _) = RegKey::predef(HKEY_CURRENT_USER).create_subkey(RUN_KEY)?;
    if enabled {
        key.set_value(RUN_NAME, &cmd)?
    } else if get_autorun().is_some() {
        key.delete_value(RUN_NAME)?
    }
    Ok(())
}

fn server_status_is_fresh(status: &Value, now: DateTime<Utc>) -> bool {
    status["UpdatedUtc"]
        .as_str()
        .and_then(|value| DateTime::parse_from_rfc3339(value).ok())
        .is_some_and(|updated| (-120..=120).contains(&(now - updated.to_utc()).num_seconds()))
}

#[test]
fn tray_rejects_stale_or_future_server_status() {
    let now = DateTime::parse_from_rfc3339("2026-10-05T10:00:00Z")
        .unwrap()
        .to_utc();
    for (timestamp, accepted) in [
        ("2026-10-05T09:59:45Z", true),
        ("2026-10-05T09:57:59Z", false),
        ("2026-10-05T10:02:01Z", false),
        ("", false),
    ] {
        assert_eq!(
            server_status_is_fresh(&json!({"UpdatedUtc": timestamp}), now),
            accepted
        );
    }
}

#[test]
fn language_preference_preserves_profile_settings() {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("profile.json");
    let existing = json!({
        "directory": r"C:\SMS\data",
        "enabled": false,
        "monitor": true,
        "future_setting": 42,
    });
    std::fs::write(&path, serde_json::to_vec(&existing).unwrap()).unwrap();

    let current = read_profile(&path).unwrap();
    assert_eq!(
        Language::from_code(current["language"].as_str()),
        Language::Russian
    );
    update_profile(&path, |profile| profile["language"] = json!("en")).unwrap();

    let mut profile = read_profile(&path).unwrap();
    assert_eq!(
        Language::from_code(profile["language"].as_str()),
        Language::English
    );
    profile.as_object_mut().unwrap().remove("language");
    assert_eq!(profile, existing);
}

struct App {
    hwnd: HWND,
    scale: Scale,
    fonts: Fonts,
    tray: tray::Tray,
    root: PathBuf,
    profile: Option<PathBuf>,
    language: Language,
    monitor: bool,
    cfg: Value,
    saved: bool,
    remember_start: bool,
    only: bool,
    autorun: bool,
    page: u32,
    children: Vec<(HWND, u32, u32)>,
    worker: Option<Worker>,
    stopping: bool,
    quitting: bool,
    status: Value,
    problem: String,
    events: VecDeque<(String, String, String)>,
    usb: bool,
}

impl App {
    unsafe fn create(hwnd: HWND, scale: Scale, dir: Option<PathBuf>) -> Result<(Self, bool)> {
        let (root, profile, resume, monitor, language) = if let Some(dir) = dir {
            (dir, None, false, false, Language::default())
        } else {
            let path = profile_path()?;
            let profile = read_profile(&path)?;
            let root = profile["directory"]
                .as_str()
                .map(PathBuf::from)
                .unwrap_or_else(|| path.with_file_name("data"));
            ensure!(root.is_absolute(), "Проверьте папку в profile.json");
            let monitor = profile["monitor"] == true;
            (
                root,
                Some(path),
                profile["enabled"] == true && !monitor,
                monitor,
                Language::from_code(profile["language"].as_str()),
            )
        };
        let mut app = Self {
            hwnd,
            scale,
            fonts: Fonts::new(scale),
            tray: tray::Tray::new(hwnd),
            root,
            profile,
            language,
            monitor,
            cfg: Value::Null,
            saved: false,
            remember_start: false,
            only: true,
            usb: false,
            autorun: get_autorun().is_some_and(|s| Some(s) == run_value().ok()),
            page: HOME,
            children: vec![],
            worker: None,
            stopping: false,
            quitting: false,
            status: Value::Null,
            problem: String::new(),
            events: VecDeque::new(),
        };
        for (i, id) in [HOME, SETTINGS, EVENTS, DATA].into_iter().enumerate() {
            app.button(0, id, [11, 104 + i as i32 * 48, 180, 42])?;
        }
        app.button(0, LANGUAGE, [11, 372, 180, 42])?;
        app.button(0, OPEN_ARCHIVE, [11, 449, 180, 42])?;
        app.button(HOME, TOGGLE, [657, 23, 175, 40])?;
        for (i, rect) in [
            [250, 118, 423, 30],
            [250, 185, 428, 30],
            [695, 185, 117, 30],
            [250, 252, 271, 30],
            [543, 252, 269, 30],
            [250, 319, 562, 30],
            [250, 386, 327, 30],
            [597, 386, 215, 30],
        ]
        .into_iter()
        .enumerate()
        {
            app.edit(SETTINGS, MODEM + i as u32, rect, matches!(i, 4 | 6))?;
        }
        app.button(SETTINGS, PORTS, [688, 117, 124, 32])?;
        app.button(SETTINGS, ARCHIVE_ONLY, [230, 455, 301, 32])?;
        app.button(SETTINGS, USB, [551, 455, 280, 32])?;
        app.button(SETTINGS, SAVE, [667, 497, 165, 40])?;
        app.button(EVENTS, OPEN_FOLDER, [610, 509, 222, 38])?;
        app.edit(DATA, DIRECTORY, [250, 150, 454, 31], false)?;
        app.button(DATA, PICK_DIR, [715, 150, 97, 32])?;
        app.button(DATA, APPLY_DIR, [649, 218, 163, 36])?;
        app.button(DATA, AUTORUN, [250, 340, 540, 32])?;
        app.button(DATA, CHECK, [230, 493, 235, 40])?;
        app.reload();
        app.layout();
        Ok((app, resume))
    }
    unsafe fn button(&mut self, page: u32, id: u32, rect: [i32; 4]) -> Result<()> {
        self.control(page, id, rect, BS_OWNERDRAW as u32, false)
    }
    unsafe fn edit(&mut self, page: u32, id: u32, rect: [i32; 4], secret: bool) -> Result<()> {
        self.control(
            page,
            id,
            rect,
            (ES_AUTOHSCROLL | if secret { ES_PASSWORD } else { 0 }) as u32,
            true,
        )
    }
    unsafe fn control(
        &mut self,
        page: u32,
        id: u32,
        r: [i32; 4],
        style: u32,
        edit: bool,
    ) -> Result<()> {
        let [x, y, w, h] = r.map(|n| self.scale.px(n));
        let child = CreateWindowExW(
            if edit { WS_EX_CLIENTEDGE } else { 0 },
            if edit { w!("EDIT") } else { w!("BUTTON") },
            w!(""),
            WS_CHILD | WS_TABSTOP | style,
            x,
            y,
            w,
            h,
            self.hwnd,
            id as usize as HMENU,
            GetModuleHandleW(null()),
            null(),
        );
        ensure!(!child.is_null(), "Не удалось создать элемент управления");
        SendMessageW(child, WM_SETFONT, self.fonts.edit(), 0);
        if edit {
            let margin = self.scale.px(6) as isize;
            SendMessageW(child, EM_SETMARGINS, 3, margin | (margin << 16));
        }
        self.children.push((child, id, page));
        Ok(())
    }
    fn event(&mut self, ru: &str, en: &str) {
        self.events.push_back((
            chrono::Local::now().format("%T").to_string(),
            ru.into(),
            en.into(),
        ));
        if self.events.len() > 10 {
            self.events.pop_front();
        }
    }
    fn configured(&self) -> bool {
        self.saved && self.cfg.is_object()
    }
    fn field(&self, key: &str, empty: &str) -> String {
        match self.status.pointer(key) {
            Some(Value::String(s)) if !s.is_empty() => s.clone(),
            Some(Value::Number(n)) => n.to_string(),
            _ => empty.into(),
        }
    }
    fn health(&self, language: Language) -> (String, String, u32) {
        let tr = |ru, en| language.text(ru, en);
        let first = |s: &str, t: &str, c| (s.to_string(), t.to_string(), c);
        if self.stopping {
            return first(
                tr("Завершение работы", "Stopping"),
                tr(
                    "Заканчиваем текущую операцию и сохраняем очередь",
                    "Finishing the current operation and saving the queue.",
                ),
                AMBER,
            );
        }
        if !self.problem.is_empty() {
            return first(
                tr("Требуется внимание", "Attention required"),
                &language.diagnostic(&self.problem),
                RED,
            );
        }
        if self.monitor && self.status.is_null() {
            return first(
                tr("Нет свежего статуса шлюза", "Gateway status is stale"),
                tr(
                    "Проверьте фоновый запуск в планировщике Windows.",
                    "Check the background task in Windows Task Scheduler.",
                ),
                AMBER,
            );
        }
        if self.worker.is_none() && !self.monitor {
            if !self.configured() {
                return first(
                    tr("Настройте приём SMS", "Set up SMS reception"),
                    tr(
                        "Выберите модем и способ доставки в разделе «Настройки».",
                        "Choose a modem and delivery options in Settings.",
                    ),
                    IDLE,
                );
            }
            return first(
                tr("Приём выключен", "Reception is off"),
                tr(
                    "Настройки сохранены. Для запуска нажмите «Начать приём».",
                    "Settings saved. Select Start reception to begin.",
                ),
                IDLE,
            );
        }
        let port = self.field("/Modem/Port", "—");
        let problem = self.status["Problems"].get(0).and_then(Value::as_str);
        match self.status["Modem"]["State"].as_str() {
            Some("state-blocked") => first(
                tr("Не удалось сохранить очередь", "Could not save the queue"),
                tr(
                    "Приём приостановлен. Через 15 секунд программа повторит запись.",
                    "Reception is paused. The gateway will retry in 15 seconds.",
                ),
                RED,
            ),
            Some("ok") => {
                if let Some(p) = problem {
                    first(
                        tr("Требуется внимание", "Attention required"),
                        &language.diagnostic(p),
                        AMBER,
                    )
                } else {
                    first(
                        tr("Шлюз работает", "Gateway is running"),
                        &format!(
                            "{port}   •   {}",
                            tr(
                                "Модем отвечает, интервал опроса 15 секунд",
                                "Modem responding. Polling every 15 seconds.",
                            )
                        ),
                        GREEN,
                    )
                }
            }
            Some("missing") => first(
                tr("Модем не найден", "Modem not found"),
                tr(
                    "Проверьте подключение и имя порта. Поиск продолжится автоматически.",
                    "Check the connection and port name. The gateway will keep looking.",
                ),
                AMBER,
            ),
            Some("open-failed") => first(
                tr("Порт недоступен", "Port unavailable"),
                &match language {
                    Language::Russian => {
                        format!("Проверьте, не занят ли {port} другой программой.")
                    }
                    Language::English => {
                        format!("Check whether another application is using {port}.")
                    }
                },
                RED,
            ),
            Some(_) => first(
                tr("Нет ответа модема", "Modem is not responding"),
                tr(
                    "Проверьте соединение. Опрос продолжится автоматически.",
                    "Check the connection. Polling will continue automatically.",
                ),
                AMBER,
            ),
            None => first(
                tr("Подключение", "Connecting"),
                tr(
                    "Проверяем настройки и опрашиваем модем…",
                    "Checking settings and polling the modem…",
                ),
                IDLE,
            ),
        }
    }
    unsafe fn set(&self, id: u32, text: &str) {
        SetWindowTextW(GetDlgItem(self.hwnd, id as i32), wide(text).as_ptr());
    }
    fn read_status(&self) -> Value {
        let status = storage::json_file(&self.root.join("check/status.json")).unwrap_or_default();
        if self.monitor && !server_status_is_fresh(&status, Utc::now()) {
            Value::Null
        } else {
            status
        }
    }
    unsafe fn reload(&mut self) {
        self.saved = self.root.join("config.json").is_file();
        self.problem.clear();
        self.status = self.read_status();
        self.cfg = match config::load(&self.root) {
            Ok(v) => v,
            Err(e) => {
                self.problem = e.to_string();
                Value::Null
            }
        };
        self.only = self.cfg["archive_only"] == true;
        self.usb = self.cfg["usb_recovery"] == true;
        for (i, key) in FIELDS.iter().enumerate() {
            self.set(MODEM + i as u32, &config::field(&self.cfg, key))
        }
        self.set(DIRECTORY, &self.root.to_string_lossy());
    }
    unsafe fn layout(&self) {
        let tr = |ru, en| self.language.text(ru, en);
        let idle = self.worker.is_none();
        let editable = idle && !self.monitor;
        for &(child, id, page) in &self.children {
            let label = match id {
                HOME => tr("Сводка", "Overview"),
                SETTINGS => tr("Настройки", "Settings"),
                EVENTS => tr("События", "Events"),
                DATA => tr("Данные", "Data"),
                LANGUAGE => tr("English", "Русский"),
                OPEN_ARCHIVE => tr("Архив SMS", "SMS archive"),
                TOGGLE if self.stopping => tr("Остановка…", "Stopping…"),
                TOGGLE if !idle => tr("Остановить", "Stop"),
                TOGGLE if !self.configured() => tr("Настроить", "Set up"),
                TOGGLE => tr("Начать приём", "Start reception"),
                PORTS => tr("Выбрать", "Choose"),
                ARCHIVE_ONLY => tr("Только архив, без отправки", "Archive only, no forwarding"),
                USB => tr("Восстановление USB", "USB recovery"),
                SAVE => tr("Сохранить", "Save"),
                OPEN_FOLDER => tr("Открыть папку данных", "Open data folder"),
                PICK_DIR => tr("Обзор…", "Browse…"),
                APPLY_DIR => tr("Выбрать папку", "Use folder"),
                AUTORUN => tr(
                    "Запускать в трее при входе в Windows",
                    "Start in the tray at Windows sign-in",
                ),
                CHECK => tr("Проверить настройки", "Check settings"),
                _ => "",
            };
            if !label.is_empty() {
                SetWindowTextW(child, wide(label).as_ptr());
            }
            let enabled = match id {
                DIRECTORY | PICK_DIR | APPLY_DIR => editable && self.profile.is_some(),
                AUTORUN => self.profile.is_some(),
                TOGGLE => !self.monitor && !self.stopping,
                MODEM | PORTS | ARCHIVE_ONLY | SAVE | USB => editable && self.cfg.is_object(),
                n if n > MODEM => editable && self.cfg.is_object() && !self.only,
                _ => true,
            };
            EnableWindow(child, enabled.into());
            ShowWindow(
                child,
                if (page == 0 || page == self.page) && !(self.monitor && id == TOGGLE) {
                    SW_SHOWNA
                } else {
                    SW_HIDE
                },
            );
            InvalidateRect(child, null(), 0);
        }
        InvalidateRect(self.hwnd, null(), 0);
    }
    fn remember(&self, dir: &Path, enabled: bool) -> Result<()> {
        if let Some(path) = &self.profile {
            update_profile(path, |profile| {
                profile["directory"] = json!(dir);
                profile["enabled"] = json!(enabled);
            })?;
        }
        Ok(())
    }
    unsafe fn save(&mut self) -> Result<()> {
        let mut new = self.cfg.clone();
        for (i, key) in FIELDS.iter().enumerate() {
            let val = control_text(GetDlgItem(self.hwnd, MODEM as i32 + i as i32));
            let val = if *key == "pass" {
                val
            } else {
                val.trim().to_owned()
            };
            new[key] = if *key == "mail_port" && !val.is_empty() {
                json!(
                    val.parse::<u16>().context(
                        self.language
                            .text("Проверьте номер порта", "Check the port number")
                    )?
                )
            } else {
                json!(val)
            };
        }
        new["archive_only"] = json!(self.only);
        new["usb_recovery"] = json!(self.usb);
        gateway::settings_save(&self.root, &self.cfg, &new)?;
        self.saved = true;
        self.cfg = new;
        self.problem.clear();
        self.page = HOME;
        self.event("Настройки сохранены", "Settings saved");
        Ok(())
    }
    unsafe fn start(&mut self, auto: bool) -> Result<()> {
        let language = self.language;
        let tr = |ru, en| language.text(ru, en);
        if !self.configured() {
            self.page = SETTINGS;
            bail!("Сначала сохраните настройки приёма SMS")
        }
        gateway::diagnose(&self.root)?;
        if !auto {
            ensure!(
                self.cfg == config::load(&self.root)?,
                "{}",
                tr(
                    "Настройки изменились на диске. Откройте программу заново",
                    "The settings changed on disk. Reopen the application",
                )
            );
            let warn = if self.cfg["archive_only"] == true {
                tr(
                    "SMS будут сохранены в архив без отправки.",
                    "SMS will be saved to the archive without forwarding.",
                )
            } else {
                tr(
                    "Уведомления будут отправлены настроенным получателям, включая задания из очереди.",
                    "Notifications, including queued jobs, will be sent to the configured recipients.",
                )
            };
            let resume = if self.profile.is_some() {
                tr(
                    " При следующем запуске приём возобновится автоматически.",
                    " Reception will resume automatically the next time the application starts.",
                )
            } else {
                ""
            };
            if alert(
                self.hwnd,
                &format!(
                    "{warn}\n\n{}{resume}\n\n{}",
                    tr(
                        "После записи на диск SMS удаляются из памяти модема.",
                        "SMS are deleted from the modem after they are saved to disk.",
                    ),
                    tr("Включить приём?", "Start reception?"),
                ),
                MB_ICONWARNING | MB_YESNO | MB_DEFBUTTON2,
            ) != IDYES
            {
                return Ok(());
            }
        }
        self.remember_start = !auto;
        self.status = Value::Null;
        self.problem.clear();
        self.worker = Some(Worker::start(self.root.clone()));
        self.event("Запуск приёма", "Starting reception");
        Ok(())
    }
    unsafe fn refresh(&mut self, restart: bool) {
        let (label, hint, c) = self.health(self.language);
        let tip = format!(
            "SMS to Email • {label}\n{}   {}\n{hint}",
            self.language.text("В очереди", "Queued"),
            self.field("/Notifications/Queued", "—"),
        );
        if !self.tray.refresh(tip, c, restart) && IsWindowVisible(self.hwnd) == 0 {
            ShowWindow(self.hwnd, SW_SHOW);
        }
        InvalidateRect(self.hwnd, null(), 0);
    }
    unsafe fn tick(&mut self) {
        let mut changed = false;
        if self.monitor {
            let status = self.read_status();
            if status != self.status {
                let before = self.health(Language::Russian);
                self.status = status;
                let (title, details, _) = self.health(Language::Russian);
                if before.0 != title || before.1 != details {
                    let (english, _, _) = self.health(Language::English);
                    self.event(&title, &english);
                }
                changed = true;
            }
        }
        if let Some(worker) = &self.worker {
            let finished = worker.finished();
            let reports: Vec<_> = worker.reports.try_iter().collect();
            for result in reports {
                let before = self.health(Language::Russian);
                match result {
                    Ok(status) => {
                        if self.remember_start && !self.stopping {
                            self.remember_start = false;
                            if self.remember(&self.root, true).is_err() {
                                self.problem = "Не удалось сохранить режим запуска".into();
                            }
                        }
                        self.status = status
                    }
                    Err(e) => self.problem = e,
                }
                let (title, details, _) = self.health(Language::Russian);
                if before.0 != title || before.1 != details {
                    let (english, english_details, _) = self.health(Language::English);
                    self.event(&title, &english);
                    if title == "Требуется внимание" {
                        self.event(&details, &english_details)
                    }
                }
                changed = true;
            }
            if finished {
                if !self.stopping && self.problem.is_empty() {
                    self.problem = "Неожиданная остановка шлюза".into()
                }
                self.worker = None;
                self.stopping = false;
                self.event("Приём остановлен", "Reception stopped");
                if self.quitting {
                    DestroyWindow(self.hwnd);
                    return;
                }
                self.layout();
                changed = true
            }
        }
        if changed || !self.tray.visible() {
            self.refresh(false)
        }
    }
    unsafe fn open(&self, target: &Path) -> Result<()> {
        let tr = |ru, en| self.language.text(ru, en);
        ensure!(
            target.exists(),
            "{}",
            tr(
                "Архивы и рабочие папки появятся после первого запуска приёма",
                "Archives and working folders are created when reception first starts",
            )
        );
        let res = ShellExecuteW(
            self.hwnd,
            w!("open"),
            wide(&target.to_string_lossy()).as_ptr(),
            null(),
            null(),
            SW_SHOWNORMAL,
        );
        ensure!(
            res as isize > 32,
            "{}",
            tr(
                "Windows не удалось открыть файл или папку",
                "Windows could not open the file or folder",
            )
        );
        Ok(())
    }
    unsafe fn command(&mut self, id: u32) -> Result<()> {
        let language = self.language;
        let tr = |ru, en| language.text(ru, en);
        if self.monitor
            && matches!(
                id,
                TOGGLE | PORTS | ARCHIVE_ONLY | USB | SAVE | PICK_DIR | APPLY_DIR
            )
        {
            return Ok(());
        }
        match id {
            HOME | SETTINGS | EVENTS | DATA => {
                self.page = id;
                show(self.hwnd)
            }
            LANGUAGE => {
                let next = language.other();
                if let Some(path) = &self.profile {
                    update_profile(path, |profile| profile["language"] = json!(next.code()))?;
                }
                self.language = next;
            }
            OPEN_ARCHIVE => self.open(&self.root.join("archive/index.html"))?,
            OPEN_FOLDER => self.open(&self.root)?,
            TOGGLE if !self.stopping => {
                if let Some(w) = &self.worker {
                    self.remember(&self.root, false)?;
                    self.stopping = true;
                    w.stop();
                } else {
                    show(self.hwnd);
                    if self.configured() {
                        self.start(false)?
                    } else {
                        self.page = SETTINGS
                    }
                }
            }
            PORTS => {
                let list = modem::ports();
                if list.is_empty() {
                    bail!(
                        "{}",
                        tr(
                            "Нет доступных COM-портов. Можно ввести имя вручную.",
                            "No COM ports are available. You can enter a name manually.",
                        )
                    )
                }
                let menu = CreatePopupMenu();
                for (i, (port, name, _)) in list.iter().enumerate() {
                    AppendMenuW(
                        menu,
                        MF_STRING,
                        i + 1,
                        wide(&format!("{port}   {name}")).as_ptr(),
                    );
                }
                let mut pt = RECT::default();
                GetWindowRect(GetDlgItem(self.hwnd, PORTS as i32), &mut pt);
                let pick = TrackPopupMenu(
                    menu,
                    TPM_RETURNCMD | TPM_RIGHTALIGN,
                    pt.right,
                    pt.bottom,
                    0,
                    self.hwnd,
                    null(),
                );
                DestroyMenu(menu);
                if pick > 0 {
                    self.set(MODEM, &list[pick as usize - 1].0)
                }
            }
            ARCHIVE_ONLY => self.only = !self.only,
            USB => {
                if self.usb
                    || alert(
                        self.hwnd,
                        tr(
                            "При сбоях программа сможет искать устройства и перезапускать модем HUAWEI и его USB-хаб. Соседние устройства могут временно отключиться. Для восстановления нужны права администратора.\n\nРазрешить восстановление?",
                            "If the modem fails, the application can scan for devices and restart the HUAWEI modem and its USB hub. Other devices on that hub may disconnect temporarily. Recovery requires administrator privileges.\n\nEnable USB recovery?",
                        ),
                        MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2,
                    ) == IDYES
                {
                    self.usb = !self.usb
                }
            }
            AUTORUN => {
                set_autorun(!self.autorun, self.language)?;
                self.autorun = !self.autorun
            }
            SAVE if self.worker.is_none() => self.save()?,
            CHECK => {
                gateway::diagnose(&self.root)?;
                alert(
                    self.hwnd,
                    tr(
                        "Настройки и состояние проверены. Модем и сеть не использовались.",
                        "Settings and saved state passed the offline check.",
                    ),
                    MB_ICONINFORMATION,
                );
            }
            PICK_DIR => {
                let title = wide(tr(
                    "Выберите закрытую папку данных",
                    "Choose a private data folder",
                ));
                let info = BROWSEINFOW {
                    hwndOwner: self.hwnd,
                    lpszTitle: title.as_ptr(),
                    ulFlags: BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE,
                    ..Default::default()
                };
                let pidl = SHBrowseForFolderW(&info);
                if !pidl.is_null() {
                    let mut buf = [0u16; 260];
                    let ok = SHGetPathFromIDListW(pidl, buf.as_mut_ptr());
                    CoTaskMemFree(pidl.cast());
                    if ok != 0 {
                        SetWindowTextW(GetDlgItem(self.hwnd, DIRECTORY as i32), buf.as_ptr());
                    }
                }
            }
            APPLY_DIR if self.worker.is_none() && self.profile.is_some() => {
                let path =
                    PathBuf::from(control_text(GetDlgItem(self.hwnd, DIRECTORY as i32)).trim());
                ensure!(
                    path.is_absolute() && (!path.try_exists()? || path.is_dir()),
                    "Укажите полный путь к папке данных"
                );
                config::load(&path)?;
                self.remember(&path, false)?;
                self.root = path;
                self.reload();
                self.page = SETTINGS;
                self.event("Выбрана папка данных", "Data folder selected");
            }
            QUIT => {
                if let Some(w) = &self.worker {
                    if self.stopping
                        || alert(
                            self.hwnd,
                            tr(
                                "Приём SMS остановится до следующего запуска. Выйти?",
                                "SMS reception will stop until the next launch. Exit?",
                            ),
                            MB_YESNO | MB_DEFBUTTON2 | MB_ICONQUESTION,
                        ) == IDYES
                    {
                        self.quitting = true;
                        self.stopping = true;
                        w.stop();
                        show(self.hwnd);
                    }
                } else {
                    DestroyWindow(self.hwnd);
                }
            }
            _ => (),
        }
        Ok(())
    }
}

thread_local! {static APP:RefCell<Option<App>>=const{RefCell::new(None)};}
unsafe fn show(hwnd: HWND) {
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
}
unsafe extern "system" fn wnd_proc(hwnd: HWND, msg: u32, w: WPARAM, l: LPARAM) -> LRESULT {
    match msg {
        WM_DESTROY => {
            PostQuitMessage(0);
            return 0;
        }
        WM_COMMAND if w >> 16 == 0 => {
            PostMessageW(hwnd, ACTION, w & 65535, 0);
            return 0;
        }
        WM_ERASEBKGND => return 1,
        WM_SIZE if w == SIZE_MINIMIZED as usize => {
            PostMessageW(hwnd, WM_CLOSE, 0, 0);
            return 0;
        }
        _ => (),
    }
    APP.with(|cell| {
        if msg == WM_PAINT || msg == WM_DRAWITEM {
            if let Ok(state) = cell.try_borrow()
                && let Some(app) = state.as_ref()
            {
                if msg == WM_PAINT {
                    draw::paint(app);
                    return 0;
                }
                if l != 0 {
                    draw::button(app, &*(l as *const DRAWITEMSTRUCT));
                    return 1;
                }
            }
        } else if let Ok(mut state) = cell.try_borrow_mut()
            && let Some(app) = state.as_mut()
        {
            match msg {
                WM_TIMER => {
                    app.tick();
                    return 0;
                }
                WM_CLOSE => {
                    if app.tray.visible() {
                        ShowWindow(hwnd, SW_HIDE);
                    } else {
                        PostMessageW(hwnd, ACTION, QUIT as usize, 0);
                    }
                    return 0;
                }
                tray::CALLBACK => {
                    match l as u32 {
                        WM_LBUTTONUP | WM_LBUTTONDBLCLK => {
                            PostMessageW(hwnd, ACTION, HOME as usize, 0);
                        }
                        WM_RBUTTONUP | WM_CONTEXTMENU => tray::popup(
                            hwnd,
                            (!app.monitor).then_some(app.worker.is_some()),
                            app.language,
                        ),
                        _ => (),
                    }
                    return 0;
                }
                ACTION => {
                    if let Err(e) = app.command(w as u32) {
                        show(hwnd);
                        alert(
                            hwnd,
                            &app.language.diagnostic(&e.to_string()),
                            MB_ICONWARNING,
                        );
                    }
                    if IsWindow(hwnd) != 0 {
                        app.layout();
                        app.refresh(false)
                    }
                    return 0;
                }
                _ if msg == app.tray.restart => {
                    app.refresh(true);
                    return 0;
                }
                _ => (),
            }
        }
        DefWindowProcW(hwnd, msg, w, l)
    })
}

pub fn run(dir: Option<PathBuf>, hidden: bool) -> Result<()> {
    unsafe {
        let mutex = CreateMutexW(null(), 0, w!("Local\\SmsToEmail.SingleInstance"));
        ensure!(!mutex.is_null(), "Не удалось создать блокировку приложения");
        if GetLastError() == ERROR_ALREADY_EXISTS {
            let other = FindWindowW(WINDOW_NAME, null());
            if !other.is_null() {
                PostMessageW(other, ACTION, HOME as usize, 0);
            }
            CloseHandle(mutex);
            return Ok(());
        }
        let com = CoInitializeEx(null(), COINIT_APARTMENTTHREADED as u32);
        let instance = GetModuleHandleW(null());
        let class = WNDCLASSW {
            lpfnWndProc: Some(wnd_proc),
            hInstance: instance,
            hIcon: app_icon(),
            hCursor: LoadCursorW(null_mut(), IDC_ARROW),
            lpszClassName: WINDOW_NAME,
            ..Default::default()
        };
        ensure!(
            RegisterClassW(&class) != 0,
            "Не удалось зарегистрировать окно"
        );
        let mut work = RECT::default();
        SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut work as *mut RECT).cast(), 0);
        let (width, height) = (work.right - work.left, work.bottom - work.top);
        let scale = Scale(
            (GetDpiForSystem() as i32)
                .min((height - 74) * 96 / HEIGHT)
                .min((width - 20) * 96 / WIDTH)
                .max(70),
        );
        let style = WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
        let mut rect = RECT {
            right: scale.px(WIDTH),
            bottom: scale.px(HEIGHT),
            ..Default::default()
        };
        AdjustWindowRect(&mut rect, style, 0);
        let (w, h) = (rect.right - rect.left, rect.bottom - rect.top);
        let hwnd = CreateWindowExW(
            0,
            WINDOW_NAME,
            w!("SMS to Email"),
            style,
            work.left + (width - w) / 2,
            work.top + (height - h) / 2,
            w,
            h,
            null_mut(),
            null_mut(),
            instance,
            null(),
        );
        ensure!(!hwnd.is_null(), "Не удалось создать окно");
        let (mut app, resume) = App::create(hwnd, scale, dir)?;
        if resume && let Err(e) = app.start(true) {
            app.problem = e.to_string()
        }
        app.layout();
        app.refresh(false);
        let visible = !hidden || !app.problem.is_empty() || !app.tray.visible();
        APP.with(|c| c.replace(Some(app)));
        SetTimer(hwnd, 1, 750, None);
        if visible {
            show(hwnd)
        }
        let mut message = MSG::default();
        while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {
            if message.message == WM_KEYDOWN && message.wParam == VK_ESCAPE as usize {
                PostMessageW(hwnd, WM_CLOSE, 0, 0);
                continue;
            }
            if IsDialogMessageW(hwnd, &message) == 0 {
                TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
        APP.with(|c| c.replace(None));
        if com >= 0 {
            CoUninitialize()
        }
        CloseHandle(mutex);
    }
    Ok(())
}
