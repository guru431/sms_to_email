use crate::{
    bank,
    config::{Config, Site},
    ledger::escape,
    state::{Now, Sms, State, id, iso, parse, stamp},
    storage,
};
use anyhow::{Context, Result, ensure};
use lettre::{
    Message, SmtpTransport, Transport,
    message::{Mailbox, header::ContentType},
    transport::smtp::authentication::Credentials,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs,
    os::windows::fs::MetadataExt,
    path::Path,
    time::{Duration, Instant},
};
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase")]
pub struct Chunk {
    pub text: String,
    pub sent: bool,
}

#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(rename_all = "PascalCase")]
pub struct Channel {
    pub state: String,
    pub attempts: u32,
    #[serde(default)]
    pub next_at: String,
    #[serde(default)]
    pub expires_at: String,
    #[serde(default)]
    pub last_error: String,
    #[serde(default)]
    pub rate_limits: u32,
    #[serde(default)]
    pub chunks: Vec<Chunk>,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}
impl Channel {
    fn new(enabled: bool, expires_at: &str) -> Self {
        Self {
            state: if enabled { "pending" } else { "off" }.into(),
            expires_at: expires_at.into(),
            ..Self::default()
        }
    }
    fn valid(&self) -> bool {
        matches!(
            self.state.as_str(),
            "off" | "pending" | "sent" | "expired" | "declined" | "failed" | "partial"
        ) && [&self.expires_at, &self.next_at]
            .iter()
            .all(|t| t.is_empty() || parse(t).is_some())
    }
    pub fn pending(&self) -> bool {
        self.state == "pending"
    }
    pub fn failed(&self) -> bool {
        matches!(self.state.as_str(), "failed" | "partial")
    }
    pub fn expired(&self, now: Now) -> bool {
        self.state == "expired"
            || ((self.pending() || self.failed())
                && parse(&self.expires_at).is_some_and(|t| t <= now))
    }
    fn due(&self, now: Now) -> bool {
        self.pending() && parse(&self.next_at).is_none_or(|t| t <= now)
    }
    fn receipt(&self) -> Value {
        let outcome = match self.state.as_str() {
            "off" => "disabled",
            "sent" => "confirmed",
            "expired" => "expired",
            "declined" => "declined",
            _ if self.extra.contains_key("AttemptedAtUtc")
                || self.attempts > 0
                || self.failed() =>
            {
                "unknown"
            }
            _ => "queued",
        };
        let mut v = json!({"State":self.state,"Outcome":outcome});
        for key in [
            "AttemptedAtUtc",
            "ConfirmedAtUtc",
            "ExpiredAtUtc",
            "DeclinedOn",
        ] {
            v[key] = self.extra.get(key).cloned().unwrap_or_default()
        }
        v
    }
    fn fail(&mut self, reason: &str, delay: Option<i64>, now: Now) {
        self.last_error = reason.into();
        self.extra.insert("LastErrorAt".into(), json!(stamp(now)));
        let wait = if let Some(sec) = delay.filter(|_| self.rate_limits < 8) {
            self.rate_limits += 1;
            sec.clamp(1, i32::MAX as i64)
        } else {
            self.attempts = self.attempts.saturating_add(1);
            if self.attempts >= 8 {
                self.state = if self.chunks.iter().any(|c| c.sent) {
                    "partial"
                } else {
                    "failed"
                }
                .into();
                return;
            }
            60 * (1 << (self.attempts - 1)).min(60)
        };
        self.next_at = iso(now + chrono::Duration::seconds(wait));
    }
}

#[derive(Clone, Serialize, Deserialize, Default)]
#[serde(rename_all = "PascalCase")]
pub struct Job {
    pub id: String,
    pub created: String,
    pub email: Channel,
    pub telegram: Channel,
    #[serde(default)]
    pub sender: String,
    #[serde(default)]
    pub priority: u32,
    #[serde(default)]
    pub messages: Vec<Sms>,
    #[serde(default)]
    pub summary_only: bool,
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}
impl Job {
    pub fn valid(&self) -> bool {
        !self.id.is_empty()
            && parse(&self.created).is_some()
            && self.email.valid()
            && self.telegram.valid()
            && if self.summary_only {
                self.extra.get("EventIds").is_some_and(Value::is_array)
                    && self.channels().iter().all(|c| !c.failed() && !c.pending())
            } else {
                !self.messages.is_empty()
                    && self.messages.iter().all(Sms::valid)
                    && (!(self.telegram.pending() || self.telegram.failed())
                        || !self.telegram.chunks.is_empty())
            }
    }
    pub fn channels(&self) -> [&Channel; 2] {
        [&self.email, &self.telegram]
    }
    fn channel(&mut self, tg: bool) -> &mut Channel {
        if tg {
            &mut self.telegram
        } else {
            &mut self.email
        }
    }
    fn receipt(&self) -> Value {
        let mut r = json!({"JobId":self.id,"Created":self.created,
            "EventIds":self.messages.iter().map(|m|&m.event_id).filter(|s|!s.is_empty()).collect::<Vec<_>>(),
            "Email":self.email.receipt(),"Telegram":self.telegram.receipt()});
        r["Telegram"]["TotalChunks"] = json!(self.telegram.chunks.len());
        r["Telegram"]["ConfirmedChunks"] =
            json!(self.telegram.chunks.iter().filter(|c| c.sent).count());
        r
    }
}

