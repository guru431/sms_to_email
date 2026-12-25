use crate::{
    config::Site,
    pdu,
    state::{Now, PendingRecord, State, iso, stamp},
    storage,
};
use anyhow::{Result, ensure};
use regex::Regex;
use serialport::{ClearBuffer, SerialPort, SerialPortType};
use std::{
    collections::HashSet,
    path::Path,
    sync::LazyLock,
    time::{Duration, Instant},
};

pub fn ports() -> Vec<(String, String, u16)> {
    serialport::available_ports()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|p| {
            if !is_com(&p.port_name) {
                return None;
            }
            let (name, vid) = if let SerialPortType::UsbPort(u) = p.port_type {
                (u.product.unwrap_or_default(), u.vid)
            } else {
                (String::new(), 0)
            };
            Some((p.port_name, name, vid))
        })
        .collect()
}
fn is_com(name: &str) -> bool {
    name.to_ascii_uppercase()
        .strip_prefix("COM")
        .is_some_and(|s| !s.is_empty() && s.bytes().all(|c| c.is_ascii_digit()))
}
fn select(pattern: &str, mut list: Vec<(String, String, u16)>) -> Option<String> {
    if is_com(pattern) {
        return list
            .into_iter()
            .find(|p| p.0.eq_ignore_ascii_case(pattern))
            .map(|p| p.0);
    }
    let re = Regex::new(&format!(
        "(?i)^{}$",
        regex::escape(pattern)
            .replace(r"\*", ".*")
            .replace(r"\?", ".")
    ))
    .ok()?;
    list.sort_by_key(|(_, name, _)| !name.to_ascii_uppercase().contains("PC UI"));
    list.iter()
        .find(|p| !p.1.is_empty() && re.is_match(&p.1))
        .or_else(|| {
            list.iter()
                .find(|p| p.2 == 0x12d1 && pattern.to_ascii_uppercase().contains("HUAWEI"))
        })
        .map(|p| p.0.clone())
}

#[derive(Default)]
pub struct Modem {
    pub state: &'static str,
    pub port: String,
    pub last_ok: String,
    pub streak: u32,
    pub probes: u32,
    pub memory: Option<(u32, u32)>,
    pub incomplete: u32,
    pub delete_errors: u32,
    pub last_delete: Option<u32>,
    pub deferred: usize,
    pub needs_sync: bool,
    pub heartbeat_error: bool,
    pub usb_actions: u32,
    pub recovery: String,
}

pub trait At {
    fn ask(&mut self, cmd: &str, seconds: u64) -> Result<String, &'static str>;
}

struct Port(Box<dyn SerialPort>);
impl At for Port {
    fn ask(&mut self, cmd: &str, seconds: u64) -> Result<String, &'static str> {
        let start = Instant::now();
        self.0
            .write_all(format!("{cmd}\r").as_bytes())
            .map_err(|_| "error")?;
        let mut bytes = vec![];
        let mut buf = [0; 4096];
        while start.elapsed() < Duration::from_secs(seconds) && bytes.len() < 2 * 1024 * 1024 {
            match self.0.read(&mut buf) {
                Ok(n) => bytes.extend(&buf[..n]),
                Err(e) if e.kind() == std::io::ErrorKind::TimedOut => continue,
                Err(_) => return Err("error"),
            }
            if !bytes.ends_with(b"\r\n") {
                continue;
            }
            let text = std::str::from_utf8(&bytes).map_err(|_| "error")?;
            let reply = if cmd == "AT+CMGF?" {
                let Some(i) = text.find("\r\n+CMGF:") else {
                    continue;
                };
                &text[i..]
            } else {
                text
            };
            if reply.lines().any(|l| {
                l == "ERROR" || l.starts_with("+CMS ERROR:") || l.starts_with("+CME ERROR:")
            }) {
                return Err("rejected");
            }
            if reply.contains("\r\nOK\r\n") {
                return Ok(reply.into());
            }
        }
        Err(if bytes.is_empty() {
            "silent"
        } else {
            "incomplete"
        })
    }
}

struct Entry {
    index: u32,
    raw: String,
    bytes: Vec<u8>,
    complete: bool,
}

