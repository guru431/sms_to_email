# Pester 5+ тесты sms.ps1. Скрипт копируется во временный каталог и dot-source'ится
# оттуда: так он определяет функции без config.json и без основного цикла, а пути
# archive/, check/, log/ от $PSScriptRoot указывают в копию, а не в репозиторий.
# Примеры PDU и SMS используют синтетические данные. Реального времени нет: ожидание ответа модема и паузы идут
# по часам $Clock (Mock Start-Sleep / Get-Date), где тест от них зависит.

BeforeAll {
    $Root = Join-Path ([IO.Path]::GetTempPath()) "sms-to-email-tests-$PID"
    foreach ($d in 'archive', 'check', 'log') {
        New-Item -ItemType Directory -Force -Path (Join-Path $Root $d) | Out-Null
    }
    Copy-Item (Join-Path $PSScriptRoot '..\sms.ps1') $Root -Force
    . (Join-Path $Root 'sms.ps1')

    $Clock = @{ Now = [datetime]'2026-10-05 12:00:00' }

    # Чистое состояние шлюза и пустые check/, log/, текстовый архив.
    function Reset-Gateway {
        $Script:PendingMessages = @{}
        $Script:FlushedGroups = @{}
        $Script:Outbox = [System.Collections.Generic.List[object]]::new()
        $Script:Notifications = [System.Collections.Generic.List[object]]::new()
        $Script:FailedNotifications = [System.Collections.Generic.List[object]]::new()
        $Script:ProcessedPdus = @{}
        $Script:ParseFailures = @{}
        $Script:BankStats = @{}
        $Script:ModemTopology = $null
        $Script:Marks = @{ LastSmsAt = ''; LastQuarantineAt = ''; HtmlGaveUpAt = ''; HtmlGaveUpBank = '' }
        $Script:Health.Streak = 0
        $Script:Health.Modem = 'starting'
        $Script:Health.ArchiveError = ''
        $Script:Health.StateError = ''
        $Script:Health.MemUsed = $null
        $Script:Health.MemTotal = $null
        $Script:LogThrottle = @{}
        foreach ($d in 'check', 'log') {
            Get-ChildItem -LiteralPath (Join-Path $Root $d) -Force | Remove-Item -Recurse -Force
        }
        Remove-Item -LiteralPath $archivePath -Recurse -Force -ErrorAction SilentlyContinue
    }

    # Перезапуск шлюза: память пуста, состояние — только из parts.json.
    function Restart-Gateway {
        $Script:PendingMessages = @{}; $Script:FlushedGroups = @{}
        $Script:Outbox = [System.Collections.Generic.List[object]]::new()
        $Script:Notifications = [System.Collections.Generic.List[object]]::new()
        $Script:ProcessedPdus = @{}; $Script:ParseFailures = @{}
        Load-Parts | Should -BeTrue
    }

    # SMS-DELIVER в UCS2 от +79001234567 (не банк), SCTS 2026.10.05 11:36:00 + $minutes.
    # $udh — байты заголовка (00 03 ref total part — склейка); $cut — отрезать байт с конца.
    function New-TestPdu {
        param([string]$text, [int[]]$udh = @(), [int]$udl = -1, [int]$cut = 0, [int]$minutes = 0, [string]$number = '79001234567')
        $ud = [System.Collections.Generic.List[byte]]::new()
        if ($udh.Count) { $ud.Add([byte]$udh.Count); foreach ($b in $udh) { $ud.Add([byte]$b) } }
        $ud.AddRange([Text.Encoding]::BigEndianUnicode.GetBytes($text))
        if ($udl -lt 0) { $udl = $ud.Count }
        $bytes = @($ud.ToArray())
        if ($cut -gt 0) { $bytes = @($bytes | Select-Object -First ($bytes.Count - $cut)) }
        $t = ([datetime]'2026-10-05 11:36:00').AddMinutes($minutes)
        $bcd = { param($n) $s = '{0:D2}' -f $n; "$($s[1])$($s[0])" }
        $scts = (& $bcd ($t.Year % 100)) + (& $bcd $t.Month) + (& $bcd $t.Day) + (& $bcd $t.Hour) + (& $bcd $t.Minute) + (& $bcd $t.Second) + '21'
        $d = $number
        if ($d.Length % 2) { $d += 'F' }
        $addr = -join (0..($d.Length / 2 - 1) | ForEach-Object { "$($d[2 * $_ + 1])$($d[2 * $_])" })
        $first = if ($udh.Count) { '44' } else { '04' }
        return '00' + $first + ('{0:X2}' -f $number.Length) + '91' + $addr + '0008' + $scts + ('{0:X2}' -f $udl) +
               (-join ($bytes | ForEach-Object { '{0:X2}' -f $_ }))
    }

    # Ответ AT+CMGL на PDU по индексам 0, 1, ...; $declared — заявить другую длину.
    function New-CmglList {
        param([string[]]$pdus, [int]$declared = -1, [switch]$NoOk)
        $out = ''
        for ($i = 0; $i -lt $pdus.Count; $i++) {
            $len = if ($declared -ge 0) { $declared } else { $pdus[$i].Length / 2 - 1 - [Convert]::ToInt32($pdus[$i].Substring(0, 2), 16) }
            $out += "`r`n+CMGL: $i,0,,$len`r`n$($pdus[$i])"
        }
        if (-not $NoOk) { $out += "`r`n`r`nOK`r`n" }
        return $out
    }

    # Модем, сразу отвечающий на каждую команду: AT+CMGL — $list, AT+CMGD — $deleteReply.
    function New-ModemPort {
        param([string]$list, [string]$deleteReply = "`r`nOK`r`n")
        $port = [pscustomobject]@{ Queue = [System.Collections.Generic.Queue[string]]::new()
                                   Sent = [System.Collections.Generic.List[string]]::new()
                                   List = $list; DeleteReply = $deleteReply; Discarded = 0 }
        $port | Add-Member -MemberType ScriptMethod -Name ReadExisting -Value {
            if ($this.Queue.Count -gt 0) { $this.Queue.Dequeue() } else { '' }
        }
        $port | Add-Member -MemberType ScriptMethod -Name Write -Value {
            param($s)
            $this.Sent.Add($s)
            $cmd = $s.TrimEnd("`r")
            $reply = if ($cmd -eq 'AT+CMGL=4') { $this.List } elseif ($cmd -like 'AT+CMGD=*') { $this.DeleteReply } else { "`r`nOK`r`n" }
            $this.Queue.Enqueue($s + $reply)
        }
        $port | Add-Member -MemberType ScriptMethod -Name DiscardInBuffer -Value { $this.Queue.Clear(); $this.Discarded++ }
        return $port
    }

    function Get-Deleted { param($port) @($port.Sent | Where-Object { $_ -like 'AT+CMGD=*' } | ForEach-Object { $_.Trim() }) }

    function Get-ArchiveLines {
        if (-not (Test-Path -LiteralPath $archivePath -PathType Leaf)) { return , @() }
        return , @((Read-TextFile $archivePath) -split "`r?`n" | Where-Object { $_ })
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

    # Архив банка с одной строкой-затравкой: её остаток — последний известный баланс.
    function New-TestArchive {
        param([string]$file, [string]$lastBal, [string]$css = 'credit', [string]$dt = '2026.10.01 10:00:00')
        $seed = if ($lastBal) { "`n      <tr class=`"$css`"><td>$dt</td><td class=`"num income`"></td><td class=`"num expense`"></td><td class=`"num`">$lastBal</td><td>seed</td></tr>" } else { '' }
        $html = @"
<html><body><table><tbody>$seed
    </tbody></table>
<div class="footer">Операций: 1 &nbsp;|&nbsp; Неизвестных: 0</div></body></html>
"@
        $path = Join-Path $Root "archive\$file"
        [IO.File]::WriteAllText($path, $html, [Text.Encoding]::UTF8)
        Remove-Item -LiteralPath "$path.bak" -ErrorAction SilentlyContinue
        return $path
    }

    # Строки, добавленные после затравки; числа — без тонких пробелов-разделителей.
    function Get-Rows {
        param([string]$path, [int]$skip = 1)
        $html = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        $rx = '<tr class="(\w+)"><td>([^<]*)</td><td class="num income">([^<]*)</td><td class="num expense">([^<]*)</td><td class="num">([^<]*)</td><td>([^<]*)</td></tr>'
        $rows = foreach ($m in [regex]::Matches($html, $rx)) {
            [pscustomobject]@{
                Css     = $m.Groups[1].Value
                Dt      = $m.Groups[2].Value
                Income  = $m.Groups[3].Value -replace "[$([char]0x2009) ]", ''
                Expense = $m.Groups[4].Value -replace "[$([char]0x2009) ]", ''
                Balance = $m.Groups[5].Value -replace "[$([char]0x2009) ]", ''
                Comment = $m.Groups[6].Value
            }
        }
        # Запятая — чтобы одна строка не развернулась в объект без .Count (PS 5.1).
        return , @($rows | Select-Object -Skip $skip)
    }

    function Get-Footer {
        param([string]$path)
        $html = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        return [regex]::Match($html, 'Операций: \d+ &nbsp;\|&nbsp; Неизвестных: \d+').Value
    }

    function New-Sms {
        param([string]$bank, [string]$text, [string]$dt = '2026.10.05 11:36:00')
        $d, $t = $dt -split ' '
        return @{ PhoneName = $bank; Text = $text; Date = $d; Time = $t }
    }

    # Часть multipart-SMS в виде, который отдаёт Parse-PDU-Message.
    function New-Part {
        param([int]$ref, [int]$part, [string]$text, [int]$total = 2, [string]$time = '10:47:46')
        return @{
            Index = $part; Phone = 'ETBANK.RU'; PhoneName = 'IP-Business'
            Date = '2026.08.12'; Time = $time; Text = $text
            IsMultipart = $true; MultipartInfo = @{ Ref = $ref; Total = $total; Part = $part; Type = '8bit' }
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
        Decode-7BitGSM (HexToBytes '49B7F90D1086DD6B') 9 -TrimFill | Should -BeExactly 'Info@Bank'
    }

    It 'нулевой септет заполнения в конце адреса не превращается в @' {
        # 7 знаков в 7 байтах: восьмой септет — биты заполнения (длина адреса в целых байтах).
        Decode-7BitGSM (HexToBytes '41E19058341E01') 8 -TrimFill | Should -BeExactly 'ABCDEFG'
    }

    It 'в тексте SMS длина точная: завершающий @ — символ' {
        Decode-7BitGSM ([byte[]]@(0)) 1 | Should -BeExactly '@'
        Decode-7BitGSM (HexToBytes '61F11800') 4 | Should -BeExactly 'abc@'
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

    It 'усечённые данные не выдаются за целую SMS' {
        # UDL=14 (ABCDEFG в UCS2), а данных 12 байт: раньше разбиралось как «ABCDEF».
        Parse-PDU-Message (New-TestPdu 'ABCDEFG' -cut 2) 0 | Should -BeNullOrEmpty
        $Script:LastParseError | Should -Match 'needs 14 bytes, 12 remain'
    }

    It 'пустая SMS — пустой текст, без символа замены' {
        (Parse-PDU-Message (New-TestPdu '') 0).Text | Should -BeExactly ''
    }

    It 'номер части вне 1..Total — PDU не разбирается' {
        Parse-PDU-Message (New-TestPdu 'ZERO' -udh @(0, 3, 7, 2, 0)) 0 | Should -BeNullOrEmpty
        Parse-PDU-Message (New-TestPdu 'THREE' -udh @(0, 3, 7, 2, 3)) 0 | Should -BeNullOrEmpty
        $Script:LastParseError | Should -Be 'part 3 of 2'
    }

    It 'заголовок, вылезающий за свои границы, — PDU не разбирается' {
        Parse-PDU-Message (New-TestPdu 'X' -udh @(0, 9, 1)) 0 | Should -BeNullOrEmpty
        $Script:LastParseError | Should -Match 'overruns'
    }

    It 'пробел на краю части сохраняется до склейки' {
        (Parse-PDU-Message (New-TestPdu '100 ' -udh @(0, 3, 5, 2, 1)) 0).Text | Should -BeExactly '100 '
    }
}

Describe 'Ответ AT+CMGL' {
    It 'длина PDU сверяется с заявленной модемом' {
        $pdu = New-TestPdu 'abc'
        (Split-CmglReply (New-CmglList @($pdu)))[0].Complete | Should -BeTrue
        (Split-CmglReply (New-CmglList @($pdu) -declared 40))[0].Complete | Should -BeFalse
    }

    It 'heartbeat: <name>' -ForEach @(
        @{ name = 'ERROR — модем не читает список'; reply = "AT+CMGL=4`r`r`nERROR`r`n"; class = 'error' }
        @{ name = '+CMS ERROR'; reply = "AT+CMGL=4`r`r`n+CMS ERROR: 321`r`n"; class = 'error' }
        @{ name = 'нет ответа'; reply = ''; class = 'silent' }
        @{ name = 'список оборван без OK'; reply = "AT+CMGL=4`r`r`n+CMGL: 0,0,,28`r`n0791"; class = 'incomplete' }
        @{ name = 'пустой список с OK'; reply = "AT+CMGL=4`r`r`nOK`r`n"; class = 'ok' }
    ) {
        Get-ListReplyClass $reply | Should -Be $class
    }
}

Describe 'Read-AtReply' {
    BeforeEach {
        Mock Start-Sleep { $Clock.Now = $Clock.Now.AddMilliseconds([Math]::Max(1, $Milliseconds)) }
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
    }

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
        $before = $Clock.Now
        Read-AtReply (New-FakePort @()) 200 | Should -Be ''
        ($Clock.Now - $before).TotalMilliseconds | Should -BeGreaterOrEqual 200
    }

    It '+CMS ERROR — конечный код, ждать таймаута не нужно' {
        $before = $Clock.Now
        Read-AtReply (New-FakePort @("AT+CMGD=3`r`r`n+CMS ERROR: 321`r`n")) 5000 | Should -Match 'CMS ERROR'
        ($Clock.Now - $before).TotalMilliseconds | Should -BeLessThan 1000
    }
}

Describe 'Remove-ModemMessage' {
    BeforeEach {
        Mock Start-Sleep { $Clock.Now = $Clock.Now.AddMilliseconds([Math]::Max(1, $Milliseconds)) }
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
    }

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
        $Script:ModemPortInstance | Should -Be 'USB\VID_12D1&PID_1001&MI_00\6&1'
    }
}

