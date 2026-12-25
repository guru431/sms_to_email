use crate::{config::Site, state::Sms};
use chrono::{Duration, NaiveDate};
use serde::{Deserialize, Serialize};
use sha1::{Digest, Sha1};

pub fn key(raw: &str) -> String {
    // Same non-security identifier as the PowerShell journal and CRM.
    hex::encode_upper(Sha1::digest(raw.to_ascii_uppercase().as_bytes()))
}

#[derive(Default, Serialize, Deserialize, PartialEq, Clone)]
#[serde(rename_all = "PascalCase")]
pub struct Edge {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub high: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub low: Option<u16>,
}
pub struct Part {
    pub reference: u16,
    pub kind: &'static str,
    pub count: u8,
    pub number: u8,
    pub edge: Edge,
}

fn gsm(data: &[u8], start: usize, end: usize, trim_fill: bool) -> String {
    let chars:Vec<_>="@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\u{1b}ÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà".chars().collect();
    let mut text = String::new();
    let mut escaped = false;
    for i in start..end {
        let bit = i * 7;
        let pos = bit / 8;
        let bytes = u16::from_le_bytes([data[pos], data.get(pos + 1).copied().unwrap_or(0)]);
        let n = ((bytes >> (bit % 8)) & 127) as usize;
        if trim_fill && n == 0 && i + 1 == end {
            break;
        }
        if escaped {
            escaped = false;
            text.push(match n {
                10 => '\x0c',
                20 => '^',
                40 => '{',
                41 => '}',
                47 => '\\',
                60 => '[',
                61 => '~',
                62 => ']',
                64 => '|',
                101 => '€',
                _ => chars[n],
            });
        } else if n == 27 {
            escaped = true
        } else {
            text.push(chars[n])
        }
    }
    text
}

fn header(mut bytes: &[u8]) -> Option<Option<Part>> {
    let mut result = None;
    while !bytes.is_empty() {
        let id = bytes[0];
        let len = *bytes.get(1)? as usize;
        let payload = bytes.get(2..2 + len)?;
        bytes = &bytes[2 + len..];
        if id != 0 && id != 8 {
            continue;
        }
        if result.is_some() {
            return None;
        }
        let (reference, kind, count, number) = match (id, payload) {
            (0, [r, n, p]) => (*r as u16, "8bit", *n, *p),
            (8, [a, b, n, p]) => (u16::from_be_bytes([*a, *b]), "16bit", *n, *p),
            _ => return None,
        };
        if number == 0 || number > count {
            return None;
        }
        result = Some(Part {
            reference,
            kind,
            count,
            number,
            edge: Edge::default(),
        });
    }
    Some(result)
}

fn bcd(n: u8) -> Option<u32> {
    let (a, b) = (n & 15, n >> 4);
    (a <= 9 && b <= 9).then_some((a * 10 + b).into())
}

pub fn decode(bytes: &[u8], site: &Site) -> Option<(Sms, Option<Part>)> {
    let &[flags, len, toa, ref rest @ ..] = bytes.get(1 + *bytes.first()? as usize..)? else {
        return None;
    };
    if flags & 3 != 0 {
        return None;
    }
    let len = len as usize;
    let (src, rest) = rest.split_at_checked(len.div_ceil(2))?;
    let raw = if toa & 0x70 == 0x50 {
        gsm(src, 0, len * 4 / 7, len.is_multiple_of(14))
    } else {
        let mut s = String::new();
        for b in src {
            s.push(char::from_digit((b & 15).into(), 16)?);
            if b >> 4 != 15 {
                s.push(char::from_digit((b >> 4).into(), 16)?)
            }
        }
        if toa == 0x91 && s.starts_with(|c: char| c.is_ascii_digit()) {
            s.insert(0, '+')
        }
        s.to_ascii_uppercase()
    };
    let (phone, phone_name) = site.sender(&raw, toa, len);
    let &[_, dcs, y, m, d, h, min, s, zone, udl, ref data @ ..] = rest else {
        return None;
    };
    let date = NaiveDate::from_ymd_opt(2000 + bcd(y)? as i32, bcd(m)?, bcd(d)?)?;
    let time = date.and_hms_opt(bcd(h)?, bcd(min)?, bcd(s)?)?;
    let offset = bcd(zone & 0xf7)?;
    if offset > 56 || dcs < 128 && dcs & 32 != 0 {
        return None;
    }
    let utc = time - Duration::minutes(offset as i64 * if zone & 8 == 0 { 15 } else { -15 });
    let ucs = dcs >> 4 == 14 || dcs < 128 && dcs & 12 == 8;
    let ascii = dcs >> 4 == 15 && dcs & 4 != 0 || dcs < 128 && dcs & 12 == 4;
    let size = udl as usize;
    if data.len()
        != if ucs || ascii {
            size
        } else {
            (size * 7).div_ceil(8)
        }
    {
        return None;
    }
    let (skip, mut part) = if flags & 64 != 0 {
        let skip = 1 + *data.first()? as usize;
        (skip, header(data.get(1..skip)?)?)
    } else {
        (0, None)
    };
    let body = &data[skip..];
    let text = if ucs {
        if !body.len().is_multiple_of(2) {
            return None;
        }
        let mut units: Vec<_> = body
            .as_chunks::<2>()
            .0
            .iter()
            .copied()
            .map(u16::from_be_bytes)
            .collect();
        if let Some(p) = part.as_mut().filter(|_| !units.is_empty()) {
            if p.number > 1 && matches!(units[0], 0xdc00..=0xdfff) {
                p.edge.low = Some(std::mem::replace(&mut units[0], 0xfffd))
            }
            let last = units.last_mut()?;
            if p.number < p.count && matches!(*last, 0xd800..=0xdbff) {
                p.edge.high = Some(std::mem::replace(last, 0xfffd))
            }
        }
        String::from_utf16(&units).ok()?
    } else if ascii {
        body.iter()
            .map(|b| if b.is_ascii() { *b as char } else { '?' })
            .collect()
    } else {
        let start = (skip * 8).div_ceil(7);
        if start > size {
            return None;
        }
        gsm(data, start, size, false)
    };
    let mut cleaned = String::new();
    let mut space = false;
    for c in text.chars() {
        if matches!(c, '\t' | '\n' | '\r') {
            if !space {
                cleaned.push(' ')
            }
            space = true;
        } else {
            space = false;
            if !c.is_control() {
                cleaned.push(c)
            }
        }
    }
    Some((
        Sms {
            phone,
            phone_name,
            date: date.format("%Y.%m.%d").to_string(),
            time: time.format("%H:%M:%S").to_string(),
            scts_utc: Some(utc.format("%FT%TZ").to_string()),
            text: cleaned,
            ..Sms::default()
        },
        part,
    ))
}
