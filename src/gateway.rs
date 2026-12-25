use crate::{
    VERSION,
    config::{self, Config, Site},
    ledger,
    modem::{self, Modem},
    notify,
    state::{Now, State, iso, parse, stamp},
    storage,
};
use anyhow::{Context, Result, ensure};
use chrono::Utc;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::File,
    path::{Path, PathBuf},
    sync::mpsc::{self, Receiver, Sender},
    thread,
    time::Duration,
};

pub struct Gateway {
    root: PathBuf,
    _lock: File,
    config: Config,
    site: Site,
    state: State,
    modem: Modem,
    started: Now,
    last_archive: String,
    last_html: String,
    last_sent: String,
    archive_error: String,
    retry_error: bool,
    problems: Vec<String>,
}

pub fn diagnose(root: &Path) -> Result<()> {
    ensure!(
        root.join("config.json").try_exists()?,
        "Сначала сохраните настройки"
    );
    Config::parse(&config::load(root)?)?;
    Site::load(root)?;
    State::load(root)?;
    Ok(())
}

pub fn settings_save(root: &Path, old: &Value, new: &Value) -> Result<()> {
    Config::parse(new)?;
    let _lock = storage::lock(root)?;
    ensure!(
        *old == config::load(root)?,
        "Файл изменился. Откройте настройки заново"
    );
    storage::atomic(
        &root.join("config.json"),
        &serde_json::to_vec_pretty(new)?,
        None,
    )
    .context("Не удалось записать config.json")
}

impl Gateway {
    pub fn open(root: &Path) -> Result<Self> {
        Self::open_at(root, Utc::now())
    }

    fn open_at(root: &Path, started: Now) -> Result<Self> {
        let lock = storage::lock(root)?;
        ensure!(
            root.join("config.json").try_exists()?,
            "Сначала сохраните настройки"
        );
        let config = Config::parse(&config::load(root)?)?;
        let site = Site::load(root)?;
        let state = State::load(root)?;
        storage::prepare(root, &site)?;
        storage::log(root, &format!("Запуск SMS to Email {VERSION}"), started);
        Ok(Self {
            root: root.into(),
            _lock: lock,
            config,
            site,
            state,
            started,
            modem: Modem {
                state: "starting",
                needs_sync: true,
                ..Default::default()
            },
            last_archive: String::new(),
            last_html: String::new(),
            last_sent: String::new(),
            archive_error: String::new(),
            retry_error: false,
            problems: vec![],
        })
    }
    fn archive(&mut self, now: Now) -> Result<()> {
        let s = &mut self.state;
        if s.outbox.is_empty() {
            return Ok(());
        }
        s.outbox.sort_by(|a, b| {
            (&a.sms.date, &a.sms.time, &a.created).cmp(&(&b.sms.date, &b.sms.time, &b.created))
        });
        let mut blocked = false;
        for m in &mut s.outbox {
            if !blocked && !m.archived {
                if storage::archive(&self.root, &m.sms, now).is_ok() {
                    m.archived = true;
                    self.last_archive = stamp(now);
                    self.archive_error.clear();
                } else {
                    blocked = true;
                    self.archive_error = stamp(now)
                }
            }
            if m.html_done {
                continue;
            }
            if m.sms.event_id.is_empty() {
                m.sms.event_id = m.id.clone()
            }
            let bank = &m.sms.phone_name;
            match ledger::update(&self.root, &self.site, &m.sms) {
                Ok(class) => {
                    m.html_done = true;
                    if class.is_empty() {
                        continue;
                    }
                    let stat = s.bank_stats.entry(bank.clone()).or_default();
                    *stat.counts.entry(class.into()).or_default() += 1;
                    if matches!(class, "unknown-format" | "suspicious") {
                        m.sms
                            .note
                            .push_str(" ⚠ Операция не попала в выписку. Проверьте формат SMS.");
                        if class == "unknown-format" {
                            stat.unknown_times.push(stamp(now));
                            if stat.unknown_times.len() > 20 {
                                stat.unknown_times.remove(0);
                            }
                            stat.last_unknown_shape.clear();
                        }
                    } else if matches!(class, "operation" | "snapshot") {
                        self.last_html = stamp(now);
                        s.marks.html_gave_up.remove(bank);
                    }
                }
                Err(_) => {
                    m.html_attempts = m.html_attempts.saturating_add(1);
                    if m.html_attempts == 1 {
                        storage::log(&self.root, "Не удалось обновить выписку", now)
                    }
                    if m.html_attempts >= 20 {
                        m.html_done = true;
                        s.marks.html_gave_up.insert(bank.clone(), stamp(now));
                        storage::log(&self.root, "HTML ARCHIVE GAVE UP", now);
                    }
                }
            }
        }
        notify::queue(s, &self.config, &self.site, now);
        s.save(&self.root, now)
    }
    fn cycle(&mut self, report: &impl Fn(Value)) -> Result<()> {
        let now = Utc::now();
        let s = &mut self.state;
        if s.cleanup(now) | modem::flush_journal(&self.root, s, now) {
            s.save(&self.root, now)?
        }
        self.retry_error = notify::retry(&self.root, s, &self.config, now).is_err();
        let appeared = self.modem.port.is_empty();
        let previous = self.modem.port.clone();
        self.modem
            .poll(&self.root, &self.config.modem, s, &self.site)?;
        self.publish(Utc::now(), None, report);
        if self.config.usb_recovery {
            let now = Utc::now();
            if !self.modem.port.is_empty()
                && (appeared || self.modem.port != previous || self.modem.streak == 1)
            {
                crate::usb::remember(&self.root, &self.modem.port, &mut self.state, now)?;
            }
            if crate::usb::recover(&self.root, &mut self.modem, &self.state, now) {
                self.publish(Utc::now(), None, report);
            }
        }
        self.archive(Utc::now())?;
        if let Some(sent) = notify::send(&self.root, &mut self.state, &self.config, &self.site)? {
            self.last_sent = sent
        }
        Ok(())
    }

