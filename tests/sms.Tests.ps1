# Pester 5+ тесты sms.ps1. Скрипт копируется во временный каталог и dot-source'ится
# оттуда: так он определяет функции без config.json и без основного цикла, а пути
# archive/, check/, log/ от $PSScriptRoot указывают в копию, а не в репозиторий.
# Запуск — CLAUDE.md, раздел «Тесты». PDU — реальные, из log/_sms_log.txt; тексты для
# HTML-архивов — реальные форматы SMS с подменёнными суммами, счетами и контрагентами.

BeforeAll {
    $Root = Join-Path ([IO.Path]::GetTempPath()) "sms-to-email-tests-$PID"
    foreach ($d in 'archive', 'check', 'log') {
        New-Item -ItemType Directory -Force -Path (Join-Path $Root $d) | Out-Null
    }
    Copy-Item (Join-Path $PSScriptRoot '..\sms.ps1') $Root -Force
    . (Join-Path $Root 'sms.ps1')

    # Архив банка с одной строкой-затравкой: её остаток — последний известный баланс.
    function New-TestArchive {
        param([string]$file, [string]$lastBal)
        $html = @"
<html><body><table><tbody>
      <tr class="credit"><td>2026.10.01 10:00:00</td><td class="num income"></td><td class="num expense"></td><td class="num">$lastBal</td><td>seed</td></tr>
    </tbody></table>
<div class="footer">Операций: 1 &nbsp;|&nbsp; Неизвестных: 0</div></body></html>
"@
        $path = Join-Path $Root "archive\$file"
        [IO.File]::WriteAllText($path, $html, [Text.Encoding]::UTF8)
        return $path
    }

    # Строки, добавленные после затравки; числа — без тонких пробелов-разделителей.
    function Get-NewRows {
        param([string]$path)
        $html = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        $rx = '<tr class="(\w+)"><td>[^<]*</td><td class="num income">([^<]*)</td><td class="num expense">([^<]*)</td><td class="num">([^<]*)</td><td>([^<]*)</td></tr>'
        $rows = foreach ($m in [regex]::Matches($html, $rx)) {
            [pscustomobject]@{
                Css     = $m.Groups[1].Value
                Income  = $m.Groups[2].Value -replace '[  ]', ''
                Expense = $m.Groups[3].Value -replace '[  ]', ''
                Balance = $m.Groups[4].Value -replace '[  ]', ''
                Comment = $m.Groups[5].Value
            }
        }
        # Запятая — чтобы одна строка не развернулась в объект без .Count (PS 5.1).
        return , @($rows | Select-Object -Skip 1)
    }

    function Get-Footer {
        param([string]$path)
        $html = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        return [regex]::Match($html, 'Операций: \d+ &nbsp;\|&nbsp; Неизвестных: \d+').Value
    }

    function New-Sms {
        param([string]$bank, [string]$text)
        return @{ PhoneName = $bank; Text = $text; Date = '2026.10.05'; Time = '11:36:00' }
    }

    # Последовательный порт, отдающий ответ модема заранее заданными кусками.
    function New-FakePort {
        param([string[]]$chunks)
        $queue = [System.Collections.Generic.Queue[string]]::new()
        foreach ($c in $chunks) { $queue.Enqueue($c) }
        $port = [pscustomobject]@{ Queue = $queue; Sent = [System.Collections.Generic.List[string]]::new(); Discarded = 0 }
        $port | Add-Member -MemberType ScriptMethod -Name ReadExisting -Value {
            if ($this.Queue.Count -gt 0) { $this.Queue.Dequeue() } else { '' }
        }
        $port | Add-Member -MemberType ScriptMethod -Name Write -Value { param($s) $this.Sent.Add($s) }
        $port | Add-Member -MemberType ScriptMethod -Name DiscardInBuffer -Value { $this.Discarded++ }
        return $port
    }

    # Часть multipart-SMS в виде, который отдаёт Parse-PDU-Message.
    function New-Part {
        param([int]$ref, [int]$part, [string]$text, [int]$total = 2)
        return @{
            Index = $part; Phone = 'ETBANK.RU'; PhoneName = 'IP-Business'
            Date = '2026.08.12'; Time = '10:47:46'; Text = $text
            IsMultipart = $true; MultipartInfo = @{ Ref = $ref; Total = $total; Part = $part }
        }
    }
}

