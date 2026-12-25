use super::*;
use config::{Config, Site};
use modem::{At, Modem};
use serde_json::json;
use state::{Now, State, parse, stamp};
use std::{fs, path::Path};
use tempfile::{TempDir, tempdir};

#[test]
#[ignore = "requires Windows PowerShell 5.1"]
fn legacy_maintenance_can_read_rust_state_and_journal() {
    let temp = copy();
    let root = temp.path();
    let site = Site::default();
    let cfg = cfg();
    let mut s = State::default();
    Fake::with(&entry(5, ALFA)).pass(root, &mut s).unwrap();
    notify::queue(&mut s, &cfg, &site, now());
    notify::deliver(root, &mut s, &cfg, now, |_, _, _| Ok(())).unwrap();
    Fake::with(&entry(7, &encoded(&[65], Some(1))))
        .pass(root, &mut s)
        .unwrap();
    Fake::with(&entry(9, &sms("Test")))
        .pass(root, &mut s)
        .unwrap();
    notify::queue(&mut s, &cfg, &site, now());
    s.save(root, now()).unwrap();
    let exe = Path::new(&std::env::var_os("SystemRoot").unwrap())
        .join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
    let result=std::process::Command::new(exe)
        .env("SMS_FIXTURE",root).env("SMS_SCRIPT",Path::new(env!("CARGO_MANIFEST_DIR")).join("sms.ps1"))
        .env("SMS_TEST_HASH",pdu::key(ALFA))
        .args(["-NoProfile","-NonInteractive","-ExecutionPolicy","Bypass","-Command",r#"
            $ErrorActionPreference = 'Stop'
            . $env:SMS_SCRIPT -DataRoot $env:SMS_FIXTURE
            $saved = Read-GatewayStateFile $pendingPath
            if ($saved.Outbox.Count -ne 2 -or $saved.PendingMessages.Count -ne 1 -or
                $saved.Notifications.Count -ne 1 -or $saved.NotificationHistory.Count -ne 1) { throw 'Counts' }
            $history = Get-PduHistory $env:SMS_TEST_HASH
            if ($history.LastDeleteResult -ne 'confirmed' -or 'state-saved' -notin $history.Observations.Stage) { throw 'Journal' }
            Import-State -data $saved
            [IO.File]::WriteAllText($pendingPath, (Export-State), [Text.Encoding]::UTF8)
        "#]).output().unwrap();
    assert!(
        result.status.success(),
        "{}",
        String::from_utf8_lossy(&result.stderr)
    );
    let restored = State::load(root).unwrap();
    assert_eq!(restored.pending_messages.len(), 1);
    assert_eq!(restored.notifications.len(), 1);
    assert_eq!(restored.notification_history.len(), 1);
}

pub(super) fn now() -> Now {
    parse("2026-01-02T11:22:35Z").unwrap()
}
fn copy() -> TempDir {
    let t = tempdir().unwrap();
    let _guard = storage::lock(t.path()).unwrap();
    storage::prepare(t.path(), &Site::default()).unwrap();
    t
}
fn cfg() -> Config {
    Config::parse(&json!({"modemFriendlyName":"COM65535","email":"a@example.net","mail_srv":"smtp.example.net",
        "login":"test","pass":"test","mail_port":"587","telegram_bot_token":"test","telegram_chat_id":-2,
        "notification_rules":[{"sender":"Sberbank","text_pattern":"код|Зачисление","priority":4,"ttl_seconds":90}]})).unwrap()
}
// Synthetic fixtures also exercised by Pester.
pub(super) const ALFA: &str = "07912120550521F30412D0C196B03E4FBBCBF3390000621020112233004DD0F79C5E87A7D96F50AC0683C15C3018683E4697E920150C068B81DE74D0F3F904898AD86013CA2C8A40F331BA4C07A9603098CC057ACEE961FA7B0D92DD6030980B0603";
fn encoded(units: &[u16], part: Option<u8>) -> String {
    let mut b = hex::decode("0000038109F0000862102011223300").unwrap();
    let mut data = vec![];
    if let Some(n) = part {
        b[1] = 0x40;
        data.extend([6, 8, 4, 0xab, 0xcd, 2, n])
    }
    data.extend(units.iter().flat_map(|u| u.to_be_bytes()));
    b.push(data.len() as u8);
    b.extend(data);
    hex::encode_upper(b)
}
fn sms(text: &str) -> String {
    encoded(&text.encode_utf16().collect::<Vec<_>>(), None)
}
pub(super) fn entry(index: u32, pdu: &str) -> String {
    let size = pdu.len() / 2 - 1 - usize::from_str_radix(&pdu[..2], 16).unwrap();
    format!("+CMGL: {index},0,,{size}\r\n{pdu}\r\n")
}
#[derive(Default)]
pub(super) struct Fake {
    list: String,
    commands: Vec<String>,
    timeout: bool,
    deleted: Vec<u32>,
}
impl Fake {
    pub(super) fn with(rows: &str) -> Self {
        Self {
            list: format!("AT+CMGL=4\r\r\n{rows}\r\nOK\r\n"),
            ..Self::default()
        }
    }
    pub(super) fn pass(&mut self, root: &Path, s: &mut State) -> anyhow::Result<&'static str> {
        Modem::default().pass(self, root, s, &Site::default(), now())
    }
}
impl At for Fake {
    fn ask(&mut self, cmd: &str, _: u64) -> Result<String, &'static str> {
        self.commands.push(cmd.into());
        if let Some(n) = cmd.strip_prefix("AT+CMGD=") {
            self.deleted.push(n.parse().unwrap());
            if self.timeout {
                return Err("silent");
            }
        }
        Ok(match cmd {
            "AT+CMGL=4" => self.list.clone(),
            "AT+CMGF?" => "\r\n+CMGF: 0\r\nOK\r\n".into(),
            _ => "\r\nOK\r\n".into(),
        })
    }
}

