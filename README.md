# sms_to_email

SMS-шлюз для Windows: USB-модем HUAWEI E173 (AT-команды, PDU) принимает SMS, а скрипт
пересылает их письмом и в Telegram и ведёт архивы — общий текстовый и HTML-выписки по банкам.
Архивы пригодны для сверки оплат в CRM.

## Из чего состоит

- `sms.ps1` — весь шлюз: опрос модема, разбор PDU, склейка multipart-SMS, очередь доставки,
  архивы, уведомления, самовосстановление USB, режимы обслуживания.
- `tests/sms.Tests.ps1` — Pester-тесты; `tests/fixtures/bank-sms-contract.json` — форматы
  банковских SMS, общие с CRM.
- `config.example.json` — образец настроек; рабочий `config.json` (SMTP, Telegram) не в git.

## Как идёт SMS

1. `AT+CMGL` — список SMS на SIM; heartbeat `check/_sms_work.txt` обновляется только на полный
   ответ с финальным OK.
2. Разбор PDU и склейка частей. Очередь хранится в локальном `check/parts.json`, сырой PDU —
   в `log/_pdu_journal.txt`. При недоступном журнале сырой PDU остаётся в состоянии до повтора записи.
3. Только после записи `parts.json` — `AT+CMGD` (удаление с SIM).
4. Из очереди: `archive/_sms_archive.txt`, HTML-выписка банка, письмо и Telegram (с повторами).
5. `check/status.json` и `archive/status.html` — состояние всего пути; мониторинг читает оттуда
   список проблем.

