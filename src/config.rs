use crate::storage;
use anyhow::{Context, Result, ensure};
use lettre::message::Mailboxes;
use regex::Regex;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::Path};

pub fn defaults() -> Value {
    json!({"modemFriendlyName":"HUAWEI Mobile Connect - 3G PC UI Interface*",
        "mail_port":587,"archive_only":true,"notification_rules":[]})
}

pub fn load(root: &Path) -> Result<Value> {
    let file = root.join("config.json");
    if !file.try_exists()? {
        return Ok(defaults());
    }
    let v: Value = storage::json_file(&file)?;
    ensure!(v.is_object(), "Проверьте структуру config.json");
    Ok(v)
}

pub fn field(v: &Value, key: &str) -> String {
    match &v[key] {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        _ => String::new(),
    }
}

pub struct Rule {
    pub sender: String,
    pub rx: Regex,
    pub priority: u32,
    pub ttl: i64,
}

pub struct Config {
    pub usb_recovery: bool,
    pub modem: String,
    pub host: String,
    pub port: u16,
    pub login: String,
    pub password: String,
    pub to: Option<Mailboxes>,
    pub token: String,
    pub chat: String,
    pub archive_only: bool,
    pub rules: Vec<Rule>,
}

impl Config {
    pub fn parse(v: &Value) -> Result<Self> {
        let get = |k| field(v, k);
        let modem = v["modemFriendlyName"]
            .as_str()
            .unwrap_or_default()
            .trim()
            .to_owned();
        ensure!(
            !modem.trim_matches('*').trim().is_empty(),
            "Укажите имя модема или COM-порт"
        );
        let archive_only = match v.get("archive_only") {
            None => false,
            Some(a) => a.as_bool().context("Проверьте archive_only")?,
        };
        let (host, login, password, addr) =
            (get("mail_srv"), get("login"), get("pass"), get("email"));
        let (token, chat) = (get("telegram_bot_token"), get("telegram_chat_id"));
        let port = if get("mail_port").is_empty() {
            0
        } else {
            get("mail_port")
                .parse::<u16>()
                .ok()
                .filter(|x| *x > 0)
                .context("Укажите порт от 1 до 65535")?
        };
        let to = if !archive_only
            && [&host, &login, &password, &addr]
                .iter()
                .any(|s| !s.is_empty())
        {
            ensure!(
                !host.is_empty() && !login.is_empty() && !password.is_empty() && port != 0,
                "Заполните все поля SMTP или очистите их"
            );
            let recipients: Mailboxes = addr
                .parse()
                .map_err(|_| anyhow::anyhow!("Проверьте адрес получателя"))?;
            ensure!(recipients.iter().next().is_some(), "Укажите получателя");
            Some(recipients)
        } else {
            None
        };
        let token = if token == "YOUR_BOT_TOKEN" {
            String::new()
        } else {
            token
        };
        let chat = if chat == "YOUR_CHAT_ID" {
            String::new()
        } else {
            chat
        };
        if !archive_only {
            ensure!(
                token.is_empty() == chat.is_empty(),
                "Укажите одновременно токен Telegram и ID чата"
            );
            ensure!(
                token
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b":_-".contains(&b)),
                "Проверьте токен Telegram"
            );
            ensure!(
                to.is_some() || !token.is_empty(),
                "Настройте почту или Telegram либо выберите «Только архив»"
            );
        }
        let mut rules = vec![];
        if let Some(list) = v.get("notification_rules") {
            for item in list.as_array().context("Проверьте notification_rules")? {
                let err = "Проверьте правило уведомления в config.json";
                let sender = item["sender"].as_str().context(err)?;
                let pattern = item["text_pattern"].as_str().context(err)?;
                let ttl = item["ttl_seconds"].as_i64().context(err)?;
                ensure!(
                    (1..=i32::MAX as i64).contains(&ttl)
                        && !sender.trim().is_empty()
                        && !pattern.trim().is_empty(),
                    "{err}"
                );
                rules.push(Rule {
                    sender: sender.into(),
                    rx: regex::RegexBuilder::new(pattern)
                        .case_insensitive(true)
                        .build()
                        .ok()
                        .context(err)?,
                    priority: item["priority"]
                        .as_u64()
                        .and_then(|n| u32::try_from(n).ok())
                        .context(err)?,
                    ttl,
                });
            }
        }
        let usb_recovery = match v.get("usb_recovery") {
            None => false,
            Some(a) => a.as_bool().context("Проверьте usb_recovery")?,
        };
        Ok(Self {
            modem,
            host,
            port,
            login,
            password,
            to,
            token,
            chat,
            archive_only,
            rules,
            usb_recovery,
        })
    }
    pub fn telegram(&self) -> bool {
        !self.archive_only && !self.token.is_empty()
    }
}