#[test]
fn gsm_ucs2_and_sender_trust() {
    let decode = |hex: &str| pdu::decode(&hex::decode(hex).unwrap(), &Site::default());
    let (a, _) = decode(ALFA).unwrap();
    assert_eq!(a.phone_name, "Alfa-Bank");
    assert_eq!(a.date, "2026.01.02");
    assert_eq!(a.time, "11:22:33");
    assert_eq!(
        a.text,
        r#"Postupilo 15000.00 schet *0001 ot OOO "EXAMPLE" schet *0002. Ostatok 27000.00"#
    );
    let s = sms("Тест 🚀");
    let (m, _) = decode(&s).unwrap();
    assert_eq!(m.phone_name, "Sberbank");
    assert_eq!(m.text, "Тест 🚀");
    assert_eq!(
        decode(&s.replacen("0381", "0301", 1)).unwrap().0.phone_name,
        "UNVERIFIED:900"
    );
    assert_eq!(
        decode(&s.replace("223300", "223321"))
            .unwrap()
            .0
            .scts_utc
            .as_deref(),
        Some("2026-01-02T08:22:33Z")
    );
    assert!(decode(&s.replace("223300", "2233ff")).is_none());
    assert!(decode(&s[..s.len() - 2]).is_none());
    assert!(decode(&encoded(&[0xdc00], None)).is_none());
    let (m,p)=decode("07912120550521F34412D0C196B03E4FBBCBF33900006210201122330043050003B10201A6F0F43CEC7E83643518CC058381E66374990E52C160B01808FE82839C6F57EC062AE2C36D38BB0C8287F3EDB29B0E72BFE9E97119").unwrap();
    assert!(m.text.starts_with("Spisano 2500.00"));
    assert_eq!(p.unwrap().reference, 0xb1);
}

#[test]
fn refuses_unsafe_or_incomplete_list() {
    let t = copy();
    let mut s = State::default();
    let e = entry(3, ALFA);
    for list in [
        format!("{e}{e}"),
        e.replace("\r\n", "\r\nRING\r\n"),
        format!("{e}BAD\r\n"),
    ] {
        let mut f = Fake::with(&list);
        assert_eq!(f.pass(t.path(), &mut s).unwrap(), "error");
        assert!(f.deleted.is_empty());
    }
    let mut f = Fake {
        list: e.clone(),
        ..Fake::default()
    };
    assert_eq!(f.pass(t.path(), &mut s).unwrap(), "error");
    assert!(!t.path().join("check/_sms_work.txt").exists());
    let mut f = Fake::with(&e.replace(ALFA, &ALFA[..ALFA.len() - 2]));
    for _ in 0..4 {
        f.pass(t.path(), &mut s).unwrap();
    }
    assert!(f.deleted.is_empty() && s.parse_failures.is_empty() && s.outbox.is_empty());
}

