<p align="center">
  <img src="docs/icon.svg" alt="" width="72" height="72">
</p>

<h1 align="center">SMS to Email</h1>

<p align="center">
  <strong>A Windows SMS gateway for email, Telegram and payment reconciliation.</strong><br>
  Receive texts through a USB modem, forward them to your inbox or chat and search bank transactions in a browser.
</p>

<p align="center">
  <strong>English</strong> · <a href="README.ru.md">Русский</a><br>
  <a href="#features">Features</a> · <a href="#screenshots">Screenshots</a> ·
  <a href="#getting-started">Getting started</a> · <a href="#documentation">Documentation</a>
</p>

[![Alfa-Bank statement with ten transactions and a 450-ruble difference highlighted in yellow](docs/screenshots/statement.png)](docs/screenshots/statement.png)

*The yellow row marks a 450 ₽ gap between the expected balance and the bank’s figure. A [late SMS](docs/screenshots/reconciled.png) identifies the delivery charge. The [gallery](docs/screenshots/README.md) shows the gateway’s Russian interface with fictional transactions and simulated modem readings.*

The gateway runs as a single [PowerShell script](sms.ps1) with a HUAWEI E173 modem. It saves incoming messages to a local queue **before deleting them from the modem**. If the mail server is down, the gateway can still archive texts and update statements. The CRM reads these files directly.

## Features

### Receive and forward messages

- Decode GSM 7-bit and UCS-2 texts and join multipart messages. After five minutes, the gateway marks missing parts. If they arrive within the next day, it delivers the complete message and keeps the earlier record.
- Send by SMTP, Telegram or both. The gateway tracks email and each Telegram fragment separately, so a failed email can be retried without resending a confirmed Telegram message. A lost acknowledgement can still cause a duplicate.
- Give time-sensitive codes priority and an expiry with `notification_rules`. Expired notifications stay out of retries. Use `archive_only` to keep messages local.

### Reconcile payments

- Keep every incoming text in `archive/_sms_archive.txt`, a tab-separated file. Open separate HTML statements for Alfa-Bank, Sberbank, T-Bank and a sole trader’s account in a browser.
- Filter by date, amount, transaction type or counterparty. Totals distinguish confirmed credits and debits from unexplained changes in the balance.
- Trace a payment back to its SMS with `-Explain`. Compare the raw modem records, queue, text archive and statements with `-Audit` before repairing a gap.

### Monitor the gateway

The status page shows the last successful modem poll, memory usage, pending messages, delivery errors and bank counters. Only a complete response to `AT+CMGL` refreshes the heartbeat. A quiet inbox is normal. After repeated failures, the gateway rescans USB devices and can restart the modem or its known hub.

## Screenshots

Open any image at full size. The [full gallery](docs/screenshots/README.md) also shows the [archive index](docs/screenshots/archives.png) and explains how to read the figures.

| **Three payments from one bookshop** | **June 11 after the late SMS** |
| --- | --- |
| [![Searching for Маяк finds three credits totalling 26,000 rubles](docs/screenshots/search.png)](docs/screenshots/search.png) | [![The 450-ruble debit appears at 12:10 and the difference falls to zero](docs/screenshots/reconciled.png)](docs/screenshots/reconciled.png) |

<p align="center">
  <a href="docs/screenshots/status.png"><img src="docs/screenshots/status.png" alt="Healthy modem, up-to-date archives and empty queues" width="260"></a>
  <a href="docs/screenshots/delay.png"><img src="docs/screenshots/delay.png" alt="Two notifications waiting after an SMTP timeout" width="260"></a>
</p>

*The modem responds in both views. The second screenshot shows two notifications waiting for delivery after an SMTP timeout. The oldest has been waiting for 32 minutes.*

## Getting started

### Try the parser without a modem

Run this block from the repository root in Windows PowerShell 5.1. It loads the functions in a temporary scope and parses the late SMS shown above. It skips configuration, modem access and delivery.

```powershell
& {
    . .\sms.ps1
    $sms = 'Spisano 450.00 schet *0000 v adres Служба доставки «Стриж». Ostatok 52550.00'
    ConvertFrom-BankSms 'Alfa-Bank' $sms
}
```

The result includes `Css = debit`, `Amount = 450` and `Bal = 52550`. You can try other examples from the [bank SMS contract](tests/fixtures/bank-sms-contract.json).

### Connect a modem

