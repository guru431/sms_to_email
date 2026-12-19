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
    Copy-Item (Join-Path $PSScriptRoot '..\backfill_tbank_2026-08-04.ps1') $Root -Force
    New-Item -ItemType Directory -Force -Path (Join-Path $Root 'tests\fixtures') | Out-Null
    Copy-Item (Join-Path $PSScriptRoot 'fixtures\bank-sms-contract.json') (Join-Path $Root 'tests\fixtures') -Force
    . (Join-Path $Root 'sms.ps1')

    $Clock = @{ Now = [datetime]'2026-10-05 12:00:00' }

    # Чистое состояние шлюза и пустые check/, log/, текстовый архив.
    function Reset-Gateway {
        $Script:PendingMessages = @{}
        $Script:FlushedGroups = @{}
        $Script:Outbox = [System.Collections.Generic.List[object]]::new()
        $Script:Notifications = [System.Collections.Generic.List[object]]::new()
        $Script:FailedNotifications = [System.Collections.Generic.List[object]]::new()
        $Script:NotificationHistory = [System.Collections.Generic.List[object]]::new()
        $Script:PendingJournal = @{}
        $Script:ProcessedPdus = @{}
        $Script:ParseFailures = @{}
        $Script:PendingJournal = @{}
        $Script:AtNeedsSync = $false; $Script:AtSyncProbePending = $false; $Script:LastDeleteIndex = -1
        $Script:BankStats = @{}
        $Script:ModemTopology = $null
        $Script:Marks = @{ LastSmsAt = ''; LastQuarantineAt = ''; HtmlGaveUpAt = ''; HtmlGaveUpBank = '' }
        $Script:Health.Streak = 0
        $Script:Health.Modem = 'starting'
        $Script:Health.LastOkAt = ''
        $Script:Health.IncompletePdus = 0; $Script:Health.DeleteFailures = 0; $Script:Health.DeferredDeletes = 0
        $Script:Health.ArchiveError = ''
        $Script:Health.StateError = ''
        $Script:Health.MemUsed = $null
        $Script:Health.MemTotal = $null
        $Script:LogThrottle = @{}
        $Script:StateLoadBlocked = $false
        $Script:StateUsingBackup = $false
        $script:config = $null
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
        $Script:PendingJournal = @{}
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
            $reply = if ($cmd -eq 'AT+CMGL=4') { $this.List } elseif ($cmd -like 'AT+CMGD=*') { $this.DeleteReply }
            elseif ($cmd -eq 'AT+CMGF?') { "`r`n+CMGF: 0`r`n`r`nOK`r`n" } else { "`r`nOK`r`n" }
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

Describe 'Регрессии сохранности SMS' {
    BeforeEach {
        Reset-Gateway
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
        Mock Start-Sleep { $Clock.Now = $Clock.Now.AddMilliseconds(100) }
        Mock Send-SmsEmail { $true }
        Mock Send-TelegramChunk { $true }
        $Clock.Now = [datetime]'2026-10-05 12:00:00'
    }

    It 'неоднозначная опоздавшая часть остаётся конфликтной и не попадает в HTML' {
        Process-MultipartMessage (New-Part 17 1 'Счет 4080. Зачисление ' -time '10:00:00') | Out-Null
        Process-MultipartMessage (New-Part 17 1 'Счет 4080. Зачисление ' -time '10:10:00') | Out-Null
        # Две независимые ранее отправленные группы с одним reference.
        $g = $Script:PendingMessages.Values | Select-Object -First 1
        $other = ConvertTo-PlainData (($g | ConvertTo-Json -Depth 8) | ConvertFrom-Json)
        $other.Time = '10:10:00'; $other.ReceivedParts['1'] = 'другое начало '
        $Script:PendingMessages['other'] = $other
        foreach ($g in $Script:PendingMessages.Values) { $g.Timestamp = '2026-10-05 10:00:00' }
        Process-IncompleteMultipart | Out-Null
        $m = Process-MultipartMessage (New-Part 17 2 '100.00 RUB. Контрагент Банк.' -time '10:00:00')
        $m.IsIncomplete | Should -BeTrue
        $m.Text | Should -Match 'INCOMPLETE: multipart conflict'
        Update-HtmlArchive $m | Should -Be ''
    }

    It 'сбой чекпоинта после HTML не повторяет ИП, разные Id сохраняют две операции' {
        $path = New-TestArchive 'ip_business_archive.html' '1 000.00' 'snapshot'
        $m = New-Sms 'IP-Business' 'Счет 4080. Списание 100.00 RUB. Контрагент Банк.'
        Add-OutboxMessage $m
        Save-Parts | Should -BeTrue
        Mock Save-Parts { $false }
        Invoke-Delivery ($Clock.Now.AddSeconds(60))
        Restart-Gateway
        Invoke-Delivery ($Clock.Now.AddSeconds(60))
        (Get-Rows $path).Count | Should -Be 1
        Add-OutboxMessage (New-Sms 'IP-Business' $m.Text)
        Invoke-Delivery ($Clock.Now.AddSeconds(60))
        (Get-Rows $path).Count | Should -Be 2
    }

    It 'пересборка сопоставляет одинаковые суммы по контрагенту' {
        $a = New-HtmlEntry @{ Css='credit'; Amount=100; Bal=200; Comment='payer A' } '2026.10.05 11:00:00' $false
        $b = New-HtmlEntry @{ Css='credit'; Amount=100; Bal=300; Comment='payer B' } $a.Dt $false
        $html = '<tbody>' + (New-HtmlRow $a.Css $a.Dt $a.Bal $a.Inc $a.Exp $a.Comment) + (New-HtmlRow $b.Css $b.Dt $b.Bal $b.Inc $b.Exp $b.Comment) + '</tbody>'
        $r = Repair-HtmlTable $html $false @($b, $a)
        $r.Stats.Corrected | Should -Be 0
        $r.Html | Should -Match '200.00</td><td>payer A'
        $r.Html | Should -Match '300.00</td><td>payer B'
    }

    It 'один PDU в двух индексах принимается один раз, два разных — дважды' {
        $pdu = New-TestPdu 'one'
        $port = New-ModemPort (New-CmglList @($pdu, $pdu, (New-TestPdu 'two')))
        Invoke-ModemPass $port | Should -Be 'ok'
        $Script:Outbox.Count | Should -Be 2
        (Get-Deleted $port).Count | Should -Be 3
    }

    It 'повтор PDU внутри пачки тоже откатывается, когда состояние не сохранилось' {
        $pdu = New-TestPdu 'one'
        $port = New-ModemPort (New-CmglList @($pdu,$pdu))
        Mock Save-Parts { $false }
        Invoke-ModemPass $port | Should -Be 'ok'
        $Script:Outbox.Count | Should -Be 0
        $Script:ProcessedPdus.Count | Should -Be 0
        (Get-Deleted $port).Count | Should -Be 0
    }

    It 'оба повреждённых состояния сохраняются, пустое не записывается' {
        [IO.File]::WriteAllText($pendingPath, '{broken')
        [IO.File]::WriteAllText("$pendingPath.bak", '{older')
        Load-Parts | Should -BeFalse
        Save-Parts | Should -BeFalse
        @(Get-Problems) -join ' ' | Should -Match 'восстанов'
        [IO.File]::ReadAllText($pendingPath) | Should -Be '{broken'
        [IO.File]::ReadAllText("$pendingPath.bak") | Should -Be '{older'
    }

    It 'восстановление резервной версии остаётся проблемой после успешного сохранения' {
        Save-Parts | Should -BeTrue
        Save-Parts | Should -BeTrue
        [IO.File]::WriteAllText($pendingPath, '{broken')
        Load-Parts | Should -BeTrue
        Save-Parts | Should -BeTrue
        @(Get-Problems) -join ' ' | Should -Match 'восстанов'
    }

    It 'оборванный хвост не поглощает следующую SMS: <name>' -ForEach @(
        @{ name='UTF-8'; enc=[Text.Encoding]::UTF8 }, @{ name='UTF-16 LE'; enc=[Text.Encoding]::Unicode }
    ) {
        $before = @(Get-ChildItem -LiteralPath $archiveDir -Filter '_sms_archive.txt.tail-*').Count
        [IO.File]::WriteAllText($archivePath, '"2026.10.04 11:00', $enc)
        $m = New-Sms '900' 'следующая'
        Write-ArchiveFile $m | Should -BeTrue
        (Get-ArchiveLines) | Should -Contain (Format-ArchiveLine $m)
        @(Get-ChildItem -LiteralPath $archiveDir -Filter '_sms_archive.txt.tail-*').Count | Should -Be ($before + 1)
    }

    It 'невалидная SCTS не превращается в текущее время' {
        $pdu = New-TestPdu 'bad date'
        $pdu = $pdu.Substring(0, 26) + '31' + $pdu.Substring(28) # месяц 13
        Parse-PDU-Message $pdu 0 | Should -BeNullOrEmpty
        $Clock.Now = $Clock.Now.AddSeconds(1)
        Parse-PDU-Message $pdu 0 | Should -BeNullOrEmpty
        [IO.File]::WriteAllText($journalPath, "now`tread`t0`tv`t$pdu`t`r`n")
        Invoke-Replay 'journal' '' $true | Should -Be 1
        $Clock.Now = $Clock.Now.AddSeconds(1)
        Invoke-Replay 'journal' '' $true | Should -Be 1
        Test-Path $archivePath | Should -BeFalse
    }

    It 'Replay восстанавливает целое, когда в архиве только INCOMPLETE' {
        $pdu = New-TestPdu 'полный текст'
        [IO.File]::WriteAllText($journalPath, "now`tread`t0`tv`t$pdu`t`r`n")
        $m = New-Sms '+79001234567' 'полный [MISSING PART 2] [INCOMPLETE: 1/2 parts]'
        $m.IsIncomplete=$true; $m.ReceivedCount=1; $m.TotalParts=2
        Write-ArchiveFile $m | Should -BeTrue
        Invoke-Replay 'journal' '' $true | Should -Be 0
        (Get-ArchiveLines).Count | Should -Be 2
    }

    It 'Replay сообщает ошибку HTML и исправляет её при повторе с уже записанным TSV' {
        $pdu = New-TestPdu 'Счет 4080. Списание 100.00 RUB. Контрагент Банк.' -number '12345'
        $phoneBook['+12345']='IP-Business'
        [IO.File]::WriteAllText($journalPath, "now`tread`t0`tv`t$pdu`t`r`n")
        $path = Join-Path $archiveDir 'ip_business_archive.html'
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        Invoke-Replay 'journal' '' $true | Should -Be 1
        $path = New-TestArchive 'ip_business_archive.html' '1 000.00' 'snapshot'
        Invoke-Replay 'journal' '' $true | Should -Be 0
        Invoke-Replay 'journal' '' $true | Should -Be 0
        (Get-Rows $path).Count | Should -Be 1
        (Get-ArchiveLines).Count | Should -Be 1
    }

    It 'неуспешный PDU-режим и текстовый список не обновляют heartbeat' {
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'one')))
        Mock Read-AtReply { param($port, $timeoutMs) if ($port.Sent[-1] -like 'AT+CMGF=*') { "`r`nERROR`r`n" } else { "`r`nOK`r`n" } }
        Invoke-ModemPass $port | Should -Be 'error'
        Test-Path $checkPath | Should -BeFalse
    }

    It 'неразобранный текстовый CMGL с OK — ошибка, следующий PDU-список исправен' {
        $port = New-ModemPort "`r`n+CMGL: 1,`"REC READ`",`"900`",,`"26/10/05,11:00:00+12`"`r`nSMS`r`nOK`r`n"
        Invoke-ModemPass $port | Should -Be 'error'
        Test-Path $checkPath | Should -BeFalse
        $port.List = New-CmglList @((New-TestPdu 'one'))
        Invoke-ModemPass $port | Should -Be 'ok'
    }

    It '51 недоставленное уведомление остаётся доступным для ручного повтора' {
        1..51 | ForEach-Object {
            $job = New-NotificationJob 'example' @((New-Sms 'example' 'test'))
            $job.Id = "job$_"; $job.Email.State = 'failed'
            $Script:FailedNotifications.Add($job)
        }
        Cleanup-ProcessedPdus
        $Script:FailedNotifications.Count | Should -Be 51
        New-Item -ItemType File -Path $retryFlagPath | Out-Null
        Invoke-RetryRequest
        $Script:Notifications.Count | Should -Be 51
        $Script:Notifications[0].Id | Should -Be 'job1'
    }

    It 'эксклюзивная блокировка защищает шлюз и -Apply независимо от status.json' {
        [IO.File]::WriteAllText($statusPath, '{"UpdatedUtc":"2000-01-01T00:00:00Z"}')
        $lock = Enter-DataLock
        try {
            { Enter-DataLock } | Should -Throw
            Invoke-Replay 'journal' '' $true | Should -Be 2
            Invoke-RebuildHtml 'all' $false $true | Should -Be 2
        } finally { $lock.Dispose() }
        $next = Enter-DataLock
        $next.Dispose()
    }

    It 'сбой сохранения ручного повтора сохраняет задания и флаг запроса' {
        $job = New-NotificationJob 'example' @((New-Sms 'example' 'test'))
        $job.Id = 'retry1'; $job.Email.State = 'failed'
        $Script:FailedNotifications.Add($job)
        New-Item -ItemType File -Path $retryFlagPath | Out-Null
        Mock Save-Parts { $false }
        Invoke-RetryRequest
        Test-Path $retryFlagPath | Should -BeTrue
        $Script:FailedNotifications.Count | Should -Be 1
        $Script:FailedNotifications[0].Email.State | Should -Be 'failed'
        $Script:Notifications.Count | Should -Be 0
    }
}

