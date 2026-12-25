use crate::{
    bank::{self, money},
    config::Site,
    state::Sms,
    storage,
};
use anyhow::{Context, Result, ensure};
use regex::Regex;
use std::{fs, path::Path, sync::LazyLock};

pub fn escape(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}
pub fn with_ui(page: &str, computed: bool) -> String {
    let ui =
        include_str!("statement-ui.html").replace("{{COMPUTED}}", if computed { "1" } else { "0" });
    if let Some((before, rest)) = page.split_once("<!-- sms-ui:") {
        if let Some((_, after)) = rest.split_once("<!-- /sms-ui -->") {
            return format!("{before}{ui}{after}");
        }
        return page.into();
    }
    page.replacen("</body>", &format!("{ui}\n</body>"), 1)
}
fn number(v: i128) -> String {
    let d = (v.abs() / 100).to_string();
    let mut out = if v < 0 { "-".to_owned() } else { String::new() };
    for (i, c) in d.chars().enumerate() {
        if i > 0 && (d.len() - i).is_multiple_of(3) {
            out.push('\u{2009}')
        }
        out.push(c)
    }
    format!("{out}.{:02}", v.abs() % 100)
}

#[derive(Clone)]
struct Row {
    source: std::ops::Range<usize>,
    id: String,
    kind: String,
    dt: String,
    amount: i128,
    balance: Option<i128>,
    comment: String,
}
impl Row {
    fn markup(&self) -> String {
        let tag = if self.id.is_empty() {
            String::new()
        } else {
            format!("<!-- sms-event:{} -->", self.id)
        };
        let inc = if self.amount > 0 {
            number(self.amount)
        } else {
            String::new()
        };
        let exp = if self.amount < 0 {
            number(-self.amount)
        } else {
            String::new()
        };
        let bal = self.balance.map(number).unwrap_or_else(|| "—".into());
        format!(
            r#"{tag}<tr class="{}"><td>{}</td><td class="num income">{inc}</td><td class="num expense">{exp}</td><td class="num">{bal}</td><td>{}</td></tr>"#,
            self.kind, self.dt, self.comment
        )
    }
}
static ROW: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r#"(?s)(?:<!-- sms-event:([a-zA-Z0-9_-]+) -->\s*)?<tr class="(credit|debit|snapshot|unknown)">\s*<td>([^<]*)</td>\s*<td class="num income">([^<]*)</td>\s*<td class="num expense">([^<]*)</td>\s*<td class="num">([^<]*)</td>\s*<td>(.*?)</td>\s*</tr>"#).unwrap()
});

fn rows(body: &str) -> Result<Vec<Row>> {
    let mut end = 0;
    let mut list = vec![];
    let err = "Повреждена строка выписки";
    for c in ROW.captures_iter(body) {
        let range = c.get(0).unwrap().range();
        ensure!(
            body[end..range.start].trim().is_empty()
                && !c[7].contains("<tr")
                && !c[7].contains("</td>"),
            "{err}"
        );
        end = range.end;
        let dt = c[3].trim();
        ensure!(
            chrono::NaiveDateTime::parse_from_str(dt, "%Y.%m.%d %T").is_ok(),
            "{err}"
        );
        let cell = |s: &str| {
            if s.trim().is_empty() {
                Some(0)
            } else {
                money(s)
            }
        };
        let inc = cell(&c[4]).context(err)?;
        let exp = cell(&c[5]).context(err)?;
        ensure!(inc >= 0 && exp >= 0 && (inc == 0 || exp == 0), "{err}");
        let balance = if matches!(c[6].trim(), "—" | "") {
            None
        } else {
            Some(money(&c[6]).context(err)?)
        };
        list.push(Row {
            source: range,
            id: c.get(1).map_or("", |s| s.as_str()).into(),
            kind: c[2].into(),
            dt: dt.into(),
            amount: inc - exp,
            balance,
            comment: c[7].into(),
        });
    }
    ensure!(body[end..].trim().is_empty(), "{err}");
    Ok(list)
}

