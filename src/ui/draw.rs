use super::*;
use windows_sys::Win32::UI::Controls::{DRAWITEMSTRUCT, ODS_DISABLED, ODS_FOCUS, ODS_SELECTED};

pub const BG: u32 = 0xf2f6fa;
const NAV: u32 = 0x102c42;
const ACTIVE: u32 = 0x20435a;
const MINT: u32 = 0x67ebd0;
const INK: u32 = 0x152e43;
const GRAY: u32 = 0x526a7c;
const WHITE: u32 = 0xffffff;
pub const TEAL: u32 = 0x00766d;
pub const GREEN: u32 = 0x069675;
pub const AMBER: u32 = 0xd07909;
pub const RED: u32 = 0xc23d3d;
pub const IDLE: u32 = 0x72889a;
pub fn rgb(hex: u32) -> u32 {
    hex.swap_bytes() >> 8
}

pub struct Fonts([HFONT; 7]);
impl Fonts {
    pub unsafe fn new(scale: Scale) -> Self {
        Self(
            [
                (13, 400),
                (15, 400),
                (15, 600),
                (19, 600),
                (27, 600),
                (18, 400),
                (13, 600),
            ]
            .map(|(size, weight)| {
                let face = if size == 18 {
                    w!("Segoe MDL2 Assets")
                } else {
                    w!("Segoe UI")
                };
                CreateFontW(
                    -scale.px(size),
                    0,
                    0,
                    0,
                    weight,
                    0,
                    0,
                    0,
                    DEFAULT_CHARSET as u32,
                    0,
                    0,
                    CLEARTYPE_QUALITY as u32,
                    0,
                    face,
                )
            }),
        )
    }
    pub fn edit(&self) -> usize {
        self.0[1] as usize
    }
}
impl Drop for Fonts {
    fn drop(&mut self) {
        for f in self.0 {
            unsafe {
                DeleteObject(f);
            }
        }
    }
}