Describe 'Сверка и объяснение SMS' {
    BeforeEach {
        Reset-Gateway
        $Clock.Now = [datetime]'2026-10-05 12:00:00'
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
        $phoneBook['+12341']='IP-Business'
        $phoneBook['+12342']='Alfa-Bank'
        $phoneBook['+12343']='Sberbank'
    }

    It 'сверка различает потерянный HTML, INCOMPLETE, повторный PDU и неоперационную SMS; ремонт выборочный' {
        New-TestArchive 'ip_business_archive.html' '1 000.00' 'snapshot' | Out-Null
        $operation = New-TestPdu 'Счет 4080. Списание 100.00 RUB. Контрагент Банк.' -number '12341'
        $incomplete = New-TestPdu 'начало ' -number '12341' -udh @(0,3,21,2,1)
        $login = New-TestPdu 'Kod dlya vhoda: 1234' -number '12342'
        $unknown = New-TestPdu 'Новая покупка 123.00 RUB.' -number '12343'
        $raw = @($operation,$incomplete,$login,$unknown,$operation)
        [IO.File]::WriteAllLines($journalPath, @($raw | ForEach-Object { "now`tread`t0`tv`t$_`t" }), [Text.Encoding]::UTF8)
        Write-ArchiveFile (Process-SingleMessage (Parse-PDU-Message $operation 0)) | Should -BeTrue
        $before = Get-FileHash $journalPath
        $a = Get-PipelineAudit
        $a.DuplicatePdus | Should -Be 1
        @($a.Messages | Where-Object Html -eq 'missing-operation').Count | Should -Be 1
        @($a.Messages | Where-Object Classification -eq 'incomplete').Count | Should -Be 1
        @($a.Messages | Where-Object Classification -eq 'non-financial').Count | Should -Be 1
        @($a.Messages | Where-Object Classification -eq 'unknown-format').Count | Should -Be 1
        $key = Get-PduKey $operation
        Invoke-Replay 'journal' '' $true @($key) | Should -Be 0
        $after = Get-PipelineAudit 'journal' '2026.10.05' '2026.10.05' @($key)
        $after.Messages.Count | Should -Be 1
        $after.Messages[0].Html | Should -Be 'present'
        $after.Plan.Count | Should -Be 0
        (Get-ArchiveLines).Count | Should -Be 1
        (Get-FileHash $journalPath).Hash | Should -Be $before.Hash
        $Script:Notifications.Count | Should -Be 0
    }

    It 'объяснение операции, кода, неполной и неизвестной денежной SMS различается, файловых записей нет' {
        $pdus = @(
            (New-TestPdu 'Счет 4080. Списание 100.00 RUB. Контрагент Банк.' -number '12341'),
            (New-TestPdu 'Kod dlya vhoda: 1234' -number '12342'),
            (New-TestPdu 'начало ' -number '12341' -udh @(0,3,22,2,1)),
            (New-TestPdu 'Новая покупка 123.00 RUB.' -number '12343')
        )
        [IO.File]::WriteAllLines($journalPath, @($pdus | ForEach-Object { "now`tread`t0`tv`t$_`t" }), [Text.Encoding]::UTF8)
        $classes = @($pdus | ForEach-Object { (Get-MessageExplanation (Get-PduKey $_)).Classification })
        $classes -join ',' | Should -Be 'operation,non-financial,incomplete,unknown-format'
        Test-Path $archivePath | Should -BeFalse
        Test-Path $pendingPath | Should -BeFalse
        Test-Path $logPath | Should -BeFalse
    }

    It 'контракт объясняет намеренное исключение из SMS-парсера CRM' {
        foreach ($case in (Get-BankContract).cases | Where-Object gateway) {
            $e = Get-SmsExplanation (New-Sms $case.bank $case.text)
            if ($case.crm) { $e.CrmRoute | Should -Match '^sms-parser' -Because $case.id }
            else { $e.CrmRoute | Should -Match '^HTML-only' -Because $case.id }
        }
    }

    It 'перечисляет повреждённые строки и блокирует запись до проверки источников' {
        $raw = New-TestPdu 'message'
        [IO.File]::WriteAllLines($journalPath, @('broken', "now`tread`tXYZ`tv`t$raw`t", "now`tread`t0`tv`t$raw`t"))
        [IO.File]::WriteAllText($archivePath, 'PRIVATE_TSV_FRAGMENT')
        $a = Get-PipelineAudit
        $a.Messages.Count | Should -Be 1
        $a.SourceIssues.Count | Should -Be 3
        $a.Coverage | Should -Be 'partial'
        $a.Plan[0].Action | Should -Match 'Review source'
        $a.SourceIssues | ConvertTo-Json | Should -Not -Match 'PRIVATE_TSV_FRAGMENT'
        Invoke-Replay 'journal' '' $true @((Get-PduKey $raw)) | Should -Be 1
        [IO.File]::ReadAllText($archivePath) | Should -Be 'PRIVATE_TSV_FRAGMENT'
    }

    It 'выборочный Replay учитывает только выбранные PDU и требует подтверждения целого чтения' {
        $raw = New-TestPdu 'message'
        $key = Get-PduKey $raw
        [IO.File]::WriteAllLines($journalPath, @("now`tparse-failed`t0`tv`t$raw`tPDU of 20 bytes, declared TPDU length 60; attempt 1/3", "now`tparse-failed`t0`tv`t00`tbad"))
        Invoke-Replay 'journal' '' $true @($key) | Should -Be 1
        Test-Path $archivePath | Should -BeFalse
        [IO.File]::AppendAllText($journalPath, "now`tread`t0`tv`t$raw`t`r`n")
        Invoke-Replay 'journal' '' $true @($key) | Should -Be 0
        Invoke-Replay 'journal' '' $true @('UNKNOWN') | Should -Be 1
        (Get-PipelineAudit 'journal' '' '' @($key)).ParseFailures.Count | Should -Be 0
        (Get-ArchiveLines).Count | Should -Be 1
    }

    It 'аудит отличает чужой ID, неверный банковский остаток и отсутствие страницы' {
        $raw = New-TestPdu 'Счет 4080. Списание 100.00 RUB. Контрагент Банк.' -number '12341'
        $key = Get-PduKey $raw
        $message = Process-SingleMessage (Parse-PDU-Message $raw 0)
        [IO.File]::WriteAllText($journalPath, "now`tread`t0`tv`t$raw`t`r`n")
        $path = Join-Path $archiveDir 'ip_business_archive.html'
        Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
        (Get-PipelineAudit).Plan[0].Action | Should -Match 'Restore verified HTML page'
        $foreign = New-HtmlRow 'debit' '2026.10.05 11:36:00' 900 0 100 'Банк' 'other-id'
        [IO.File]::WriteAllText($path, "<tbody>$foreign</tbody>")
        $audit = Get-PipelineAudit
        $audit.Messages[0].Html | Should -Be 'missing-operation'
        $audit.HtmlEvidence[0].State | Should -Be 'source-not-found'
        $snapshot = New-Sms 'IP-Business' ((Get-BankContract).cases | Where-Object id -eq 'ipd-snapshot').text
        $snapshot.EventId = $key
        $explanation = Get-SmsExplanation $snapshot
        $entry = Get-StatementEntry $snapshot $explanation $true
        $wrong = New-HtmlRow 'snapshot' $explanation.Date 1 0 0 $entry.Comment $key
        [IO.File]::WriteAllText($path, "<tbody>$wrong</tbody>")
        (Get-HtmlEvidence $snapshot $explanation) | Should -Be 'differs'
    }

    It 'Replay резервирует старую строку за одной комиссией, выводит HTML-план и применяет его идемпотентно' {
        $path = New-TestArchive 'ip_business_archive.html' '1000.00' 'snapshot'
        $raw = @((New-TestPdu 'Счет 4080. Списание 45.00 RUB. Контрагент Банк.' -number '12341'),
                 (New-TestPdu 'Счет 4080. Списание 45.00 RUB. Контрагент  Банк.' -number '12341'))
        [IO.File]::WriteAllLines($journalPath, @($raw | ForEach-Object { "now`tread`t0`tv`t$_`t" }))
        foreach ($pdu in $raw) { Write-ArchiveFile (Process-SingleMessage (Parse-PDU-Message $pdu 0)) | Should -BeTrue }
        $first = Process-SingleMessage (Parse-PDU-Message $raw[0] 0)
        $legacy = $first.Clone(); $legacy.EventId = ''
        Update-HtmlArchive $legacy | Out-Null
        $before = (Get-FileHash $path).Hash
        $preview = @(Invoke-Replay 'journal' '' $false 6>&1)
        $preview[-1] | Should -Be 0
        ($preview -join "`n") | Should -Match 'link-legacy-row'
        ($preview -join "`n") | Should -Match 'add-operation'
        (Get-FileHash $path).Hash | Should -Be $before
        Invoke-Replay 'journal' '' $true | Should -Be 0
        $after = (Get-FileHash $path).Hash
        Invoke-Replay 'journal' '' $true | Should -Be 0
        (Get-FileHash $path).Hash | Should -Be $after
        $rows = @(Get-HtmlRows (Read-TextFile $path) | Where-Object Css -eq 'debit')
        $rows.Count | Should -Be 2
        $rows[-1].Bal | Should -Be 910
        $rows.EventId | Should -Contain (Get-PduKey $raw[0])
        $rows.EventId | Should -Contain (Get-PduKey $raw[1])
    }

    It 'сверка видит принятую Outbox без записи в PDU-журнале' {
        Add-OutboxMessage (New-Sms 'Alfa-Bank' 'Postupilo 10.00 schet *0001. Ostatok 110.00')
        Save-Parts | Should -BeTrue
        $a = Get-PipelineAudit
        $a.Messages.Count | Should -Be 1
        $a.Messages[0].Journal | Should -Be 'not-found'
        $a.Messages[0].SavedOutbox | Should -Be 1
        $a.Plan[0].Action | Should -Match 'Resume saved outbox'
    }

    It 'кандидат правила проверяется на выбранной записи и всех форматах, но не устанавливается' {
        $m = New-Sms 'Sberbank' 'Новая покупка 123.00 RUB магазин'
        Write-ArchiveFile $m | Should -BeTrue
        $path = Join-Path $Root 'candidate.json'
        [IO.File]::WriteAllText($path, '{"bank":"Sberbank","css":"debit","text_pattern":"^Новая покупка (?<amount>\\d+\\.\\d+) RUB (?<comment>.+)$"}', [Text.Encoding]::UTF8)
        try {
            $e = Get-MessageExplanation 'archive:1' 'journal' $path
            $e.Classification | Should -Be 'unknown-format'
            $e.Candidate.Selected.Amount | Should -Be 123
            $e.Candidate.Contract.Count | Should -Be (Get-BankContract).cases.Count
            $e.Candidate.ContractPassed | Should -BeTrue
            $e.Candidate.Installed | Should -BeFalse
            ConvertFrom-BankSms 'Sberbank' $m.Text | Should -BeNullOrEmpty
        } finally { Remove-Item -LiteralPath $path -Force }
    }

    It 'неоднозначный слабый поиск не меняет остатки' {
        $a = New-HtmlRow 'credit' '2026.10.05 11:00:00' 200 100 0 'payer A'
        $b = New-HtmlRow 'credit' '2026.10.05 11:00:00' 300 100 0 'payer B'
        $x = New-HtmlEntry @{Css='credit'; Amount=100; Bal=999; Comment='payer C'} '2026.10.05 11:00:00' $false
        $r = Repair-HtmlTable "<tbody>$a$b</tbody>" $false @($x)
        $r.Stats.Ambiguous | Should -Be 1
        $r.Stats.Corrected | Should -Be 0
        $r.Stats.Added | Should -Be 0
    }

    It 'пересборка сохраняет два одинаковых настоящих события ИП с разными Id' {
        $path = New-TestArchive 'ip_business_archive.html' '1 000.00' 'snapshot'
        $m = New-Sms 'IP-Business' 'Счет 4080. Списание 100.00 RUB. Контрагент Банк.'
        $m.Id='event1'; Update-HtmlArchive $m | Out-Null
        $m.Id='event2'; Update-HtmlArchive $m | Out-Null
        Write-ArchiveFile $m | Should -BeTrue
        Invoke-RebuildHtml 'IP-Business' $true $true | Should -Be 0
        $rows = Get-Rows $path
        @($rows | Where-Object Css -eq 'debit').Count | Should -Be 2
        $html = Read-TextFile $path
        $html | Should -Match 'sms-event:event1'
        $html | Should -Match 'sms-event:event2'
    }
}