Describe 'Test-ParseGiveUp' {
    It 'неразобранное SMS снимается с SIM только на третьей неудаче того же PDU' {
        $Script:ParseFailures = @{}
        (1..3 | ForEach-Object { Test-ParseGiveUp 'PDU1' }) -join ',' | Should -Be 'False,False,True'
        Test-ParseGiveUp 'PDU2' | Should -BeFalse
    }
}

Describe 'Save-Parts / Load-Parts' {
    BeforeEach {
        Reset-Gateway
        $Script:PendingMessages = @{
            'g1' = @{
                Phone = '900'; PhoneName = 'Sberbank'; Date = '2026.10.05'; Time = '11:36:00'; Ref = 5; RefType = '8bit'
                TotalParts = 2; ReceivedParts = @{ '1' = 'первая часть' }; OriginalIndices = @(3)
                Timestamp = '2026-10-05 11:36:05'; LastUpdated = '2026-10-05 11:36:05'; Conflict = $false; Restoring = $false
            }
        }
        $Script:ProcessedPdus = @{ 'A1B2C3' = '2026-10-05 11:30:00' }
        Add-OutboxMessage @{ Phone = '900'; PhoneName = 'Sberbank'; Date = '2026.10.05'; Time = '11:00:00'; Text = 'готовая'; IsIncomplete = $false }
    }

    It 'после перезапуска восстанавливает части, очередь и уже взятые PDU' {
        Save-Parts | Should -BeTrue   # первая запись создаёт parts.json,
        Save-Parts | Should -BeTrue   # вторая заменяет существующий
        Test-Path "$pendingPath.tmp" | Should -BeFalse
        Restart-Gateway
        $p = $Script:PendingMessages['g1']
        $p.ReceivedParts['1']  | Should -Be 'первая часть'
        $p.TotalParts          | Should -Be 2
        $p.OriginalIndices -join ',' | Should -Be '3'
        $Script:ProcessedPdus['A1B2C3'] | Should -Be '2026-10-05 11:30:00'
        $Script:Outbox.Count   | Should -Be 1
        $Script:Outbox[0].Text | Should -Be 'готовая'
    }

    It 'сбой записи оставляет прежний parts.json целым и сообщается вызывающему' {
        Save-Parts | Should -BeTrue
        $before = [IO.File]::ReadAllText($pendingPath)
        # Временный файл занят каталогом — запись падает до замены parts.json.
        New-Item -ItemType Directory -Path "$pendingPath.tmp" | Out-Null
        $Script:PendingMessages = @{}
        Save-Parts | Should -BeFalse
        [IO.File]::ReadAllText($pendingPath) | Should -Be $before
    }

    It 'испорченный parts.json — состояние из предыдущей версии' {
        Save-Parts | Should -BeTrue
        Save-Parts | Should -BeTrue
        [IO.File]::WriteAllText($pendingPath, '{ обрыв')
        Restart-Gateway
        $Script:PendingMessages['g1'].ReceivedParts['1'] | Should -Be 'первая часть'
    }

    It 'не читается ни parts.json, ни .bak — файл откладывается, а не затирается следующей записью' {
        [IO.File]::WriteAllText($pendingPath, '{ обрыв')
        Load-Parts | Should -BeFalse
        $aside = @(Get-ChildItem -LiteralPath (Split-Path $pendingPath) -Filter 'parts.json.unreadable-*')
        $aside.Count | Should -Be 1
        [IO.File]::ReadAllText($aside[0].FullName) | Should -Be '{ обрыв'
    }

    It 'parts.json прежнего формата читается: ссылка склейки — из ключа' {
        $old = '{"ProcessedPdus":{"K1":"2026-10-05 11:30:00"},"PendingMessages":{"ETBANK.RU_120":{"Phone":"ETBANK.RU","PhoneName":"IP-Business","Date":"2026.08.12","Time":"10:47:46","TotalParts":2,"ReceivedParts":{"1":"Счет 4080. Списа"},"OriginalIndices":[0],"Timestamp":"2026-08-12 10:48:00","LastUpdated":"2026-08-12 10:48:00"}},"LastUpdate":"2026-08-12 10:48:00"}'
        [IO.File]::WriteAllText($pendingPath, $old)
        Restart-Gateway
        $Script:PendingMessages['ETBANK.RU_120'].Ref | Should -Be 120
        Process-MultipartMessage (New-Part 120 2 'ние 141.00 RUB.') | Should -Not -BeNullOrEmpty
    }
}

