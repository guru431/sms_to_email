use super::*;
use windows_sys::Win32::UI::Shell::{
    NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
    Shell_NotifyIconW,
};

pub const CALLBACK: u32 = WM_APP + 10;

pub struct Tray {
    window: HWND,
    icon: HICON,
    tip: String,
    colour: u32,
    registered: bool,
    pub restart: u32,
}

impl Tray {
    pub unsafe fn new(window: HWND) -> Self {
        Self {
            window,
            icon: null_mut(),
            tip: String::new(),
            colour: 0,
            registered: false,
            restart: RegisterWindowMessageW(w!("TaskbarCreated")),
        }
    }
    fn data(&self) -> NOTIFYICONDATAW {
        NOTIFYICONDATAW {
            cbSize: size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.window,
            uID: 1,
            uFlags: NIF_MESSAGE | NIF_TIP | NIF_ICON,
            uCallbackMessage: CALLBACK,
            hIcon: self.icon,
            ..Default::default()
        }
    }
    pub unsafe fn refresh(&mut self, tip: String, colour: u32, force: bool) -> bool {
        if !force && self.registered && self.tip == tip && self.colour == colour {
            return true;
        }
        if self.colour != colour || self.icon.is_null() {
            if !self.icon.is_null() {
                DestroyIcon(self.icon);
            }
            self.icon = status_icon(colour);
            self.colour = colour;
        }
        let mut data = self.data();
        if data.hIcon.is_null() {
            data.hIcon = app_icon()
        }
        for (c, v) in data.szTip.iter_mut().take(127).zip(tip.encode_utf16()) {
            *c = v
        }
        self.tip = tip;
        self.registered = ((self.registered || force) && Shell_NotifyIconW(NIM_MODIFY, &data) != 0)
            || Shell_NotifyIconW(NIM_ADD, &data) != 0;
        self.registered
    }
    pub fn visible(&self) -> bool {
        self.registered
    }
}
impl Drop for Tray {
    fn drop(&mut self) {
        unsafe {
            Shell_NotifyIconW(NIM_DELETE, &self.data());
            if !self.icon.is_null() {
                DestroyIcon(self.icon);
            }
        }
    }
}

// Draw the state badge into an alpha DIB so it stays visible on light and dark taskbars.
unsafe fn status_icon(colour: u32) -> HICON {
    let side = 32;
    let dc = CreateCompatibleDC(null_mut());
    if dc.is_null() {
        return null_mut();
    }
    let mut info = BITMAPINFO::default();
    info.bmiHeader.biSize = size_of::<BITMAPINFOHEADER>() as u32;
    info.bmiHeader.biWidth = side;
    info.bmiHeader.biHeight = -side;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    let mut bits = null_mut();
    let bmp = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut bits, null_mut(), 0);
    if bmp.is_null() {
        DeleteDC(dc);
        return null_mut();
    }
    let old = SelectObject(dc, bmp);
    DrawIconEx(dc, 0, 0, app_icon(), side, side, 0, null_mut(), DI_NORMAL);
    GdiFlush();
    let pixels = std::slice::from_raw_parts_mut(bits.cast::<u32>(), (side * side) as usize);
    for y in 0..side {
        for x in 0..side {
            let d = (x - 23).pow(2) + (y - 23).pow(2);
            if d <= 81 {
                pixels[(y * side + x) as usize] =
                    0xff000000 | if d <= 49 { colour } else { 0xffffff }
            }
        }
    }
    SelectObject(dc, old);
    let mask = CreateBitmap(side, side, 1, 1, [0u8; 128].as_ptr().cast());
    let icon = CreateIconIndirect(&ICONINFO {
        fIcon: 1,
        hbmColor: bmp,
        hbmMask: mask,
        ..Default::default()
    });
    DeleteObject(mask);
    DeleteObject(bmp);
    DeleteDC(dc);
    icon
}

pub unsafe fn popup(hwnd: HWND, running: Option<bool>, language: Language) {
    let tr = |ru, en| language.text(ru, en);
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return;
    }
    for (id, label) in [
        (HOME, tr("Открыть сводку", "Open overview")),
        (SETTINGS, tr("Настройки", "Settings")),
        (OPEN_ARCHIVE, tr("Архив SMS", "SMS archive")),
        (
            TOGGLE,
            if running == Some(true) {
                tr("Остановить приём", "Stop reception")
            } else {
                tr("Начать приём", "Start reception")
            },
        ),
        (0, ""),
        (QUIT, tr("Выход", "Exit")),
    ] {
        if id == TOGGLE {
            if running.is_none() {
                continue;
            }
            AppendMenuW(menu, MF_SEPARATOR, 0, null());
        }
        AppendMenuW(
            menu,
            if id == 0 { MF_SEPARATOR } else { MF_STRING },
            id as usize,
            wide(label).as_ptr(),
        );
    }
    SetMenuDefaultItem(menu, HOME, 0);
    let mut pt = POINT::default();
    GetCursorPos(&mut pt);
    SetForegroundWindow(hwnd);
    let choice = TrackPopupMenu(
        menu,
        TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_BOTTOMALIGN,
        pt.x,
        pt.y,
        0,
        hwnd,
        null(),
    );
    DestroyMenu(menu);
    PostMessageW(hwnd, WM_NULL, 0, 0);
    if choice > 0 {
        PostMessageW(hwnd, ACTION, choice as usize, 0);
    }
}