// Reorder only a unique balance chain, bounding the search even for repeated amounts.
fn order(rows: &mut [Row], balance: Option<i128>, computed: bool) {
    if rows.len() < 2 {
        return;
    }
    if computed {
        let Some(start) = balance else { return };
        let mut anchors = rows
            .iter()
            .enumerate()
            .filter(|(_, r)| r.kind == "snapshot");
        if let Some((i, r)) = anchors.next()
            && anchors.next().is_none()
            && let Some(b) = r.balance
        {
            let gap =
                |slice: &[Row]| (start + slice.iter().map(|r| r.amount).sum::<i128>() - b).abs();
            if gap(&rows[..i]) > 1 && gap(rows) < gap(&rows[..i]) {
                rows[i..].rotate_left(1)
            }
        }
        return;
    }
    if rows.len() > 64 || rows.iter().any(|r| r.balance.is_none()) {
        return;
    }
    fn search(
        rows: &[Row],
        balance: Option<i128>,
        path: &mut Vec<usize>,
        solutions: &mut Vec<Vec<usize>>,
        visits: &mut usize,
    ) {
        *visits += 1;
        if path.len() == rows.len() {
            solutions.push(path.clone());
            return;
        }
        for (i, r) in rows.iter().enumerate() {
            if *visits > 512 || solutions.len() > 1 {
                return;
            }
            if path.contains(&i) || balance.is_some_and(|b| Some(b + r.amount) != r.balance) {
                continue;
            }
            path.push(i);
            search(rows, r.balance, path, solutions, visits);
            path.pop();
        }
    }
    let mut solutions = vec![];
    let mut visits = 0;
    search(rows, balance, &mut vec![], &mut solutions, &mut visits);
    if solutions.is_empty() && balance.is_some() {
        search(rows, None, &mut vec![], &mut solutions, &mut visits)
    }
    if solutions.len() == 1 && visits <= 512 {
        let orig = rows.to_vec();
        for (r, i) in rows.iter_mut().zip(&solutions[0]) {
            *r = orig[*i].clone()
        }
    }
}
fn render(
    mut list: Vec<Row>,
    computed: bool,
    mut running: Option<i128>,
    body: &str,
) -> (String, usize, usize) {
    list.retain(|r| r.kind != "unknown");
    let (mut output, mut operations, mut unknown) = (String::new(), 0, 0);
    for group in list.chunk_by_mut(|a, b| a.dt == b.dt) {
        order(group, running, computed);
        for r in group {
            let original = r.balance;
            if r.kind != "snapshot" {
                operations += 1
            }
            if computed && r.kind != "snapshot" {
                r.balance = running.map(|n| n + r.amount)
            } else if let (Some(b), Some(prev)) = (r.balance, running) {
                let before = b - r.amount;
                let gap: i128 = before - prev;
                if gap.abs() > 1 {
                    let sign = if gap > 0 { '+' } else { '-' };
                    let comment = format!(
                        "&#x26A0; Неизвестная операция ({sign}{}.{:02})",
                        gap.abs() / 100,
                        gap.abs() % 100
                    );
                    let row = Row {
                        source: 0..0,
                        id: String::new(),
                        kind: "unknown".into(),
                        dt: r.dt.clone(),
                        amount: gap,
                        balance: Some(before),
                        comment,
                    };
                    output.push_str(&format!("\n      {}", row.markup()));
                    unknown += 1;
                }
            }
            output.push_str("\n      ");
            if !r.source.is_empty() && r.balance == original {
                output.push_str(&body[r.source.clone()])
            } else {
                output.push_str(&r.markup())
            }
            running = r.balance;
        }
    }
    (output, operations, unknown)
}