AfterAll {
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Decode-7BitGSM' {
    It 'распаковывает септеты GSM 03.38' {
        Decode-7BitGSM (HexToBytes 'E8329BFD4697D9EC37') 10 | Should -Be 'hellohello'
    }

    It 'алфавит GSM, а не ASCII: @ $ _ и символы через escape 0x1B' {
        Decode-7BitGSM (HexToBytes '00F4BB5D06096AA0081EB4E18537BE4D19') 19 | Should -BeExactly '@home $5 _x [a]€'
    }

    It '@ внутри имени отправителя не теряется' {
        Decode-7BitGSM (HexToBytes '49B7F90D1086DD6B') 9 | Should -BeExactly 'Info@Bank'
    }

    It 'нулевой септет заполнения в конце не превращается в @' {
        # 7 знаков в 7 байтах: восьмой септет — биты заполнения (длина адреса в целых байтах).
        Decode-7BitGSM (HexToBytes '41E19058341E01') 8 | Should -BeExactly 'ABCDEFG'
    }
}

Describe 'Parse-PDU-Message' {
    It 'буквенный отправитель, 7 бит' {
        $pdu = '07912120550521F30412D0C196B03E4FBBCBF3390000621020112233004DD0F79C5E87A7D96F50AC0683C15C3018683E4697E920150C068B81DE74D0F3F904898AD86013CA2C8A40F331BA4C07A9603098CC057ACEE961FA7B0D92DD6030980B0603'
        $m = Parse-PDU-Message $pdu 7
        $m.Phone       | Should -Be 'A-Business'
        $m.PhoneName   | Should -Be 'Alfa-Bank'
        $m.Date        | Should -Be '2026.01.02'
        $m.Time        | Should -Be '11:22:33'
        $m.Text        | Should -Be 'Postupilo 15000.00 schet *0001 ot OOO "EXAMPLE" schet *0002. Ostatok 27000.00'
        $m.IsMultipart | Should -BeFalse
    }

    It 'часть multipart в 7 битах: UDH пропущен по битовому смещению' {
        $pdu = '07912120550521F34412D0C196B03E4FBBCBF33900006210201122330043050003B10201A6F0F43CEC7E83643518CC058381E66374990E52C160B01808FE82839C6F57EC062AE2C36D38BB0C8287F3EDB29B0E72BFE9E97119'
        $m = Parse-PDU-Message $pdu 0
        $m.Text | Should -BeLike 'Spisano 2500.00 schet `*0001 p/p No.17 *'
        $m.MultipartInfo.Ref   | Should -Be 0xB1
        $m.MultipartInfo.Total | Should -Be 2
        $m.MultipartInfo.Part  | Should -Be 1
    }

    It 'часть multipart в UCS2 от цифрового отправителя' {
        $pdu = '07912120550521F3440481103200086210201122330050050003A10401041704340440043004320441044204320443043904420435002C0020044D0442043E00200442043504410442043E0432043E043500200441043E043E043104490435043D04380435002E'
        $m = Parse-PDU-Message $pdu 0
        $m.Phone | Should -Be '0123'
        $m.Date  | Should -Be '2026.01.02'
        $m.Time  | Should -Be '11:22:33'
        $m.Text  | Should -BeLike 'Здравствуйте, это тестовое сообщение.*'
        $m.MultipartInfo.Total | Should -Be 4
        $m.MultipartInfo.Part  | Should -Be 1
    }
}

Describe 'Read-AtReply' {
    It 'дочитывает до своего OK: запоздалый OK команды инициализации не обрывает AT+CMGL' {
        $port = New-FakePort @(
            "AT+CSDH=1`r", '', "`r`nOK`r`n",
            "AT+CMGL=4`r`r`n+CMGL: 0,0,,1`r`n0011", "`r`n`r`nOK`r`n"
        )
        $init = Read-AtReply $port 2000
        $init | Should -Match "`r`nOK`r`n"
        $init | Should -Not -Match '\+CMGL:'
        $list = Read-AtReply $port 2000
        $list | Should -Match '\+CMGL: 0,0,,1\r\n0011\r\n\r\nOK\r\n$'
    }

    It 'молчащий модем — выход по таймауту с пустым ответом' {
        Read-AtReply (New-FakePort @()) 200 | Should -Be ''
    }
}