fn chunks(items: &[Sms]) -> Vec<Chunk> {
    let mut out = vec![];
    let mut text = format!("<b>SMS from {}</b>\n", escape(&items[0].phone_name));
    for m in items {
        if text.len() >= 3700 {
            out.push(Chunk {
                text: std::mem::take(&mut text),
                sent: false,
            });
        }
        text.push_str(&format!("\n<b>{} {}</b>\n", m.date, m.time));
        for part in [&m.text, &m.note] {
            if part.is_empty() {
                continue;
            }
            // Split before escaping so neither UTF-16 pairs nor HTML entities are cut.
            for c in part.chars() {
                if text.len() >= 3800 {
                    out.push(Chunk {
                        text: std::mem::take(&mut text),
                        sent: false,
                    });
                }
                match c {
                    '<' => text.push_str("&lt;"),
                    '>' => text.push_str("&gt;"),
                    '&' => text.push_str("&amp;"),
                    _ => text.push(c),
                }
            }
            text.push('\n');
        }
    }
    if !text.is_empty() {
        out.push(Chunk { text, sent: false })
    }
    out
}

pub fn queue(s: &mut State, cfg: &Config, site: &Site, now: Now) {
    let mut jobs: Vec<Job> = vec![];
    let mut groups = BTreeMap::new();
    for m in s.outbox.iter_mut().filter(|m| !m.queued) {
        m.queued = true;
        if cfg.archive_only {
            continue;
        }
        let sms = &m.sms;
        let name = if sms.phone_name == site.business_bank_name {
            "IP-Business"
        } else {
            &sms.phone_name
        };
        let rule = cfg
            .rules
            .iter()
            .find(|r| r.sender == sms.phone_name && r.rx.is_match(&sms.text))
            .filter(|_| {
                !sms.incomplete()
                    && !bank::financial(&sms.text)
                    && bank::parse(name, &sms.text).is_none()
            });
        let index = if rule.is_some() {
            jobs.len()
        } else {
            *groups.entry(sms.phone_name.clone()).or_insert(jobs.len())
        };
        if index == jobs.len() {
            let expires = rule
                .map(|r| {
                    let created = parse(&m.created).unwrap_or(now);
                    iso(created.min(sms.instant().unwrap_or(created))
                        + chrono::Duration::seconds(r.ttl))
                })
                .unwrap_or_default();
            jobs.push(Job {
                id: id(),
                sender: sms.phone_name.clone(),
                created: stamp(now),
                priority: rule.map_or(0, |r| r.priority),
                email: Channel::new(cfg.to.is_some(), &expires),
                telegram: Channel::new(cfg.telegram(), &expires),
                ..Job::default()
            });
        }
        jobs[index].messages.push(sms.clone());
    }
    for mut j in jobs {
        if j.telegram.pending() {
            j.telegram.chunks = chunks(&j.messages)
        }
        s.notifications.push(j);
    }
    s.outbox
        .retain(|m| !(m.queued && m.archived && m.html_done));
}