#[test]
fn failed_commit_leaves_sim_and_state_intact() {
    let t = copy();
    let mut s = State::default();
    fs::create_dir(t.path().join("check/parts.json")).unwrap();
    let mut f = Fake::with(&entry(4, ALFA));
    assert!(f.pass(t.path(), &mut s).is_err());
    assert!(f.deleted.is_empty() && s.outbox.is_empty() && s.processed_pdus.is_empty());
}

#[test]
fn reread_after_timeout_requires_sync_and_a_new_slot() {
    let t = copy();
    let mut s = State::default();
    let mut modem = Modem::default();
    let mut f = Fake::with(&(entry(4, ALFA) + &entry(7, &sms("Test"))));
    f.timeout = true;
    modem
        .pass(&mut f, t.path(), &mut s, &Site::default(), now())
        .unwrap();
    assert_eq!(f.deleted, [4]);
    assert_eq!(modem.deferred, 1);
    let mut s = State::load(t.path()).unwrap();
    let mut f = Fake::with(&entry(9, ALFA));
    modem
        .pass(&mut f, t.path(), &mut s, &Site::default(), now())
        .unwrap();
    assert_eq!(f.commands[0], "AT+CMGF?");
    assert_eq!(f.deleted, [9]);
    assert_eq!(s.outbox.len(), 2);
    assert!(t.path().join("check/parts.json.bak").is_file());
    assert_eq!(
        fs::read_to_string(t.path().join("check/_sms_work.txt"))
            .unwrap()
            .trim(),
        state::iso(now())
    );
}

#[test]
fn outage_and_truncated_reads_do_not_expire_a_message_still_on_the_sim() {
    let t = copy();
    let mut s = State::default();
    let site = Site::default();
    let mut modem = Modem::default();
    let mut original = Fake::with(&entry(5, ALFA));
    original.timeout = true;
    modem
        .pass(&mut original, t.path(), &mut s, &site, now())
        .unwrap();
    let later = now() + chrono::Duration::days(8);
    s.cleanup(later);
    let mut broken = Fake::with(&entry(5, ALFA).replace(ALFA, &ALFA[..ALFA.len() - 2]));
    modem
        .pass(&mut broken, t.path(), &mut s, &site, later)
        .unwrap();
    assert_eq!(s.processed_pdus.len(), 1);
    let mut reread = Fake::with(&(entry(5, ALFA) + &entry(6, &sms("Test"))));
    modem
        .pass(&mut reread, t.path(), &mut s, &site, later)
        .unwrap();
    assert_eq!(reread.deleted, [6, 5]);
    assert_eq!(s.outbox.len(), 2);
    modem
        .pass(
            &mut Fake::with(""),
            t.path(),
            &mut s,
            &site,
            later + chrono::Duration::days(8),
        )
        .unwrap();
    assert!(s.processed_pdus.is_empty());
}

#[test]
fn quarantine_requires_three_passes_and_a_durable_raw_record() {
    let t = copy();
    let mut s = State::default();
    let invalid = "0001FFFF";
    let log = t.path().join("log/_pdu_journal.txt");
    fs::create_dir(&log).unwrap();
    let mut f = Fake::with(&(entry(1, invalid) + &entry(2, invalid) + &entry(3, ALFA)));
    f.pass(t.path(), &mut s).unwrap();
    assert_eq!(s.parse_failures[&pdu::key(invalid)], 1);
    assert_eq!(f.deleted, [3]);
    assert_eq!(State::load(t.path()).unwrap().pending_journal.len(), 1);
    let mut f = Fake::with(&entry(8, invalid));
    for _ in 0..2 {
        f.pass(t.path(), &mut s).unwrap();
    }
    assert!(f.deleted.is_empty());
    fs::remove_dir(&log).unwrap();
    assert!(modem::flush_journal(t.path(), &mut s, now()));
    f.pass(t.path(), &mut s).unwrap();
    assert_eq!(f.deleted, [8]);
    let data = fs::read_to_string(log).unwrap();
    assert!(
        data.contains(ALFA)
            && data
                .lines()
                .any(|r| r.contains("\tquarantined\t") && r.contains(invalid))
    );
}