pub fn update(root: &Path, site: &Site, m: &Sms) -> Result<&'static str> {
    let Some((name, file)) = site.banks().into_iter().find(|(n, _)| *n == m.phone_name) else {
        return Ok("");
    };
    if m.incomplete() {
        return Ok("");
    }
    let computed = name == site.business_bank_name;
    let Some(p) = bank::parse(if computed { "IP-Business" } else { name }, &m.text) else {
        return Ok(if bank::financial(&m.text) {
            "unknown-format"
        } else {
            "non-financial"
        });
    };
    let snapshot = p.css == "snapshot";
    if !snapshot && p.amount <= 0 {
        return Ok("suspicious");
    }
    let path = root.join("archive").join(file);
    let html = fs::read_to_string(&path)?;
    let err = "Проверьте таблицу выписки";
    let (head, rest) = html.split_once("<tbody>").context(err)?;
    let (body, tail) = rest.split_once("</tbody>").context(err)?;
    let mut list = rows(body)?;
    ensure!(
        m.valid()
            && m.event_id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c)),
        "Неверный идентификатор SMS"
    );
    let row = Row {
        source: 0..0,
        id: m.event_id.clone(),
        kind: p.css.into(),
        dt: format!("{} {}", m.date, m.time),
        amount: if p.css == "debit" {
            -p.amount
        } else {
            p.amount
        },
        balance: p.balance,
        comment: if snapshot {
            "&#x2713; Сверка баланса".into()
        } else {
            escape(&p.comment)
        },
    };
    let mut duplicate = false;
    for r in &list {
        let same_id = !row.id.is_empty() && r.id == row.id;
        let same = r.kind == row.kind
            && r.dt == row.dt
            && r.amount == row.amount
            && (snapshot
                || r.comment
                    .split_whitespace()
                    .eq(row.comment.split_whitespace()))
            && if computed && !snapshot {
                same_id
            } else {
                r.balance == row.balance
            };
        ensure!(
            !same_id || same && !duplicate,
            "Конфликт идентификаторов в выписке"
        );
        duplicate |= same;
    }
    if duplicate {
        return Ok("duplicate");
    }
    // Only the inserted second through the next reported balance can change.
    // Preserve all unrelated rows, including historic reconciliation adjustments.
    ensure!(list.is_sorted_by(|a, b| a.dt <= b.dt), "{err}");
    let first = list.partition_point(|r| r.dt < row.dt);
    let insert = list.partition_point(|r| r.dt <= row.dt);
    let end = (insert..list.len())
        .find(|&i| list[i].kind == "snapshot" || (!computed && list[i].kind != "unknown"))
        .map_or(list.len(), |i| i + 1);
    let running = first.checked_sub(1).and_then(|i| list[i].balance);
    let start_byte = first.checked_sub(1).map_or(0, |i| list[i].source.end);
    let end_byte = end.checked_sub(1).map_or(0, |i| list[i].source.end);
    let mut section: Vec<_> = list.drain(first..end).collect();
    section.insert(insert - first, row);
    let (text, ops, unknown) = render(section, computed, running, body);
    let output = format!("{}{}{}", &body[..start_byte], text, &body[end_byte..]);
    let ops = ops
        + list
            .iter()
            .filter(|r| matches!(r.kind.as_str(), "credit" | "debit"))
            .count();
    let unknown = unknown + list.iter().filter(|r| r.kind == "unknown").count();
    static FOOTER: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"Операций:\s*\d+((?:\s|&nbsp;|\|)*)Неизвестных:\s*\d+").unwrap()
    });
    let tail = FOOTER.replace(tail, |c: &regex::Captures| {
        format!("Операций: {ops}{}Неизвестных: {unknown}", &c[1])
    });
    let page = format!(
        "\u{feff}{}<tbody>{output}</tbody>{tail}",
        head.trim_start_matches('\u{feff}')
    );
    storage::atomic(
        &path,
        with_ui(&page, computed).as_bytes(),
        Some(&root.join(format!("check/backups/{file}.bak"))),
    )?;
    Ok(if snapshot { "snapshot" } else { "operation" })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{state, storage};
    fn read(path: &Path) -> Vec<Row> {
        let html = fs::read_to_string(path).unwrap();
        rows(
            html.split_once("<tbody>")
                .unwrap()
                .1
                .split_once("</tbody>")
                .unwrap()
                .0,
        )
        .unwrap()
    }
    #[test]
    fn statement_sequences() {
        let contract: serde_json::Value = serde_json::from_str(
            include_str!("../tests/fixtures/bank-sms-contract.json").trim_start_matches('\u{feff}'),
        )
        .unwrap();
        let now = state::parse("2026-10-05T08:03:00Z").unwrap();
        for seq in contract["sequences"].as_array().unwrap() {
            let site = Site::default();
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path();
            storage::prepare(root, &site).unwrap();
            let path = root.join("archive").join(seq["file"].as_str().unwrap());
            for e in seq["events"].as_array().unwrap() {
                let (d, t) = e["dt"].as_str().unwrap().split_once(' ').unwrap();
                let m = Sms {
                    phone_name: seq["bank"].as_str().unwrap().into(),
                    date: d.into(),
                    time: t.into(),
                    text: e["text"].as_str().unwrap().into(),
                    event_id: e["id"].as_str().unwrap().into(),
                    ..Sms::default()
                };
                storage::archive(root, &m, now).unwrap();
                update(root, &site, &m).unwrap();
            }
            let tsv = fs::read_to_string(root.join("archive/_sms_archive.txt")).unwrap();
            assert_eq!(tsv.lines().count(), seq["tsv"].as_array().unwrap().len());
            let actual = read(&path);
            let expected = seq["html"].as_array().unwrap();
            assert_eq!(actual.len(), expected.len());
            for (r, expected) in actual.iter().zip(expected) {
                assert_eq!(r.kind, expected["kind"]);
                assert_eq!(r.dt, expected["dt"]);
                if let Some(id) = expected["id"].as_str() {
                    assert_eq!(r.id, id)
                }
                assert_eq!(
                    r.amount.abs(),
                    money(&expected["amount"].to_string()).unwrap_or_default()
                );
                assert_eq!(r.balance, money(&expected["balance"].to_string()));
                assert_eq!(r.comment.replace("&#x2713;", "✓"), expected["comment"]);
            }
        }
    }

    #[test]
    fn late_payment_closes_gap_and_refuses_bad_markup() {
        let site = Site::default();
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        storage::prepare(root, &site).unwrap();
        let path = root.join("archive/sberbank_archive.html");
        let mut m = Sms {
            phone_name: "Sberbank".into(),
            date: "2026.01.01".into(),
            ..Sms::default()
        };
        for (i, b) in [(1, 100), (3, 300), (2, 200)] {
            m.time = format!("10:00:0{i}");
            m.event_id = i.to_string();
            m.text = format!("Зачисление 100р от <x> & A Баланс: {b}р");
            update(root, &site, &m).unwrap();
            assert_eq!(
                read(&path).iter().filter(|r| r.kind == "unknown").count(),
                usize::from(i == 3)
            );
        }
        let html = fs::read_to_string(&path).unwrap();
        assert!(
            html.contains("&lt;x&gt; &amp; A")
                && !html.contains("<x>")
                && html.contains("Операций: 3")
        );
        assert!(
            root.join("check/backups/sberbank_archive.html.bak")
                .is_file()
        );
        let broken = html.replace("<tbody>", "<tbody><tr>bad");
        fs::write(&path, &broken).unwrap();
        assert!(update(root, &site, &m).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), broken);
    }
}
