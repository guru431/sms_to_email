use crate::{
    config::Site,
    state::{Now, Sms, id, iso},
};
use anyhow::{Context, Result, ensure};
use serde::de::DeserializeOwned;
use std::{
    fs::{self, File, OpenOptions},
    io::Write,
    os::windows::{ffi::OsStrExt, fs::OpenOptionsExt},
    path::Path,
};
use windows_sys::Win32::Storage::FileSystem::ReplaceFileW;

pub fn json_file<T: DeserializeOwned>(path: &Path) -> Result<T> {
    let bytes = fs::read(path)?;
    let data = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes);
    serde_json::from_slice(data).ok().with_context(|| {
        format!(
            "Проверьте формат {}",
            path.file_name().unwrap_or_default().to_string_lossy()
        )
    })
}

pub fn lock(root: &Path) -> Result<File> {
    fs::create_dir_all(root.join("check"))?;
    OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .share_mode(0)
        .open(root.join("check/gateway.lock"))
        .context("Каталог занят другим шлюзом или недоступен для записи")
}

pub fn atomic(path: &Path, bytes: &[u8], backup: Option<&Path>) -> Result<()> {
    let dir = backup
        .unwrap_or(path)
        .parent()
        .context("Нет родительской папки")?;
    let temp = dir.join(format!(".{}.tmp", uuid::Uuid::new_v4().simple()));
    let mut file = File::create_new(&temp)?;
    let result = (|| -> Result<()> {
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        if path.try_exists()? {
            let wide = |p: &Path| p.as_os_str().encode_wide().chain([0]).collect::<Vec<_>>();
            let bak = backup.map(wide);
            let ok = unsafe {
                ReplaceFileW(
                    wide(path).as_ptr(),
                    wide(&temp).as_ptr(),
                    bak.as_ref().map_or(std::ptr::null(), |v| v.as_ptr()),
                    0,
                    std::ptr::null(),
                    std::ptr::null(),
                )
            };
            if ok == 0 {
                return Err(std::io::Error::last_os_error().into());
            }
        } else {
            fs::rename(&temp, path)?
        }
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

pub fn prepare(root: &Path, site: &Site) -> Result<()> {
    for d in ["archive", "log", "check/backups"] {
        fs::create_dir_all(root.join(d))?
    }
    let dir = root.join("archive");
    let index = dir.join("index.html");
    if !index.try_exists()? {
        let html = include_str!("../examples/index.html")
            .replace("ip_business_archive.html", &site.business_archive_file);
        atomic(&index, html.as_bytes(), None)?;
    }
    for (name, file) in site.banks() {
        let path = dir.join(file);
        if !path.try_exists()? {
            let html = include_str!("../examples/statement.html").replace("Выписка по SMS", name);
            let html = crate::ledger::with_ui(&html, name == site.business_bank_name);
            atomic(&path, format!("\u{feff}{html}").as_bytes(), None)?;
        }
    }
    Ok(())
}

pub fn append_log(root: &Path, name: &str, line: &str, now: Now) -> Result<()> {
    let path = root.join("log").join(name);
    if path.metadata().is_ok_and(|m| m.len() >= 32 * 1024 * 1024) {
        fs::rename(
            &path,
            path.with_file_name(format!("{name}.{}-{}", now.format("%Y%m%d%H%M%S%7f"), id())),
        )?;
    }
    let mut f = OpenOptions::new()
        .append(true)
        .create(true)
        .share_mode(1)
        .open(path)?;
    f.write_all(format!("{line}\r\n").as_bytes())?;
    f.sync_all()?;
    Ok(())
}
pub fn log(root: &Path, msg: &str, now: Now) {
    let _ = append_log(root, "_sms_log.txt", &format!("[{}] {msg}", iso(now)), now);
}

fn encode(s: &str, bom: &[u8]) -> Vec<u8> {
    if bom == b"\xff\xfe" {
        s.encode_utf16().flat_map(u16::to_le_bytes).collect()
    } else if bom == b"\xfe\xff" {
        s.encode_utf16().flat_map(u16::to_be_bytes).collect()
    } else {
        s.as_bytes().to_vec()
    }
}

pub fn archive(root: &Path, m: &Sms, now: Now) -> Result<()> {
    ensure!(m.valid(), "Недопустимая строка архива");
    let path = root.join("archive/_sms_archive.txt");
    let sender = if m.is_incomplete {
        format!(
            "{} (INCOMPLETE: {}/{})",
            m.phone_name, m.received_count, m.total_parts
        )
    } else {
        m.phone_name.clone()
    };
    let line = format!("\"{} {}\"\t\"{}\"\t\"{}\"", m.date, m.time, sender, m.text);
    let bytes = if path.try_exists()? {
        fs::read(&path)?
    } else {
        vec![]
    };
    let mut bom: &[u8] = b"";
    for b in [b"\xef\xbb\xbf".as_slice(), b"\xff\xfe", b"\xfe\xff"] {
        if bytes.starts_with(b) {
            bom = b;
            break;
        }
    }
    let width = if bom.len() == 2 { 2 } else { 1 };
    let lf = encode("\n", bom);
    let data = &bytes[bom.len()..];
    let end = data
        .chunks_exact(width)
        .rposition(|b| b == lf)
        .map_or(0, |i| (i + 1) * width);
    if end != data.len() {
        let bak = root.join(format!(
            "check/backups/_sms_archive.txt.tail-{}-{}",
            now.format("%Y%m%d-%H%M%S"),
            id()
        ));
        atomic(&path, &bytes[..bom.len() + end], Some(&bak))?;
    }
    let record = encode(&line, bom);
    let cr = encode("\r", bom);
    let mut start = 0;
    for (i, b) in data[..end].chunks_exact(width).enumerate() {
        if b == lf {
            let row = &data[start..i * width];
            if row.strip_suffix(&cr[..]).unwrap_or(row) == record {
                return Ok(());
            }
            start = (i + 1) * width;
        }
    }
    let mut f = OpenOptions::new()
        .append(true)
        .create(true)
        .share_mode(1)
        .open(path)?;
    if bytes.is_empty() {
        f.write_all(b"\xef\xbb\xbf")?
    }
    f.write_all(&record)?;
    f.write_all(&cr)?;
    f.write_all(&lf)?;
    f.sync_all()?;
    Ok(())
}
