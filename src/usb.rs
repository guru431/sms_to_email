//! Optional, explicitly enabled recovery for the USB branch of the selected HUAWEI.
use crate::{
    modem::Modem,
    state::{Now, State, stamp},
    storage,
};
use anyhow::Result;
use serde_json::{Value, json};
use std::{
    ffi::OsString,
    os::windows::{ffi::OsStringExt, process::CommandExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};
use windows_sys::{
    Win32::{
        Devices::DeviceAndDriverInstallation::*,
        System::{SystemInformation::GetSystemDirectoryW, Threading::CREATE_NO_WINDOW},
    },
    core::w,
};
use winreg::{RegKey, enums::HKEY_LOCAL_MACHINE};

fn device_id(node: u32) -> Option<String> {
    let mut buf = [0u16; 256];
    if unsafe { CM_Get_Device_IDW(node, buf.as_mut_ptr(), buf.len() as u32, 0) } != CR_SUCCESS {
        return None;
    }
    Some(String::from_utf16_lossy(
        &buf[..buf.iter().position(|v| *v == 0)?],
    ))
}

fn topology(port: &str, now: Now) -> Option<Value> {
    let mut size = 0;
    let flags = CM_GETIDLIST_FILTER_ENUMERATOR | CM_GETIDLIST_FILTER_PRESENT;
    if unsafe { CM_Get_Device_ID_List_SizeW(&mut size, w!("USB"), flags) } != CR_SUCCESS {
        return None;
    }
    let mut ids = vec![0u16; size as usize];
    if unsafe { CM_Get_Device_ID_ListW(w!("USB"), ids.as_mut_ptr(), size, flags) } != CR_SUCCESS {
        return None;
    }
    for words in ids.split(|v| *v == 0) {
        let key = String::from_utf16_lossy(words);
        if !key.starts_with(r"USB\VID_12D1&") {
            continue;
        }
        let Ok(params) = RegKey::predef(HKEY_LOCAL_MACHINE).open_subkey(format!(
            r"SYSTEM\CurrentControlSet\Enum\{key}\Device Parameters"
        )) else {
            continue;
        };
        if !params
            .get_value::<String, _>("PortName")
            .is_ok_and(|v| v.eq_ignore_ascii_case(port))
        {
            continue;
        }
        let mut node = 0;
        let mut id = words.to_vec();
        id.push(0);
        if unsafe { CM_Locate_DevNodeW(&mut node, id.as_ptr(), 0) } != CR_SUCCESS {
            return None;
        }
        for _ in 0..8 {
            let device = device_id(node)?;
            let mut parent = 0;
            if unsafe { CM_Get_Parent(&mut parent, node, 0) } != CR_SUCCESS {
                return None;
            }
            if device.starts_with(r"USB\VID_12D1&") && !device.contains("&MI_") {
                let hub = device_id(parent)?;
                if !hub.starts_with(r"USB\") {
                    return None;
                }
                let mut siblings = vec![];
                let mut child = 0;
                if unsafe { CM_Get_Child(&mut child, parent, 0) } == CR_SUCCESS {
                    loop {
                        let sibling = device_id(child)?;
                        if sibling != device {
                            siblings.push(sibling)
                        }
                        let prev = child;
                        if unsafe { CM_Get_Sibling(&mut child, prev, 0) } != CR_SUCCESS {
                            break;
                        }
                    }
                }
                return Some(
                    json!({"Device":device,"Hub":hub,"Siblings":siblings,"SeenAt":stamp(now)}),
                );
            }
            node = parent;
        }
    }
    None
}

pub fn remember(root: &Path, port: &str, s: &mut State, now: Now) -> Result<()> {
    // Do not reuse the previous branch after a different device takes this port.
    let value = topology(port, now).unwrap_or_default();
    if s.extra.get("ModemTopology") != Some(&value) {
        s.extra.insert("ModemTopology".into(), value);
        s.save(root, now)?;
    }
    Ok(())
}

fn action(streak: u32, visible: bool, topo: Option<&Value>) -> Option<Vec<&str>> {
    match streak % 240 {
        4 => Some(vec!["/scan-devices"]),
        step @ (8 | 12) => {
            let t = topo?;
            let device = t["Device"].as_str()?;
            let hub = t["Hub"].as_str()?;
            if !regex::Regex::new(r"^USB\\VID_12D1&[A-Z0-9_&.-]+\\[A-Z0-9_&.-]+$")
                .ok()?
                .is_match(device)
                || !regex::Regex::new(
                    r"^USB\\(?:VID_[0-9A-F]{4}&[A-Z0-9_&.-]+|ROOT_HUB[A-Z0-9_]*)\\[A-Z0-9_&.-]+$",
                )
                .ok()?
                .is_match(hub)
            {
                return None;
            }
            if step == 8 && !visible {
                return None;
            }
            Some(vec![
                "/restart-device",
                if step == 8 { device } else { hub },
            ])
        }
        _ => None,
    }
}

fn run(args: &[&str]) -> std::io::Result<bool> {
    let mut dir = [0u16; 512];
    let len = unsafe { GetSystemDirectoryW(dir.as_mut_ptr(), dir.len() as u32) } as usize;
    if len == 0 || len >= dir.len() {
        return Ok(false);
    }
    let exe = PathBuf::from(OsString::from_wide(&dir[..len])).join("pnputil.exe");
    let mut child = Command::new(exe)
        .args(args)
        .creation_flags(CREATE_NO_WINDOW)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .stdin(Stdio::null())
        .spawn()?;
    let start = Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            return Ok(status.success());
        }
        if start.elapsed() >= Duration::from_secs(20) {
            child.kill()?;
            child.wait()?;
            return Ok(false);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

pub fn recover(root: &Path, m: &mut Modem, s: &State, now: Now) -> bool {
    let topo = s.extra.get("ModemTopology");
    let Some(args) = action(m.streak, !m.port.is_empty(), topo) else {
        return false;
    };
    if m.streak % 240 == 12
        && let Some(t) = topo
    {
        storage::log(
            root,
            &format!("USB • соседние устройства {}", t["Siblings"]),
            now,
        )
    }
    m.usb_actions += 1;
    let ok = run(&args).unwrap_or_default();
    m.recovery = format!(
        "{} • {} • {}",
        stamp(now),
        args.join(" "),
        if ok { "OK" } else { "ошибка" }
    );
    storage::log(root, &m.recovery, now);
    true
}

#[test]
fn only_known_huawei_branch_can_be_restarted() {
    let valid = json!({"Device":r"USB\VID_12D1&PID_1234\1","Hub":r"USB\ROOT_HUB30\2"});
    assert!(action(12, false, None).is_none());
    assert!(action(8, false, Some(&valid)).is_none());
    assert_eq!(action(8, true, Some(&valid)).unwrap()[1], valid["Device"]);
    assert_eq!(action(252, false, Some(&valid)).unwrap()[1], valid["Hub"]);
    let mut bad = valid;
    bad["Device"] = json!(r"USB\VID_9999&PID_1234\1");
    assert!(action(12, false, Some(&bad)).is_none());
}