struct Canvas<'a> {
    dc: HDC,
    app: &'a App,
}
impl Canvas<'_> {
    fn px(&self, n: i32) -> i32 {
        self.app.scale.px(n)
    }
    fn rect(&self, x: i32, y: i32, w: i32, h: i32) -> RECT {
        RECT {
            left: self.px(x),
            top: self.px(y),
            right: self.px(x + w),
            bottom: self.px(y + h),
        }
    }
    unsafe fn fill(&self, r: RECT, c: u32) {
        let brush = CreateSolidBrush(rgb(c));
        FillRect(self.dc, &r, brush);
        DeleteObject(brush);
    }
    unsafe fn panel(&self, x: i32, y: i32, w: i32, h: i32, c: u32) {
        let r = self.rect(x, y, w, h);
        let b = CreateSolidBrush(rgb(c));
        let old = SelectObject(self.dc, b);
        let pen = SelectObject(self.dc, GetStockObject(NULL_PEN));
        let radius = self.px(18.min(h));
        RoundRect(
            self.dc,
            r.left,
            r.top,
            r.right + 1,
            r.bottom + 1,
            radius,
            radius,
        );
        SelectObject(self.dc, pen);
        SelectObject(self.dc, old);
        DeleteObject(b);
    }
    unsafe fn text(&self, x: i32, y: i32, width: i32, s: &str, font: usize, c: u32) {
        let h = [18, 22, 22, 28, 38, 24, 18][font];
        self.label(self.rect(x, y, width, h), s, font, c, 0)
    }
    unsafe fn label(&self, mut rect: RECT, s: &str, font: usize, colour: u32, style: u32) {
        let old = SelectObject(self.dc, self.app.fonts.0[font]);
        SetBkMode(self.dc, TRANSPARENT as i32);
        SetTextColor(self.dc, rgb(colour));
        let mut buf = wide(s);
        DrawTextW(
            self.dc,
            buf.as_mut_ptr(),
            -1,
            &mut rect,
            DT_END_ELLIPSIS | DT_NOPREFIX | DT_SINGLELINE | DT_VCENTER | style,
        );
        SelectObject(self.dc, old);
    }
    unsafe fn background(&self) {
        let app = self.app;
        self.fill(self.rect(0, 0, WIDTH, HEIGHT), BG);
        self.fill(self.rect(0, 0, 202, HEIGHT), NAV);
        DrawIconEx(
            self.dc,
            self.px(18),
            self.px(26),
            app_icon(),
            self.px(36),
            self.px(36),
            0,
            null_mut(),
            DI_NORMAL,
        );
        self.text(63, 29, 133, "SMS to Email", 3, WHITE);
        self.fill(self.rect(20, 83, 162, 1), ACTIVE);
        self.fill(self.rect(20, 426, 162, 1), ACTIVE);
        self.text(
            24,
            519,
            165,
            &format!("Версия  {}", crate::VERSION),
            0,
            0xacc4d5,
        );
        let title = match app.page {
            SETTINGS => "Настройки",
            DATA => "Данные и запуск",
            EVENTS => "Журнал событий",
            _ => "Сводка",
        };
        self.text(232, 23, 400, title, 4, INK);
        match app.page {
            SETTINGS => {
                self.panel(230, 81, 602, 363, WHITE);
                for (x, y, label) in [
                    (250, 96, "Модем или COM-порт"),
                    (250, 163, "Сервер SMTP"),
                    (695, 163, "Порт"),
                    (250, 230, "Логин"),
                    (543, 230, "Пароль"),
                    (250, 297, "Получатели почты через запятую"),
                    (250, 364, "Токен бота Telegram"),
                    (597, 364, "ID чата"),
                ] {
                    self.text(x, y, 350, label, 6, GRAY)
                }
                self.text(
                    230,
                    507,
                    418,
                    if app.monitor {
                        "Настройки используются фоновым шлюзом."
                    } else if app.worker.is_some() {
                        "Чтобы изменить настройки, остановите приём."
                    } else {
                        "Почта и Telegram работают независимо."
                    },
                    0,
                    GRAY,
                );
            }
            DATA => {
                self.panel(230, 81, 602, 192, WHITE);
                self.text(250, 98, 550, "Папка данных", 2, INK);
                self.text(
                    250,
                    125,
                    555,
                    "Здесь хранятся config.json, архивы, журнал и очередь сообщений.",
                    0,
                    GRAY,
                );
                self.text(
                    250,
                    187,
                    555,
                    "Укажите закрытую папку. Настройки и архивы останутся в ней после удаления.",
                    0,
                    GRAY,
                );
                self.panel(230, 291, 602, 139, WHITE);
                self.text(250, 306, 518, "Запуск Windows", 2, INK);
                self.text(
                    250,
                    379,
                    551,
                    if app.monitor {
                        "При входе откроется значок состояния фонового шлюза."
                    } else {
                        "При входе программа возобновит приём, если вы включили его ранее."
                    },
                    0,
                    GRAY,
                );
                self.text(
                    250,
                    399,
                    551,
                    "Для работы до входа в систему доступен режим --headless.",
                    0,
                    GRAY,
                );
                self.text(
                    231,
                    457,
                    590,
                    "Проверка читает настройки и очередь без подключения к модему или сети.",
                    0,
                    GRAY,
                );
            }
            EVENTS => {
                self.text(
                    231,
                    64,
                    600,
                    "События текущего запуска. Тексты SMS и адреса получателей скрыты.",
                    0,
                    GRAY,
                );
                self.panel(230, 100, 602, 399, WHITE);
                if app.events.is_empty() {
                    self.text(250, 122, 550, "Событий пока нет", 1, GRAY)
                }
                for (i, (time, msg)) in app.events.iter().rev().take(10).enumerate() {
                    let y = 110 + 39 * i as i32;
                    if i > 0 {
                        self.fill(self.rect(249, y - 4, 560, 1), BG)
                    }
                    self.text(250, y + 5, 78, time, 0, GRAY);
                    self.text(332, y + 3, 477, msg, 1, INK);
                }
                self.text(231, 519, 380, "Последние 10 событий", 0, GRAY);
            }
            _ => self.dashboard(),
        }
    }

    unsafe fn dashboard(&self) {
        let app = self.app;
        let (label, hint, c) = app.health();
        self.panel(230, 81, 602, 106, WHITE);
        self.panel(251, 104, 14, 14, c);
        self.text(277, 96, 531, &label, 3, INK);
        self.text(251, 132, 558, &hint, 1, GRAY);
        let get = |key: &str| app.field(key, "—");
        let s = &app.status;
        let details = if s["Modem"]["MemoryTotal"].is_number() {
            format!(
                "Память модема   {} из {}",
                get("/Modem/MemoryUsed"),
                get("/Modem/MemoryTotal")
            )
        } else {
            "Память модема   —".into()
        };
        self.text(251, 159, 308, &details, 0, GRAY);
        self.label(
            self.rect(534, 159, 276, 18),
            &format!("Последняя SMS   {}", get("/LastSmsAt")),
            0,
            GRAY,
            DT_RIGHT,
        );
        for (i, (text, key, icon)) in [
            ("Ожидают частей", "/Pending/Count", "\u{e823}"),
            ("В очереди", "/Notifications/Queued", "\u{e715}"),
            ("Не доставлено", "/Notifications/Failed", "\u{e7ba}"),
        ]
        .iter()
        .enumerate()
        {
            let x = 230 + i as i32 * 205;
            self.panel(x, 201, 192, 100, WHITE);
            self.text(x + 18, 216, 160, text, 1, GRAY);
            let col = if i == 2 && s["Notifications"]["Failed"].as_u64().unwrap_or_default() > 0 {
                RED
            } else {
                TEAL
            };
            self.text(x + 18, 244, 112, &get(key), 4, INK);
            self.text(x + 144, 251, 30, icon, 5, col);
        }
        self.panel(230, 315, 602, 184, WHITE);
        self.text(250, 330, 350, "Каналы доставки", 3, INK);
        let only = app.cfg["archive_only"] == true;
        for (i, (title, icon, key, ready)) in [
            ("Электронная почта", "\u{e715}", "mail_srv", "SMTP"),
            ("Telegram", "\u{e724}", "telegram_bot_token", "Бот"),
        ]
        .iter()
        .enumerate()
        {
            let y = 369 + i as i32 * 61;
            self.fill(self.rect(251, y - 4, 559, 1), BG);
            self.text(253, y + 12, 32, icon, 5, TEAL);
            self.text(292, y + 11, 270, title, 2, INK);
            let set = !config::field(&app.cfg, key).is_empty() && app.cfg[*key] != "YOUR_BOT_TOKEN";
            let (state, col) = if !app.configured() {
                ("Не настроено".into(), GRAY)
            } else if only {
                ("Только архив".into(), GRAY)
            } else if set {
                (format!("{ready} настроен"), TEAL)
            } else {
                ("Отключено".into(), GRAY)
            };
            self.label(self.rect(593, y + 11, 213, 22), &state, 1, col, DT_RIGHT);
        }
        self.text(
            231,
            520,
            600,
            &format!(
                "Последний опрос   {}       •       В обработке   {}",
                get("/Modem/LastOkAt"),
                get("/Outbox/Count")
            ),
            0,
            GRAY,
        );
    }
}