1. Install the HUAWEI E173 driver and check the COM port name in Windows Device Manager. The driver installer is separate from this repository.
2. Prepare a private data directory with writable `archive`, `check` and `log` folders. Copy the [archive index](examples/index.html) into `archive`, then copy the [empty statement](examples/statement.html) into the same directory as `alfa_bank_archive.html`, `sberbank_archive.html`, `ip_business_archive.html` and `tbank_archive.html`.
3. Copy [config.example.json](config.example.json) to `config.json` in the data directory. Match `modemFriendlyName` to the device. Replace the SMTP and Telegram placeholders, clear unused credentials or set `"archive_only": true`. Restrict access to the configuration, archives, queue and logs. They can contain credentials, payment details and login codes.
4. Check the installation first. Replace the example path below with your data directory.

```powershell
powershell -NoProfile -File .\sms.ps1 -Diagnose -DataRoot C:\SMS\data
```

**Starting the gateway enables real message processing and deletion from modem storage.** Run the following command only when the settings and destination are ready. The loop pauses for 15 seconds between passes.

```powershell
powershell -NoProfile -File .\sms.ps1 -DataRoot C:\SMS\data
```

> **Updating an existing installation?** Back up `sms.ps1` and your data directory. Use [local settings](docs/gateway.md#настройки-установки) to preserve custom sender aliases, statement filenames and the From domain before you replace the script.

## How it works

```mermaid
flowchart LR
    M["USB modem"] -->|AT+CMGL| P["Decode and join SMS"]
    P --> Q["Save check/parts.json"]
    Q -->|AT+CMGD| D["Delete from modem"]
    Q --> A["Text archive"]
    Q --> H["HTML statements"]
    Q --> N["Email and Telegram"]
    A --> C["CRM"]
    H --> C
```

The raw PDU journal in `log/_pdu_journal.txt` supports replay. If the journal is unavailable, the queue retains the raw data until it can be written. The text archive preserves order within each batch. Late messages append to the text file and appear in time order in HTML.

Monitoring reads `check/_sms_work.txt` and `check/status.json`. Open `archive/status.html` to inspect the gateway in a browser. Coordinate any changes to archive filenames, encoding or row formats with the CRM importer.

## Maintenance

Start with a private copy of `archive/`, `check/` and `log/` under `.tmp\sms-copy`. Run these commands from a checkout with `tests/fixtures/`. They never open the modem port or send notifications. The example inspects the first available PDU key from the audit. Include `config.json` in the private copy for `-PreviewRetry` to see which channels are configured.

```powershell
$data = '.\.tmp\sms-copy'
$audit = .\sms.ps1 -Audit -DataRoot $data | ConvertFrom-Json
$audit.Plan
$key = $audit.Messages.PduKeys | Select-Object -First 1
if ($key) { .\sms.ps1 -Explain $key -DataRoot $data }
.\sms.ps1 -PreviewRetry -DataRoot $data
.\sms.ps1 -Replay -DataRoot $data
.\sms.ps1 -RebuildHtml all -FromArchive -DataRoot $data
```

- `-Explain` accepts a PDU key from the selected message. Add `-CandidateRule` to try a parser rule against that message and the shared bank examples.
- `-PreviewRetry` lists pending retries by channel. See the [maintenance guide](docs/maintenance.md) before using `-QueueRetry`. Only `-QueueRetry -Apply` writes a request.
- `-Replay` previews recovery from the journal. Use `-From log` for older modem dumps. `-RebuildHtml` writes previews to `check/rebuild-preview/`. Review the results and stop the gateway for that directory before adding `-Apply` to either command. Only one writer can hold `check/gateway.lock`.

### Tests

The [gateway tests](tests/sms.Tests.ps1) use a simulated serial port. The [statement tests](tests/ledger.Tests.ps1) work on temporary files.

Use Windows PowerShell 5.1 and Pester 5.5 or later. The [test runner](scripts/test.ps1) checks the CLI, runs the suite within a 60-second limit and checks the Git diff.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\test.ps1
```

## Documentation

| Read this | For |
| --- | --- |
| [Русское описание](README.ru.md) | Complete overview in Russian |
| [Screenshot gallery](docs/screenshots/README.md) | Sample payments, reconciliation and delivery status |
| [Maintenance guide](docs/maintenance.md) (Russian) | Selective replay, notification retries, rule testing and recovery |
| [Bank SMS contract](tests/fixtures/bank-sms-contract.json) | Examples with expected gateway and CRM results |
| [Gateway internals](docs/gateway.md) | Read before changing intake, delivery, file formats or tests |

## Contributors

[Codex](https://github.com/codex) and [Claude](https://github.com/claude) assist with this project.