Describe 'Remove-ModemMessage' {
    It 'удалено только по OK модема, и этот OK прочитан до следующей команды' {
        $port = New-FakePort @("AT+CMGD=3`r", '', "`r`nOK`r`n", "AT+CMGD=4`r`r`nOK`r`n")
        Remove-ModemMessage $port 3 2000 | Should -BeTrue
        Remove-ModemMessage $port 4 2000 | Should -BeTrue
        $port.Sent -join '|' | Should -Be "AT+CMGD=3`r|AT+CMGD=4`r"
    }

    It 'ERROR модема — не удалено' {
        $port = New-FakePort @("AT+CMGD=3`r`r`n+CMS ERROR: 321`r`n")
        Remove-ModemMessage $port 3 200 | Should -BeFalse
        $port.Discarded | Should -Be 0
    }

    It 'нет ответа — не удалено, буфер сброшен от запоздалого OK' {
        $port = New-FakePort @()
        Remove-ModemMessage $port 3 200 | Should -BeFalse
        $port.Discarded | Should -Be 1
    }
}

Describe 'Get-ModemPort' {
    BeforeAll {
        $modemFriendlyName = 'HUAWEI Mobile Connect - 3G PC UI Interface*'   # как в config.json
        function New-Device { param($name) [pscustomobject]@{ InstanceId = 'USB\VID_12D1&PID_1001&MI_00\6&1'; Name = $name } }
    }

    It 'имя устройства без (COMn) — не порт: модем не найден' {
        # Так 2026-10-06 «нашёлся» порт «USB Mass Storage Device» и обнулил счёт пропусков модема.
        Mock Get-PnpDevice { New-Device 'HUAWEI Mobile Connect - 3G Modem'; New-Device 'USB Mass Storage Device' }
        Get-ModemPort | Should -BeNullOrEmpty
    }

    It 'порт берётся из имени устройства с (COMn), сколько бы устройств ни нашлось' {
        Mock Get-PnpDevice { New-Device 'USB Mass Storage Device'; New-Device 'HUAWEI Mobile Connect - 3G PC UI Interface (COM5)' }
        Get-ModemPort | Should -Be 'COM5'
    }
}

Describe 'Test-ParseGiveUp' {
    It 'неразобранное SMS удаляется только на третьей неудаче того же PDU' {
        $Script:ParseFailures = @{}
        (1..3 | ForEach-Object { Test-ParseGiveUp 'PDU1' }) -join ',' | Should -Be 'False,False,True'
        Test-ParseGiveUp 'PDU2' | Should -BeFalse
    }
}

Describe 'Save-Parts / Load-Parts' {
    BeforeEach {
        Remove-Item -LiteralPath $pendingPath, "$pendingPath.tmp" -Recurse -Force -ErrorAction SilentlyContinue
        $Script:PendingMessages = @{
            '900_5' = @{
                Phone = '900'; PhoneName = 'Sberbank'; Date = '2026.10.05'; Time = '11:36:00'
                TotalParts = 2; ReceivedParts = @{ '1' = 'первая часть' }; OriginalIndices = @(3)
                Timestamp = '2026-10-05 11:36:05'; LastUpdated = '2026-10-05 11:36:05'
            }
        }
        $Script:ProcessedPdus = @{ 'A1B2C3' = '2026-10-05 11:30:00' }
    }

    It 'после перезапуска восстанавливает недособранные части и уже обработанные PDU' {
        Save-Parts @{}                      # первая запись создаёт parts.json,
        Save-Parts $Script:PendingMessages  # вторая заменяет существующий
        Test-Path "$pendingPath.tmp" | Should -BeFalse
        $Script:PendingMessages = @{}; $Script:ProcessedPdus = @{}
        Load-Parts
        $p = $Script:PendingMessages['900_5']
        $p.ReceivedParts['1']  | Should -Be 'первая часть'
        $p.TotalParts          | Should -Be 2
        $p.OriginalIndices -join ',' | Should -Be '3'
        $Script:ProcessedPdus['A1B2C3'] | Should -Be '2026-10-05 11:30:00'
    }

    It 'сбой записи оставляет прежний parts.json целым' {
        Save-Parts $Script:PendingMessages
        $before = [IO.File]::ReadAllText($pendingPath)
        # Временный файл занят каталогом — запись падает до замены parts.json.
        New-Item -ItemType Directory -Path "$pendingPath.tmp" | Out-Null
        $Script:PendingMessages = @{}
        Save-Parts $Script:PendingMessages
        [IO.File]::ReadAllText($pendingPath) | Should -Be $before
    }
}