pub fn retry(root: &Path, s: &mut State, cfg: &Config, now: Now) -> Result<()> {
    let path = root.join("check/retry-notify");
    if !path.try_exists()? {
        return Ok(());
    }
    let meta = path.metadata()?;
    let text = fs::read_to_string(&path)?;
    let text = text.trim_start_matches('\u{feff}');
    // PowerShell identifies a request with .NET ticks, whose epoch precedes FILETIME.
    let key = crate::pdu::key(&format!(
        "{}|{}|{text}",
        meta.creation_time() + 504_911_232_000_000_000,
        meta.last_write_time() + 504_911_232_000_000_000
    ));
    if !s
        .marks
        .extra
        .get("RetryProcessed")
        .is_some_and(|v| *v == key)
    {
        let request = if text.trim().is_empty() {
            json!({})
        } else {
            let v: Value = serde_json::from_str(text)?;
            ensure!(
                v.as_object().is_some_and(|o| !o.is_empty()
                    && o.iter()
                        .all(|(k, list)| matches!(k.as_str(), "Channels" | "JobIds")
                            && list.as_array().is_some_and(|a| !a.is_empty()
                                && a.iter().all(|val| val.as_str().is_some_and(|x| !x
                                    .is_empty()
                                    && (k == "JobIds" || matches!(x, "Email" | "Telegram"))))))),
                "Некорректный запрос повтора"
            );
            v
        };
        let selected = |key: &str, value: &str| {
            request[key]
                .as_array()
                .is_none_or(|a| a.iter().any(|v| v == value))
        };
        let before = s.clone();
        for mut job in std::mem::take(&mut s.failed_notifications) {
            let mut active = false;
            if !job.summary_only && selected("JobIds", &job.id) {
                for (name, c, enabled) in [
                    ("Email", &mut job.email, cfg.to.is_some()),
                    ("Telegram", &mut job.telegram, cfg.telegram()),
                ] {
                    if enabled
                        && selected("Channels", name)
                        && c.failed()
                        && !c.expired(now)
                        && (name == "Email" || c.chunks.iter().any(|p| !p.sent))
                    {
                        c.state = "pending".into();
                        c.attempts = 0;
                        c.rate_limits = 0;
                        c.next_at.clear();
                        c.last_error.clear();
                        active = true;
                    }
                }
            }
            if active {
                s.notifications.push(job)
            } else {
                s.failed_notifications.push(job)
            }
        }
        s.marks.extra.insert("RetryProcessed".into(), json!(key));
        if let Err(e) = s.save(root, now) {
            *s = before;
            return Err(e);
        }
    }
    fs::remove_file(path)?;
    Ok(())
}

fn mail(cfg: &Config, site: &Site, job: &Job, timeout: Duration) -> Result<()> {
    let name = &job.messages[0].phone_name;
    let addr = name.replace(
        |c: char| !c.is_ascii_alphanumeric() && !"+_-".contains(c),
        "_",
    );
    let addr = addr.trim_matches('_');
    let addr = addr[..addr.len().min(64)].trim_matches('_');
    let addr = if addr.is_empty() { "sms" } else { addr };
    let from = Mailbox::new(
        Some(name.clone()),
        format!("{addr}@{}", site.sender_domain).parse()?,
    );
    let mut message = Message::builder()
        .from(from)
        .subject(format!("{} {}", job.messages[0].date, job.messages[0].time));
    for r in cfg.to.as_ref().context("SMTP")?.iter() {
        message = message.to(r.clone())
    }
    let mut body = format!("<h3>SMS from {}</h3><ul>", escape(name));
    for m in &job.messages {
        body.push_str(&format!(
            "<li><b>{} {}</b>:<br>{}",
            m.date,
            m.time,
            escape(&m.text)
        ));
        if !m.note.is_empty() {
            body.push_str(&format!("<br><i>{}</i>", escape(&m.note)))
        }
        body.push_str("</li>");
    }
    let email = message
        .header(ContentType::TEXT_HTML)
        .body(body + "</ul>")?;
    let client = if cfg.port == 465 {
        SmtpTransport::relay(&cfg.host)?
    } else {
        SmtpTransport::starttls_relay(&cfg.host)?
    };
    client
        .port(cfg.port)
        .timeout(Some(timeout))
        .credentials(Credentials::new(cfg.login.clone(), cfg.password.clone()))
        .build()
        .send(&email)?;
    Ok(())
}