#[derive(Deserialize)]
#[serde(default)]
pub struct Site {
    pub phone_aliases: BTreeMap<String, String>,
    pub business_bank_name: String,
    pub business_archive_file: String,
    pub sender_domain: String,
}
impl Default for Site {
    fn default() -> Self {
        Self {
            phone_aliases: Default::default(),
            business_bank_name: "IP-Business".into(),
            business_archive_file: "ip_business_archive.html".into(),
            sender_domain: "sms.example.invalid".into(),
        }
    }
}
impl Site {
    pub fn load(root: &Path) -> Result<Self> {
        let file = root.join("site.json");
        if !file.try_exists()? {
            return Ok(Self::default());
        }
        let s: Self = storage::json_file(&file)?;
        ensure!(
            Regex::new(r"(?i)^ip_[a-z0-9_-]+_archive\.html$")?.is_match(&s.business_archive_file)
                && Regex::new(r"^[\pL\pN][\pL\pN _-]{0,63}$")?.is_match(&s.business_bank_name)
                && Regex::new(r"(?i)^[a-z0-9-]+(?:\.[a-z0-9-]+)+$")?.is_match(&s.sender_domain)
                && !matches!(
                    s.business_bank_name.to_lowercase().as_str(),
                    "alfa-bank" | "sberbank" | "t-bank"
                ),
            "Проверьте настройки банка и домена в site.json"
        );
        for (addr, alias) in &s.phone_aliases {
            ensure!(
                !matches!(addr.as_str(), "900" | "A-Business" | "T-Bank" | "ETBANK.RU")
                    && !alias.trim().is_empty()
                    && !s.reserved(alias.trim())
                    && !addr.chars().chain(alias.chars()).any(unsafe_char),
                "Проверьте phone_aliases в site.json"
            );
        }
        Ok(s)
    }
    pub fn banks(&self) -> [(&str, &str); 4] {
        [
            ("Alfa-Bank", "alfa_bank_archive.html"),
            ("Sberbank", "sberbank_archive.html"),
            (&self.business_bank_name, &self.business_archive_file),
            ("T-Bank", "tbank_archive.html"),
        ]
    }
    fn reserved(&self, name: &str) -> bool {
        let n = name.to_lowercase();
        n == self.business_bank_name.to_lowercase()
            || matches!(
                n.as_str(),
                "alfa-bank"
                    | "sberbank"
                    | "t-bank"
                    | "ip-business"
                    | "alfa"
                    | "альфа"
                    | "альфа-банк"
                    | "sber"
                    | "сбер"
                    | "сбербанк"
                    | "tbank"
                    | "т-банк"
                    | "тинькофф"
            )
    }
    pub fn sender(&self, raw: &str, toa: u8, len: usize) -> (String, String) {
        let addr = raw.replace(unsafe_char, "");
        let addr = if addr.trim().is_empty() {
            "UNKNOWN"
        } else {
            addr.trim()
        };
        let alpha = toa & 0x70 == 0x50;
        let bank = match raw {
            "900" if !alpha && len == 3 && toa & 0x70 != 0x70 => Some("Sberbank"),
            "A-Business" if alpha => Some("Alfa-Bank"),
            "T-Bank" if alpha => Some("T-Bank"),
            "ETBANK.RU" if alpha => Some(self.business_bank_name.as_str()),
            _ => None,
        };
        let name = if bank.is_some() && toa & 128 != 0 {
            bank.unwrap_or_default().into()
        } else if matches!(raw, "900" | "A-Business" | "T-Bank" | "ETBANK.RU")
            || self.reserved(addr)
        {
            format!("UNVERIFIED:{addr}")
        } else if let Some(alias) = self.phone_aliases.get(raw) {
            alias.clone()
        } else {
            match raw {
                "77677283" => "MCHS",
                "778467" => "MTS",
                _ => addr,
            }
            .to_owned()
        };
        (addr.into(), name)
    }
}
fn unsafe_char(c: char) -> bool {
    c == '"' || c.is_control()
}