Describe 'Проход модема: SMS уходит с SIM только сохранённой' {
    BeforeEach {
        Reset-Gateway
        # Модем здесь отвечает сразу: шаг часов в секунду сокращает ожидание таймаута до 10 кругов.
        Mock Start-Sleep { $Clock.Now = $Clock.Now.AddSeconds(1) }
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
        $email = $null; $tg_token = $null
    }

    It 'удаление — после записи parts.json; архив — из очереди' {
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'код 1234')))
        Invoke-ModemPass $port | Should -Be 'ok'
        Get-Deleted $port | Should -Be @('AT+CMGD=0')
        (Get-Content -LiteralPath $pendingPath -Raw -Encoding UTF8) | Should -Match 'код 1234'
        Test-Path -LiteralPath $checkPath | Should -BeTrue
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        Get-ArchiveLines | Should -Be @("`"2026.10.05 11:36:00`"`t`"+79001234567`"`t`"код 1234`"")
        $Script:Outbox.Count | Should -Be 0
        Get-Content -LiteralPath $journalPath -Raw | Should -Match "`tread`t0`t"
    }

    It 'parts.json не пишется — ничего не удалено, проход откатан' {
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'код 1234')))
        New-Item -ItemType Directory -Path "$pendingPath.tmp" | Out-Null
        Invoke-ModemPass $port | Should -Be 'ok'
        Get-Deleted $port | Should -BeNullOrEmpty
        $Script:Outbox.Count | Should -Be 0
        $Script:ProcessedPdus.Count | Should -Be 0
        Remove-Item -LiteralPath "$pendingPath.tmp" -Force
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'код 1234')))
        Invoke-ModemPass $port | Should -Be 'ok'
        Get-Deleted $port | Should -Be @('AT+CMGD=0')
        $Script:Outbox.Count | Should -Be 1
    }

    It 'перезапуск после чтения SIM: SMS, не удалённая модемом, только удаляется снова' {
        $list = New-CmglList @((New-TestPdu 'код 1234'))
        Invoke-ModemPass (New-ModemPort $list "`r`n+CMS ERROR: 500`r`n") | Should -Be 'ok'
        Restart-Gateway
        $port = New-ModemPort $list
        Invoke-ModemPass $port | Should -Be 'ok'
        Get-Deleted $port | Should -Be @('AT+CMGD=0')
        $Script:Outbox.Count | Should -Be 1
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        (Get-ArchiveLines).Count | Should -Be 1
    }

    It 'архив не пишется — SMS ждёт в очереди и после перезапуска дописывается один раз' {
        Invoke-ModemPass (New-ModemPort (New-CmglList @((New-TestPdu 'код 1234')))) | Out-Null
        New-Item -ItemType Directory -Path $archivePath | Out-Null
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        $Script:Outbox[0].Archived | Should -BeFalse
        $Script:Outbox[0].Queued | Should -BeTrue      # уведомление архива не ждёт
        Restart-Gateway
        Remove-Item -LiteralPath $archivePath -Force
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        (Get-ArchiveLines).Count | Should -Be 1
        $Script:Outbox.Count | Should -Be 0
    }

    It 'перезапуск до сохранения очереди не дублирует пачку больше 64 КБ: <encoding>' -ForEach @(
        @{ encoding = 'UTF8' }, @{ encoding = 'Unicode' }
    ) {
        param($encoding)
        # Пачка длинных multipart-SMS целиком записана, но её чекпоинт не сохранился.
        # Первые строки уже дальше 64 КБ от конца и после перезапуска остаются в Outbox.
        [IO.File]::WriteAllText($archivePath, '', [Text.Encoding]::$encoding)
        foreach ($i in 0..7) {
            Add-OutboxMessage (New-Sms '+79001234567' ("$i " + ('я' * 5000)) "2026.10.05 11:36:0$i")
        }
        Save-Parts | Should -BeTrue
        New-Item -ItemType Directory -Path "$pendingPath.tmp" | Out-Null
        try { Invoke-Delivery $Clock.Now.AddSeconds(60) }
        finally { Remove-Item -LiteralPath "$pendingPath.tmp" -Force }
        (Get-ArchiveLines).Count | Should -Be 8
        (Get-Item -LiteralPath $archivePath).Length | Should -BeGreaterThan 65536
        $before = Read-TextFile $archivePath
        Restart-Gateway
        $Script:Outbox.Count | Should -Be 8
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        (Get-ArchiveLines).Count | Should -Be 8
        (Read-TextFile $archivePath) | Should -BeExactly $before
        $Script:Outbox.Count | Should -Be 0
    }

    It 'multipart: вторая часть после перезапуска — первая не потеряна' {
        Invoke-ModemPass (New-ModemPort (New-CmglList @((New-TestPdu 'Списание 100 ' -udh @(0, 3, 9, 2, 1))))) | Out-Null
        Restart-Gateway
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'RUB.' -udh @(0, 3, 9, 2, 2))))
        Invoke-ModemPass $port | Out-Null
        Get-Deleted $port | Should -Be @('AT+CMGD=0')
        Restart-Gateway                                   # сбой до архива
        $Script:Outbox.Count | Should -Be 1
        $Script:Outbox[0].Text | Should -BeExactly 'Списание 100 RUB.'
    }

    It 'просроченное multipart после перезапуска уходит недособранным, а не пропадает' {
        Invoke-ModemPass (New-ModemPort (New-CmglList @((New-TestPdu 'Списа' -udh @(0, 3, 9, 2, 1))))) | Out-Null
        $Clock.Now = $Clock.Now.AddMinutes(6)
        Invoke-ModemPass (New-ModemPort (New-CmglList @())) | Out-Null
        Restart-Gateway                                   # сбой до архива
        $Script:Outbox.Count | Should -Be 1
        $Script:Outbox[0].Text | Should -Be 'Списа[MISSING PART 2] [INCOMPLETE: 1/2 parts]'
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        Get-ArchiveLines | Should -Match '"\+79001234567 \(INCOMPLETE: 1/2\)"'
    }

    It 'оборванный ответ — PDU не удаляется и не считается целым' {
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'код 1234')) -declared 60)
        Invoke-ModemPass $port | Should -Be 'ok'
        Get-Deleted $port | Should -BeNullOrEmpty
        $Script:Outbox.Count | Should -Be 0
    }

    It 'неразбираемый PDU — на третьей неудаче в карантин журнала, и только тогда с SIM' {
        $list = New-CmglList @((New-TestPdu 'X' -udh @(0, 3, 7, 2, 5)))
        foreach ($n in 1, 2) {
            $port = New-ModemPort $list
            Invoke-ModemPass $port | Out-Null
            Get-Deleted $port | Should -BeNullOrEmpty
        }
        $port = New-ModemPort $list
        Invoke-ModemPass $port | Out-Null
        Get-Deleted $port | Should -Be @('AT+CMGD=0')
        Get-Content -LiteralPath $journalPath -Raw | Should -Match "`tquarantined`t0`t"
        (Get-Problems $Clock.Now) -join '|' | Should -Match 'карантин|снята с SIM'
    }

    It 'список без финального OK — heartbeat не обновляется, ничего не удаляется' {
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'код 1234')) -NoOk)
        Invoke-ModemPass $port | Should -Be 'incomplete'
        Test-Path -LiteralPath $checkPath | Should -BeFalse
        Get-Deleted $port | Should -BeNullOrEmpty
    }

    It 'занятость памяти модема — из ответа AT+CPMS' {
        $port = New-ModemPort (New-CmglList @())
        $port | Add-Member -Force -MemberType ScriptMethod -Name Write -Value {
            param($s)
            $this.Sent.Add($s)
            $reply = if ($s -like 'AT+CPMS*') { "`r`n+CPMS: 22,23,22,23,22,23`r`n`r`nOK`r`n" } elseif ($s -like 'AT+CMGL*') { $this.List } else { "`r`nOK`r`n" }
            $this.Queue.Enqueue($s + $reply)
        }
        Invoke-ModemPass $port | Out-Null
        $Script:Health.MemUsed | Should -Be 22
        (Get-Problems $Clock.Now) -join '|' | Should -Match 'память модема почти заполнена: 22 из 23'
    }
}