type Outcome = std::result::Result<(), (&'static str, Option<i64>)>;
fn telegram(cfg: &Config, text: &str, timeout: Duration) -> Outcome {
    let fail = ("Нет подтверждения Telegram", None);
    let agent = ureq::Agent::config_builder()
        .tls_config(
            TlsConfig::builder()
                .provider(TlsProvider::NativeTls)
                .root_certs(RootCerts::PlatformVerifier)
                .build(),
        )
        .http_status_as_error(false)
        .max_redirects(0)
        .timeout_global(Some(timeout))
        .build()
        .new_agent();
    let mut r = agent
        .post(format!(
            "https://api.telegram.org/bot{}/sendMessage",
            cfg.token
        ))
        .send_json(json!({"chat_id":cfg.chat,"text":text,"parse_mode":"HTML"}))
        .map_err(|_| fail)?;
    let data: Value = r.body_mut().read_json().unwrap_or_default();
    if r.status().is_success() && data["ok"] == true {
        return Ok(());
    }
    if r.status().as_u16() == 429 || data["error_code"] == 429 {
        return Err((
            "Telegram просит подождать",
            Some(data["parameters"]["retry_after"].as_i64().unwrap_or(60)),
        ));
    }
    Err(fail)
}

fn complete(s: &mut State, now: Now) -> bool {
    let mut dirty = false;
    for mut j in std::mem::take(&mut s.notifications) {
        if j.channels().iter().any(|c| c.pending()) {
            s.notifications.push(j);
            continue;
        }
        dirty = true;
        let receipt = j.receipt();
        if receipt["EventIds"]
            .as_array()
            .is_some_and(|a| !a.is_empty())
        {
            s.notification_history.retain(|r| r["JobId"] != j.id);
            s.notification_history.push(receipt.clone());
            if s.notification_history.len() > 2048 {
                s.notification_history.remove(0);
            }
        }
        if j.channels()
            .iter()
            .all(|c| matches!(c.state.as_str(), "sent" | "off"))
        {
            continue;
        }
        j.extra.insert("FailedAt".into(), json!(stamp(now)));
        if !j.channels().iter().any(|c| c.failed()) {
            j.summary_only = true;
            j.messages.clear();
            j.sender.clear();
            j.telegram.chunks.clear();
            j.extra
                .insert("EventIds".into(), receipt["EventIds"].clone());
            for (name, c) in [("Email", &mut j.email), ("Telegram", &mut j.telegram)] {
                for (k, v) in receipt[name].as_object().unwrap() {
                    if k != "State" {
                        c.extra.insert(k.clone(), v.clone());
                    }
                }
            }
        }
        s.failed_notifications.push(j);
    }
    dirty
}

pub fn send(root: &Path, s: &mut State, cfg: &Config, site: &Site) -> Result<Option<String>> {
    deliver(root, s, cfg, chrono::Utc::now, |job, chunk, timeout| {
        if let Some(i) = chunk {
            telegram(cfg, &job.telegram.chunks[i].text, timeout)
        } else {
            mail(cfg, site, job, timeout).map_err(|_| ("Ошибка отправки SMTP", None))
        }
    })
}

pub fn deliver(
    root: &Path,
    s: &mut State,
    cfg: &Config,
    clock: impl Fn() -> Now,
    mut send: impl FnMut(&Job, Option<usize>, Duration) -> Outcome,
) -> Result<Option<String>> {
    let start = Instant::now();
    let mut last = None;
    if cfg.archive_only || s.notifications.is_empty() {
        return Ok(None);
    }
    s.notifications
        .sort_by(|a, b| b.priority.cmp(&a.priority).then(a.created.cmp(&b.created)));
    let mail_due = cfg.to.is_some() && s.notifications.iter().any(|j| j.email.due(clock()));
    let mut dirty = false;
    for tg in [true, false] {
        let mut enabled = if tg { cfg.telegram() } else { mail_due };
        let deadline = Duration::from_secs(if tg && mail_due { 30 } else { 60 });
        for i in 0..s.notifications.len() {
            loop {
                let c = s.notifications[i].channel(tg);
                if !c.pending() {
                    break;
                }
                let piece = c.chunks.iter().position(|k| !k.sent);
                if tg && piece.is_none() {
                    c.state = "sent".into();
                    dirty = true;
                    break;
                }
                let now = clock();
                if c.expired(now) {
                    c.state = "expired".into();
                    c.extra.insert("ExpiredAtUtc".into(), json!(iso(now)));
                    dirty = true;
                    break;
                }
                if !enabled || !c.due(now) || deadline.saturating_sub(start.elapsed()).as_secs() < 5
                {
                    break;
                }
                c.extra.insert("AttemptedAtUtc".into(), json!(iso(now)));
                s.save(root, now)?;
                let left = deadline.saturating_sub(start.elapsed());
                if left.as_secs() < 5 {
                    break;
                }
                if s.notifications[i].channel(tg).expired(clock()) {
                    continue;
                }
                let result = send(
                    &s.notifications[i],
                    if tg { piece } else { None },
                    left.min(Duration::from_secs(if tg { 20 } else { 30 })),
                );
                let now = clock();
                let c = s.notifications[i].channel(tg);
                match result {
                    Ok(()) => {
                        c.last_error.clear();
                        c.rate_limits = 0;
                        last = Some(stamp(now));
                        if tg && let Some(i) = piece {
                            c.chunks[i].sent = true
                        }
                        if !tg || c.chunks.iter().all(|p| p.sent) {
                            c.state = "sent".into();
                            c.extra.insert("ConfirmedAtUtc".into(), json!(iso(now)));
                        }
                    }
                    Err((reason, delay)) => {
                        c.fail(reason, delay, now);
                        enabled = false;
                        storage::log(root, reason, now)
                    }
                }
                // A crash between channels must not repeat a confirmed chunk.
                s.save(root, now)?;
            }
        }
    }
    if complete(s, clock()) || dirty {
        s.save(root, clock())?
    }
    Ok(last)
}