Describe 'Сборка multipart' {
    BeforeEach {
        $Script:PendingMessages = @{}
        Remove-Item -LiteralPath $archivePath -Force -ErrorAction SilentlyContinue
    }

    It 'просроченное сообщение уходит недособранным, в архиве — число пришедших частей' {
        Process-MultipartMessage (New-Part 120 1 'Счет 4080. Списа') | Should -BeNullOrEmpty
        $Script:PendingMessages['ETBANK.RU_120'].Timestamp = '2020-01-01 00:00:00'
        $flushed = Process-IncompleteMultipart
        $flushed.Count   | Should -Be 1
        $flushed[0].Text | Should -Be 'Счет 4080. Списа[MISSING PART 2] [INCOMPLETE: 1/2 parts]'
        Write-ArchiveFile $flushed[0]
        Get-Content $archivePath -Encoding UTF8 | Should -Match '"IP-Business \(INCOMPLETE: 1/2\)"'
    }

    It 'часть, опоздавшая после отправки недособранного, не теряется' {
        Process-MultipartMessage (New-Part 120 1 'Счет 4080. Списа') | Out-Null
        $Script:PendingMessages['ETBANK.RU_120'].Timestamp = '2020-01-01 00:00:00'
        Process-IncompleteMultipart | Out-Null
        Process-MultipartMessage (New-Part 120 2 'ние 141.00 RUB.') | Should -BeNullOrEmpty
        $Script:PendingMessages['ETBANK.RU_120'].ReceivedParts['2'] | Should -Be 'ние 141.00 RUB.'
    }
}

Describe 'Cleanup-ProcessedPdus' {
    It 'забывает PDU старше недели и не трогает недособранные части' {
        Mock Get-Date { [datetime]'2026-10-11 12:00:00' }
        $Script:ProcessedPdus = @{ 'OLD' = '2026-10-01 12:00:00'; 'NEW' = '2026-10-10 12:00:00'; 'BAD' = 'garbage' }
        $Script:PendingMessages = @{ 'ETBANK.RU_120' = @{ LastUpdated = '2026-01-01 00:00:00' } }
        Cleanup-ProcessedPdus
        @($Script:ProcessedPdus.Keys) | Should -Be @('NEW')
        $Script:PendingMessages.ContainsKey('ETBANK.RU_120') | Should -BeTrue
    }
}

Describe 'Split-TelegramText' {
    It 'короткий текст — одним сообщением без изменений' {
        $text = "<b>SMS from 900</b>`n`n<b>2026.10.05 11:36:00</b>`nтекст`n"
        $chunks = Split-TelegramText $text
        $chunks.Count | Should -Be 1
        $chunks[0]    | Should -BeExactly $text
    }

    It 'строка длиннее лимита режется по длине, но не внутри HTML-сущности' {
        $line = ('a' * 7) + '&amp;' + ('b' * 10)   # сущность пересекает границу 10
        $chunks = Split-TelegramText "head`n$line" 10
        $chunks | ForEach-Object { $_.Length | Should -BeLessOrEqual 10 }
        $chunks -join '|' | Should -BeExactly 'head|aaaaaaa|&amp;bbbbb|bbbbb'
    }
}

