use crate::{
    notify::Job,
    pdu::{self, Edge, Part},
    storage,
};
use anyhow::{Context, Result, ensure};
use chrono::{DateTime, Local, NaiveDateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap as Map, HashSet},
    path::Path,
};

pub type Now = DateTime<Utc>;
pub fn stamp(t: Now) -> String {
    t.with_timezone(&Local).format("%F %T").to_string()
}
pub fn iso(t: Now) -> String {
    t.to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}
pub fn parse(s: &str) -> Option<Now> {
    DateTime::parse_from_rfc3339(s)
        .map(|d| d.to_utc())
        .ok()
        .or_else(|| {
            NaiveDateTime::parse_from_str(s, "%F %T")
                .ok()?
                .and_local_timezone(Local)
                .earliest()
                .map(|t| t.to_utc())
        })
}
pub fn id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..12].into()
}

#[derive(Default, Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase")]
pub struct Sms {
    #[serde(default)]
    pub phone: String,
    pub phone_name: String,
    pub date: String,
    pub time: String,
    pub text: String,
    pub note: String,
    pub scts_utc: Option<String>,
    #[serde(default)]
    pub event_id: String,
    #[serde(default)]
    pub is_incomplete: bool,
    #[serde(default)]
    pub received_count: u8,
    #[serde(default)]
    pub total_parts: u8,
    #[serde(default)]
    pub pdu_keys: Vec<String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}
impl Sms {
    pub fn instant(&self) -> Option<Now> {
        self.scts_utc
            .as_deref()
            .and_then(parse)
            .or_else(|| parse(&format!("{} {}", self.date.replace('.', "-"), self.time)))
    }
    pub fn valid(&self) -> bool {
        !self.phone_name.contains(['"', '\t', '\n', '\r'])
            && !self.text.contains(['\t', '\n', '\r'])
            && NaiveDateTime::parse_from_str(&format!("{} {}", self.date, self.time), "%Y.%m.%d %T")
                .is_ok()
    }
    pub fn incomplete(&self) -> bool {
        let text = self.text.to_uppercase();
        self.is_incomplete
            || self.phone_name.to_uppercase().contains("INCOMPLETE")
            || text.contains("INCOMPLETE")
            || text.contains("MISSING PART")
    }
}

#[derive(Serialize, Deserialize, Clone, Default)]
#[serde(rename_all = "PascalCase")]
pub struct Outbox {
    pub id: String,
    pub created: String,
    pub archived: bool,
    pub html_done: bool,
    pub html_attempts: u32,
    pub queued: bool,
    #[serde(flatten)]
    pub sms: Sms,
}

#[derive(Default, Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase")]
pub struct Group {
    pub phone: String,
    pub phone_name: String,
    pub date: String,
    pub time: String,
    pub scts_utc: Option<String>,
    #[serde(rename = "Ref")]
    reference: u16,
    ref_type: Option<String>,
    total_parts: u8,
    received_parts: Map<u8, String>,
    #[serde(default)]
    edges: Map<u8, Edge>,
    #[serde(default)]
    original_indices: Vec<u32>,
    pub timestamp: String,
    last_updated: String,
    #[serde(default)]
    conflict: bool,
    #[serde(default)]
    restoring: bool,
    #[serde(default)]
    pdu_keys: Map<String, bool>,
    flushed_at: Option<String>,
    #[serde(flatten)]
    extra: Map<String, Value>,
}

