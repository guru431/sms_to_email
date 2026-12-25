#![windows_subsystem = "windows"]

mod bank;
mod config;
mod gateway;
mod ledger;
mod modem;
mod notify;
mod pdu;
mod state;
mod storage;
mod usb;
const VERSION: &str = env!("CARGO_PKG_VERSION");
#[cfg(test)]
mod tests;
mod ui;
use anyhow::{Context, Result, bail, ensure};
use std::{env, path::PathBuf};

fn launch() -> Result<()> {
    let mut args = env::args_os().skip(1);
    let (mut tray, mut headless, mut diagnose) = (false, false, false);
    let mut dir = None;
    while let Some(a) = args.next() {
        match a.to_str() {
            Some("--tray") => tray = true,
            Some("--headless") => headless = true,
            Some("--diagnose") => diagnose = true,
            Some("--data-dir") => {
                let path = PathBuf::from(args.next().context("Укажите папку данных")?);
                ensure!(path.is_absolute(), "Укажите полный путь к папке данных");
                dir = Some(path);
            }
            _ => bail!("Параметры запуска — --tray, --data-dir, --diagnose, --headless"),
        }
    }
    if diagnose || headless {
        let root = dir.context("Укажите --data-dir")?;
        if diagnose {
            return gateway::diagnose(&root);
        }
        let (_tx, rx) = std::sync::mpsc::channel();
        return gateway::Gateway::open(&root)?.run(rx, |_| {});
    }
    ui::run(dir, tray)
}

fn main() {
    if let Err(e) = launch() {
        if !env::args_os().any(|a| a == "--headless" || a == "--diagnose") {
            ui::error(&e.to_string())
        }
        std::process::exit(1)
    }
}
