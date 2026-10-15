# sms_to_email

SMS-шлюз для Windows: USB-модем HUAWEI E173 (AT-команды, PDU) принимает SMS, а скрипт
пересылает их письмом и в Telegram и ведёт архивы — общий текстовый и HTML-выписки по банкам.
Архивы пригодны для сверки оплат в CRM.

## Из чего состоит

- `sms.ps1` — весь шлюз: опрос модема, разбор PDU, склейка multipart-SMS, рассылка, архивы,
  самовосстановление USB.
- `tests/sms.Tests.ps1` — Pester-тесты.
- `config.example.json` — образец настроек; рабочий `config.json` (SMTP, Telegram) не в git.