Describe 'Update-HtmlArchive' {
    Context 'Сбербанк' {
        It 'сумма с копейками через запятую: копейки не теряются, ложной неизвестной операции нет' {
            $path = New-TestArchive 'sberbank_archive.html' '8 765.44'
            Update-HtmlArchive (New-Sms 'Sberbank' 'СЧЁТ1719 11:36 Зачисление 1 234,56р Баланс: 10 000,00р')
            $rows = Get-NewRows $path
            $rows.Count      | Should -Be 1
            $rows[0].Css     | Should -Be 'credit'
            $rows[0].Income  | Should -Be '1234.56'
            $rows[0].Balance | Should -Be '10000.00'
            Get-Footer $path | Should -Be 'Операций: 2 &nbsp;|&nbsp; Неизвестных: 0'
        }

        It 'сумма с копейками через точку' {
            $path = New-TestArchive 'sberbank_archive.html' '1 000.00'
            Update-HtmlArchive (New-Sms 'Sberbank' 'СЧЁТ1719 09:07 Перевод 300.50р от Иван И. Баланс: 1 300.50р')
            $rows = Get-NewRows $path
            $rows.Count     | Should -Be 1
            $rows[0].Income | Should -Be '300.50'
        }

        It 'выдача целой суммы с пробелом-разделителем' {
            $path = New-TestArchive 'sberbank_archive.html' '60 052.78'
            Update-HtmlArchive (New-Sms 'Sberbank' 'MIR-3208 09:44 Выдача 60 000р ATM 60000000 Баланс: 52.78р')
            $rows = Get-NewRows $path
            $rows.Count      | Should -Be 1
            $rows[0].Css     | Should -Be 'debit'
            $rows[0].Expense | Should -Be '60000.00'
            $rows[0].Balance | Should -Be '52.78'
            $rows[0].Comment | Should -Be 'Выдача в банкомате'
        }

        It 'плата за уведомления' {
            $path = New-TestArchive 'sberbank_archive.html' '5 012.78'
            Update-HtmlArchive (New-Sms 'Sberbank' 'СЧЁТ1719 03:27 Оплата уведомлений 59р до 06.08.25. Баланс: 4953,78р')
            $rows = Get-NewRows $path
            $rows.Count      | Should -Be 1
            $rows[0].Expense | Should -Be '59.00'
            $rows[0].Balance | Should -Be '4953.78'
        }

        It 'не операция — архив не меняется' {
            $path = New-TestArchive 'sberbank_archive.html' '100.00'
            $before = [IO.File]::ReadAllText($path)
            Update-HtmlArchive (New-Sms 'Sberbank' 'Вход в СберБанк Онлайн в 19:14 по московскому времени. Если входили')
            [IO.File]::ReadAllText($path) | Should -Be $before
        }
    }

    It 'Альфа-Банк: поступление' {
        $path = New-TestArchive 'alfa_bank_archive.html' '12 000.00'
        Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Postupilo 15000.00 schet *0001 ot OOO "ROMASHKA" schet *0002. Ostatok 27000.00')
        $rows = Get-NewRows $path
        $rows.Count      | Should -Be 1
        $rows[0].Income  | Should -Be '15000.00'
        $rows[0].Balance | Should -Be '27000.00'
        $rows[0].Comment | Should -Be 'Поступление от OOO "ROMASHKA"'
    }

    It 'Т-Банк: снятие в банкомате' {
        $path = New-TestArchive 'tbank_archive.html' '40 100.00'
        Update-HtmlArchive (New-Sms 'T-Bank' 'Снятие, карта *0000. 40000 RUB. Банкомат Т-Банка. Доступно 100 RUB')
        $rows = Get-NewRows $path
        $rows.Count      | Should -Be 1
        $rows[0].Expense | Should -Be '40000.00'
        $rows[0].Balance | Should -Be '100.00'
        $rows[0].Comment | Should -Be 'Снятие наличных, карта *0000'
    }

    Context 'ИП Примерова' {
        It 'зачисление прибавляется к последнему остатку' {
            $path = New-TestArchive 'ip_business_archive.html' '1 000.00'
            Update-HtmlArchive (New-Sms 'IP-Business' 'Cчет 40802810000000000000. Зачисление 48600.00 RUB. Контрагент ООО "РОМАШКА".')
            $rows = Get-NewRows $path
            $rows.Count      | Should -Be 1
            $rows[0].Income  | Should -Be '48600.00'
            $rows[0].Balance | Should -Be '49600.00'
            $rows[0].Comment | Should -Be 'Поступление от ООО "РОМАШКА"'
        }

        It 'сверка остатка с расхождением добавляет неизвестную операцию' {
            $path = New-TestArchive 'ip_business_archive.html' '7 000.00'
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 40802810000000000000. Остаток 7001.89 RUB.')
            $rows = Get-NewRows $path
            $rows.Css -join ',' | Should -Be 'unknown,snapshot'
            $rows[0].Income  | Should -Be '1.89'
            $rows[1].Balance | Should -Be '7001.89'
            Get-Footer $path | Should -Be 'Операций: 1 &nbsp;|&nbsp; Неизвестных: 1'
        }
    }
}