Describe 'Сборка multipart' {
    BeforeEach { Reset-Gateway }

    It 'просроченное сообщение уходит недособранным, в архиве — число пришедших частей' {
        Process-MultipartMessage (New-Part 120 1 'Счет 4080. Списа') | Should -BeNullOrEmpty
        @($Script:PendingMessages.Values)[0].Timestamp = '2020-01-01 00:00:00'
        $flushed = Process-IncompleteMultipart
        $flushed.Count   | Should -Be 1
        $flushed[0].Text | Should -Be 'Счет 4080. Списа[MISSING PART 2] [INCOMPLETE: 1/2 parts]'
        Write-ArchiveFile $flushed[0] | Should -BeTrue
        Get-Content $archivePath -Encoding UTF8 | Should -Match '"IP-Business \(INCOMPLETE: 1/2\)"'
    }

    It 'пробел на границе частей сохраняется' {
        Process-MultipartMessage (New-Part 7 1 'Списание 100 ') | Should -BeNullOrEmpty
        (Process-MultipartMessage (New-Part 7 2 'RUB.')).Text | Should -BeExactly 'Списание 100 RUB.'
    }

    It 'старая часть и новая SMS с тем же номером склейки не смешиваются' {
        Process-MultipartMessage (New-Part 7 1 'OLD-') | Should -BeNullOrEmpty
        Process-MultipartMessage (New-Part 7 2 'NEW' -time '14:00:00') | Should -BeNullOrEmpty
        $Script:PendingMessages.Count | Should -Be 2
    }

    It 'другой текст в занятом номере части — отдельная группа с пометкой конфликта' {
        Process-MultipartMessage (New-Part 7 1 'ПЕРВОЕ ') | Out-Null
        Process-MultipartMessage (New-Part 7 1 'ВТОРОЕ ') | Out-Null
        $done = Process-MultipartMessage (New-Part 7 2 'окончание')
        $done.IsIncomplete | Should -BeTrue
        $done.Text | Should -Match 'multipart conflict'
    }

    It 'повтор той же части тем же текстом — одна часть' {
        Process-MultipartMessage (New-Part 7 1 'раз ') | Out-Null
        Process-MultipartMessage (New-Part 7 1 'раз ') | Should -BeNullOrEmpty
        $Script:PendingMessages.Count | Should -Be 1
        (Process-MultipartMessage (New-Part 7 2 'два')).Text | Should -BeExactly 'раз два'
    }

    It 'опоздавшая часть восстанавливает ушедшее неполным сообщение' {
        Process-MultipartMessage (New-Part 120 1 'Счет 4080. Списа') | Out-Null
        @($Script:PendingMessages.Values)[0].Timestamp = '2020-01-01 00:00:00'
        Process-IncompleteMultipart | Out-Null
        $Script:FlushedGroups.Count | Should -Be 1
        $restored = Process-MultipartMessage (New-Part 120 2 'ние 141.00 RUB.')
        $restored.Text | Should -BeExactly 'Счет 4080. Списание 141.00 RUB.'
        $restored.IsRestored | Should -BeTrue
        $restored.IsIncomplete | Should -BeFalse
        Format-ArchiveLine $restored | Should -Match '^"2026.08.12 10:47:46"\t"IP-Business"\t'
    }
}

