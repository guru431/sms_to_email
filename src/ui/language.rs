use std::borrow::Cow;

#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub(super) enum Language {
    #[default]
    Russian,
    English,
}

impl Language {
    pub fn from_code(code: Option<&str>) -> Self {
        match code {
            Some("en") => Self::English,
            _ => Self::Russian,
        }
    }

    pub fn code(self) -> &'static str {
        self.text("ru", "en")
    }

    pub fn other(self) -> Self {
        match self {
            Self::Russian => Self::English,
            Self::English => Self::Russian,
        }
    }

    pub fn text<'a>(self, ru: &'a str, en: &'a str) -> &'a str {
        match self {
            Self::Russian => ru,
            Self::English => en,
        }
    }

    // The local worker and older headless installations provide Russian diagnostics.
    // Translate known messages at display time and keep any external error details.
    pub fn diagnostic(self, message: &str) -> Cow<'_, str> {
        if self == Self::Russian {
            return message.into();
        }
        let translated = match message {
            "Нет LOCALAPPDATA" => "LOCALAPPDATA is unavailable",
            "Укажите папку данных" => "Specify the data folder",
            "Укажите полный путь к папке данных" => {
                "Specify the full path to the data folder"
            }
            "Проверьте папку в profile.json" => "Check the folder in profile.json",
            "Параметры запуска — --tray, --data-dir, --diagnose, --headless" => {
                "Startup options are --tray, --data-dir, --diagnose and --headless"
            }
            "Не удалось создать блокировку приложения" => {
                "Could not create the application lock"
            }
            "Не удалось зарегистрировать окно" => {
                "Could not register the application window"
            }
            "Не удалось создать окно" => {
                "Could not create the application window"
            }
            "Не удалось создать элемент управления" => {
                "Could not create a window control"
            }
            "Проверьте структуру config.json" => {
                "Check the structure of config.json"
            }
            "Укажите имя модема или COM-порт" => {
                "Enter a modem name or COM port"
            }
            "Проверьте archive_only" => "Check the archive_only setting",
            "Укажите порт от 1 до 65535" => "Enter a port from 1 to 65535",
            "Заполните все поля SMTP или очистите их" => {
                "Fill in all SMTP fields or clear them"
            }
            "Проверьте адрес получателя" => "Check the recipient address",
            "Укажите получателя" => "Enter a recipient",
            "Укажите одновременно токен Telegram и ID чата" => {
                "Enter both the Telegram bot token and chat ID"
            }
            "Проверьте токен Telegram" => "Check the Telegram bot token",
            "Настройте почту или Telegram либо выберите «Только архив»" => {
                "Set up email or Telegram, or select Archive only"
            }
            "Проверьте notification_rules" => "Check the notification_rules setting",
            "Проверьте правило уведомления в config.json" => {
                "Check the notification rule in config.json"
            }
            "Проверьте usb_recovery" => "Check the usb_recovery setting",
            "Проверьте настройки банка и домена в site.json" => {
                "Check the bank and domain settings in site.json"
            }
            "Проверьте phone_aliases в site.json" => "Check phone_aliases in site.json",
            "Каталог занят другим шлюзом или недоступен для записи" => {
                "Another gateway is using this folder, or the folder is not writable"
            }
            "Нет родительской папки" => "The parent folder is missing",
            "Сначала сохраните настройки" => "Save the settings first",
            "Сначала сохраните настройки приёма SMS" => {
                "Save the SMS reception settings first"
            }
            "Файл изменился. Откройте настройки заново" => {
                "The file changed on disk. Reopen Settings"
            }
            "Не удалось записать config.json" => "Could not write config.json",
            "Отсутствует parts.json при наличии резервной копии" => {
                "parts.json is missing and a backup exists"
            }
            "Повреждено состояние parts.json. Приём заблокирован" => {
                "parts.json is damaged. SMS reception is blocked"
            }
            "Не удалось сохранить parts.json" => "Could not save parts.json",
            "Проверьте восстановление состояния" => {
                "Check state recovery"
            }
            "Нет полного ответа модема более двух минут" => {
                "No complete modem response for more than two minutes"
            }
            "Память модема почти заполнена" => {
                "Modem storage is almost full"
            }
            "Неполный PDU оставлен на модеме" => {
                "An incomplete PDU remains on the modem"
            }
            "Есть отложенные записи журнала PDU" => {
                "Some PDU journal entries are pending"
            }
            "Модем не подтвердил удаление SMS" => {
                "The modem did not confirm SMS deletion"
            }
            "Не обновлена отметка опроса" => {
                "Could not update the poll timestamp"
            }
            "Неразобранная SMS в карантине" => {
                "An unrecognized SMS is in quarantine"
            }
            "Запись архива задерживается" => "Archive writes are delayed",
            "Повтор записи выписки" => "A statement write will be retried",
            "Есть пропуски в выписке" => {
                "Some statement entries could not be written"
            }
            "Проверьте запрос retry-notify" => "Check the retry-notify request",
            "Уведомления ждут более 30 минут" => {
                "Notifications have been queued for over 30 minutes"
            }
            "Есть недоставленные уведомления" => {
                "Some notifications could not be delivered"
            }
            "Есть задания для отключённого канала" => {
                "Notifications are queued for a disabled channel"
            }
            "Не удалось записать статус" => "Could not write gateway status",
            "Ошибка записи очереди. Повтор через 15 секунд" => {
                "Could not save the queue. Retrying in 15 seconds"
            }
            "Приём остановлен" => "Reception stopped",
            "Не удалось сохранить режим запуска" => {
                "Could not save the startup setting"
            }
            "Неожиданная остановка шлюза" => {
                "The gateway stopped unexpectedly"
            }
            _ => {
                if let Some(file) = message.strip_prefix("Проверьте формат ") {
                    return format!("Check the format of {file}").into();
                }
                if let Some(bank) = message.strip_suffix(" • неизвестный формат SMS")
                {
                    return format!("{bank} • unrecognized SMS format").into();
                }
                return message.into();
            }
        };
        translated.into()
    }
}
