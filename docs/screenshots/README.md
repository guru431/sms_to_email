# Screenshots · Скриншоты

[SMS to Email in English](../../README.md) · [SMS to Email на русском](../../README.ru.md)

Open a screenshot at full size by selecting its thumbnail. The gateway pages are in Russian. The example follows a small publisher collecting payments from a bookshop called **«Книжный Маяк»**. All transactions, names and device readings are fictional.

Нажмите на миниатюру, чтобы открыть снимок в полном размере. В примере небольшое издательство сверяет платежи книжного магазина **«Книжный Маяк»**. Все операции, имена и показания устройств вымышлены.

| Screenshot · Скриншот | What to look for · На что обратить внимание |
| --- | --- |
| <a href="archives.png"><img src="archives.png" alt="Archive index · Обзор архивов" width="320"></a> | **Archive index** · Choose an account to open its statement. The example uses Alfa-Bank.<br><br>**Обзор архивов** · У каждого счёта своя выписка. Для примера откроем Альфа-Банк. |
| <a href="statement.png"><img src="statement.png" alt="A 450-ruble difference · Разница в 450 рублей" width="320"></a> | **Balance check** · Ten texts confirm ten transactions. The yellow row shows a 450 ₽ difference between balances. The amounts alone cannot tell us what caused it.<br><br>**Сверка остатков** · Десять SMS подтверждают десять операций. Жёлтая строка показывает расхождение в 450 ₽. По одним остаткам нельзя определить, куда ушли деньги. |
| <a href="search.png"><img src="search.png" alt="Three credits from the bookshop · Три поступления от магазина" width="320"></a> | **Search** · Select `приход` (credits) and enter `Маяк`. The bookshop paid 12,500 ₽, 8,750 ₽ and 4,750 ₽, a total of **26,000 ₽**.<br><br>**Поиск** · Выберите «приход» и введите «Маяк». Магазин перечислил 12 500 ₽, 8 750 ₽ и 4 750 ₽. Итого **26 000 ₽**. |
| <a href="reconciled.png"><img src="reconciled.png" alt="June 11 after reconciliation · Выписка за 11 июня после сверки" width="320"></a> | **Late SMS** · A delivery charge at 12:10 explains the gap. Filter both dates to June 11 to see the four confirmed transactions and zero difference.<br><br>**Запоздавшая SMS** · Списание за доставку в 12:10 объясняет разницу. Задайте 11 июня в обоих полях даты. В выборке четыре подтверждённые операции, расхождений нет. |
| <a href="status.png"><img src="status.png" alt="Gateway status · Состояние шлюза" width="205"></a> | **Normal operation** · The modem responds on COM7. The gateway has archived all eleven payments and the notification queue is empty.<br><br>**Штатная работа** · Модем отвечает на COM7. Все одиннадцать операций в архиве, очередь уведомлений пуста. |
| <a href="delay.png"><img src="delay.png" alt="Delivery delay · Задержка уведомлений" width="205"></a> | **SMTP timeout** · The last modem poll and archive writes succeeded. The oldest of two queued notifications has been waiting for 32 minutes.<br><br>**Таймаут SMTP** · Последний опрос модема и запись в архивы прошли успешно. Из двух уведомлений в очереди самое старое ждёт отправки 32 минуты. |

## Reproduce the balance check · Как повторить сверку

Run this example from the repository root in Windows PowerShell. It uses the gateway’s parser and statement functions in memory. The three messages arrive out of order. No modem, configuration or archive files are needed.

Выполните пример в Windows PowerShell из корня репозитория. Три SMS приходят не по порядку. Шлюз разбирает их и собирает таблицу в памяти. Модем, конфигурация и файлы архива не нужны.

```powershell
& {
    . .\sms.ps1
    $html = '<table><tbody></tbody></table><div class="footer">Операций: 0 | Неизвестных: 0</div>'
    $messages = [ordered]@{
        '09:34:12' = 'Postupilo 8750.00 schet *0000 ot ООО «Книжный Маяк». Ostatok 53000.00'
        '13:18:20' = 'Spisano 2400.00 schet *0000 v adres Бумажная фабрика «Лист». Ostatok 50150.00'
        '12:10:55' = 'Spisano 450.00 schet *0000 v adres Служба доставки «Стриж». Ostatok 52550.00'
    }
    foreach ($time in $messages.Keys) {
        $payment = ConvertFrom-BankSms 'Alfa-Bank' $messages[$time]
        $entry = New-HtmlEntry $payment "2026.06.11 $time" $false
        $html = (Add-HtmlEntry $html $entry $false).Html
        $counts = Get-FooterCounters $html
        [pscustomobject]@{ Time = $time; Operations = $counts.Operations; Unknown = $counts.Unknown }
    }
}
```

| SMS time · Время SMS | Operations · Операций | Unknown · Расхождений |
| --- | ---: | ---: |
| 09:34:12 | 1 | 0 |
| 13:18:20 | 2 | 1 |
| 12:10:55 | 3 | 0 |

## Capture notes · Как сделаны снимки

The screenshots come from a local browser with network access disabled. Only the statement header and styles were taken from the original bank page. `Update-HtmlArchive` populated an empty table from sample SMS. `Get-StatusData` and `Format-StatusHtml` rendered the normal and delayed delivery scenarios. The account label in the index was replaced with a fictional name.

Снимки сделаны в локальном браузере с отключённой сетью. Из исходной выписки взяты только шапка и стили. Функция `Update-HtmlArchive` заполнила пустую таблицу по тестовым SMS. С помощью `Get-StatusData` и `Format-StatusHtml` получены страницы состояния при штатной работе и задержке доставки. В обзоре архивов имя владельца счёта заменено вымышленным.