    fn status(&self, now: Now, critical: Option<&str>) -> Value {
        let (s, m) = (&self.state, &self.modem);
        let mut problems: BTreeMap<&str, Vec<String>> = BTreeMap::new();
        let mut add =
            |category, msg: &str| problems.entry(category).or_default().push(msg.to_owned());
        let age = |t: &str| parse(t).map(|d| (now - d).num_minutes().max(0));
        let queued = s.notifications.iter().filter_map(|j| age(&j.created)).max();
        let waiting = s.outbox.iter().filter_map(|m| age(&m.created)).max();
        let pending = s
            .pending_messages
            .values()
            .filter_map(|g| age(&g.timestamp))
            .max();
        let failed = s
            .failed_notifications
            .iter()
            .filter(|j| j.channels().iter().any(|c| c.failed() && !c.expired(now)))
            .count();
        let expired = s
            .failed_notifications
            .iter()
            .filter(|j| j.channels().iter().any(|c| c.expired(now)))
            .count();
        let declined = s
            .failed_notifications
            .iter()
            .filter(|j| j.channels().iter().any(|c| c.state == "declined"))
            .count();
        let retrying = s
            .outbox
            .iter()
            .filter(|m| !m.html_done && m.html_attempts > 0)
            .count();
        let notify_error = s
            .notifications
            .iter()
            .flat_map(|j| j.channels())
            .find(|c| c.pending() && !c.last_error.is_empty());
        if let Some(err) = critical {
            add("state", err)
        }
        if s.marks
            .extra
            .get("StateRecovery")
            .and_then(Value::as_str)
            .is_some_and(|v| !v.is_empty())
        {
            add("state", "Проверьте восстановление состояния")
        }
        if m.streak > 0
            && age(&m.last_ok).unwrap_or_else(|| (now - self.started).num_minutes()) >= 2
        {
            add("modem", "Нет полного ответа модема более двух минут")
        }
        if m.memory
            .is_some_and(|(a, b)| b > 0 && b.saturating_sub(a) <= 2)
        {
            add("modem", "Память модема почти заполнена")
        }
        if m.incomplete > 0 {
            add("intake", "Неполный PDU оставлен на модеме")
        }
        if !s.pending_journal.is_empty() {
            add("intake", "Есть отложенные записи журнала PDU")
        }
        if m.delete_errors >= 2 {
            add("intake", "Модем не подтвердил удаление SMS")
        }
        if m.heartbeat_error {
            add("state", "Не обновлена отметка опроса")
        }
        if age(&s.marks.last_quarantine_at).is_some_and(|a| a < 1440) {
            add("parse", "Неразобранная SMS в карантине")
        }
        if s.outbox
            .iter()
            .any(|m| !m.archived && age(&m.created) >= Some(5))
        {
            add("archive", "Запись архива задерживается")
        }
        if retrying > 0 {
            add("html", "Повтор записи выписки")
        }
        if !s.marks.html_gave_up.is_empty() {
            add("html", "Есть пропуски в выписке")
        }
        if self.retry_error {
            add("notifications", "Проверьте запрос retry-notify")
        }
        if queued >= Some(30) {
            add("notifications", "Уведомления ждут более 30 минут")
        }
        if failed > 0 {
            add("notifications", "Есть недоставленные уведомления")
        }
        if s.notifications.iter().any(|j| {
            j.email.pending() && self.config.to.is_none()
                || j.telegram.pending() && !self.config.telegram()
        }) {
            add("notifications", "Есть задания для отключённого канала")
        }
        let mut banks = json!({});
        for (name, stat) in &s.bank_stats {
            let week = stat
                .unknown_times
                .iter()
                .filter(|t| age(t).is_some_and(|a| a < 10080))
                .count();
            if week >= 2
                && stat
                    .unknown_times
                    .last()
                    .and_then(|t| age(t))
                    .is_some_and(|a| a < 1440)
            {
                add("bank-format", &format!("{name} • неизвестный формат SMS"))
            }
            banks[name] =
                json!({"Counts":stat.counts,"UnknownLastWeek":week,"LastUnknownShape":""});
        }
        let size = |name: &str| self.root.join(name).metadata().map_or(0, |m| m.len());
        let error = |msg: &str, t: &str| {
            if t.is_empty() {
                String::new()
            } else {
                msg.to_owned()
            }
        };
        json!({"Version":VERSION,"UpdatedUtc":iso(now),"Updated":stamp(now),"StartedAt":stamp(self.started),
            "FileBytes":{"State":size("check/parts.json"),"Log":size("log/_sms_log.txt"),"Journal":size("log/_pdu_journal.txt")},
            "Modem":{"State":m.state,"Port":m.port,"LastOkAt":m.last_ok,"FailedCycles":m.streak,"AtProbes":m.probes,"LastRecovery":m.recovery,"UsbActions":m.usb_actions,
                "MemoryUsed":m.memory.map(|p|p.0),"MemoryTotal":m.memory.map(|p|p.1)},
            "LastSmsAt":s.marks.last_sms_at,"Archive":{"LastWriteAt":self.last_archive,"Error":error("Ошибка TSV",&self.archive_error),"ErrorAt":self.archive_error},
            "Html":{"LastWriteAt":self.last_html,"GaveUp":s.marks.html_gave_up,"Retrying":retrying,"Error":if retrying>0{"Ошибка HTML"}else{""},"ErrorAt":if retrying>0{stamp(now)}else{String::new()}},
            "Pending":{"Count":s.pending_messages.len(),"OldestMinutes":pending},"Outbox":{"Count":s.outbox.len(),"OldestMinutes":waiting},
            "Notifications":{"Queued":s.notifications.len(),"OldestMinutes":queued,"Failed":failed,"Expired":expired,"Declined":declined,"LastSentAt":self.last_sent,
                "Error":if notify_error.is_some(){"Доставка отложена"}else{""},"ErrorAt":notify_error.and_then(|c|c.extra.get("LastErrorAt")).and_then(Value::as_str).unwrap_or("")},
            "ParseFailures":s.parse_failures.len(),"LastQuarantineAt":s.marks.last_quarantine_at,"Banks":banks,
            "Problems":problems.values().flatten().collect::<Vec<_>>(),"ProblemCategories":problems})
    }
    fn publish(&mut self, now: Now, critical: Option<&str>, report: &impl Fn(Value)) {
        let mut status = self.status(now, critical);
        let issues: Vec<_> = status["Problems"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect();
        if self.problems != issues {
            storage::log(
                &self.root,
                &format!(
                    "Проблемы • {}",
                    if issues.is_empty() {
                        "нет".into()
                    } else {
                        issues.join(" • ")
                    }
                ),
                now,
            );
            self.problems = issues;
        }
        let file = storage::atomic(
            &self.root.join("check/status.json"),
            &serde_json::to_vec_pretty(&status).unwrap(),
            None,
        );
        let page = status_page(&status);
        let html = storage::atomic(
            &self.root.join("archive/status.html"),
            page.as_bytes(),
            None,
        );
        if file.is_err() || html.is_err() {
            status["Problems"]
                .as_array_mut()
                .unwrap()
                .push(json!("Не удалось записать статус"))
        }
        report(status);
    }
    pub fn run(mut self, stop: Receiver<()>, report: impl Fn(Value)) -> Result<()> {
        let mut pending_write = false;
        loop {
            // Checkpoint any confirmed delivery before another poll or send. A failed
            // modem intake has already discarded its in-memory delete plan.
            let ready = if pending_write {
                self.state.save(&self.root, Utc::now())
            } else {
                Ok(())
            };
            if ready.and_then(|_| self.cycle(&report)).is_err() {
                pending_write = true;
                self.modem.state = "state-blocked";
                self.publish(
                    Utc::now(),
                    Some("Ошибка записи очереди. Повтор через 15 секунд"),
                    &report,
                );
            } else {
                pending_write = false;
                self.publish(Utc::now(), None, &report);
            }
            match stop.recv_timeout(Duration::from_secs(15)) {
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                _ => break,
            }
        }
        if pending_write {
            self.state.save(&self.root, Utc::now())?
        }
        self.modem.state = "stopped";
        self.publish(Utc::now(), Some("Приём остановлен"), &report);
        storage::log(&self.root, "Остановка", Utc::now());
        Ok(())
    }
}

pub struct Worker {
    pub reports: Receiver<Result<Value, String>>,
    stop: Sender<()>,
    thread: thread::JoinHandle<()>,
}
impl Worker {
    pub fn start(root: PathBuf) -> Self {
        let (stop, rx) = mpsc::channel();
        let (tx, reports) = mpsc::channel();
        let thread = thread::spawn(move || {
            if let Err(e) = Gateway::open(&root).and_then(|g| {
                g.run(rx, |v| {
                    let _ = tx.send(Ok(v));
                })
            }) {
                let _ = tx.send(Err(e.to_string()));
            }
        });
        Self {
            reports,
            stop,
            thread,
        }
    }
    pub fn stop(&self) {
        let _ = self.stop.send(());
    }
    pub fn finished(&self) -> bool {
        self.thread.is_finished()
    }
}

fn status_page(s: &Value) -> String {
    let mut html = String::from(
        r#"<!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><meta http-equiv="refresh" content="30"><title>Состояние шлюза</title>
<style>body{background:#f1f5f9;color:#152e43;font:16px 'Segoe UI',sans-serif;max-width:680px;margin:4vh auto;padding:16px}article{background:white;border-radius:16px;padding:24px}a{color:#036c71}p{border-bottom:1px solid #e6ecf0;padding:10px 0;margin:0}b{float:right}li{color:#a63617}</style>
<a href="index.html">Архив SMS</a><h1>Состояние шлюза</h1><article>"#,
    );
    for msg in s["Problems"].as_array().unwrap() {
        html += &format!(
            "<li>{}</li>",
            ledger::escape(msg.as_str().unwrap_or_default())
        )
    }
    for (name, key) in [
        ("Обновлено", "/Updated"),
        ("Версия", "/Version"),
        ("Модем", "/Modem/State"),
        ("Порт", "/Modem/Port"),
        ("Последний ответ", "/Modem/LastOkAt"),
        ("В памяти модема", "/Modem/MemoryUsed"),
        ("Всего ячеек", "/Modem/MemoryTotal"),
        ("Последняя SMS", "/LastSmsAt"),
        ("Ожидают частей", "/Pending/Count"),
        ("В обработке", "/Outbox/Count"),
        ("Очередь", "/Notifications/Queued"),
        ("Отправлено", "/Notifications/LastSentAt"),
        ("Не доставлено", "/Notifications/Failed"),
        ("Истёк срок", "/Notifications/Expired"),
    ] {
        let v = s.pointer(key).unwrap_or(&Value::Null);
        let val = match v {
            Value::String(t) => t.clone(),
            Value::Number(n) => n.to_string(),
            _ => String::new(),
        };
        html += &format!(
            "<p>{name}<b>{}</b></p>",
            if val.is_empty() {
                "—".into()
            } else {
                ledger::escape(&val)
            }
        );
    }
    for (name, b) in s["Banks"].as_object().unwrap() {
        html += &format!(
            "<p>{} • незнакомый формат за неделю<b>{}</b></p>",
            ledger::escape(name),
            b["UnknownLastWeek"]
        );
    }
    html + "</article></html>"
}

#[test]
fn offline_intake_to_archive_queue_and_monitoring() {
    use crate::tests::{ALFA, Fake, entry, now};
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let mut cfg = config::defaults();
    cfg["archive_only"] = json!(false);
    cfg["telegram_bot_token"] = json!("fake");
    cfg["telegram_chat_id"] = json!(123);
    settings_save(root, &config::defaults(), &cfg).unwrap();
    let mut gateway = Gateway::open_at(root, now()).unwrap();
    let mut port = Fake::with(&entry(5, ALFA));
    port.pass(root, &mut gateway.state).unwrap();
    gateway.archive(now()).unwrap();
    let saved = State::load(root).unwrap();
    assert!(saved.outbox.is_empty());
    assert_eq!(saved.notifications.len(), 1);
    let job = &saved.notifications[0];
    assert_eq!(job.email.state, "off");
    assert_eq!(job.telegram.chunks.len(), 1);
    assert!(job.telegram.chunks[0].text.contains("EXAMPLE"));
    let page = std::fs::read_to_string(root.join("archive/alfa_bank_archive.html")).unwrap();
    assert!(page.contains("15\u{2009}000.00") && page.contains(&crate::pdu::key(ALFA)));
    let archive = std::fs::read_to_string(root.join("archive/_sms_archive.txt")).unwrap();
    assert!(archive.contains("\"2026.01.02 11:22:33\"\t\"Alfa-Bank\""));
    gateway.publish(now() + chrono::Duration::minutes(31), None, &|_| {});
    let status: Value = storage::json_file(&root.join("check/status.json")).unwrap();
    assert_eq!(status["Notifications"]["Queued"], 1);
    assert!(status["ProblemCategories"]["notifications"].is_array());
    assert_eq!(status["Banks"]["Alfa-Bank"]["Counts"]["operation"], 1);
    assert!(!status.to_string().contains("EXAMPLE"));
}
