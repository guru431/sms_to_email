BeforeAll {
    $root = Join-Path $TestDrive 'ledger'
    foreach ($directory in 'archive', 'check') {
        New-Item -ItemType Directory -Path (Join-Path $root $directory) -Force | Out-Null
    }
    . (Join-Path $PSScriptRoot '..\sms.ps1') -DataRoot $root

    function Reset-Gateway {
        Remove-Item -LiteralPath $archivePath -ErrorAction SilentlyContinue
    }

    function New-TestArchive {
        param([string]$file)
        $path = Join-Path $archiveDir $file
        $page = '<html><body><table><tbody></tbody></table><div class="footer">Операций: 0 &nbsp;|&nbsp; Неизвестных: 0</div></body></html>'
        [IO.File]::WriteAllText($path, $page)
        return $path
    }

    function New-Sms {
        param([string]$bank, [string]$text, [string]$dt = '2026.10.05 11:36:00')
        $date, $time = $dt -split ' '
        return @{ PhoneName = $bank; Text = $text; Date = $date; Time = $time }
    }
}

Describe 'Локальные настройки выписки и отправителя' {
    It 'сохраняет прежнюю выписку, псевдонимы и адрес From' {
        $site = Join-Path $root 'site.json'
        $profile = @{
            business_bank_name = 'IP-Example'
            business_archive_file = 'ip_example_archive.html'
            phone_aliases = @{ '+12025550123' = 'Test contact' }
            sender_domain = 'example.net'
        }
        try {
            [IO.File]::WriteAllText($site, ($profile | ConvertTo-Json))
            Import-SiteSettings
            $phoneBook['+12025550123'] | Should -Be 'Test contact'
            $phoneBook['ETBANK.RU'] | Should -Be 'IP-Example'
            (Get-MailFrom 'Example Sender').Address | Should -Be 'Example_Sender@example.net'

            $path = New-TestArchive 'ip_example_archive.html'
            $bank = $phoneBook['ETBANK.RU']
            Update-HtmlArchive (New-Sms $bank 'Счет 4080. Остаток 500.00 RUB.') | Should -Be 'snapshot'
            [IO.File]::ReadAllText($path) | Should -Match '500\.00'
        } finally {
            Remove-Item -LiteralPath $site -ErrorAction SilentlyContinue
            . (Join-Path $PSScriptRoot '..\sms.ps1') -DataRoot $root
        }
    }
}