Describe 'Приоритет и срок уведомлений' {
    BeforeEach {
        Reset-Gateway
        $Clock.Now = [datetime]'2026-10-05 12:00:00'
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
        $email='recipient@example.com'; $mail_srv='smtp'
        $tg_token='YOUR_BOT_TOKEN'; $tg_chat_id='YOUR_CHAT_ID'
        $config = @{ notification_rules=@(@{sender='Alfa-Bank'; text_pattern='^Kod dlya vhoda'; priority=10; ttl_seconds=120}) }
        $script:SentTexts = [Collections.Generic.List[string]]::new()
        Mock Send-SmsEmail { param($messages) $script:SentTexts.Add($messages[0].Text); $true }
    }
    It 'старый config без notification_rules и пустой список разрешают запуск' {
        $legacy = '{"email":"recipient@example.com"}' | ConvertFrom-Json
        { Assert-NotificationRules $legacy.notification_rules } | Should -Not -Throw
        { Assert-NotificationRules @() } | Should -Not -Throw
        { Assert-NotificationRules $config.notification_rules } | Should -Not -Throw
    }
    It 'невалидные правила диагностируются той же проверкой, которая защищает запуск' {
        { Assert-NotificationRules @(@{sender='Alfa-Bank'; text_pattern='['; ttl_seconds=120; priority=10}) } | Should -Throw
        { Assert-NotificationRules @(@{sender='Alfa-Bank'; text_pattern='code'; ttl_seconds=0; priority=10}) } | Should -Throw
    }
    It 'готовый новый код обгоняет старый дайджест, денежное сообщение не истекает' {
        $money = New-Sms 'Alfa-Bank' 'Postupilo 10.00 schet *0001. Ostatok 110.00' '2026.10.05 11:00:00'
        $code = New-Sms 'Alfa-Bank' 'Kod dlya vhoda: 1234' '2026.10.05 12:00:00'
        $Script:Notifications.Add((New-NotificationJob 'Alfa-Bank' @($money)))
        $Script:Notifications.Add((New-NotificationJob 'Alfa-Bank' @($code)))
        Send-Notifications ($Clock.Now.AddSeconds(60)) | Should -BeTrue
        $script:SentTexts -join '|' | Should -Be "$($code.Text)|$($money.Text)"
    }
    It 'истёкший код не отправляется и не оживает через retry-notify, банковская операция повторяется' {
        $code = New-Sms 'Alfa-Bank' 'Kod dlya vhoda: 1234' '2026.10.05 11:50:00'
        $job = New-NotificationJob 'Alfa-Bank' @($code)
        $Script:Notifications.Add($job)
        Send-Notifications ($Clock.Now.AddSeconds(60)) | Should -BeTrue
        $job.Email.State | Should -Be 'expired'
        $Script:FailedNotifications.Count | Should -Be 1
        New-Item -ItemType File -Path $retryFlagPath | Out-Null
        Invoke-RetryRequest
        $Script:Notifications.Count | Should -Be 0
        $script:SentTexts.Count | Should -Be 0
        $money = New-Sms 'Alfa-Bank' 'Postupilo 10.00 schet *0001. Ostatok 110.00'
        $Script:Notifications.Add((New-NotificationJob 'Alfa-Bank' @($money)))
        Mock Send-SmsEmail { $script:LastSendError='offline'; $false }
        Send-Notifications ($Clock.Now.AddSeconds(60)) | Should -BeTrue
        $Script:Notifications[0].Email.State | Should -Be 'pending'
        $Script:Notifications[0].Email.ExpiresAt | Should -Be ''
    }

    It 'срок проверяется по каждому каналу: письмо дошло, Telegram к этому времени истёк' {
        $tg_token='TOKEN'; $tg_chat_id='1'
        $code = New-Sms 'Alfa-Bank' 'Kod dlya vhoda: 1234' '2026.10.05 11:58:01'
        $job = New-NotificationJob 'Alfa-Bank' @($code)
        $Script:Notifications.Add($job)
        Mock Send-SmsEmail { $Clock.Now = $Clock.Now.AddSeconds(2); $true }
        Mock Send-TelegramChunk { throw 'expired channel must not send' }
        Send-Notifications ($Clock.Now.AddSeconds(60)) | Should -BeTrue
        $job.Email.State | Should -Be 'sent'
        $job.Telegram.State | Should -Be 'expired'
    }

    It 'широкое правило кодов не ограничивает срок денежной или неизвестной денежной SMS' {
        $config.notification_rules[0].text_pattern='.*'
        $money = New-Sms 'Alfa-Bank' 'Postupilo 10.00 schet *0001. Ostatok 110.00'
        $unknown = New-Sms 'Alfa-Bank' 'Новая покупка 100.00 RUB'
        Get-NotificationPolicy $money | Should -BeNullOrEmpty
        Get-NotificationPolicy $unknown | Should -BeNullOrEmpty
    }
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
    It 'буквенный отправитель, 7 бит (тип адреса <addressType>)' -ForEach @(
        @{ addressType = 'D0' }, @{ addressType = 'D3' }, @{ addressType = 'D8' }
    ) {
        $pdu = '07912120550521F30412D0C196B03E4FBBCBF3390000621020112233004DD0F79C5E87A7D96F50AC0683C15C3018683E4697E920150C068B81DE74D0F3F904898AD86013CA2C8A40F331BA4C07A9603098CC057ACEE961FA7B0D92DD6030980B0603'
        $pdu = $pdu.Substring(0, 20) + $addressType + $pdu.Substring(22)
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

    It 'после таймаута синхронизация ждёт ответ команды с префиксом' {
        $port = New-FakePort @("`r`nOK`r`n", "`r`n+CMGF: 0`r`n", "`r`nOK`r`n")
        $reply = Read-AtReply $port 2000 "`r`n+CMGF:"
        $reply | Should -Be "`r`n+CMGF: 0`r`n`r`nOK`r`n"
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
        $script:config = @{ archive_only = $true }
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

    It 'заголовок без строки PDU между корректными SMS отклоняет весь список' {
        $list = New-CmglList @((New-TestPdu 'one'), (New-TestPdu 'two'))
        $list = $list.Replace('+CMGL: 1,', "+CMGL: 20,0,,27`r`n+CMGL: 1,")
        $port = New-ModemPort $list
        Invoke-ModemPass $port | Should -Be 'error'
        Test-Path -LiteralPath $checkPath | Should -BeFalse
        Get-Deleted $port | Should -BeNullOrEmpty
        $Script:Outbox.Count | Should -Be 0
        $Script:ParseFailures.Count | Should -Be 0
    }

    It 'таймаут необязательной <cmd> оставляет следующий поздний OK за границей прохода' -ForEach @(
        @{ cmd='AT^CURC=0' }, @{ cmd='AT+CSDH=1' }
    ) {
        param($cmd)
        $port = New-ModemPort (New-CmglList @((New-TestPdu 'one')))
        $Script:timedOutCommand = $cmd
        Mock Read-AtReply {
            param($port, $timeoutMs)
            if ($port.Sent[-1].Trim() -eq $Script:timedOutCommand) { return '' }
            return "`r`nOK`r`n"
        }
        Invoke-ModemPass $port | Should -Be 'error'
        $port.Sent[-1].Trim() | Should -Be $cmd
        $Script:AtNeedsSync | Should -BeTrue
        Test-Path -LiteralPath $checkPath | Should -BeFalse
    }

    It 'несколько недочитанных SMS с общим префиксом не считаются попытками и не удаляются' {
        $Script:ProcessedPdus[(Get-PduKey '00')] = Get-Stamp
        foreach ($length in 28, 29) {
            $port = New-ModemPort (New-CmglList @('00','00','00','00') -declared $length)
            Invoke-ModemPass $port | Should -Be 'ok'
            Get-Deleted $port | Should -BeNullOrEmpty
            $Script:ParseFailures.Count | Should -Be 0
        }
        Get-IntakeProblems $Clock.Now | Should -Match 'неполные PDU'
    }

    It 'одинаковые полные PDU считаются одной неудачной попыткой за проход' {
        $invalidPdu = New-TestPdu 'x' -udh @(0, 3, 7, 2, 5)
        $port = New-ModemPort (New-CmglList @($invalidPdu,$invalidPdu,$invalidPdu,$invalidPdu))
        Invoke-ModemPass $port | Should -Be 'ok'
        Get-Deleted $port | Should -BeNullOrEmpty
        $Script:ParseFailures[(Get-PduKey $invalidPdu)] | Should -Be 1
    }

    It 'так и не удалённый PDU после простоя старше недели не принимается заново' {
        $pdu = New-TestPdu 'old queue item'; $list = New-CmglList @($pdu)
        Invoke-ModemPass (New-ModemPort $list "`r`nERROR`r`n") | Should -Be 'ok'
        $Clock.Now = $Clock.Now.AddDays(8)
        Cleanup-ProcessedPdus
        Invoke-ModemPass (New-ModemPort $list) | Should -Be 'ok'
        $Script:Outbox.Count | Should -Be 1
        $Script:ProcessedPdus[(Get-PduKey $pdu)] | Should -Be (Get-Stamp ($Clock.Now.AddSeconds(-1)))
        $Clock.Now = $Clock.Now.AddDays(8)
        Invoke-ModemPass (New-ModemPort (New-CmglList @())) | Should -Be 'ok'
        $Script:ProcessedPdus.Count | Should -Be 0
    }

    It 'удаление без ответа ограничено и на следующем опросе пробует другую ячейку' {
        $pdus = @(1..12 | ForEach-Object { New-TestPdu "message $_" })
        $list = New-CmglList $pdus
        $before = $Clock.Now
        $first = New-ModemPort $list ''
        Invoke-ModemPass $first | Should -Be 'ok'
        ($Clock.Now - $before).TotalSeconds | Should -BeLessThan 22
        Get-Deleted $first | Should -Be @('AT+CMGD=0')
        $next = New-ModemPort $list ''
        Invoke-ModemPass $next | Should -Be 'ok'
        $next.Sent[0].Trim() | Should -Be 'AT+CMGF?'
        Get-Deleted $next | Should -Be @('AT+CMGD=1')
        Get-IntakeProblems $Clock.Now | Should -Match 'не подтверждает удаление SMS'
        $Script:Outbox.Count | Should -Be 12
    }

    It 'сырой PDU дожидается журнала в parts.json, в том числе после перезапуска' {
        $pdu = New-TestPdu 'private synthetic text'; $key = Get-PduKey $pdu
        New-Item -ItemType Directory -Path $journalPath | Out-Null
        try {
            $port = New-ModemPort (New-CmglList @($pdu))
            Invoke-ModemPass $port | Should -Be 'ok'
            Get-Deleted $port | Should -Be @('AT+CMGD=0')
            Restart-Gateway
            $Script:PendingJournal[$key].Pdu | Should -BeExactly $pdu
            Get-IntakeProblems $Clock.Now | Should -Match 'запись PDU-журнала отложена'
        } finally { Remove-Item -LiteralPath $journalPath }
        Flush-PendingJournal
        $Script:PendingJournal.Count | Should -Be 0
        $history = Get-PduHistory $key
        $history.Observations.Stage -join ',' | Should -Be 'read,queued,state-saved'
        $history.LastDeleteResult | Should -Be 'unknown'
        ($history | ConvertTo-Json -Depth 8) | Should -Not -Match "private synthetic text|$pdu"
        Restart-Gateway
        $Script:PendingJournal.Count | Should -Be 0
        $Script:Outbox.Count | Should -Be 1
    }

    It 'история различает принятие, запрос удаления и подтверждение модема' {
        $pdu = New-TestPdu 'private synthetic text'; $key = Get-PduKey $pdu
        Invoke-ModemPass (New-ModemPort (New-CmglList @($pdu)) "`r`nERROR`r`n") | Should -Be 'ok'
        Invoke-ModemPass (New-ModemPort (New-CmglList @($pdu))) | Should -Be 'ok'
        $history = Get-PduHistory $key
        $history.Observations.Stage -join ',' | Should -Be 'read,queued,state-saved,delete-requested,delete-rejected,reread,delete-requested,deleted'
        @($history.Observations.Pass | Sort-Object -Unique).Count | Should -Be 2
        $history.LastConfirmedStage | Should -Be 'deleted'
        $history.LastDeleteResult | Should -Be 'confirmed'
        ($history | ConvertTo-Json -Depth 8) | Should -Not -Match "private synthetic text|$pdu"
    }
}

Describe 'Сборка multipart' {
    BeforeEach { Reset-Gateway }

    It 'начало в PendingMessages не скрывает старую группу из FlushedGroups' {
        $old = New-Part 17 1 'Счет 4080. Списание ' -time '10:00:00'
        Process-MultipartMessage $old | Out-Null
        @($Script:PendingMessages.Values)[0].Timestamp = '2020-01-01 00:00:00'
        Process-IncompleteMultipart | Out-Null
        Process-MultipartMessage (New-Part 17 1 'Счет 4080. Зачисление ' -time '10:10:00') | Out-Null
        Save-Parts | Should -BeTrue
        Restart-Gateway
        $late = New-Part 17 2 '100.00 RUB. Контрагент Банк.' -time '10:00:02'
        $m = Process-MultipartMessage $late
        $m.IsIncomplete | Should -BeTrue
        $m.Text | Should -Match 'Списание .*INCOMPLETE: multipart conflict'
        Update-HtmlArchive $m | Should -Be ''
        $late.MultipartEvidence.Ambiguous | Should -BeTrue
        $late.MultipartEvidence.Candidates.Source -join ',' | Should -Be 'flushed,pending'
        $late.MultipartEvidence.Candidates.SctsGapSeconds -join ',' | Should -Be '2,598'
        $late.MultipartEvidence.Candidates.OccupiedParts | Should -Be @('1','1')
        Save-Parts | Should -BeTrue
        Restart-Gateway
        @($Script:PendingMessages.Values)[0].Conflict | Should -BeTrue
    }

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
        Cleanup-ProcessedPdus @{}
        @($Script:ProcessedPdus.Keys) | Should -Be @('NEW')
        $Script:PendingMessages.ContainsKey('ETBANK.RU_120') | Should -BeTrue
        @($Script:FlushedGroups.Keys) | Should -Be @('new')
    }
}

Describe 'Достоверность SMS-DELIVER' {
    It 'отклоняет неправильный MTI и UDHI без тела' {
        $one = New-TestPdu 'part'
        Parse-PDU-Message ($one.Substring(0,2) + '05' + $one.Substring(4)) 0 | Should -BeNullOrEmpty
        $Script:LastParseError | Should -Be 'PDU is not SMS-DELIVER'
        $empty = New-TestPdu ''
        Parse-PDU-Message ($empty.Substring(0,2) + '44' + $empty.Substring(4)) 0 | Should -BeNullOrEmpty
        $Script:LastParseError | Should -Match 'UDHI set without user data'
    }

    It 'не принимает заголовок склейки неправильной длины или две ссылки' {
        Parse-PDU-Message (New-TestPdu 'part' -udh @(0,2,38,2)) 0 | Should -BeNullOrEmpty
        Parse-PDU-Message (New-TestPdu 'part' -udh @(8,3,38,2,1)) 0 | Should -BeNullOrEmpty
        Parse-PDU-Message (New-TestPdu 'part' -udh @(0,3,1,2,1,0,3,2,2,1)) 0 | Should -BeNullOrEmpty
    }

    It 'отклоняет нечётную длину, лишние октеты и оборванную суррогатную пару UCS2' {
        $half = New-TestPdu 'part' -udl 7 -cut 1
        $extra = New-TestPdu 'part' -udl 4
        $surrogate = (New-TestPdu 'x') -replace '0078$', 'D800'
        foreach ($pdu in $half, $extra, $surrogate) { Parse-PDU-Message $pdu 0 | Should -BeNullOrEmpty }
        $Script:LastParseError | Should -Be 'invalid UCS2 user data'
    }

    It 'перевод строки на стыке частей остаётся разделителем банковских полей и полей TSV' {
        Reset-Gateway
        $head = Parse-PDU-Message (New-TestPdu "Карта1234 Списание 1 000р`r`n" -number '900' -udh @(0,3,9,2,1)) 0
        $tail = Parse-PDU-Message (New-TestPdu 'Баланс: 500.00р' -number '900' -udh @(0,3,9,2,2)) 1
        $head.PhoneName = 'Sberbank'; $tail.PhoneName = 'Sberbank'
        Process-MultipartMessage $head | Out-Null
        $m = Process-MultipartMessage $tail
        $m.Text | Should -Match '1 000р Баланс: 500\.00р$'
        $tsv = Format-ArchiveLine $m
        $tsv -split "`t" | Should -HaveCount 3
        $tsv | Should -Not -Match '[\r\n]'
    }

    It 'сопоставляет SCTS одного момента в двух зонах, сохраняя архивное время' {
        $east = New-TestPdu 'text'
        $utcTime = [datetime]'2026-10-05 08:36:00Z'
        $west = New-TestPdu 'text' -minutes (-240)
        $west = $west.Substring(0,36) + '48' + $west.Substring(38)
        $m1 = Parse-PDU-Message $east 0; $m2 = Parse-PDU-Message $west 0
        (Get-MessageTime $m1).ToString('s') | Should -Be $utcTime.ToUniversalTime().ToString('s')
        (Get-MessageTime $m1) | Should -Be (Get-MessageTime $m2)
        (Process-SingleMessage $m1).Time | Should -Be '11:36:00'
        $bad = $east.Substring(0,36) + 'FF' + $east.Substring(38)
        Parse-PDU-Message $bad 0 | Should -BeNullOrEmpty
        $Script:LastParseError | Should -Be 'invalid SCTS time zone'
    }
}

Describe 'Смена экземпляра USB-модема' {
    It 'ошибка проверки ветки нового экземпляра сбрасывает старый хаб' {
        Reset-Gateway
        $Script:ModemPortInstance = 'new'; $Script:ModemTopology = @{ PortInstance='old'; Device='old-device'; Hub='old-hub' }
        $Script:Health.Modem = 'error'; $Script:Health.Streak = 12
        Mock Get-ModemTopology { throw 'USB branch unavailable' }
        Mock Set-ModemPowerPolicy { $true }
        Mock Invoke-PnpUtil { throw 'unexpected call' }
        Update-ActiveModem 'old' $false
        $Script:ModemTopology | Should -BeNullOrEmpty
        Invoke-ModemRecovery $true
        Should -Invoke Get-ModemTopology -Times 1 -Exactly -ParameterFilter { $portInstanceId -eq 'new' }
        Should -Invoke Set-ModemPowerPolicy -Times 1 -Exactly
        Should -Invoke Invoke-PnpUtil -Times 0 -Exactly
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

Describe 'T-Bank backfill' {
    BeforeEach { Reset-Gateway }

    It 'отказывается менять выписку при открытом lock шлюза' {
        $path = New-TestArchive 'tbank_archive.html' ''
        $before = (Get-FileHash $path).Hash
        $lock = Enter-DataLock
        try { { & (Join-Path $Root 'backfill_tbank_2026-08-04.ps1') -ArchiveTxt $archivePath -HtmlPath $path } | Should -Throw }
        finally { $lock.Dispose() }
        (Get-FileHash $path).Hash | Should -Be $before
    }

    It 'пропускает повреждённые даты и сохраняет корректную операцию (<encoding>)' -ForEach @(
        @{ encoding = 'UTF8' }, @{ encoding = 'Unicode' }
    ) {
        $path = New-TestArchive 'tbank_archive.html' ''
        $text = 'Снятие, карта *0000. 50 RUB. Банкомат Т-Банка. Доступно 100 RUB'
        $lines = @('', 'bad', '2026.02.30 12:00:00', '2026.08.04 25:00:00',
                   '2026.08.04', '2026.08.04 12:00:00') | ForEach-Object {
            '"' + $_ + '"' + "`t" + '"T-Bank"' + "`t" + '"' + $text + '"'
        }
        [IO.File]::WriteAllLines($archivePath, [string[]]$lines, [Text.Encoding]::$encoding)

        & (Join-Path $Root 'backfill_tbank_2026-08-04.ps1') -ArchiveTxt $archivePath -HtmlPath $path

        $rows = Get-Rows $path 0
        $rows.Count | Should -Be 1
        $rows[0].Dt | Should -BeExactly '2026.08.04 12:00:00'
        $rows[0].Expense | Should -Be '50.00'
        $rows[0].Balance | Should -Be '100.00'
        [IO.File]::ReadAllLines($archivePath).Count | Should -Be 6
    }

    It 'оставляет выписку побайтно неизменной без восстанавливаемых операций (<sender>)' -ForEach @(
        @{ sender = 'OtherBank' }, @{ sender = 'T-Bank' }
    ) {
        $path = New-TestArchive 'tbank_archive.html' ''
        $before = (Get-FileHash $path).Hash
        [IO.File]::WriteAllText($archivePath, ('"2026.08.04 12:00:00"' + "`t`"$sender`"`t`"Уведомление`""), [Text.Encoding]::Unicode)

        { & (Join-Path $Root 'backfill_tbank_2026-08-04.ps1') -ArchiveTxt $archivePath -HtmlPath $path } |
            Should -Throw -ExpectedMessage '*no T-Bank statement rows generated*'
        (Get-FileHash $path).Hash | Should -Be $before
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
        (Get-Problems $Clock.Now) -join '|' | Should -Match 'не доставлены: 1'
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

Describe 'Доставка и восстановление очередей' {
    BeforeEach {
        Reset-Gateway
        $Clock.Now = [datetime]'2026-12-12 12:00:00'
        Mock Get-Date { if ($Format) { $Clock.Now.ToString($Format) } else { $Clock.Now } }
        $email = 'recipient@example.com'; $mail_srv = 'smtp.example.com'
        $tg_token = 'TOKEN'; $tg_chat_id = 'CHAT'
        $settings = @{
            email = $email; mail_srv = $mail_srv; mail_port = 587; login = 'sender'; pass = 'SENTINEL-SMTP'
            telegram_bot_token = $tg_token; telegram_chat_id = $tg_chat_id; modemFriendlyName = 'modem'
        }
    }
    AfterEach { Remove-Item -LiteralPath $configPath -Force -ErrorAction SilentlyContinue }

    It 'проверяет форму состояния, использует .bak и сохраняет пригодные основной файл и копию' {
        Process-MultipartMessage (New-Part 120 1 'part') | Should -BeNullOrEmpty
        $Script:Notifications.Add((New-NotificationJob 'example' @((New-Sms 'example' 'two'))))
        $Script:Notifications.Add((New-NotificationJob 'example' @((New-Sms 'example' 'three'))))
        Save-Parts | Should -BeTrue
        Save-Parts | Should -BeTrue
        $workingBackup = [IO.File]::ReadAllText("$pendingPath.bak")
        $invalid = $workingBackup -replace '(?s)"ReceivedParts"\s*:\s*\{[^}]*\}', '"ReceivedParts": ["part"]'
        $invalid | Should -Not -BeExactly $workingBackup
        [IO.File]::WriteAllText($pendingPath, $invalid)
        Load-Parts | Should -BeTrue
        $Script:Marks.StateRecovery | Should -Match 'предыдущая'
        $Script:Notifications.Count | Should -Be 2
        Save-Parts | Should -BeTrue
        [IO.File]::ReadAllText("$pendingPath.bak") | Should -BeExactly $workingBackup
        (Read-GatewayStateFile $pendingPath).Notifications.Count | Should -Be 2
        [IO.File]::WriteAllText($pendingPath, '{}')
        Load-Parts | Should -BeTrue
        $Script:Notifications.Count | Should -Be 2
    }

    It 'неудачная копия повреждённого файла не мешает чтению резервного состояния' {
        Add-OutboxMessage (New-Sms 'example' 'kept on backup')
        Save-Parts | Should -BeTrue
        Save-Parts | Should -BeTrue
        [IO.File]::WriteAllText($pendingPath, '{}')
        Mock Copy-Item { throw 'disk unavailable' }
        Load-Parts | Should -BeTrue
        $Script:Outbox[0].Text | Should -Be 'kept on backup'
        $Script:StateLoadBlocked | Should -BeTrue
        (Get-ProblemCategories $Clock.Now).state -join ' ' | Should -Match 'сохранение остановлено'
        Save-Parts | Should -BeFalse
        [IO.File]::ReadAllText($pendingPath) | Should -BeExactly '{}'
    }

    It 'таймауты SMTP и Telegram ограничены оставшимся временем' {
        $job = New-NotificationJob 'example' @((New-Sms 'example' 'one'))
        $Script:Notifications.Add($job)
        Mock Send-SmsEmail { $timeoutMs | Should -Be 1800; $Clock.Now = $Clock.Now.AddMilliseconds(600); $true }
        Mock Send-TelegramChunk { $timeoutSec | Should -Be 1; $true }
        Send-Notifications $Clock.Now.AddMilliseconds(1800) | Should -BeTrue
        Should -Invoke Send-SmsEmail -Times 1 -Exactly
        Should -Invoke Send-TelegramChunk -Times 1 -Exactly
    }

    It 'не печатает пароль, токен и исходные данные при повреждении JSON' {
        foreach ($entry in @(
            @{ Path=$configPath; Marker='SENTINEL-CONFIG' }
            @{ Path=$pendingPath; Marker='SENTINEL-QUEUE' }
            @{ Path=$statusPath; Marker='SENTINEL-STATUS' }
        )) { [IO.File]::WriteAllText($entry.Path, ('{"secret":"' + $entry.Marker + '",')) }
        Mock Write-Host { $script:diag += "$Object`n" }
        $script:diag = ''
        (Invoke-Diagnose) | Should -Be 1
        Load-Parts | Should -BeFalse
        $script:diag | Should -Not -Match 'SENTINEL-'
        (Read-TextFile $logPath) | Should -Not -Match 'SENTINEL-'
        Get-ChildItem (Split-Path $pendingPath) -Filter 'parts.json.unreadable-*' | Should -HaveCount 1
    }

    It 'одинаково читает правила с кириллицей: UTF-8 BOM=<bom>' -ForEach @(@{bom=$true}, @{bom=$false}) {
        $settings.notification_rules = @(@{ sender='example'; text_pattern='^Код'; ttl_seconds=120; priority=20 })
        [IO.File]::WriteAllText($configPath, ($settings | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($bom))
        $script:config = Read-GatewayConfig
        (Get-NotificationPolicy (New-Sms 'example' 'Код 777')).Priority | Should -Be 20
    }

    It 'оставляет SMS для доставки при потере каналов и поддерживает явный archive_only' {
        $email = $null; $mail_srv = $null; $tg_token = $null
        Add-OutboxMessage (New-Sms 'example' 'pending text')
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        Restart-Gateway
        $Script:Outbox.Count | Should -Be 1
        $Script:Outbox[0].Queued | Should -BeFalse
        (Get-ProblemCategories $Clock.Now).notifications -join ' ' | Should -Match 'нет настроенного канала'
        [IO.File]::WriteAllText($configPath, '{"modemFriendlyName":"modem"}')
        { Read-GatewayConfig } | Should -Throw '*configure SMTP or Telegram*'
        [IO.File]::WriteAllText($configPath, '{"modemFriendlyName":"modem","archive_only":true}')
        $script:config = Read-GatewayConfig
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        $Script:Outbox.Count | Should -Be 0
        $Script:Notifications.Count | Should -Be 0
    }

    It 'таймаут правила не блокирует соседние SMS, а очередь фиксируется до отправки' {
        $script:config = @{ notification_rules = @(@{ sender='example'; text_pattern='^(x+)+$'; ttl_seconds=30; priority=10 }) }
        $tg_token = $null
        foreach ($n in 1..3) {
            $message = New-Sms 'example' 'body' "2026.12.12 11:58:0$n"
            $message.EventId = "evt-$n"
            if ($n -eq 2) { $message.Text = ('x' * 2000) + '!' }
            Add-OutboxMessage $message
        }
        Save-Parts | Should -BeTrue
        Mock Send-SmsEmail {
            @($messages).Count | Should -Be 3
            $saved = Read-GatewayStateFile $pendingPath
            $saved.Outbox.Count | Should -Be 0
            (Get-DeliveryEvidence @{EventId='evt-1'} $saved).Email.Outcome | Should -Be 'unknown'
            $true
        }
        Mock Save-Parts { $false }
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        Should -Invoke Send-SmsEmail -Times 0 -Exactly
        $Script:Outbox.Count | Should -Be 3
        @($Script:Outbox | Where-Object Queued).Count | Should -Be 0
        Mock Save-Parts { Write-FileAtomic $pendingPath (Export-State) ([Text.UTF8Encoding]::new($true)); $true }
        Invoke-Delivery $Clock.Now.AddSeconds(60)
        Should -Invoke Send-SmsEmail -Times 1 -Exactly
        $saved = Read-GatewayStateFile $pendingPath
        foreach ($n in 1..3) {
            $receipt = Get-DeliveryEvidence @{EventId="evt-$n"} $saved
            $receipt.Email.Outcome | Should -Be 'confirmed'
            $receipt.Email.ConfirmedAtUtc | Should -Match 'Z$'
            ($receipt | ConvertTo-Json -Depth 5) | Should -Not -Match 'body|example\.com'
        }
        $saved.NotificationHistory.Count | Should -Be 1
    }

    It 'предпросмотр сообщает причину отказа для каждого повреждённого файла состояния' {
        [IO.File]::WriteAllText("$pendingPath.bak", '{"payload":"private SMS text"')
        { Get-RetryPreview @() @() } | Should -Throw -ExpectedMessage '*parts.json.bak: invalid JSON object*'

        [IO.File]::WriteAllText($pendingPath, '{}')
        { Get-RetryPreview @() @() } |
            Should -Throw -ExpectedMessage '*parts.json: invalid gateway state; parts.json.bak: invalid JSON object'
    }

    It 'предпросмотр и выборочный повтор исключают отклонённые, доставленные и просроченные каналы' {
        [IO.File]::WriteAllText($configPath, ($settings | ConvertTo-Json))
        foreach ($n in 'declined', 'fresh', 'expired') {
            $message = New-Sms 'example' 'SENTINEL-TEXT'
            $job = New-NotificationJob 'example' @($message)
            $job.Id = $n; $job.Email.State = 'failed'
            if ($n -eq 'declined') {
                $job.Created = '2026-11-02 11:12:13'; $job.Telegram.State = 'sent'
            } elseif ($n -eq 'expired') {
                $job.Email.State = 'expired'; $job.Telegram.State = 'sent'
            } else {
                $job.Telegram.State = 'partial'
                $job.Telegram.Chunks = @(@{Text='first'; Sent=$true}, @{Text='second'; Sent=$false})
            }
            $Script:FailedNotifications.Add($job)
        }
        Save-Parts | Should -BeTrue
        $before = [IO.File]::ReadAllText($pendingPath)
        $preview = Get-RetryPreview @('declined', 'fresh', 'expired', 'missing') @('Email', 'Telegram')
        $preview.Email | Should -Be 1
        $preview.TelegramChunks | Should -Be 1
        $preview.MissingJobIds | Should -Be 'missing'
        @($preview.Jobs | Where-Object JobId -eq declined | Where-Object Channel -eq Email).Reason | Should -Be 'declined'
        @($preview.Jobs | Where-Object JobId -eq expired | Where-Object Channel -eq Email).Reason | Should -Be 'expired'
        ($preview | ConvertTo-Json -Depth 6) | Should -Not -Match 'SENTINEL|example\.com'
        [IO.File]::ReadAllText($pendingPath) | Should -BeExactly $before
        Restart-Gateway
        [IO.File]::WriteAllText($retryFlagPath, '{"JobIds":["declined","fresh","expired"],"Channels":["Email"]}')
        Invoke-RetryRequest
        $Script:Notifications.Count | Should -Be 1
        $Script:Notifications[0].Id | Should -Be 'fresh'
        $Script:Notifications[0].Email.State | Should -Be 'pending'
        $Script:Notifications[0].Telegram.State | Should -Be 'partial'
        ($Script:FailedNotifications | Where-Object Id -eq declined).Email.State | Should -Be 'declined'
    }

    It 'показывает пропавший модем и отклоняет будущий timestamp при совпадении версии' {
        [IO.File]::WriteAllText($configPath, ($settings | ConvertTo-Json))
        foreach ($bank in $Script:BankArchives.Keys) { New-TestArchive $Script:BankArchives[$bank].File '' | Out-Null }
        $status = @{
            Version = Get-ScriptVersion (Join-Path $Root 'sms.ps1')
            UpdatedUtc = $Clock.Now.ToUniversalTime().ToString('o')
            Modem = @{State='missing'; LastOkAt='2026-12-12 11:00:00'}
        }
        [IO.File]::WriteAllText($statusPath, ($status | ConvertTo-Json))
        Mock Write-Host { $script:diag += "$Object`n" }
        $script:diag = ''
        (Invoke-Diagnose) | Should -Be 1
        $script:diag | Should -Match '\[OK  \] running status: fresh'
        $script:diag | Should -Match '\[FAIL\] modem: missing'
        $status.UpdatedUtc = $Clock.Now.ToUniversalTime().AddDays(1).ToString('o')
        [IO.File]::WriteAllText($statusPath, ($status | ConvertTo-Json))
        $script:diag = ''
        (Invoke-Diagnose) | Should -Be 1
        $script:diag | Should -Match 'UpdatedUtc is in the future'
        $Script:Health.Streak = 150
        $Script:Health.LastOkAt = '2026-12-12 11:00:00'
        $Script:Health.Modem = 'missing'
        (Get-ProblemCategories $Clock.Now).modem -join ' ' | Should -Match 'нет успешного опроса'
    }
}
