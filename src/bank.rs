use regex::Regex;

macro_rules! rx {
    ($pattern:literal) => {{
        static RE: std::sync::LazyLock<Regex> =
            std::sync::LazyLock::new(|| Regex::new(concat!("(?i)", $pattern)).unwrap());
        &*RE
    }};
}

pub fn financial(text: &str) -> bool {
    let t=rx!(r"\b\d{1,4}[./-]\d{1,2}[./-]\d{2,4}\b|\b(?:с|по|от|до|на|за)\s+(?:0[1-9]|[12]\d|3[01])\.(?:0[1-9]|1[0-2])\b").replace_all(text," ");
    let balance = rx!("ostatok|остаток|баланс|доступно").is_match(&t);
    let code=rx!(r"никому не (?:говорите|сообщайте).{0,80}код|код(?:\s+\d+)?\s+(?:для\s+)?подтвержден|одноразовый\s+код").is_match(&t);
    let action =
        rx!("postupilo|spisan|зачислен|списан|пополнен|снятие|перевод|выдача|покупка|оплата")
            .is_match(&t);
    (balance || !code && action)
        && rx!(r"\d(?:[.,]\d{1,2})?\s*(?:р\b|р\.|руб|rub|₽|USD\b|EUR\b)|\d[.,]\d{2}\b").is_match(&t)
}

// Integer kopecks, including negative bank balances. Never parse a currency through f64.
pub fn money(s: &str) -> Option<i128> {
    let s = s.replace(char::is_whitespace, "").replace(',', ".");
    let sign = if s.starts_with('-') { -1 } else { 1 };
    let value = s.strip_prefix('-').unwrap_or(&s);
    let (a, b) = value.split_once('.').unwrap_or((value, ""));
    if a.len() > 26 || !a.bytes().chain(b.bytes()).all(|n| n.is_ascii_digit()) {
        return None;
    }
    let mut cents = b.bytes().map(|n| (n - b'0') as i128);
    Some(
        sign * (a.parse::<i128>().ok()? * 100
            + 10 * cents.next().unwrap_or(0)
            + cents.next().unwrap_or(0)
            + i128::from(cents.next().unwrap_or(0) >= 5)),
    )
}

#[derive(Debug)]
pub struct Operation {
    pub css: &'static str,
    pub amount: i128,
    pub balance: Option<i128>,
    pub comment: String,
}
fn op(
    css: &'static str,
    amount: &str,
    balance: &str,
    comment: impl Into<String>,
) -> Option<Operation> {
    Some(Operation {
        css,
        amount: money(amount)?,
        balance: if balance.is_empty() {
            None
        } else {
            Some(money(balance)?)
        },
        comment: comment.into(),
    })
}
fn repeated(re: &Regex, text: &str) -> bool {
    re.find_iter(text).nth(1).is_some()
}

pub fn parse(name: &str, text: &str) -> Option<Operation> {
    let t = text.trim();
    match name {
        "Alfa-Bank" => {
            if repeated(rx!("ostatok"), t) || repeated(rx!("postupilo|spisa(?:no|nie)"), t) {
                return None;
            }
            let c=rx!(r"(Postupilo|Spisa(?:no|nie))\s+([\d.]+)\s+schet\s+\*?\d+(.*?)\.\s*Ostatok\s+(-?\d+(?:[.,]\d{1,2})?)$").captures(t)?;
            let credit = c[1].to_lowercase() == "postupilo";
            let payee = if credit {
                rx!(r"^\s+ot\s+(.+)$")
            } else {
                rx!(r"\bv\s+adres\s+(.+)$")
            };
            let desc = if let Some(p) = payee.captures(&c[3]) {
                let who = rx!(r"\s+schet\s+(?:\*?\d+|\(RecipientAccount\))$").replace(&p[1], "");
                format!(
                    "{} {}",
                    if credit {
                        "Поступление от"
                    } else {
                        "Списание:"
                    },
                    who.trim()
                )
            } else if credit {
                "Поступление".into()
            } else {
                "Списание".into()
            };
            op(if credit { "credit" } else { "debit" }, &c[2], &c[4], desc)
        }
        "Sberbank" => sber(t),
        "IP-Business" => {
            if repeated(rx!(r"\b(?:Остаток|Зачисление|Списание)\s+-?\d"), t)
            {
                return None;
            }
            if let Some(c) =
                rx!(r"(Зачисление|Списание)\s+([\d.]+)\s+RUB\.\s+Контрагент\s+(.*?)\.?$")
                    .captures(t)
            {
                let cp = c[3].trim().trim_end_matches('.');
                if c[1].to_lowercase().starts_with('з') {
                    op("credit", &c[2], "", format!("Поступление от {cp}"))
                } else {
                    op("debit", &c[2], "", format!("Списание: {cp}"))
                }
            } else {
                let c = rx!(r"\bОстаток\s+(\d+(?:\.\d{1,2})?)\s+RUB\.?$").captures(t)?;
                op("snapshot", "0", &c[1], "")
            }
        }
        "T-Bank" => {
            if repeated(rx!("доступно"), t) || repeated(rx!("пополнение|снятие"), t)
            {
                return None;
            }
            let c=rx!(r"(?:Пополнение\.\s*Сч[её]т\s+\S+|Снятие,\s*(?:сч[её]т\s+карты|карт[аы])\s*\*?(\d+))\.\s*([\d\x{a0} .,]+?)\s*(?:RUB|₽)\..*?Доступно\s+([\d\x{a0} .,]+?)\s*(?:RUB|₽)\.?$").captures(t)?;
            if let Some(card) = c.get(1) {
                op(
                    "debit",
                    &c[2],
                    &c[3],
                    format!("Снятие наличных, карта *{}", card.as_str()),
                )
            } else {
                op(
                    "credit",
                    &c[2],
                    &c[3],
                    "Пополнение (перевод с другого счёта)",
                )
            }
        }
        _ => None,
    }
}