impl Group {
    fn message(&self) -> Sms {
        let mut text = String::new();
        let mut high = None;
        let mut incomplete = self.conflict;
        for i in 1..=self.total_parts {
            let missing = format!("[MISSING PART {i}]");
            let mut s = self.received_parts.get(&i).unwrap_or(&missing).as_str();
            let edge = self.edges.get(&i);
            match (high, edge.and_then(|e| e.low)) {
                (Some(a), Some(b)) if text.ends_with('�') && s.starts_with('�') => {
                    text.pop();
                    text.push_str(&String::from_utf16_lossy(&[a, b]));
                    s = &s['�'.len_utf8()..];
                }
                (None, None) => (),
                _ => incomplete = true,
            }
            text.push_str(s);
            high = edge.and_then(|e| e.high);
        }
        let count = self.received_parts.len() as u8;
        incomplete |= high.is_some() || count != self.total_parts;
        let mut text = text.trim().to_owned();
        if incomplete {
            let why = if self.conflict {
                "multipart conflict, "
            } else {
                ""
            };
            text.push_str(&format!(
                " [INCOMPLETE: {why}{count}/{} parts]",
                self.total_parts
            ));
        }
        let keys: Vec<_> = self.pdu_keys.keys().cloned().collect();
        let mut msg = Sms {
            phone: self.phone.clone(),
            phone_name: self.phone_name.clone(),
            date: self.date.clone(),
            time: self.time.clone(),
            scts_utc: self.scts_utc.clone(),
            text,
            is_incomplete: incomplete,
            total_parts: self.total_parts,
            received_count: count,
            note: if self.conflict {
                "Конфликт частей SMS"
            } else if self.restoring && !incomplete {
                "Восстановлено целиком после опоздания частей"
            } else {
                ""
            }
            .into(),
            event_id: pdu::key(&keys.join("|")),
            pdu_keys: keys,
            ..Sms::default()
        };
        msg.extra
            .insert("OriginalIndices".into(), json!(self.original_indices));
        msg.extra
            .insert("IsRestored".into(), json!(self.restoring && !incomplete));
        msg.extra.insert("IsMerged".into(), json!(true));
        msg
    }
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase")]
pub struct PendingRecord {
    pub index: u32,
    pub pdu: String,
    pub pass: String,
    pub stage: String,
    pub evidence: Option<Value>,
}

#[derive(Default, Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase", default)]
pub struct BankStat {
    pub counts: Map<String, u64>,
    pub unknown_times: Vec<String>,
    pub last_unknown_shape: String,
}
#[derive(Default, Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase", default)]
pub struct Marks {
    pub last_sms_at: String,
    pub last_quarantine_at: String,
    pub html_gave_up: Map<String, String>,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

#[derive(Default, Serialize, Deserialize, Clone)]
#[serde(rename_all = "PascalCase")]
pub struct State {
    pub pending_messages: Map<String, Group>,
    pub flushed_groups: Map<String, Group>,
    pub outbox: Vec<Outbox>,
    pub notifications: Vec<Job>,
    pub failed_notifications: Vec<Job>,
    #[serde(default)]
    pub notification_history: Vec<Value>,
    #[serde(default)]
    pub pending_journal: Map<String, PendingRecord>,
    pub processed_pdus: Map<String, String>,
    pub parse_failures: Map<String, u32>,
    pub bank_stats: Map<String, BankStat>,
    pub marks: Marks,
    pub last_update: String,
    #[serde(flatten)]
    pub extra: Map<String, Value>,
}

impl State {
    pub fn load(root: &Path) -> Result<Self> {
        let file = root.join("check/parts.json");
        if !file.try_exists()? {
            ensure!(
                !root.join("check/parts.json.bak").try_exists()?,
                "Отсутствует parts.json при наличии резервной копии"
            );
            return Ok(Self::default());
        }
        let err = "Повреждено состояние parts.json. Приём заблокирован";
        let mut value: Value = storage::json_file(&file)?;
        // Only a pre-outbox file can omit all delivery collections. Never default
        // one missing modern queue to empty when a write may have been interrupted.
        if value.as_object().is_some_and(|o| {
            o.len() == 2 && o.contains_key("PendingMessages") && o.contains_key("LastUpdate")
        }) {
            let mut modern = serde_json::to_value(Self::default())?;
            modern["PendingMessages"] = value["PendingMessages"].take();
            modern["LastUpdate"] = value["LastUpdate"].take();
            value = modern;
        }
        for field in ["PendingMessages", "FlushedGroups"] {
            for (id, g) in value[field].as_object_mut().context(err)? {
                ensure!(g.is_object(), "{err}");
                if g.get("Ref").is_none() {
                    let (_, suffix) = id.rsplit_once('_').context(err)?;
                    g["Ref"] = json!(suffix.parse::<u16>().ok().context(err)?);
                }
                if g["OriginalIndices"].is_null() {
                    g["OriginalIndices"] = json!([])
                }
            }
        }
        let mut s: Self = serde_json::from_value(value).ok().context(err)?;
        ensure!(
            parse(&s.last_update).is_some()
                && s.processed_pdus.values().all(|v| parse(v).is_some()),
            "{err}"
        );
        for g in s.pending_messages.values().chain(s.flushed_groups.values()) {
            ensure!(
                !g.received_parts.is_empty()
                    && parse(&g.timestamp).is_some()
                    && parse(&g.last_updated).is_some()
                    && g.received_parts
                        .keys()
                        .all(|i| *i > 0 && *i <= g.total_parts)
                    && g.message().valid()
                    && g.edges.iter().all(|(i, e)| g.received_parts.contains_key(i)
                        && e.low
                            .is_none_or(|v| *i > 1 && (0xdc00..=0xdfff).contains(&v))
                        && e.high
                            .is_none_or(|v| *i < g.total_parts && (0xd800..=0xdbff).contains(&v))),
                "{err}"
            );
        }
        ensure!(
            s.pending_journal.iter().all(|(k, r)| pdu::key(&r.pdu) == *k
                && !r.pdu.is_empty()
                && hex::decode(&r.pdu).is_ok()),
            "{err}"
        );
        ensure!(
            s.outbox
                .iter()
                .all(|m| !m.id.is_empty() && parse(&m.created).is_some() && m.sms.valid()),
            "{err}"
        );
        let mut ids = HashSet::new();
        ensure!(!s.notifications.iter().any(|j| j.summary_only), "{err}");
        for job in s
            .notifications
            .iter_mut()
            .chain(s.failed_notifications.iter_mut())
        {
            ensure!(ids.insert(job.id.clone()) && job.valid(), "{err}");
            // Respect the owner's decision on the historic mail outage, including old queue files.
            if job.created.as_str() >= "2026-11-02"
                && job.created.as_str() < "2026-11-14"
                && job.telegram.state == "sent"
                && matches!(job.email.state.as_str(), "pending" | "failed")
            {
                job.email.state = "declined".into();
                job.email
                    .extra
                    .insert("DeclinedOn".into(), json!("2026-11-22"));
            }
        }
        ensure!(
            s.notification_history.iter().all(|r| r["JobId"].is_string()
                && r["EventIds"].is_array()
                && r["Email"]["Outcome"].is_string()
                && r["Telegram"]["Outcome"].is_string()),
            "{err}"
        );
        Ok(s)
    }
    pub fn save(&mut self, root: &Path, now: Now) -> Result<()> {
        self.last_update = stamp(now);
        storage::atomic(
            &root.join("check/parts.json"),
            &serde_json::to_vec(self)?,
            Some(&root.join("check/parts.json.bak")),
        )
        .context("Не удалось сохранить parts.json")
    }
    pub fn enqueue(&mut self, sms: Sms, now: Now) {
        self.marks.last_sms_at = stamp(now);
        self.outbox.push(Outbox {
            sms,
            id: id(),
            created: stamp(now),
            ..Outbox::default()
        })
    }
    pub fn accept(
        &mut self,
        mut sms: Sms,
        part: Option<Part>,
        index: u32,
        key: &str,
        now: Now,
    ) -> Option<Value> {
        let Some(p) = part else {
            sms.text = sms.text.trim().to_owned();
            sms.event_id = key.into();
            sms.pdu_keys.push(key.into());
            sms.extra.insert("OriginalIndices".into(), json!([index]));
            self.enqueue(sms, now);
            return None;
        };
        let mut candidates = vec![];
        let mut fits = vec![];
        let mut clashes = vec![];
        let mut duplicate = false;
        for (src, groups) in [
            ("pending", &self.pending_messages),
            ("flushed", &self.flushed_groups),
        ] {
            for (id, g) in groups {
                if g.phone != sms.phone
                    || g.phone_name != sms.phone_name
                    || g.reference != p.reference
                    || g.total_parts != p.count
                    || g.ref_type.as_deref().is_some_and(|s| s != p.kind)
                {
                    continue;
                }
                let at = g
                    .scts_utc
                    .as_deref()
                    .and_then(parse)
                    .or_else(|| parse(&format!("{} {}", g.date.replace('.', "-"), g.time)));
                let gap = at
                    .zip(sms.instant())
                    .map(|(a, b)| (a - b).num_seconds().unsigned_abs())
                    .unwrap_or_default();
                let reason = if gap > 3600 {
                    "outside-scts-window"
                } else if let Some(text) = g.received_parts.get(&p.number) {
                    let same = *text == sms.text
                        && g.edges.get(&p.number).cloned().unwrap_or_default() == p.edge;
                    if same && (gap == 0 || g.pdu_keys.contains_key(key)) {
                        duplicate = true;
                        "duplicate-part"
                    } else {
                        clashes.push(id.clone());
                        if same {
                            "same-text-other-time"
                        } else {
                            "occupied-by-other-text"
                        }
                    }
                } else {
                    fits.push((gap, src, id.clone()));
                    "compatible"
                };
                candidates.push(json!({"GroupKey":pdu::key(id),"Source":src,"SctsGapSeconds":gap,"Reason":reason,
                    "OccupiedParts":g.received_parts.keys().map(u8::to_string).collect::<Vec<_>>(),"PduKeys":g.pdu_keys.keys().collect::<Vec<_>>()}));
            }
        }
        fits.sort();
        let conflict = fits.len() > 1 || !clashes.is_empty();
        let evidence = json!({"Ref":p.reference,"RefType":p.kind,"Part":p.number,"Total":p.count,"Ambiguous":!duplicate&&conflict,
            "SelectedGroup":fits.first().filter(|_|!duplicate).map(|f|pdu::key(&f.2)).unwrap_or_default(),"Candidates":candidates});
        if duplicate {
            return Some(evidence);
        }
        if conflict {
            for k in clashes.iter().chain(fits.iter().map(|f| &f.2)) {
                if let Some(g) = self
                    .pending_messages
                    .get_mut(k)
                    .or_else(|| self.flushed_groups.get_mut(k))
                {
                    g.conflict = true
                }
            }
        }
        let name = fits.first().map(|f| f.2.clone()).unwrap_or_else(id);
        if let Some(mut g) = self.flushed_groups.remove(&name) {
            g.restoring = true;
            g.timestamp = stamp(now);
            self.pending_messages.insert(name.clone(), g);
        }
        let g = self
            .pending_messages
            .entry(name.clone())
            .or_insert_with(|| Group {
                phone: sms.phone,
                phone_name: sms.phone_name,
                date: sms.date,
                time: sms.time,
                scts_utc: sms.scts_utc,
                reference: p.reference,
                ref_type: Some(p.kind.into()),
                total_parts: p.count,
                timestamp: stamp(now),
                conflict,
                ..Group::default()
            });
        g.received_parts.insert(p.number, sms.text);
        g.original_indices.push(index);
        g.pdu_keys.insert(key.into(), true);
        if p.edge != Edge::default() {
            g.edges.insert(p.number, p.edge);
        }
        g.last_updated = stamp(now);
        if g.received_parts.len() == g.total_parts as usize {
            let msg = g.message();
            self.pending_messages.remove(&name);
            self.enqueue(msg, now);
        }
        Some(evidence)
    }
    pub fn cleanup(&mut self, now: Now) -> bool {
        let old = self.flushed_groups.len();
        self.flushed_groups.retain(|_, g| {
            g.flushed_at
                .as_deref()
                .and_then(parse)
                .is_none_or(|t| (now - t).num_hours() < 24)
        });
        old != self.flushed_groups.len()
    }

    // Missing or truncated reads do not prove that the modem released an old SMS.
    pub fn forget_absent(&mut self, seen: &HashSet<String>, now: Now) -> bool {
        let before = self.processed_pdus.len() + self.parse_failures.len();
        self.parse_failures.retain(|key, _| seen.contains(key));
        self.processed_pdus.retain(|key, t| {
            seen.contains(key) || parse(t).is_none_or(|t| now - t <= chrono::Duration::days(7))
        });
        before != self.processed_pdus.len() + self.parse_failures.len()
    }
    pub fn flush(&mut self, now: Now) -> bool {
        let due: Vec<_> = self
            .pending_messages
            .iter()
            .filter(|(_, g)| parse(&g.timestamp).is_some_and(|t| (now - t).num_seconds() >= 300))
            .map(|(k, _)| k.clone())
            .collect();
        for k in &due {
            if let Some(mut g) = self.pending_messages.remove(k) {
                self.enqueue(g.message(), now);
                g.flushed_at = Some(stamp(now));
                self.flushed_groups.insert(k.clone(), g);
            }
        }
        !due.is_empty()
    }
}