Describe 'Cleanup-ProcessedPdus' {
    It 'забывает PDU старше недели и не трогает недособранные части' {
        Mock Get-Date { [datetime]'2026-10-11 12:00:00' }
        $Script:ProcessedPdus = @{ 'OLD' = '2026-10-01 12:00:00'; 'NEW' = '2026-10-10 12:00:00'; 'BAD' = 'garbage' }
        $Script:PendingMessages = @{ 'ETBANK.RU_120' = @{ LastUpdated = '2026-01-01 00:00:00' } }
        $Script:FlushedGroups = @{ 'old' = @{ FlushedAt = '2026-10-09 12:00:00' }; 'new' = @{ FlushedAt = '2026-10-11 11:00:00' } }
        Cleanup-ProcessedPdus
        @($Script:ProcessedPdus.Keys) | Should -Be @('NEW')
        $Script:PendingMessages.ContainsKey('ETBANK.RU_120') | Should -BeTrue
        @($Script:FlushedGroups.Keys) | Should -Be @('new')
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

    It 'одиночный high surrogate перед сущностью на границе не зацикливает нарезку' {
        $hs = [string][char]0xD83D
        $chunks = Split-TelegramText "$hs&amp;xyz" 5
        $chunks -join '|' | Should -BeExactly "$hs|&amp;|xyz"
    }
}

Describe 'Уведомления' {
    BeforeEach {
        Reset-Gateway
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
        $email = 'to@example.com'; $mail_srv = 'smtp.example.com'
        $tg_token = 'T0KEN'; $tg_chat_id = '42'
        $sms = @{ PhoneName = 'Alfa-Bank'; Date = '2026.10.05'; Time = '11:36:00'; Text = 'текст'; Note = '' }
    }

    It 'адрес отправителя письма: <sender>' -ForEach @(
        @{ sender = 'Alfa-Bank'; address = 'Alfa-Bank@sms.example.invalid' }
        @{ sender = 'Some Sender'; address = 'Some_Sender@sms.example.invalid' }
        @{ sender = '+79001234567'; address = '+79001234567@sms.example.invalid' }
        @{ sender = 'a"b@c'; address = 'a_b_c@sms.example.invalid' }
        @{ sender = ''; address = 'sms@sms.example.invalid' }
    ) {
        $a = Get-MailFrom $sender
        $a.Address | Should -Be $address
        $a.DisplayName | Should -Be $sender
    }

    It 'письмо не ушло — повтор по расписанию, Telegram от него не зависит' {
        $script:mailOk = $false
        Mock Send-SmsEmail { $Script:LastSendError = 'smtp down'; $script:mailOk }
        Mock Send-TelegramChunk { $true }
        [void]$Script:Notifications.Add((New-NotificationJob 'Alfa-Bank' @($sms)))
        Send-Notifications $Clock.Now.AddSeconds(60) | Should -BeTrue
        $job = $Script:Notifications[0]
        $job.Telegram.State | Should -Be 'sent'
        $job.Email.State | Should -Be 'pending'
        $job.Email.Attempts | Should -Be 1
        Send-Notifications $Clock.Now.AddSeconds(60) | Out-Null   # ещё рано
        Should -Invoke Send-SmsEmail -Times 1 -Exactly
        $Clock.Now = $Clock.Now.AddMinutes(2)
        $script:mailOk = $true
        Send-Notifications $Clock.Now.AddSeconds(60) | Out-Null
        $Script:Notifications.Count | Should -Be 0
        $Script:FailedNotifications.Count | Should -Be 0
    }

    It 'Telegram: повторяется только не дошедший фрагмент' {
        $long = @{ PhoneName = 'Alfa-Bank'; Date = '2026.10.05'; Time = '11:36:00'; Text = ('x' * 5000); Note = '' }
        $email = $null
        $script:sent = [System.Collections.Generic.List[string]]::new()
        $script:fail = $true
        Mock Send-TelegramChunk { if ($text.StartsWith('x') -and $script:fail) { $Script:LastSendError = 'timeout'; return $false }; $script:sent.Add($text); $true }
        [void]$Script:Notifications.Add((New-NotificationJob 'Alfa-Bank' @($long)))
        $Script:Notifications[0].Telegram.Chunks.Count | Should -BeGreaterThan 1
        Send-Notifications $Clock.Now.AddSeconds(60) | Out-Null
        $script:sent.Count | Should -Be 1
        $Clock.Now = $Clock.Now.AddMinutes(2)
        $script:fail = $false
        Send-Notifications $Clock.Now.AddSeconds(60) | Out-Null
        $script:sent.Count | Should -Be 3   # заголовок один раз и два фрагмента текста
        $Script:Notifications.Count | Should -Be 0
    }

    It 'после всех попыток — в недоставленных; check\retry-notify возвращает только недоставленный канал' {
        Mock Send-SmsEmail { $Script:LastSendError = 'smtp down'; $false }
        Mock Send-TelegramChunk { $true }
        [void]$Script:Notifications.Add((New-NotificationJob 'Alfa-Bank' @($sms)))
        for ($i = 0; $i -lt $Script:MaxNotifyAttempts; $i++) {
            Send-Notifications $Clock.Now.AddSeconds(60) | Out-Null
            $Clock.Now = $Clock.Now.AddMinutes(61)
        }
        $Script:Notifications.Count | Should -Be 0
        $Script:FailedNotifications.Count | Should -Be 1
        (Get-Problems $Clock.Now) -join '|' | Should -Match 'не доставлены за сутки: 1'
        New-Item -ItemType File -Path $retryFlagPath | Out-Null
        Invoke-RetryRequest
        Test-Path -LiteralPath $retryFlagPath | Should -BeFalse
        $Script:Notifications[0].Email.State | Should -Be 'pending'
        $Script:Notifications[0].Telegram.State | Should -Be 'sent'
    }

    It 'зависший канал не держит цикл: бюджет времени итерации' {
        Mock Send-SmsEmail { $Clock.Now = $Clock.Now.AddSeconds(40); $true }
        $tg_token = $null
        foreach ($n in 1..3) { [void]$Script:Notifications.Add((New-NotificationJob "S$n" @($sms))) }
        Send-Notifications $Clock.Now.AddSeconds(60) | Out-Null
        Should -Invoke Send-SmsEmail -Times 2 -Exactly
        $Script:Notifications.Count | Should -Be 1
        $Script:Notifications[0].Email.Attempts | Should -Be 0
    }

    It 'Telegram — с таймаутом, токен в ошибке скрыт' {
        Mock Invoke-RestMethod { throw "500 at https://api.telegram.org/botT0KEN/sendMessage (timeout $TimeoutSec)" }
        Send-TelegramChunk 'x' | Should -BeFalse
        $Script:LastSendError | Should -Match 'bot<token>/'
        $Script:LastSendError | Should -Match 'timeout 20'
    }

    It 'пометка к SMS — в письме и в Telegram' {
        $noted = @{ PhoneName = 'Alfa-Bank'; Date = '2026.10.05'; Time = '11:36:00'; Text = 'текст'; Note = '⚠ формат <не> распознан' }
        Format-TelegramText @($noted) | Should -Match '<i>⚠ формат &lt;не&gt; распознан</i>'
    }
}

Describe 'Update-HtmlArchive' {
    BeforeEach { Reset-Gateway }

    Context 'Сбербанк' {
        It 'сумма с копейками через запятую: копейки не теряются, ложной неизвестной операции нет' {
            $path = New-TestArchive 'sberbank_archive.html' '8 765.44'
            Update-HtmlArchive (New-Sms 'Sberbank' 'СЧЁТ1719 11:36 Зачисление 1 234,56р Баланс: 10 000,00р') | Should -Be 'operation'
            $rows = Get-Rows $path
            $rows.Count      | Should -Be 1
            $rows[0].Css     | Should -Be 'credit'
            $rows[0].Income  | Should -Be '1234.56'
            $rows[0].Balance | Should -Be '10000.00'
            Get-Footer $path | Should -Be 'Операций: 2 &nbsp;|&nbsp; Неизвестных: 0'
        }

        It 'выдача целой суммы с пробелом-разделителем' {
            $path = New-TestArchive 'sberbank_archive.html' '60 052.78'
            Update-HtmlArchive (New-Sms 'Sberbank' 'MIR-3208 09:44 Выдача 60 000р ATM 60000000 Баланс: 52.78р') | Out-Null
            $rows = Get-Rows $path
            $rows[0].Css     | Should -Be 'debit'
            $rows[0].Expense | Should -Be '60000.00'
            $rows[0].Balance | Should -Be '52.78'
            $rows[0].Comment | Should -Be 'Выдача в банкомате'
        }

        It 'не операция — архив не меняется; покупка — «формат не распознан»' {
            $path = New-TestArchive 'sberbank_archive.html' '100.00'
            $before = [IO.File]::ReadAllText($path)
            Update-HtmlArchive (New-Sms 'Sberbank' 'Вход в СберБанк Онлайн в 19:14 по московскому времени. Если входили') | Should -Be 'non-financial'
            Update-HtmlArchive (New-Sms 'Sberbank' 'MIR-0000 11:00 Покупка 1328р SHOP Баланс: 35 642.79р') | Should -Be 'unknown-format'
            [IO.File]::ReadAllText($path) | Should -Be $before
        }
    }

    Context 'Альфа-Банк' {
        It 'поступление' {
            $path = New-TestArchive 'alfa_bank_archive.html' '12 000.00'
            Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Postupilo 15000.00 schet *0001 ot OOO "ROMASHKA" schet *0002. Ostatok 27000.00') | Out-Null
            $rows = Get-Rows $path
            $rows.Count      | Should -Be 1
            $rows[0].Income  | Should -Be '15000.00'
            $rows[0].Balance | Should -Be '27000.00'
            $rows[0].Comment | Should -Be 'Поступление от OOO "ROMASHKA"'
        }

        It 'имя контрагента из SMS — текст, а не разметка' {
            $path = New-TestArchive 'alfa_bank_archive.html' '12 000.00'
            Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Postupilo 1.00 schet *0001 ot <img src=x onerror=alert(1)> & Co schet *0002. Ostatok 12001.00') | Out-Null
            $html = [IO.File]::ReadAllText($path)
            $html | Should -Not -Match '<img'
            $html | Should -Match 'Поступление от &lt;img src=x onerror=alert\(1\)&gt; &amp; Co'
        }

        It 'списание со счётом получателя без звёздочки (формат с июня 2026)' {
            $path = New-TestArchive 'alfa_bank_archive.html' '2 300.00'
            Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Spisano 750.00 schet *0001 p/p No.52 ot 01.07.26 v adres AO "Alfa-Bank" schet 0003. Ostatok 1550.00') | Should -Be 'operation'
            (Get-Rows $path)[0].Comment | Should -Be 'Списание: AO "Alfa-Bank"'
            Get-Footer $path | Should -Be 'Операций: 2 &nbsp;|&nbsp; Неизвестных: 0'
        }

        It 'опоздавшая SMS встаёт по времени и не создаёт ложной неизвестной операции' {
            $path = New-TestArchive 'alfa_bank_archive.html' '100.00' -dt '2026.10.05 10:00:00'
            # В 11:00 списали 20, в 12:00 пришло 30. SMS о 12:00 доставлена первой.
            Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Postupilo 30.00 schet *0001 ot OOO "A" schet *0002. Ostatok 110.00' '2026.10.05 12:00:00') | Out-Null
            (Get-Rows $path).Css -join ',' | Should -Be 'unknown,credit'
            Get-Footer $path | Should -Be 'Операций: 2 &nbsp;|&nbsp; Неизвестных: 1'
            Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Spisano 20.00 schet *0001 p/p No.1 ot 05.10.26 v adres OOO "B" schet 0003. Ostatok 80.00' '2026.10.05 11:00:00') | Out-Null
            $rows = Get-Rows $path
            ($rows | ForEach-Object { "$($_.Css) $($_.Balance)" }) -join ',' | Should -Be 'debit 80.00,credit 110.00'
            Get-Footer $path | Should -Be 'Операций: 3 &nbsp;|&nbsp; Неизвестных: 0'
            Get-LastHtmlBalance ([IO.File]::ReadAllText($path)) | Should -Be 110
        }

        It 'повторная SMS той же операции строку не дублирует' {
            $path = New-TestArchive 'alfa_bank_archive.html' '12 000.00'
            $sms = New-Sms 'Alfa-Bank' 'Postupilo 15000.00 schet *0001 ot OOO "ROMASHKA" schet *0002. Ostatok 27000.00'
            Update-HtmlArchive $sms | Should -Be 'operation'
            Update-HtmlArchive $sms | Should -Be 'duplicate'
            (Get-Rows $path).Count | Should -Be 1
        }

        It 'запись атомарна: рядом прежняя версия .bak, временного файла нет' {
            $path = New-TestArchive 'alfa_bank_archive.html' '12 000.00'
            $before = [IO.File]::ReadAllText($path)
            Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Postupilo 1.00 schet *0001 ot OOO "A" schet *0002. Ostatok 12001.00') | Out-Null
            [IO.File]::ReadAllText("$path.bak") | Should -Be $before
            Test-Path -LiteralPath "$path.tmp" | Should -BeFalse
        }

        It 'нет страницы — исключение, чтобы повторить позже' {
            Remove-Item -LiteralPath (Join-Path $Root 'archive\alfa_bank_archive.html') -ErrorAction SilentlyContinue
            { Update-HtmlArchive (New-Sms 'Alfa-Bank' 'Postupilo 1.00 schet *0001. Ostatok 2.00') } | Should -Throw '*not found*'
        }
    }

    It 'Т-Банк: снятие в банкомате' {
        $path = New-TestArchive 'tbank_archive.html' '40 100.00'
        Update-HtmlArchive (New-Sms 'T-Bank' 'Снятие, карта *0000. 40000 RUB. Банкомат Т-Банка. Доступно 100 RUB') | Out-Null
        $rows = Get-Rows $path
        $rows.Count      | Should -Be 1
        $rows[0].Expense | Should -Be '40000.00'
        $rows[0].Balance | Should -Be '100.00'
        $rows[0].Comment | Should -Be 'Снятие наличных, карта *0000'
    }

    Context 'ИП Примерова' {
        It 'зачисление прибавляется к последнему остатку' {
            $path = New-TestArchive 'ip_business_archive.html' '1 000.00'
            Update-HtmlArchive (New-Sms 'IP-Business' 'Cчет 40802810000000000000. Зачисление 48600.00 RUB. Контрагент ООО "РОМАШКА".') | Out-Null
            $rows = Get-Rows $path
            $rows.Count      | Should -Be 1
            $rows[0].Income  | Should -Be '48600.00'
            $rows[0].Balance | Should -Be '49600.00'
            $rows[0].Comment | Should -Be 'Поступление от ООО "РОМАШКА"'
        }

        It 'сверка остатка с расхождением добавляет неизвестную операцию' {
            $path = New-TestArchive 'ip_business_archive.html' '7 000.00'
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 40802810000000000000. Остаток 7001.89 RUB.') | Should -Be 'snapshot'
            $rows = Get-Rows $path
            $rows.Css -join ',' | Should -Be 'unknown,snapshot'
            $rows[0].Income  | Should -Be '1.89'
            $rows[1].Balance | Should -Be '7001.89'
            Get-Footer $path | Should -Be 'Операций: 1 &nbsp;|&nbsp; Неизвестных: 1'
        }

        It 'остаток до первой сверки неизвестен, а не выдуман из суммы' {
            $path = New-TestArchive 'ip_business_archive.html' ''
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 4080. Списание 10.00 RUB. Контрагент Банк.' '2026.10.05 10:00:00') | Out-Null
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 4080. Остаток 500.00 RUB.' '2026.10.05 11:00:00') | Out-Null
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 4080. Списание 10.00 RUB. Контрагент Банк.' '2026.10.05 12:00:00') | Out-Null
            ((Get-Rows $path 0) | ForEach-Object { "$($_.Css) $($_.Balance)" }) -join ',' | Should -Be 'debit —,snapshot 500.00,debit 490.00'
            Get-Footer $path | Should -Be 'Операций: 3 &nbsp;|&nbsp; Неизвестных: 0'
        }

        It 'опоздавшее списание пересчитывает остатки до сверки и убирает ложную разницу' {
            $path = New-TestArchive 'ip_business_archive.html' '1 000.00' -css 'snapshot' -dt '2026.10.05 10:00:00'
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 4080. Зачисление 100.00 RUB. Контрагент ООО "А".' '2026.10.05 12:00:00') | Out-Null
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 4080. Остаток 1050.00 RUB.' '2026.10.05 13:00:00') | Out-Null
            Get-Footer $path | Should -Be 'Операций: 2 &nbsp;|&nbsp; Неизвестных: 1'
            Update-HtmlArchive (New-Sms 'IP-Business' 'Счет 4080. Списание 50.00 RUB. Контрагент Банк.' '2026.10.05 11:00:00') | Out-Null
            ((Get-Rows $path) | ForEach-Object { "$($_.Css) $($_.Balance)" }) -join ',' | Should -Be 'debit 950.00,credit 1050.00,snapshot 1050.00'
            Get-Footer $path | Should -Be 'Операций: 3 &nbsp;|&nbsp; Неизвестных: 0'
        }
    }

    It 'блок поиска вставляется один раз и не мешает разбору строк' {
        $path = New-TestArchive 'tbank_archive.html' '40 100.00'
        Update-HtmlArchive (New-Sms 'T-Bank' 'Снятие, карта *0000. 40000 RUB. Банкомат Т-Банка. Доступно 100 RUB') | Out-Null
        Update-HtmlArchive (New-Sms 'T-Bank' 'Снятие, карта *0000. 50 RUB. Банкомат Т-Банка. Доступно 50 RUB' '2026.10.05 12:00:00') | Out-Null
        $html = [IO.File]::ReadAllText($path)
        ([regex]::Matches($html, '<!-- sms-ui:')).Count | Should -Be 1
        $block = [regex]::Match($html, '(?s)<!-- sms-ui:.*?<!-- /sms-ui -->').Value
        $block | Should -Not -Match '<tr class=|<td class="num">|</tbody>|Операций:|Неизвестных:'
        Get-LastHtmlBalance $html | Should -Be 50
        $Script:ArchiveUiVersion = 'ui-test'
        try { $html2 = Set-ArchiveUi $html $false } finally { $Script:ArchiveUiVersion = 'ui1' }
        ([regex]::Matches($html2, '<!-- sms-ui:')).Count | Should -Be 1
        $html2 | Should -Match '<!-- sms-ui:ui-test -->'
    }
}

Describe 'Контракт банковских форматов со CRM' {
    BeforeAll {
        $contractPath = Join-Path $PSScriptRoot 'fixtures\bank-sms-contract.json'
        $cases = @((Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json).cases)
    }

    It 'шлюз разбирает каждый формат так, как записано' {
        $bad = foreach ($c in $cases) {
            $r = ConvertFrom-BankSms $c.bank $c.text
            $want = $c.gateway
            if ($null -eq $want) {
                if ($r) { "$($c.id): ждали `$null, получили $($r.Css)" }
                continue
            }
            if (-not $r) { "$($c.id): не разобрано"; continue }
            $num = { param($v) if ($null -eq $v) { '-' } else { ([double]$v).ToString([Globalization.CultureInfo]::InvariantCulture) } }
            $got = "$($r.Css)|$(& $num $r.Amount)|$(& $num $r.Bal)|$($r.Comment)"
            $exp = "$($want.css)|$(& $num $want.amount)|$(& $num $want.balance)|$($want.comment)"
            if ($got -cne $exp) { "$($c.id): $got <> $exp" }
        }
        @($bad) | Should -BeNullOrEmpty
    }

}

Describe 'USB self-healing' {
    BeforeEach {
        Reset-Gateway
        $script:pnp = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-PnpUtil { $script:pnp.Add($arguments -join ' '); @{ ExitCode = 0; Output = '' } }
        $Script:ModemTopology = @{ Device = 'USB\VID_12D1&PID_1003\6&1'; Hub = 'USB\VID_214B&PID_7250\5&9'; Siblings = @('USB\VID_10C4&PID_EA60\0001') }
    }

    It 'видимый, но молчащий модем: пересканирование, перезапуск модема, затем только его хаба' {
        for ($i = 0; $i -lt 12; $i++) {
            Update-ModemHealth 'silent' 'COM5'
            Invoke-ModemRecovery $true
        }
        $script:pnp -join '|' | Should -Be '/scan-devices|/restart-device USB\VID_12D1&PID_1003\6&1|/restart-device USB\VID_214B&PID_7250\5&9'
        Get-Content -LiteralPath $logPath -Raw | Should -Match 'also restarts: USB\\VID_10C4'
    }

    It 'исчезнувший модем перезапускает хаб по последней известной топологии, без перезапуска модема' {
        for ($i = 0; $i -lt 12; $i++) { Update-ModemHealth 'missing' $null; Invoke-ModemRecovery $false }
        $script:pnp -join '|' | Should -Be '/scan-devices|/restart-device USB\VID_214B&PID_7250\5&9'
    }

    It 'успешный обмен обнуляет счёт' {
        foreach ($r in 'silent', 'silent', 'ok', 'silent', 'silent', 'silent') { Update-ModemHealth $r 'COM5'; Invoke-ModemRecovery $true }
        $script:pnp.Count | Should -Be 0
        $Script:Health.Streak | Should -Be 3
    }

    It 'ветка модема неизвестна — хабы не перезапускаются' {
        $Script:ModemTopology = $null
        for ($i = 0; $i -lt 12; $i++) { Update-ModemHealth 'missing' $null; Invoke-ModemRecovery $false }
        $script:pnp -join '|' | Should -Be '/scan-devices'
        Get-Content -LiteralPath $logPath -Raw | Should -Match 'USB branch is unknown, no hub restarted'
    }

    It 'pnputil с ошибкой — в журнале FAILED, а не «перезапущено»' {
        Mock Invoke-PnpUtil { @{ ExitCode = 5; Output = 'Access is denied.' } }
        for ($i = 0; $i -lt 4; $i++) { Update-ModemHealth 'missing' $null; Invoke-ModemRecovery $false }
        Get-Content -LiteralPath $logPath -Raw | Should -Match 'pnputil scan-devices : FAILED, exit 5: Access is denied'
    }

    It 'топология: устройство модема и его хаб — вверх от COM-интерфейса' {
        Mock Get-PnpDeviceProperty -ParameterFilter { $KeyName -eq 'DEVPKEY_Device_Parent' } {
            $up = @{ 'USB\VID_12D1&PID_1003&MI_01\7&1' = 'USB\VID_12D1&PID_1003\6&1'; 'USB\VID_12D1&PID_1003\6&1' = 'USB\VID_214B&PID_7250\5&9'
                     'USB\VID_214B&PID_7250\5&9' = 'USB\ROOT_HUB30\4&2' }
            [pscustomobject]@{ Data = $up[$InstanceId] }
        }
        Mock Get-PnpDeviceProperty -ParameterFilter { $KeyName -eq 'DEVPKEY_Device_Children' } {
            [pscustomobject]@{ Data = @('USB\VID_10C4&PID_EA60\0001', 'USB\VID_12D1&PID_1003\6&1') }
        }
        $t = Get-ModemTopology 'USB\VID_12D1&PID_1003&MI_01\7&1'
        $t.Device | Should -Be 'USB\VID_12D1&PID_1003\6&1'
        $t.Hub | Should -Be 'USB\VID_214B&PID_7250\5&9'
        $t.Siblings | Should -Be @('USB\VID_10C4&PID_EA60\0001')
    }

    It 'политика питания: отказ реестра не считается применённой, новый экземпляр получает её' {
        Mock Get-PnpDevice { [pscustomobject]@{ InstanceId = 'USB\VID_12D1&PID_1003\6&1'; Status = 'OK' } }
        Mock Test-Path { $true }
        Mock Set-ItemProperty { throw 'Access denied' }
        Mock Get-CimInstance { }
        $done = @{}
        Set-ModemPowerPolicy $done | Should -BeFalse
        $done.Count | Should -Be 0
        Mock Set-ItemProperty { }
        Mock Get-ItemProperty { [pscustomobject]@{ SelectiveSuspendEnabled = 0; EnhancedPowerManagementEnabled = 0 } }
        Set-ModemPowerPolicy $done | Should -BeTrue
        $done.ContainsKey('USB\VID_12D1&PID_1003\6&1') | Should -BeTrue
        Mock Get-PnpDevice { [pscustomobject]@{ InstanceId = 'USB\VID_12D1&PID_1003\6&1'; Status = 'OK' }
                             [pscustomobject]@{ InstanceId = 'USB\VID_12D1&PID_1003\7&2'; Status = 'OK' } }
        Set-ModemPowerPolicy $done | Should -BeTrue
        @($done.Keys | Sort-Object) | Should -Be @('USB\VID_12D1&PID_1003\6&1', 'USB\VID_12D1&PID_1003\7&2')
        Get-Content -LiteralPath $logPath -Raw | Should -Match 'registry FAILED \(Access denied\)'
    }
}

Describe 'Состояние и проблемы' {
    BeforeEach {
        Reset-Gateway
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
    }

    It 'тишина — не проблема; застрявший архив и новый формат банка — проблема' {
        @(Get-Problems $Clock.Now).Count | Should -Be 0
        Add-OutboxMessage @{ Phone = '900'; PhoneName = 'Sberbank'; Date = '2026.10.05'; Time = '11:00:00'; Text = 't'; IsIncomplete = $false }
        $Script:Health.ArchiveError = 'disk full'
        Add-BankStat 'Sberbank' 'unknown-format' 'Покупка 1328р SHOP Баланс: 35 642.79р'
        Add-BankStat 'Sberbank' 'unknown-format' 'Покупка 12р SHOP Баланс: 35 630.79р'
        $Clock.Now = $Clock.Now.AddMinutes(10)
        $p = (Get-Problems $Clock.Now) -join '|'
        $p | Should -Match 'архив SMS не пишется 10 мин.*disk full'
        $p | Should -Match 'у Sberbank новый формат SMS: 2 за неделю.*Покупка 9р SHOP Баланс: 9р'
    }

    It 'status.json и status.html пишутся' {
        Write-Status
        $s = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $s.Modem.State | Should -Be 'starting'
        [IO.File]::ReadAllText($statusHtmlPath) | Should -Match 'Проблем нет'
    }
}

Describe 'Обслуживание' {
    BeforeEach { Reset-Gateway }

    It '-Replay по журналу: недостающая строка дописывается один раз, уведомлений нет' {
        Mock Send-Notifications { throw 'no notifications in replay' }
        $pdu = New-TestPdu 'код 1234'
        [IO.File]::WriteAllText($journalPath, "2026-10-05T08:36:00Z`tread`t0`tv`t$pdu`t`r`n")
        Invoke-Replay 'journal' '' $false | Should -Be 0
        Test-Path -LiteralPath $archivePath | Should -BeFalse
        Invoke-Replay 'journal' '' $true | Should -Be 0
        Invoke-Replay 'journal' '' $true | Should -Be 0
        (Get-ArchiveLines).Count | Should -Be 1
    }

    It '-Replay: SMS, лежащая в архиве обрывками, не дописывается второй раз' {
        $pdu = New-TestPdu 'Списание 100 RUB. Контрагент Банк.'
        [IO.File]::WriteAllText($journalPath, "2026-10-05T08:36:00Z`tread`t0`tv`t$pdu`t`r`n")
        Add-Content -LiteralPath $archivePath -Encoding UTF8 -Value "`"2026.10.05 11:36:00`"`t`"+79001234567`"`t`"Списание 100`""
        Add-Content -LiteralPath $archivePath -Encoding UTF8 -Value "`"2026.10.05 11:36:00`"`t`"+79001234567 (INCOMPLETE: 1/2)`"`t`"RUB. Контрагент Банк.`""
        Invoke-Replay 'journal' '' $true | Should -Be 0
        (Get-ArchiveLines).Count | Should -Be 2
    }

    It '-Replay по журналу шлюза собирает multipart из дампов AT+CMGL' {
        $dump = New-CmglList @((New-TestPdu 'раз ' -udh @(0, 3, 4, 2, 1)), (New-TestPdu 'два' -udh @(0, 3, 4, 2, 2)))
        [IO.File]::WriteAllText($logPath, "AT+CMGL Response (raw):`r`n$dump")
        Invoke-Replay 'log' '' $true | Should -Be 0
        (Get-ArchiveLines)[0] | Should -Match '"раз два"$'
    }

    It '-RebuildHtml: неизвестные операции пересчитаны, повторы убраны, недостающее взято из архива' {
        $rows = @(
            '<tr class="credit"><td>2018.10.09 10:00:00</td><td class="num income">1 000.00</td><td class="num expense"></td><td class="num">66 363.50</td><td>Поступление от A</td></tr>'
            '<tr class="unknown"><td>2018.10.09 15:55:00</td><td class="num income"></td><td class="num expense">5 000.00</td><td class="num">51 967.50</td><td>&#x26A0; Неизвестная операция (-5000.00)</td></tr>'
            '<tr class="debit"><td>2018.10.09 15:55:00</td><td class="num income"></td><td class="num expense">9 396.00</td><td class="num">51 967.50</td><td>Списание: B</td></tr>'
            '<tr class="debit"><td>2018.10.09 15:55:00</td><td class="num income"></td><td class="num expense">9 396.00</td><td class="num">51 967.50</td><td>Списание: B</td></tr>'
        ) -join "`n      "
        $path = Join-Path $Root 'archive\alfa_bank_archive.html'
        [IO.File]::WriteAllText($path, "<html><body><table><tbody>`n      $rows`n    </tbody></table><div>Операций: 3 &nbsp;|&nbsp; Неизвестных: 1</div></body></html>", [Text.Encoding]::UTF8)
        Add-Content -LiteralPath $archivePath -Encoding UTF8 -Value "`"2018.10.10 09:00:00`"`t`"Alfa-Bank`"`t`"Spisano 967.50 schet *0001 p/p No.2 v adres C schet 0004. Ostatok 51000.00`""
        $before = [IO.File]::ReadAllText($path)
        Invoke-RebuildHtml 'Alfa-Bank' $true $false | Should -Be 0
        [IO.File]::ReadAllText($path) | Should -Be $before   # пробный прогон ничего не пишет
        Invoke-RebuildHtml 'Alfa-Bank' $true $true | Should -Be 0
        $html = [IO.File]::ReadAllText($path)
        Measure-HtmlArithmetic $html | Should -Be 0
        ((Get-Rows $path 0) | ForEach-Object { "$($_.Css) $($_.Balance)" }) -join ',' | Should -Be 'credit 66363.50,unknown 61363.50,debit 51967.50,debit 51000.00'
        $html | Should -Match 'Операций: 3 &nbsp;\|&nbsp; Неизвестных: 1'
        @(Get-ChildItem -LiteralPath (Join-Path $Root 'archive') -Filter 'alfa_bank_archive.html.bak-*').Count | Should -Be 1
    }

    It '-Diagnose проверяет без порта и отправки и скрывает секреты' {
        $cfg = @{ email = 'to@example.com'; mail_srv = 'smtp'; mail_port = 587; login = 'l'; pass = 'SECRET-PASS'
                  modemFriendlyName = 'HUAWEI*'; telegram_bot_token = 'SECRET-TOKEN'; telegram_chat_id = '1' }
        [IO.File]::WriteAllText($configPath, ($cfg | ConvertTo-Json))
        Mock Write-Host { $script:diag += "$Object`n" }
        $script:diag = ''
        try { Invoke-Diagnose | Out-Null } finally { Remove-Item -LiteralPath $configPath -Force }
        $script:diag | Should -Match 'config pass is set'
        $script:diag | Should -Not -Match 'SECRET'
        $script:diag | Should -Match 'folder check is writable'
    }

    It '-Diagnose: архив, открытый шлюзом на запись, читается; недоступный — FAIL, проверки идут дальше' {
        Add-Content -LiteralPath $archivePath -Encoding UTF8 -Value "`"2026.10.05 11:36:00`"`t`"+79001234567`"`t`"код 1234`""
        Mock Write-Host { $script:diag += "$Object`n" }
        $script:diag = ''
        $lock = [IO.File]::Open($archivePath, 'Append', 'Write', 'Read')   # шлюз дописывает строку
        try { Invoke-Diagnose | Out-Null } finally { $lock.Dispose() }
        $script:diag | Should -Match '\[OK  \] _sms_archive.txt: UTF-8, last line 2026.10.05 11:36:00'
        $script:diag = ''
        $lock = [IO.File]::Open($archivePath, 'Open', 'Read', 'None')
        try { Invoke-Diagnose | Out-Null } finally { $lock.Dispose() }
        $script:diag | Should -Match '\[FAIL\] _sms_archive.txt :'
        $script:diag | Should -Match 'tbank_archive.html'
    }
}