fn list(reply: &str) -> Option<Vec<Entry>> {
    if !reply.contains("\r\nOK\r\n") {
        return None;
    }
    static HEADER: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^\+CMGL:[ \t]*([0-9]+),[0-9]+,[^,\r\n]*,([0-9]+)[ \t]*$").unwrap()
    });
    let mut entries = vec![];
    let mut slots = HashSet::new();
    let mut lines = reply.split('\n').map(|l| l.trim_end_matches('\r'));
    let mut done = false;
    let mut echo = false;
    while let Some(line) = lines.next() {
        if line.trim().is_empty()
            || line == "RING"
            || [
                "+CMTI:",
                "^RSSI:",
                "^MODE:",
                "^BOOT:",
                "^DSFLOWRPT:",
                "^SRVST:",
                "^SIMST:",
            ]
            .iter()
            .any(|s| line.starts_with(s))
        {
            continue;
        }
        if done {
            return None;
        }
        if line == "OK" {
            done = true;
            continue;
        }
        if line == "AT+CMGL=4" && !echo && entries.is_empty() {
            echo = true;
            continue;
        }
        let cap = HEADER.captures(line)?;
        let index = cap[1].parse().ok()?;
        if !slots.insert(index) {
            return None;
        }
        let len: usize = cap[2].parse().ok()?;
        let raw = lines.next()?.trim_end_matches([' ', '\t']).to_string();
        let bytes = hex::decode(&raw).ok()?;
        let complete =
            len > 0 && bytes.len().checked_sub(1 + *bytes.first()? as usize) == Some(len);
        entries.push(Entry {
            index,
            raw,
            bytes,
            complete,
        });
    }
    done.then_some(entries)
}

fn journal(root: &Path, r: &PendingRecord, stage: &str, now: Now) -> Result<()> {
    let key = pdu::key(&r.pdu);
    let raw = if matches!(stage, "read" | "quarantined" | "parse-failed" | "truncated") {
        &r.pdu
    } else {
        ""
    };
    let evidence = if stage == "read" {
        r.evidence
            .as_ref()
            .map(ToString::to_string)
            .unwrap_or_default()
    } else {
        String::new()
    };
    storage::append_log(
        root,
        "_pdu_journal.txt",
        &format!(
            "{}\t{stage}\t{}\t{}\t{raw}\t\t{}\t{evidence}\t{key}",
            iso(now),
            r.index,
            crate::VERSION,
            r.pass
        ),
        now,
    )
}

pub fn flush_journal(root: &Path, s: &mut State, now: Now) -> bool {
    let before = s.pending_journal.len();
    s.pending_journal.retain(|_, r| {
        if journal(root, r, "read", now).is_err() {
            return true;
        }
        if matches!(r.stage.as_str(), "queued" | "multipart") {
            let _ = journal(root, r, &r.stage, now);
        }
        let _ = journal(root, r, "state-saved", now);
        false
    });
    before != s.pending_journal.len()
}

impl Modem {
    pub fn poll(&mut self, root: &Path, pattern: &str, s: &mut State, site: &Site) -> Result<()> {
        self.port = select(pattern, ports()).unwrap_or_default();
        let now = chrono::Utc::now();
        let result = if self.port.is_empty() {
            "missing"
        } else if let Ok(mut port) = serialport::new(&self.port, 9600)
            .timeout(Duration::from_millis(150))
            .open()
        {
            if port.write_data_terminal_ready(true).is_err()
                || port.clear(ClearBuffer::Input).is_err()
            {
                "open-failed"
            } else {
                self.pass(&mut Port(port), root, s, site, now)?
            }
        } else {
            "open-failed"
        };
        if result != self.state {
            storage::log(root, &format!("Модем {} • {result}", self.port), now)
        }
        self.state = result;
        if result == "ok" {
            self.streak = 0;
            self.last_ok = stamp(now)
        } else {
            self.streak = self.streak.saturating_add(1);
            if s.flush(now) {
                s.save(root, now)?
            }
        }
        Ok(())
    }