fn sber(t: &str) -> Option<Operation> {
    if repeated(rx!(r"\bБаланс\b\s*:?\s*-?\d"), t) {
        return None;
    }
    const NUM: &str = r"(?:\d{1,3}(?:[\x{a0}\x{2009}\x{202f} ]\d{3})+|\d+)(?:[.,]\d{1,2})?";
    const RUB: &str = r"(?:руб(?:\.|лей)?|RUB\.?|р\.?|₽\.?)";
    static RE: std::sync::LazyLock<Regex> = std::sync::LazyLock::new(|| {
        Regex::new(&format!(
        r"(?i)\b(Зачисление|Перевод|Выдача|Списание|(?:оплата|плата)\s+уведомлений\b.*?)\s+({NUM})(?:\s*({RUB}))?(?:\s+(.*?))?\s+Баланс:?\s*(-?{NUM})(?:\s*{RUB})?$"
    )).unwrap()
    });
    let c = RE.captures(t)?;
    let extra = c.get(4).map_or("", |v| v.as_str());
    let from = rx!(r"^от\s+(.+)$").captures(extra);
    let currency = c.get(3).is_some();
    let (dir, comment) = match c[1].to_lowercase().as_str() {
        "зачисление" if from.is_some() => {
            ("credit", format!("Зачисление от {}", from?[1].trim()))
        }
        "зачисление" if extra.is_empty() || currency => ("credit", "Зачисление".into()),
        "перевод" if from.is_some() => ("credit", "Перевод (входящий)".into()),
        "выдача" if extra.is_empty() || currency => ("debit", "Выдача в банкомате".into()),
        "списание" if extra.is_empty() => ("debit", "Списание".into()),
        s if s.contains("уведомлений") && currency => {
            ("debit", "Плата за уведомления".into())
        }
        _ => return None,
    };
    op(dir, &c[2], &c[5], comment)
}

#[test]
fn shared_bank_contract() {
    let contract: serde_json::Value = serde_json::from_str(
        include_str!("../tests/fixtures/bank-sms-contract.json").trim_start_matches('\u{feff}'),
    )
    .unwrap();
    for case in contract["cases"].as_array().unwrap() {
        let text = case["text"].as_str().unwrap();
        let parsed = parse(case["bank"].as_str().unwrap(), text);
        let expected = &case["gateway"];
        assert_eq!(parsed.is_none(), expected.is_null(), "{}", case["id"]);
        if let Some(p) = parsed {
            assert_eq!(p.css, expected["css"], "{}", case["id"]);
            assert_eq!(p.comment, expected["comment"], "{}", case["id"]);
            assert_eq!(
                Some(p.amount),
                money(&expected["amount"].to_string()),
                "{}",
                case["id"]
            );
            assert_eq!(
                p.balance,
                money(&expected["balance"].to_string()),
                "{}",
                case["id"]
            );
        }
        if let Some(v) = case["gateway_classification"].as_str() {
            assert_eq!(financial(text), v == "unknown-format", "{}", case["id"])
        }
    }
}