#[test]
fn split_surrogate_survives_timeout_restart_and_late_delivery() {
    let t = copy();
    let mut s = State::default();
    let a = encoded(&[65, 32, 0xd83d], Some(1));
    let b = encoded(&[0xde80, 66], Some(2));
    Fake::with(&entry(2, &a)).pass(t.path(), &mut s).unwrap();
    assert!(s.outbox.is_empty() && s.pending_messages.len() == 1);
    let mut s = State::load(t.path()).unwrap();
    let later = now() + chrono::Duration::minutes(5);
    assert!(s.flush(later));
    s.save(t.path(), later).unwrap();
    let mut s = State::load(t.path()).unwrap();
    assert!(s.outbox[0].sms.incomplete());
    Modem::default()
        .pass(
            &mut Fake::with(&entry(5, &b)),
            t.path(),
            &mut s,
            &Site::default(),
            later,
        )
        .unwrap();
    let m = &s.outbox[1].sms;
    assert!(!m.incomplete());
    assert_eq!(m.text, "A 🚀B");
    assert!(s.pending_messages.is_empty() && s.flushed_groups.is_empty());
}

#[test]
fn lock_and_corrupt_state_prevent_another_writer() {
    let t = copy();
    let root = t.path();
    let guard = storage::lock(root).unwrap();
    assert!(storage::lock(root).is_err());
    drop(guard);
    fs::write(root.join("check/parts.json.bak"), b"{}").unwrap();
    assert!(State::load(root).is_err());
    fs::write(
        root.join("check/parts.json"),
        br#"{"PendingMessages":{},"Outbox":[]}"#,
    )
    .unwrap();
    assert!(State::load(root).is_err());
}

#[test]
fn partial_telegram_delivery_restarts_without_repeating_confirmations() {
    let t = copy();
    let cfg = cfg();
    let site = Site::default();
    let mut s = State::default();
    let mut msg = pdu::decode(&hex::decode(ALFA).unwrap(), &site).unwrap().0;
    msg.event_id = "test".into();
    msg.text = "Ж&".repeat(900);
    s.enqueue(msg, now());
    notify::queue(&mut s, &cfg, &site, now());
    let mut order = vec![];
    notify::deliver(t.path(), &mut s, &cfg, now, |_, piece, _| {
        order.push(piece);
        if piece == Some(1) {
            Err(("limited", Some(60)))
        } else {
            Ok(())
        }
    })
    .unwrap();
    assert_eq!(order, vec![Some(0), Some(1), None]);
    let mut s = State::load(t.path()).unwrap();
    let j = &s.notifications[0];
    assert_eq!(j.email.state, "sent");
    assert_eq!(j.telegram.attempts, 0);
    assert_eq!(j.telegram.rate_limits, 1);
    assert!(j.telegram.chunks[0].sent);
    let later = now() + chrono::Duration::minutes(1);
    notify::deliver(
        t.path(),
        &mut s,
        &cfg,
        || later,
        |_, piece, _| {
            assert_eq!(piece, Some(1));
            Ok(())
        },
    )
    .unwrap();
    let s = State::load(t.path()).unwrap();
    assert!(s.notifications.is_empty());
    assert_eq!(s.notification_history[0]["Telegram"]["ConfirmedChunks"], 2);
}

#[test]
fn expired_code_removed_payment_has_no_ttl() {
    let t = copy();
    let mut s = State::default();
    let cfg = cfg();
    let site = Site::default();
    for text in ["код 1234", "Зачисление 50р Баланс: 500р"] {
        Fake::with(&entry(4, &sms(text)))
            .pass(t.path(), &mut s)
            .unwrap();
    }
    notify::queue(&mut s, &cfg, &site, now());
    assert_eq!(s.notifications.len(), 2);
    let later = now() + chrono::Duration::seconds(91);
    notify::deliver(
        t.path(),
        &mut s,
        &cfg,
        || later,
        |j, _, _| {
            assert_eq!(j.priority, 0);
            assert!(j.email.expires_at.is_empty());
            Ok(())
        },
    )
    .unwrap();
    let s = State::load(t.path()).unwrap();
    assert_eq!(s.failed_notifications.len(), 1);
    let expired = &s.failed_notifications[0];
    assert!(
        expired.summary_only && expired.messages.is_empty() && expired.telegram.chunks.is_empty()
    );
    assert_eq!(expired.email.state, "expired");
}