    pub fn pass(
        &mut self,
        port: &mut impl At,
        root: &Path,
        s: &mut State,
        site: &Site,
        now: Now,
    ) -> Result<&'static str> {
        // Leave sync enabled after any early return. A stale OK alone cannot satisfy CMGF?.
        let sync = std::mem::replace(&mut self.needs_sync, true);
        if sync {
            self.probes += 1;
            let Ok(r) = port.ask("AT+CMGF?", 2) else {
                return Ok("error");
            };
            if !r
                .lines()
                .any(|l| matches!(l.trim(), "+CMGF: 0" | "+CMGF: 1" | "+CMGF:0" | "+CMGF:1"))
            {
                return Ok("error");
            }
        }
        for cmd in ["AT", "AT^CURC=0", r#"AT+CPMS="ME","ME","ME""#, "AT+CMGF=0"] {
            match port.ask(cmd, 2) {
                Ok(r) => {
                    if cmd.starts_with("AT+CPMS") {
                        self.memory = r.split_once("+CPMS:").and_then(|(_, v)| {
                            let mut nums = v.trim().split(',');
                            Some((nums.next()?.parse().ok()?, nums.next()?.parse().ok()?))
                        });
                    }
                }
                Err("rejected") if cmd == "AT^CURC=0" => (),
                Err(_) => return Ok("error"),
            }
        }
        let reply = match port.ask("AT+CMGL=4", 10) {
            Ok(reply) => reply,
            Err("rejected") => return Ok("error"),
            Err(e) => return Ok(e),
        };
        let Some(entries) = list(&reply) else {
            return Ok("error");
        };
        self.needs_sync = false;
        self.incomplete = 0;
        self.deferred = 0;
        self.heartbeat_error = storage::atomic(
            &root.join("check/_sms_work.txt"),
            format!("{}\r\n", iso(now)).as_bytes(),
            None,
        )
        .is_err();
        let pass = uuid::Uuid::new_v4().simple().to_string();
        let mut failed = HashSet::new();
        let mut seen = HashSet::new();
        let mut delete = vec![];
        let mut next = s.clone();
        let mut dirty = false;
        for e in &entries {
            let key = pdu::key(&e.raw);
            let mut r = PendingRecord {
                pass: pass.clone(),
                pdu: e.raw.clone(),
                index: e.index,
                stage: String::new(),
                evidence: None,
            };
            if !e.complete {
                self.incomplete += 1;
                let _ = journal(root, &r, "truncated", now);
                continue;
            }
            dirty = true;
            seen.insert(key.clone());
            if next.processed_pdus.contains_key(&key) {
                let _ = journal(root, &r, "reread", now);
            } else if let Some((sms, part)) = pdu::decode(&e.bytes, site) {
                let count = next.outbox.len();
                r.evidence = next.accept(sms, part, e.index, &key, now);
                r.stage = if next.outbox.len() > count {
                    "queued"
                } else {
                    "multipart"
                }
                .into();
                if journal(root, &r, "read", now).is_err() {
                    next.pending_journal.insert(key.clone(), r.clone());
                } else {
                    let _ = journal(root, &r, &r.stage, now);
                }
            } else {
                if !failed.insert(key.clone()) {
                    continue;
                }
                let attempts = next.parse_failures.entry(key.clone()).or_default();
                *attempts = attempts.saturating_add(1);
                let _ = journal(root, &r, "parse-failed", now);
                if *attempts < 3 || journal(root, &r, "quarantined", now).is_err() {
                    continue;
                }
                next.marks.last_quarantine_at = stamp(now);
                storage::log(root, "Неразобранный PDU сохранён в карантине", now);
            }
            next.parse_failures.remove(&key);
            next.processed_pdus.insert(key, stamp(now));
            delete.push(r);
        }
        if self.incomplete == 0 {
            dirty |= next.forget_absent(&seen, now);
        }
        dirty |= next.flush(now);
        // Only this pass owns these indices. Never carry a delete plan across port opens.
        if dirty {
            let saved = next.save(root, now);
            for record in &delete {
                let stage = if saved.is_ok() {
                    "state-saved"
                } else {
                    "state-save-failed"
                };
                let _ = journal(root, record, stage, now);
            }
            saved?;
            *s = next
        }
        ensure!(delete.is_empty() || dirty, "Нет сохранённого состояния");
        let start = Instant::now();
        let mut errors = false;
        // A single unresponsive slot must not starve the rest of the SIM.
        delete.sort_by_key(|r| (Some(r.index) <= self.last_delete, r.index));
        for (i, r) in delete.iter().enumerate() {
            let left = 15u64.saturating_sub(start.elapsed().as_secs());
            if left == 0 || self.needs_sync {
                self.deferred = delete.len() - i;
                break;
            }
            self.last_delete = Some(r.index);
            let _ = journal(root, r, "delete-requested", now);
            let stage = match port.ask(&format!("AT+CMGD={}", r.index), left.min(5)) {
                Ok(_) => "deleted",
                Err("rejected") => "delete-rejected",
                Err(_) => {
                    self.needs_sync = true;
                    "delete-unconfirmed"
                }
            };
            errors |= stage != "deleted";
            let _ = journal(root, r, stage, now);
        }
        self.delete_errors = if errors {
            self.delete_errors.saturating_add(1)
        } else {
            0
        };
        Ok("ok")
    }
}