Describe 'Контракт банковских форматов со CRM' {
    BeforeDiscovery {
        $contractPath = Join-Path $PSScriptRoot 'fixtures\bank-sms-contract.json'
        $contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $sequences = @(foreach ($s in $contract.sequences) { @{ sequence = $s } })
    }

    BeforeAll {
        $contractPath = Join-Path $PSScriptRoot 'fixtures\bank-sms-contract.json'
        $contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $cases = @($contract.cases)
    }

    It 'шлюз разбирает каждый формат так, как записано' {
        $bad = foreach ($c in $cases) {
            $r = ConvertFrom-BankSms $c.bank $c.text
            $want = $c.gateway
            if ($c.gateway_classification) {
                $classification = if (Test-FinancialText $c.text) { 'unknown-format' } else { 'non-financial' }
                if ($classification -ne $c.gateway_classification) { "$($c.id): $classification <> $($c.gateway_classification)" }
            }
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

    It 'проводит последовательность <sequence.id> и сохраняет остатки при повторной сверке' -ForEach $sequences {
        $s = $sequence
        Reset-Gateway
        $path = New-TestArchive $s.file
        $toRestore = @{}
        foreach ($event in $s.events) {
            $m = New-Sms $s.bank $event.text $event.dt
            $m.EventId = $event.id
            Write-ArchiveFile $m | Should -BeTrue
            if ($event.restore) { $toRestore[$event.id] = $m; continue }
            if ($toRestore.ContainsKey($event.id)) { continue }
            [void](Update-HtmlArchive $m)
        }
        $archiveTexts = @(foreach ($record in Read-ArchiveRecords) { $record.Text })
        $expectedTexts = @(foreach ($index in $s.tsv) { $s.events[$index].text })
        $archiveTexts | Should -BeExactly $expectedTexts
        if ($s.bank -eq 'IP-Business') {
            $entries = @(foreach ($event in $s.events) {
                $entry = New-HtmlEntry (ConvertFrom-BankSms $s.bank $event.text) $event.dt $true
                $entry.EventId = $event.id
                $entry
            })
            [array]::Reverse($entries)
            $repaired = Repair-HtmlTable (Read-TextFile $path) $true $entries
            $repaired.Stats.Ambiguous | Should -Be 0
            $repaired.Stats.Added | Should -Be 1
            $repaired = Repair-HtmlTable $repaired.Html $true $entries
            $repaired.Changes.Count | Should -Be 0
            [IO.File]::WriteAllText($path, $repaired.Html)
        }
        Invoke-RebuildHtml $s.bank $true $true | Should -Be 0
        $page = Read-TextFile $path
        $rows = @(Get-HtmlRows $page)
        $rows.Count | Should -Be $s.html.Count -Because $s.id
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $got = $rows[$i]; $want = $s.html[$i]
            $actualRow = @($got.Dt, $got.EventId, $got.Css, $got.Bal,
                ([double]$got.Inc + [double]$got.Exp), (Get-NormalizedComment $got.Comment))
            $expectedRow = @($want.dt, [string]$want.id, $want.kind, $want.balance,
                [double]$want.amount, $want.comment)
            $actualRow | Should -BeExactly $expectedRow -Because "expected date, ID, kind, balance, amount and comment in row $($i + 1)"
        }
        (Repair-HtmlTable $page ($s.bank -eq 'IP-Business')).Changes.Count | Should -Be 0
    }

}

Describe 'Сверка строк выписки и сохранение исходника' {
    It 'резервирует точную строку до слабой пары в обоих порядках' {
        $a = New-HtmlEntry @{ Css='credit'; Amount=100; Bal=200; Comment='A' } '2026.10.05 11:00:00' $false
        $b = New-HtmlEntry @{ Css='credit'; Amount=100; Bal=300; Comment='B' } '2026.10.05 11:01:00' $false
        $existing = '<tbody>' + (New-HtmlRow 'credit' $b.Dt $b.Bal 100 0 'B' 'oldId') + '</tbody>'
        foreach ($entries in @(@($a, $b), @($b, $a))) {
            $r = Repair-HtmlTable $existing $false $entries 3>$null
            $r.Stats.Added | Should -Be 1
            $r.Stats.Corrected | Should -Be 0
            $r.Html | Should -Match '>200.00</td><td>A</td>'
            $r.Html | Should -Match '(?s)sms-event:oldId.*>300.00</td><td>B</td>'
        }
    }

    It 'резервирует точный остаток двух операций одного контрагента в одну секунду' {
        $a = New-HtmlEntry @{ Css='credit'; Amount=100; Bal=200; Comment='A' } '2026.10.05 11:00:00' $false
        $b = New-HtmlEntry @{ Css='credit'; Amount=100; Bal=300; Comment='A' } $a.Dt $false
        $existing = '<tbody>' + (New-HtmlRow 'credit' $b.Dt 300 100 0 'A' 'oldId') + '</tbody>'
        foreach ($entries in @(@($a, $b), @($b, $a))) {
            $r = Repair-HtmlTable $existing $false $entries 3>$null
            $r.Stats.Added | Should -Be 1
            $r.Stats.Corrected | Should -Be 0
            $r.Html | Should -Match '(?s)sms-event:oldId.*>300.00</td><td>A</td>'
        }
    }

    It 'не удваивает операцию с известным остатком при разных хэшах' {
        $path = New-TestArchive 'sberbank_archive.html'
        $m = New-Sms 'Sberbank' 'Зачисление 100р Баланс: 300р'
        $m.EventId = 'variant1'; Update-HtmlArchive $m | Should -Be 'operation'
        $m.EventId = 'variant2'; Update-HtmlArchive $m | Should -Be 'duplicate'
        $rows = @(Get-HtmlRows (Read-TextFile $path))
        $rows.Count | Should -Be 1
        $rows[0].EventId | Should -Be 'variant1'
    }

    It 'сопоставляет нормализованные пробелы и сущности не меняя остаток' {
        $debit = New-HtmlEntry @{Css='debit'; Amount=100; Comment='Списание: ООО A & B'} '2026.10.05 11:01:00' $true
        $page = '<tbody>' + (New-HtmlRow 'snapshot' '2026.10.05 11:00:00' 500 0 0 'anchor') +
            (New-HtmlRow 'debit' $debit.Dt 400 0 100 'Списание: ООО A&nbsp;  &amp; B') + '</tbody>'
        $r = Repair-HtmlTable $page $true @($debit) 3>$null
        $r.Stats.Added | Should -Be 0
        $r.Changes.Count | Should -Be 0
    }

    It 'обновляет счётчики только после таблицы' {
        $html = '<table><tbody><tr><td>ООО Операций: 10</td></tr></tbody></table><div class="footer">Операций: 10 &nbsp;|&nbsp; Неизвестных: 2</div>'
        $out = Update-FooterCounters $html 1 -1
        $out | Should -Match 'ООО Операций: 10</td>'
        (Get-FooterCounters $out).Operations | Should -Be 11
        (Get-FooterCounters $out).Unknown | Should -Be 1
    }

    It 'прерывает замену если резервная копия недоступна' {
        Reset-Gateway
        $path = New-TestArchive 'sberbank_archive.html'
        $m = New-Sms 'Sberbank' 'Зачисление 100р Баланс: 300р'
        Write-ArchiveFile $m | Should -BeTrue
        Mock Get-Date { '20261212-170000' } -ParameterFilter { $Format -eq 'yyyyMMdd-HHmmss' }
        Mock New-ShortId { 'readonly' }
        $backup = Get-ArchiveBackup $path '.bak-20261212-170000-readonly'
        [IO.File]::WriteAllText($backup, 'sentinel')
        [IO.File]::SetAttributes($backup, [IO.FileAttributes]::ReadOnly)
        $before = (Get-FileHash $path).Hash
        try {
            Invoke-RebuildHtml 'Sberbank' $true $true | Should -Be 1
            (Get-FileHash $path).Hash | Should -Be $before
            [IO.File]::ReadAllText($backup) | Should -BeExactly 'sentinel'
        } finally { [IO.File]::SetAttributes($backup, [IO.FileAttributes]::Normal) }
    }
}

Describe 'Остатки банков и порядок операций' {
    BeforeEach { Reset-Gateway }

    It 'вставка и пересборка находят единственную цепочку в одной секунде' {
        $dt = '2026.10.05 11:01:00'
        $seed = New-HtmlRow 'credit' '2026.10.05 11:00:00' 100 0 0 'seed'
        $late = New-HtmlRow 'credit' $dt 250 50 0 'B' 'second'
        $early = New-HtmlEntry @{Css='credit';Amount=100;Bal=200;Comment='A'} $dt $false
        $gap = New-UnknownRow $dt 100 200
        $raw = New-HtmlRow 'credit' $dt 200 100 0 'A' 'first'
        $inserted = Add-HtmlEntry "<tbody>$seed$gap$late</tbody>" $early $false 3>$null
        $rebuilt = Repair-HtmlTable "<tbody>$seed$gap$late$raw</tbody>" $false 3>$null
        foreach ($page in $inserted.Html, $rebuilt.Html) {
            @(Get-HtmlRows $page).Bal | Should -Be @(100,200,250)
            Measure-HtmlArithmetic $page | Should -Be 0
        }
    }

    It 'переносит сверку ИП только когда это сокращает расхождение' {
        $dt = '2026.10.05 11:01:00'
        $seed = New-HtmlRow 'snapshot' '2026.10.05 11:00:00' 100 0 0 'seed'
        $debit = New-HtmlEntry @{Css='debit';Amount=30;Comment='B'} $dt $true
        foreach ($balance in 70,100) {
            $snap = New-HtmlRow 'snapshot' $dt $balance 0 0 'check'
            $r = Add-HtmlEntry "<tbody>$seed$snap</tbody>" $debit $true 3>$null
            $rows = @(Get-HtmlRows $r.Html)
            $rows.Count | Should -Be 3
            $rows[-1].Bal | Should -Be 70
            $rows[-1].Css | Should -Be $(if ($balance -eq 70) { 'snapshot' } else { 'debit' })
        }
    }

    It 'сохраняет второе списание с тем же описанием при точном времени и в окне' {
        $dt = '2026.10.05 11:01:00'
        $old = New-HtmlRow 'debit' $dt 900 0 100 'A' 'old'
        foreach ($time in $dt, '2026.10.05 11:02:00') {
            $next = New-HtmlEntry @{Css='debit';Amount=100;Bal=800;Comment='A'} $time $false
            $r = Repair-HtmlTable "<tbody>$old</tbody>" $false @($next) 3>$null
            $r.Stats.Added | Should -Be 1
            $r.Stats.Corrected | Should -Be 0
            @(Get-HtmlRows $r.Html).Bal | Should -Be @(900,800)
            $next.Bal = 430
            $r = Repair-HtmlTable "<tbody>$old</tbody>" $false @($next) 3>$null
            $r.Stats.Ambiguous | Should -Be 1
            $r.Stats.Corrected | Should -Be 0
        }
    }

    It 'проверяет скачок перед сверкой и округляет копейки одинаково' {
        $seed = New-HtmlRow 'snapshot' 'a' 100 0 0 'seed'
        $check = New-HtmlRow 'snapshot' 'b' 500 0 0 'check'
        $blank = New-HtmlRow 'credit' 'a' $null 100 0 'blank'
        Measure-HtmlArithmetic "<tbody>$seed$check</tbody>" | Should -Be 1
        Measure-HtmlArithmetic "<tbody>$blank$check</tbody>" | Should -Be 0
        Format-Bal (ConvertFrom-CellNumber '-1.005') | Should -BeExactly '-1.01'
        (ConvertFrom-CellNumber '12.30') | Should -BeOfType decimal
    }

    It 'безопасно обновляет страницу с BODY в верхнем регистре' {
        $html = Set-ArchiveUi '<HTML><BODY></BODY></HTML>' $false
        $html | Should -Match 'sms-ui:ui2'
        $html | Should -Not -Match 'sum\.innerHTML'
        $html | Should -Match 'isFinite\(n\)'
        New-HtmlRow 'credit' '<bad>' 1 1 0 'a' | Should -Match '&lt;bad&gt;'
        New-UnknownRow '<bad>' 1 0 | Should -Match '&lt;bad&gt;'
    }

    It 'использует одно имя счёта ИП в выбранном примере и во всём контракте' {
        $site = Join-Path $root 'site.json'
        $file = Join-Path $root 'candidate.json'
        try {
            [IO.File]::WriteAllText($site, '{"business_bank_name":"IP-Example"}')
            Import-SiteSettings
            $m = New-Sms 'IP-Example' 'Счет 4080. Остаток 10.00 RUB.'
            Write-ArchiveFile $m | Should -BeTrue
            foreach ($name in 'IP-Example','IP-Business') {
                $rule = @{bank=$name;css='snapshot';text_pattern='Остаток (?<balance>\d+)'}
                [IO.File]::WriteAllText($file, ($rule | ConvertTo-Json), [Text.Encoding]::UTF8)
                $c = (Get-MessageExplanation 'archive:1' 'journal' $file).Candidate
                $c.Selected.Bal | Should -Be 10
                $c.ContractPassed | Should -BeFalse
                ($c.Contract | Where-Object Case -eq 'ipd-snapshot').CandidateMatched | Should -BeTrue
            }
        } finally {
            Remove-Item -LiteralPath $site -ErrorAction SilentlyContinue
            . (Join-Path $PSScriptRoot '..\sms.ps1') -DataRoot $root
        }
    }
}