#[test]
fn tsv_handles_utf16_torn_tail_and_deduplication() {
    let t = copy();
    let path = t.path().join("archive/_sms_archive.txt");
    let mut b = vec![0xff, 0xfe];
    b.extend("previous\r\nbad".encode_utf16().flat_map(u16::to_le_bytes));
    b.push(21);
    fs::write(&path, &b).unwrap();
    let m = pdu::decode(&hex::decode(ALFA).unwrap(), &Site::default())
        .unwrap()
        .0;
    for _ in 0..2 {
        storage::archive(t.path(), &m, now()).unwrap()
    }
    let bytes = fs::read(path).unwrap();
    let decoded = String::from_utf16(
        &bytes[2..]
            .as_chunks::<2>()
            .0
            .iter()
            .copied()
            .map(u16::from_le_bytes)
            .collect::<Vec<_>>(),
    )
    .unwrap();
    assert_eq!(decoded.lines().count(), 2);
    assert!(decoded.contains("\t\"Alfa-Bank\"\t"));
    let bak = fs::read_dir(t.path().join("check/backups"))
        .unwrap()
        .next()
        .unwrap()
        .unwrap();
    assert_eq!(fs::read(bak.path()).unwrap(), b);
}

#[test]
fn config_preserves_rules_and_detects_concurrent_changes() {
    let t = copy();
    let v = config::defaults();
    let mut change = v.clone();
    change["extension"] = json!(true);
    gateway::settings_save(t.path(), &v, &change).unwrap();
    assert!(gateway::settings_save(t.path(), &v, &v).is_err());
    assert_eq!(config::load(t.path()).unwrap(), change);
    assert!(gateway::diagnose(t.path()).is_ok());
    fs::write(
        t.path().join("site.json"),
        r#"{"phone_aliases":{"someone":"Sberbank"}}"#,
    )
    .unwrap();
    assert!(Site::load(t.path()).is_err());
}

#[test]
fn retry_keeps_declined_mail_and_sent_telegram_disabled() {
    let t = copy();
    let mut s = State::default();
    let cfg = cfg();
    Fake::with(&entry(4, ALFA)).pass(t.path(), &mut s).unwrap();
    notify::queue(&mut s, &cfg, &Site::default(), now());
    let mut j = s.notifications.pop().unwrap();
    j.email.state = "failed".into();
    j.telegram.state = "sent".into();
    let mut old = j.clone();
    old.id = "old".into();
    old.created = "2026-11-07 10:00:00".into();
    j.created = stamp(now());
    s.failed_notifications = vec![old, j];
    s.save(t.path(), now()).unwrap();
    let mut s = State::load(t.path()).unwrap();
    let file = t.path().join("check/retry-notify");
    fs::write(&file, r#"{"Channels":["Email"]}"#).unwrap();
    notify::retry(t.path(), &mut s, &cfg, now()).unwrap();
    assert_eq!(s.notifications.len(), 1);
    assert_eq!(s.notifications[0].telegram.state, "sent");
    assert_eq!(s.failed_notifications[0].email.state, "declined");
    assert!(!file.exists());
}

#[test]
fn legacy_state_preserves_unfinished_parts() {
    let t = copy();
    let file = t.path().join("check/parts.json");
    let local = stamp(now() - chrono::Duration::seconds(2));
    let g = json!({"Phone":"900","PhoneName":"Sberbank","Date":local[..10].replace('-',".").to_string(),"Time":&local[11..],
        "TotalParts":2,"ReceivedParts":{"1":"Test "},"LastUpdated":stamp(now()),"Timestamp":stamp(now())});
    fs::write(
        &file,
        json!({"PendingMessages":{"900_43981":g},"LastUpdate":stamp(now())}).to_string(),
    )
    .unwrap();
    let mut s = State::load(t.path()).unwrap();
    Fake::with(&entry(5, &encoded(&[66], Some(2))))
        .pass(t.path(), &mut s)
        .unwrap();
    assert_eq!(State::load(t.path()).unwrap().outbox[0].sms.text, "Test B");
    let mut partial: serde_json::Value = storage::json_file(&file).unwrap();
    partial.as_object_mut().unwrap().remove("Notifications");
    fs::write(file, partial.to_string()).unwrap();
    assert!(State::load(t.path()).is_err());
}