pub unsafe fn paint(app: &App) {
    let mut ps = PAINTSTRUCT::default();
    let dest = BeginPaint(app.hwnd, &mut ps);
    let dc = CreateCompatibleDC(dest);
    let (w, h) = (app.scale.px(WIDTH), app.scale.px(HEIGHT));
    let bitmap = CreateCompatibleBitmap(dest, w, h);
    let old = SelectObject(dc, bitmap);
    Canvas { dc, app }.background();
    BitBlt(dest, 0, 0, w, h, dc, 0, 0, SRCCOPY);
    SelectObject(dc, old);
    DeleteObject(bitmap);
    DeleteDC(dc);
    EndPaint(app.hwnd, &ps);
}

pub unsafe fn button(app: &App, d: &DRAWITEMSTRUCT) {
    let cv = Canvas { dc: d.hDC, app };
    let id = d.CtlID;
    let (w, h) = (
        app.scale.units(d.rcItem.right),
        app.scale.units(d.rcItem.bottom),
    );
    let pressed = d.itemState & ODS_SELECTED != 0;
    let disabled = d.itemState & ODS_DISABLED != 0;
    let label = control_text(d.hwndItem);
    if matches!(id, HOME | SETTINGS | EVENTS | DATA | OPEN_ARCHIVE) {
        let icon = match id {
            HOME => "\u{e80f}",
            SETTINGS => "\u{e713}",
            EVENTS => "\u{e81c}",
            DATA => "\u{e8b7}",
            _ => "\u{e8a7}",
        };
        cv.fill(d.rcItem, NAV);
        if app.page == id || pressed {
            cv.panel(0, 0, w, h, ACTIVE)
        }
        let col = if app.page == id { MINT } else { 0xd6e5f0 };
        cv.label(cv.rect(12, 0, 28, h), icon, 5, col, 0);
        cv.label(cv.rect(44, 0, w - 46, h), &label, 2, col, 0);
    } else if matches!(id, ARCHIVE_ONLY | AUTORUN | USB) {
        let checked = match id {
            ARCHIVE_ONLY => app.only,
            USB => app.usb,
            _ => app.autorun,
        };
        cv.fill(d.rcItem, if id == AUTORUN { WHITE } else { BG });
        cv.panel(0, 6, 36, 20, if disabled || !checked { IDLE } else { TEAL });
        cv.panel(if checked { 19 } else { 3 }, 9, 14, 14, WHITE);
        cv.label(
            cv.rect(47, 0, w - 49, h),
            &label,
            1,
            if disabled { GRAY } else { INK },
            0,
        );
    } else {
        let primary = matches!(id, SAVE | TOGGLE | APPLY_DIR);
        let bg = if id == APPLY_DIR || id == PICK_DIR || id == PORTS {
            WHITE
        } else {
            BG
        };
        cv.fill(d.rcItem, bg);
        let colour = if disabled {
            0xd9e2e8
        } else if pressed {
            0x12545c
        } else if primary {
            if id == TOGGLE && app.worker.is_some() {
                0xa43232
            } else {
                TEAL
            }
        } else {
            0xe0ebf0
        };
        cv.panel(0, 0, w, h, colour);
        cv.label(
            d.rcItem,
            &label,
            2,
            if disabled {
                GRAY
            } else if primary || pressed {
                WHITE
            } else {
                INK
            },
            DT_CENTER,
        );
    }
    if d.itemState & ODS_FOCUS != 0 {
        let mut r = d.rcItem;
        InflateRect(&mut r, -4, -4);
        DrawFocusRect(d.hDC, &r);
    }
}
