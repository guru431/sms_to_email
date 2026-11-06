# Windows SMS gateway: USB modem HUAWEI E173 (AT commands, PDU mode) -> text and HTML
# archives, email and Telegram. Tests dot-source this file for its functions: no config.json
# and no main loop then. The maintenance switches open no COM port and send nothing.
param(
    [switch]$Diagnose,                  # check config, folders, state, archives and version
    [switch]$Replay,                    # re-parse raw PDUs and compare them with the archive
    [switch]$Audit,                     # read-only pipeline evidence and selective repair plan
    [string]$Explain = '',              # a PDU hash, or archive:<1-based record number>
    [string[]]$PduKey = @(),            # audit: select messages containing these PDU hashes
    [string]$Until = '',                # audit: last day inclusive (yyyy.MM.dd)
    [string]$CandidateRule = '',        # explain: local JSON candidate, never installs a rule
    [ValidateSet('journal', 'log')]
    [string]$From = 'journal',          # replay source: log\_pdu_journal.txt or log\_sms_log.txt
    [string]$Since = '',                # replay: messages from this day on (yyyy.MM.dd)
    [string]$RebuildHtml = '',          # re-derive a bank statement: a bank name or 'all'
    [switch]$FromArchive,               # rebuild: add operations found only in _sms_archive.txt
    [switch]$Apply,                     # replay/rebuild: write the result (dry run otherwise)
    [string]$DataRoot = $PSScriptRoot   # folder with archive\, check\, log\ and config.json
)
$dotSourced = $MyInvocation.InvocationName -eq '.'
$maintenance = $Diagnose -or $Replay -or $Audit -or [bool]$Explain -or [bool]$RebuildHtml

# Load configuration from config.json
$configPath = Join-Path $DataRoot "config.json"
if (-not $dotSourced -and -not $maintenance) {
    if (-not (Test-Path $configPath)) {
        Write-Host "ERROR: config.json not found at $configPath"
        exit 1
    }
    $config = Get-Content $configPath -Raw | ConvertFrom-Json
}

$email		= $config.email
$mail_srv	= $config.mail_srv
$mail_port	= $config.mail_port
$login		= $config.login
$pass		= $config.pass

$modemFriendlyName = $config.modemFriendlyName

$tg_token	= $config.telegram_bot_token
$tg_chat_id	= $config.telegram_chat_id

# File paths
$logPath = Join-Path $DataRoot "\log\_sms_log.txt"
$journalPath = Join-Path $DataRoot "\log\_pdu_journal.txt"
$checkPath = Join-Path $DataRoot "\check\_sms_work.txt"
$pendingPath = Join-Path $DataRoot "\check\parts.json"
$statusPath = Join-Path $DataRoot "\check\status.json"
$retryFlagPath = Join-Path $DataRoot "\check\retry-notify"
$archiveDir = Join-Path $DataRoot "archive"
$archivePath = Join-Path $archiveDir "_sms_archive.txt"
$statusHtmlPath = Join-Path $archiveDir "status.html"

# Phone number to name mapping
$phoneBook = @{
    # Alphanumeric senders (7-bit GSM decoded)
    "A-Business" = "Alfa-Bank"
    "T-Bank" = "T-Bank"
    "ETBANK.RU" = "IP-Business"
    # Legacy keys (nibble-swapped, for fallback)
    "1C690BE3F4BBBC393" = "Alfa-Bank"
    "54AA038EC5AB4A55" = "IP-Business"
    "4D6903CEE530" = "T-Bank"
    # Numeric senders
    "900" = "Sberbank"
    "77677283" = "MCHS"
    "778467" = "MTS"


}

# Bank statements in archive\. Computed: the bank sends no balance with an operation, so the
# balance of an operation row is the previous one plus or minus the amount (IP-Business).
$Script:BankArchives = [ordered]@{
    'Alfa-Bank'    = @{ File = 'alfa_bank_archive.html';    Computed = $false }
    'Sberbank'     = @{ File = 'sberbank_archive.html';     Computed = $false }
    'IP-Business' = @{ File = 'ip_business_archive.html'; Computed = $true }
    'T-Bank'       = @{ File = 'tbank_archive.html';        Computed = $false }
}

# State kept in check\parts.json (Save-Parts / Load-Parts)
$Script:PendingMessages = @{}     # multipart groups being collected, by group id
$Script:FlushedGroups = @{}       # groups sent incomplete, kept a day for parts that come late
$Script:Outbox = [System.Collections.Generic.List[object]]::new()         # read, not yet archived/queued
$Script:Notifications = [System.Collections.Generic.List[object]]::new()  # email/Telegram jobs
$Script:FailedNotifications = [System.Collections.Generic.List[object]]::new()
# PDU hash -> when it was taken off the SIM into parts.json. A PDU still on the SIM because
# AT+CMGD did not go through is re-read on the next pass: it is deleted again, not taken twice.
$Script:ProcessedPdus = @{}
$Script:ParseFailures = @{}       # PDU hash -> failed parses; the SMS stays on the SIM meanwhile
$Script:BankStats = @{}           # bank -> how its SMS were classified (Update-HtmlArchive)
$Script:ModemTopology = $null     # the modem's USB device and hub, for the USB recovery
$Script:Marks = @{ LastSmsAt = ''; LastQuarantineAt = ''; HtmlGaveUpAt = ''; HtmlGaveUpBank = '' }

$Script:MaxWaitTime = 300         # seconds a multipart group waits for its parts
$Script:GroupWindowMinutes = 60   # parts of one SMS: SCTS this close (segments may differ a bit)
$Script:FlushedGroupHours = 24    # how long a group sent incomplete can still be restored
$Script:PduMemoryHours = 168      # a week: far longer than any modem outage before a retry
$Script:MaxParseAttempts = 3
$Script:MaxHtmlAttempts = 20      # ~5 min of retries of a failing bank statement update
$Script:MaxNotifyAttempts = 8     # backoff 1, 2, 4 ... 60 min: about three hours in all
$Script:NotifyBudgetSec = 60      # sending per loop iteration, then the modem is polled again
$Script:SmtpTimeoutMs = 30000
$Script:TelegramTimeoutSec = 20
$Script:RecoveryCycle = 240       # USB recovery steps repeat hourly while the modem stays bad

# Not saved: the health of this run (status.json) and the log throttle
$Script:Health = @{
    StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Modem = 'starting'; Port = ''
    Streak = 0; LastOkAt = ''; LastRecovery = ''; MemUsed = $null; MemTotal = $null
    LastArchiveAt = ''; ArchiveError = ''; ArchiveErrorAt = ''
    LastHtmlAt = ''; HtmlError = ''; HtmlErrorAt = ''
    StateError = ''; StateErrorAt = ''
    LastNotifyAt = ''; NotifyError = ''; NotifyErrorAt = ''
}
$Script:LogThrottle = @{}
$Script:LogToConsole = $false
$Script:LastParseError = ''
$Script:LastSendError = ''
$Script:ModemPortInstance = $null
$Script:PowerPolicyDone = @{}
$Script:PowerPolicyRetryAt = $null
$Script:Version = 'unknown'
$Script:StateLoadBlocked = $false

# ── Small helpers ────────────────────────────────────────────────────────────

function Get-Stamp {
    param($when = (Get-Date))
    return $when.ToString('yyyy-MM-dd HH:mm:ss')
}

function ConvertFrom-Stamp {
    param([string]$text)
    try { return [datetime]::ParseExact($text, 'yyyy-MM-dd HH:mm:ss', $null) } catch { return $null }
}

function New-ShortId {
    return [guid]::NewGuid().ToString('N').Substring(0, 12)
}

function Get-ScriptVersion {
    # First 12 hex digits of the SHA-256 of the script: the running instance writes it to
    # status.json, -Diagnose compares it with the file on disk.
    param([string]$path)
    try { return (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.Substring(0, 12) } catch { return 'unknown' }
}

function ConvertTo-PlainData {
    # ConvertFrom-Json in PowerShell 5.1 gives PSCustomObjects; the state is kept as hashtables.
    param($value)
    if ($null -eq $value) { return $null }
    if ($value -is [System.Management.Automation.PSCustomObject]) {
        $table = @{}
        foreach ($p in $value.PSObject.Properties) { $table[$p.Name] = ConvertTo-PlainData $p.Value }
        return $table
    }
    if ($value -is [array]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($v in $value) { $list.Add((ConvertTo-PlainData $v)) }
        return ,$list
    }
    return $value
}

function New-ObjectList {
    param($items)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($i in @($items)) { if ($null -ne $i) { $list.Add($i) } }
    return ,$list
}

function Write-FileAtomic {
    # Writes aside, flushes to the disk and swaps in one step: a kill or power loss mid-write
    # leaves the previous file whole. $backup keeps that previous version.
    param([string]$path, [string]$text, [System.Text.Encoding]$encoding, [string]$backup = '')
    $tmp = "$path.tmp"
    $stream = [System.IO.FileStream]::new($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $writer = [System.IO.StreamWriter]::new($stream, $encoding)
        $writer.Write($text)
        $writer.Flush()
        $stream.Flush($true)
        $writer.Dispose()
    } finally {
        $stream.Dispose()
    }
    if (Test-Path -LiteralPath $path) {
        # [NullString]: a plain $null reaches .NET as "" and Replace rejects it as a path.
        if ($backup) { [System.IO.File]::Replace($tmp, $path, $backup) }
        else { [System.IO.File]::Replace($tmp, $path, [NullString]::Value) }
    } else {
        [System.IO.File]::Move($tmp, $path)
    }
}

function Read-FileTail {
    # The last $bytes of a text file, decoded by its BOM: _sms_archive.txt is UTF-16 LE.
    param([string]$path, [int]$bytes = 65536)
    $stream = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        $head = [byte[]]::new(3)
        $n = $stream.Read($head, 0, 3)
        $unicode = $n -ge 2 -and $head[0] -eq 0xFF -and $head[1] -eq 0xFE
        $start = [Math]::Max(0, $stream.Length - $bytes)
        if ($unicode -and ($start % 2)) { $start++ }
        $stream.Position = $start
        $buffer = [byte[]]::new($stream.Length - $start)
        $read = 0
        while ($read -lt $buffer.Length) {
            $got = $stream.Read($buffer, $read, $buffer.Length - $read)
            if ($got -le 0) { break }
            $read += $got
        }
        $encoding = if ($unicode) { [System.Text.Encoding]::Unicode } else { [System.Text.Encoding]::UTF8 }
        return $encoding.GetString($buffer, 0, $read).TrimStart([char]0xFEFF)
    } finally {
        $stream.Dispose()
    }
}

function Read-TextFile {
    # A whole text file decoded by its BOM (UTF-16 LE or UTF-8).
    param([string]$path)
    $bytes = [System.IO.File]::ReadAllBytes($path)
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        return [System.Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    }
    return [System.Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
}

function Get-ModemPort {
    # Search modem by friendly name, then by USB VID. Only "(COMn)" in a device name is a port:
    # the VID search also finds the modem's mass-storage and modem-class devices, and their
    # names taken for a port (Jul, Oct 2026) reset the missing count the USB self-healing needs.
    foreach ($search in { Get-PnpDevice -Status OK -FriendlyName $modemFriendlyName -ErrorAction SilentlyContinue },
                        { Get-PnpDevice -Status OK | Where-Object { $_.InstanceId -like "USB\VID_12D1*" } }) {
        foreach ($d in & $search) {
            if ($d.Name -match '\((COM\d+)\)') {
                $Script:ModemPortInstance = $d.InstanceId
                return $Matches[1]
            }
        }
    }
    return $null
}

function Update-CheckFile {
    # Write a fresh UTC timestamp so Check_SMS can verify freshness instead of merely
    # testing for existence. Called only after a complete AT+CMGL list (final OK).
    try {
        Set-Content -Path $checkPath -Value ([DateTime]::UtcNow.ToString('o')) -Encoding ASCII -Force
    } catch {
        Write-Host "Warning: Could not update check file: $_"
    }
}

function Write-LogFile {
    param([string]$content)
    if ($Script:LogToConsole) { Write-Host $content; return }
    try {
        Add-Content -Path $logPath -Value $content -Encoding UTF8
    } catch {
        Write-Host "Warning: Could not write to log file: $_"
    }
}

function Write-LogThrottled {
    # A failure repeating every 15 s loop is logged when it changes or once per 10 minutes.
    param([string]$key, [string]$text)
    $now = Get-Date
    $last = $Script:LogThrottle[$key]
    if ($last -and $last.Text -eq $text -and ($now - $last.At).TotalMinutes -lt 10) { return }
    $Script:LogThrottle[$key] = @{ Text = $text; At = $now }
    Write-Host $text
    Write-LogFile "[$($now.ToString('u'))] $text"
}

# ── HTML archive helpers ──────────────────────────────────────────────────────

function ConvertTo-HtmlText {
    # SMS text goes into the statement page as text, never as markup (stored XSS). Quotes
    # stay: harmless in element content, and thousands of earlier rows carry them as is.
    param([string]$text)
    return $text -replace '&', '&amp;' -replace '<', '&lt;' -replace '>', '&gt;'
}

function Format-Bal {
    param($v)
    if ($null -eq $v) { return '—' }   # balance not known yet: no bank snapshot so far
    return (([double]$v).ToString('N2', [System.Globalization.CultureInfo]::InvariantCulture) `
            -replace ',', [char]0x2009)   # thin space as thousand separator
}

function Get-LastHtmlBalance {
    param([string]$html)
    $m = [regex]::new(
        '<td class="num">(-?[\d\u2009 ]+\.\d{2})</td>',
        [System.Text.RegularExpressions.RegexOptions]::RightToLeft
    ).Match($html)
    if (-not $m.Success) { return $null }
    return [double]($m.Groups[1].Value -replace '[\u2009 ]', '')
}

function New-UnknownRow {
    param([string]$dt, [double]$diff, [double]$bal)
    $inv  = [System.Globalization.CultureInfo]::InvariantCulture
    $sign = if ($diff -gt 0) { "+$($diff.ToString('0.00', $inv))" } `
            else              { $diff.ToString('0.00', $inv) }
    $iStr = if ($diff -gt 0) { Format-Bal $diff    } else { '' }
    $eStr = if ($diff -lt 0) { Format-Bal (-$diff) } else { '' }
    return "<tr class=`"unknown`"><td>$dt</td><td class=`"num income`">$iStr</td><td class=`"num expense`">$eStr</td><td class=`"num`">$(Format-Bal $bal)</td><td>&#x26A0; Неизвестная операция ($sign)</td></tr>"
}

function New-HtmlRow {
    # $commentHtml is page markup already: SMS text passes ConvertTo-HtmlText first.
    param([string]$css, [string]$dt, $bal, [double]$inc, [double]$exp, [string]$commentHtml, [string]$eventId = '')
    $iStr = if ($inc -gt 0) { Format-Bal $inc } else { '' }
    $eStr = if ($exp -gt 0) { Format-Bal $exp } else { '' }
    $tag = if ($eventId -match '^[a-zA-Z0-9_-]+$') { "<!-- sms-event:$eventId -->" } else { '' }
    return "$tag<tr class=`"$css`"><td>$dt</td><td class=`"num income`">$iStr</td><td class=`"num expense`">$eStr</td><td class=`"num`">$(Format-Bal $bal)</td><td>$commentHtml</td></tr>"
}

# One table row of a statement page. The comment cell may not contain another row: a broken
# row must not swallow the next one.
$Script:RowRegex = [regex]::new('(?s)(?:<!-- sms-event:(?<EventId>[a-zA-Z0-9_-]+) -->\s*)?<tr class="([^"]*)">\s*<td>([^<]*)</td>\s*<td class="num income">([^<]*)</td>\s*<td class="num expense">([^<]*)</td>\s*<td class="num">([^<]*)</td>\s*<td>((?:(?!</td>|<tr).)*)</td>\s*</tr>')

function ConvertFrom-CellNumber {
    param([string]$text)
    $t = $text -replace '[\s\u2009\u00A0]', ''
    $v = 0.0
    if ($t -and [double]::TryParse($t, [System.Globalization.NumberStyles]::Float,
                                   [System.Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function ConvertTo-HtmlRow {
    param($match)
    return @{
        Css = $match.Groups[1].Value; Dt = $match.Groups[2].Value.Trim()
        Inc = ConvertFrom-CellNumber $match.Groups[3].Value
        Exp = ConvertFrom-CellNumber $match.Groups[4].Value
        Bal = ConvertFrom-CellNumber $match.Groups[5].Value
        Comment = $match.Groups[6].Value; Raw = $match.Value; EventId = $match.Groups['EventId'].Value
    }
}

function Get-RowKind {
    # anchor: a balance the bank reported (any row of Alfa, Sber, T-Bank; a snapshot of the
    # IP); computed: an IP operation, previous balance +/- amount; unknown: a reconciling row
    # derived from the gap between anchors, rebuilt whenever its neighbours change.
    param([hashtable]$row, [bool]$computed)
    if ($row.Css -eq 'unknown') { return 'unknown' }
    if ($row.Css -eq 'snapshot') { return 'anchor' }
    if ($row.Css -eq 'credit' -or $row.Css -eq 'debit') {
        if ($computed) { return 'computed' }
        return 'anchor'
    }
    return 'other'
}

function Test-SameEntry {
    # The same operation twice: re-delivered SMS, or an update repeated after a restart. Only
    # a row with a reported balance can tell: the same balance after the same operation in
    # the same second. Two equal IP operations in one second (two 45.00 fees) are two.
    param([hashtable]$a, [hashtable]$b, [bool]$computed)
    if ($a.EventId -and $b.EventId) { return $a.EventId -ceq $b.EventId }
    if ((Get-RowKind $a $computed) -ne 'anchor' -or $a.Css -ne $b.Css -or $a.Dt -ne $b.Dt -or $a.Comment -cne $b.Comment) { return $false }
    if ([Math]::Abs([double]$a.Inc - [double]$b.Inc) -gt 0.005) { return $false }
    if ([Math]::Abs([double]$a.Exp - [double]$b.Exp) -gt 0.005) { return $false }
    if (($null -eq $a.Bal) -ne ($null -eq $b.Bal)) { return $false }
    return $null -eq $a.Bal -or [Math]::Abs($a.Bal - $b.Bal) -le 0.005
}

function Resolve-HtmlSegment {
    # Rows from an insertion point to the next anchor, re-derived from the balance before
    # them ($running): unknown rows dropped and made anew from the gaps (pre-operation balance
    # of an anchor vs the running one), computed balances re-summed. Rows that do not change
    # keep their markup. Returns the row markup, the unknown rows made and the last balance.
    param($running, [array]$items, [bool]$computed)
    $out = [System.Collections.Generic.List[string]]::new()
    $unknown = 0
    foreach ($it in $items) {
        $kind = Get-RowKind $it $computed
        $inc = [double]$it.Inc
        $exp = [double]$it.Exp
        if ($kind -eq 'unknown') { continue }
        if ($kind -eq 'anchor') {
            $pre = $null
            if ($null -ne $it.Bal) {
                $pre = if ($it.Css -eq 'snapshot') { [double]$it.Bal } else { [Math]::Round($it.Bal - $inc + $exp, 2) }
            }
            if ($null -ne $running -and $null -ne $pre -and [Math]::Abs($pre - $running) -gt 0.015) {
                $out.Add((New-UnknownRow $it.Dt ([Math]::Round($pre - $running, 2)) $pre))
                $unknown++
            }
            if ($it.Raw) { $out.Add($it.Raw) } else { $out.Add((New-HtmlRow $it.Css $it.Dt $it.Bal $inc $exp $it.Comment $it.EventId)) }
            $running = $it.Bal
        } elseif ($kind -eq 'computed') {
            $bal = if ($null -eq $running) { $null } else { [Math]::Round($running + $inc - $exp, 2) }
            $same = ($null -eq $bal -and $null -eq $it.Bal) -or
                    ($null -ne $bal -and $null -ne $it.Bal -and [Math]::Abs($bal - $it.Bal) -lt 0.005)
            if ($it.Raw -and $same) { $out.Add($it.Raw) } else { $out.Add((New-HtmlRow $it.Css $it.Dt $bal $inc $exp $it.Comment $it.EventId)) }
            $running = $bal
        } else {
            $out.Add($it.Raw)
        }
    }
    return @{ Rows = $out; Unknown = $unknown; Running = $running }
}

function Update-FooterCounters {
    param([string]$html, [int]$opsDelta, [int]$unknownDelta)
    if ($opsDelta -ne 0) {
        $m = [regex]::Match($html, 'Операций:\s*(\d+)')
        if ($m.Success) { $html = $html.Replace($m.Value, "Операций: $([Math]::Max(0, [int]$m.Groups[1].Value + $opsDelta))") }
    }
    if ($unknownDelta -ne 0) {
        $m = [regex]::Match($html, 'Неизвестных:\s*(\d+)')
        if ($m.Success) { $html = $html.Replace($m.Value, "Неизвестных: $([Math]::Max(0, [int]$m.Groups[1].Value + $unknownDelta))") }
    }
    return $html
}

function Get-TableBody {
    param([string]$html)
    $open = $html.IndexOf('<tbody>')
    $close = $html.LastIndexOf('</tbody>')
    if ($open -lt 0 -or $close -lt $open) { throw 'the page has no <tbody>...</tbody>' }
    $start = $open + '<tbody>'.Length
    return @{ Start = $start; End = $close; Text = $html.Substring($start, $close - $start) }
}

function Add-HtmlEntry {
    # Puts one operation or balance snapshot into a statement page in date order — an SMS
    # delivered late goes before the rows that are newer — and re-derives what follows it up
    # to the next bank-reported balance (Resolve-HtmlSegment). Rows of one second keep their
    # arrival order. Returns @{ Html; Result = added | duplicate }; throws on a broken page.
    param([string]$html, [hashtable]$entry, [bool]$computed)
    $body = Get-TableBody $html
    $ms = $Script:RowRegex.Matches($body.Text)
    if ($entry.EventId -and @($ms | Where-Object { $_.Groups['EventId'].Value -ceq $entry.EventId }).Count) {
        return @{ Html = $html; Result = 'duplicate' }
    }
    $n = $ms.Count
    $p = $n
    while ($p -gt 0 -and [string]::CompareOrdinal($ms[$p - 1].Groups[2].Value.Trim(), $entry.Dt) -gt 0) { $p-- }
    for ($i = $p - 1; $i -ge 0 -and $ms[$i].Groups[2].Value.Trim() -eq $entry.Dt; $i--) {
        if (Test-SameEntry (ConvertTo-HtmlRow $ms[$i]) $entry $computed) { return @{ Html = $html; Result = 'duplicate' } }
    }
    $running = $null
    if ($p -gt 0) { $running = (ConvertTo-HtmlRow $ms[$p - 1]).Bal }
    $window = [System.Collections.Generic.List[object]]::new()
    for ($i = $p; $i -lt $n; $i++) {
        $row = ConvertTo-HtmlRow $ms[$i]
        $window.Add($row)
        if ($i -gt $p) {
            $gapStart = $ms[$i - 1].Index + $ms[$i - 1].Length
            if ($body.Text.Substring($gapStart, $ms[$i].Index - $gapStart).Trim()) { throw "unexpected markup between rows near $($row.Dt)" }
        }
        if ((Get-RowKind $row $computed) -eq 'anchor') { break }
    }
    $dropped = @($window | Where-Object { $_.Css -eq 'unknown' }).Count
    $seg = Resolve-HtmlSegment $running (@($entry) + @($window)) $computed
    $joined = $seg.Rows -join "`n      "
    if ($window.Count -gt 0) {
        $from = $ms[$p].Index
        $last = $ms[$p + $window.Count - 1]
        $text = $body.Text.Substring(0, $from) + $joined + $body.Text.Substring($last.Index + $last.Length)
    } else {
        $at = 0
        if ($n -gt 0) { $at = $ms[$n - 1].Index + $ms[$n - 1].Length }
        $text = $body.Text.Substring(0, $at) + "`n      " + $joined + $body.Text.Substring($at)
    }
    $html = $html.Substring(0, $body.Start) + $text + $html.Substring($body.End)
    $ops = if ($entry.Css -eq 'credit' -or $entry.Css -eq 'debit') { 1 } else { 0 }
    return @{ Html = (Update-FooterCounters $html $ops ($seg.Unknown - $dropped)); Result = 'added' }
}

function ConvertFrom-BankSms {
    # The bank rules: an SMS of a known bank -> @{ Css = credit|debit|snapshot; Amount; Bal
    # (reported, $null if the bank gives none); Comment (plain text) }, or $null. CRM parses the
    # same SMS by its own rules (a downstream CRM parser): both are pinned to the formats in
    # tests/fixtures/bank-sms-contract.json.
    param([string]$sender, [string]$text)
    $text = $text.Trim()
    switch ($sender) {
        'Alfa-Bank' {
            # The payee's account came as "schet *0002" until June 2026, now as "schet 0002"
            # or "schet (RecipientAccount)"; some operations name no counterparty at all.
            $acc = '(?:\s+schet\s+(?:\*?\d+|\(RecipientAccount\)))?'
            if ($text -match "(?i)Postupilo\s+([\d.]+)\s+schet\s+\*?\d+\s+ot\s+(.*?)$acc\.\s*Ostatok\s+([\d.]+)") {
                return @{ Css = 'credit'; Amount = [double]$Matches[1]; Bal = [double]$Matches[3]; Comment = "Поступление от $($Matches[2].Trim())" }
            }
            if ($text -match '(?i)Postupilo\s+([\d.]+)\s+schet\s+\*?\d+[^.]*\.\s*Ostatok\s+([\d.]+)') {
                return @{ Css = 'credit'; Amount = [double]$Matches[1]; Bal = [double]$Matches[2]; Comment = 'Поступление' }
            }
            if ($text -match "(?i)Spisa(?:no|nie)\s+([\d.]+)\s+schet\s+\*?\d+.*?\bv\s+adres\s+(.*?)$acc\.\s*Ostatok\s+([\d.]+)") {
                return @{ Css = 'debit'; Amount = [double]$Matches[1]; Bal = [double]$Matches[3]; Comment = "Списание: $($Matches[2].Trim())" }
            }
            if ($text -match '(?i)Spisa(?:no|nie)\s+([\d.]+)\s+schet\s+\*?\d+[^.]*\.\s*Ostatok\s+([\d.]+)') {
                return @{ Css = 'debit'; Amount = [double]$Matches[1]; Bal = [double]$Matches[2]; Comment = 'Списание' }
            }
            return $null
        }
        'Sberbank' {
            $ap = '(\d[\d\xA0 ]*(?:[.,]\d+)?)'         # amount sub-pattern, kopecks included
            $bp = 'Баланс:?\s*([\d\xA0 ]+[.,]?\d*)'   # balance sub-pattern
            $css = $null; $comment = ''
            if     ($text -match "(?i)Зачисление\s+$ap\S*\s+от\s+(.+?)\s+$bp") { $css = 'credit'; $comment = "Зачисление от $($Matches[2].Trim())"; $bal = $Matches[3] }
            elseif ($text -match "(?i)Зачисление\s+$ap\S+.*?$bp")             { $css = 'credit'; $comment = 'Зачисление' }
            elseif ($text -match "(?i)Перевод\s+$ap\S+.*?$bp")                { $css = 'credit'; $comment = 'Перевод (входящий)' }
            elseif ($text -match "(?i)Выдача\s+$ap\S+.*?$bp")                 { $css = 'debit';  $comment = 'Выдача в банкомате' }
            elseif ($text -match "(?i)Списание\s+$ap\S+\s+$bp")               { $css = 'debit';  $comment = 'Списание' }
            elseif ($text -match "(?i)плата\s+\S+\s+$ap\S+.*?$bp")            { $css = 'debit';  $comment = 'Плата за уведомления' }
            if (-not $css) { return $null }
            if ($comment -notlike 'Зачисление от *') { $bal = $Matches[2] }
            # [double]'1234,56' silently gives 123456 (comma = thousands separator), so normalize first.
            return @{
                Css = $css; Comment = $comment
                Amount = [double]($Matches[1] -replace '[\xA0 ]', '' -replace ',', '.')
                Bal    = [double]($bal -replace '[\xA0 ]', '' -replace ',', '.')
            }
        }
        'IP-Business' {
            if ($text -match '(?i)Остаток\s+([\d.]+)\s+RUB') {
                return @{ Css = 'snapshot'; Amount = 0.0; Bal = [double]$Matches[1]; Comment = '' }
            }
            if ($text -match '(?i)(Зачисление|Списание)\s+([\d.]+)\s+RUB\.\s+Контрагент\s+(.*?)\.?\s*$') {
                $credit = $Matches[1] -like 'З*' -or $Matches[1] -like 'з*'
                $cp = $Matches[3].Trim() -replace '\.$', ''
                return @{
                    Css = $(if ($credit) { 'credit' } else { 'debit' }); Amount = [double]$Matches[2]; Bal = $null
                    Comment = $(if ($credit) { "Поступление от $cp" } else { "Списание: $cp" })
                }
            }
            return $null
        }
        'T-Bank' {
            # Working account of the managers, not a client-facing one: top-ups from other
            # accounts and ATM withdrawals. There is no counterparty field in these SMS —
            # "Др. банк" and "Банкомат Т-Банка" name the channel, not the payer.
            # Amount and balance arrive both as "RUB" and as "₽" (wording changed in Mar 2026).
            $cur = '(?:RUB|₽)'
            $num = '([\d\xA0 .,]+?)'
            if ($text -match "(?i)Пополнение\.\s*Сч[её]т\s+\S+\.\s*$num\s*$cur\..*?Доступно\s+$num\s*$cur\s*$") {
                return @{
                    Css = 'credit'; Comment = 'Пополнение (перевод с другого счёта)'
                    Amount = [double]($Matches[1] -replace '[\xA0 ]', '' -replace ',', '.')
                    Bal    = [double]($Matches[2] -replace '[\xA0 ]', '' -replace ',', '.')
                }
            }
            if ($text -match "(?i)Снятие,\s*(?:сч[её]т\s+карты|карт[аы])\s*\*?(\d+)\.\s*$num\s*$cur\..*?Доступно\s+$num\s*$cur\s*$") {
                return @{
                    Css = 'debit'; Comment = "Снятие наличных, карта *$($Matches[1])"
                    Amount = [double]($Matches[2] -replace '[\xA0 ]', '' -replace ',', '.')
                    Bal    = [double]($Matches[3] -replace '[\xA0 ]', '' -replace ',', '.')
                }
            }
            return $null
        }
    }
    return $null
}

function Test-FinancialText {
    # Looks like money moved: an operation word and an amount. A bank SMS like this that no
    # rule takes is a new format ('unknown-format'), not a login code or an advert.
    param([string]$text)
    return $text -match '(?i)(ostatok|postupilo|spisan|остаток|баланс|доступно|зачислен|списан|пополнен|снятие|перевод|выдача|покупка|оплата)' -and
           $text -match '(?i)\d[\d \xA0]*(?:[.,]\d{1,2})?\s*(?:р\b|р\.|руб|rub|₽)|\d\.\d{2}\b'
}

function New-HtmlEntry {
    param([hashtable]$parsed, [string]$dt, [bool]$computed)
    $comment = if ($parsed.Css -eq 'snapshot') { '&#x2713; Сверка баланса' } else { ConvertTo-HtmlText $parsed.Comment }
    $bal = $parsed.Bal
    if ($computed -and $parsed.Css -ne 'snapshot') { $bal = $null }
    return @{
        Css = $parsed.Css; Dt = $dt; Bal = $bal; Comment = $comment; Raw = $null
        Inc = $(if ($parsed.Css -eq 'credit') { $parsed.Amount } else { 0.0 })
        Exp = $(if ($parsed.Css -eq 'debit') { $parsed.Amount } else { 0.0 })
    }
}

function Update-HtmlArchive {
    # One SMS into its bank's HTML statement. Returns how it was classified: operation,
    # snapshot, duplicate, non-financial, unknown-format, suspicious; '' when the sender has no
    # statement or the message is incomplete. Throws when the page is missing or broken.
    param([hashtable]$message, [switch]$Reconcile)
    $bank = $Script:BankArchives[[string]$message.PhoneName]
    if (-not $bank -or $message.IsIncomplete) { return '' }
    $parsed = ConvertFrom-BankSms $message.PhoneName $message.Text
    if (-not $parsed) {
        if (Test-FinancialText $message.Text) { return 'unknown-format' }
        return 'non-financial'
    }
    if ($parsed.Css -ne 'snapshot' -and -not ($parsed.Amount -gt 0)) { return 'suspicious' }
    $path = Join-Path $archiveDir $bank.File
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "statement page $($bank.File) not found" }
    $html = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $entry = New-HtmlEntry $parsed "$($message.Date) $($message.Time)" $bank.Computed
    $entry.EventId = if ($message.EventId) { $message.EventId } else { $message.Id }
    if ($Reconcile) {
        $repair = Repair-HtmlTable $html $bank.Computed @($entry)
        if ($repair.Stats.Ambiguous) { throw 'ambiguous HTML operation: manual reconciliation required' }
        $result = @{ Html = $repair.Html; Result = $(if ($repair.Stats.Added -or $repair.Stats.Corrected) { 'added' } else { 'duplicate' }) }
    } else { $result = Add-HtmlEntry $html $entry $bank.Computed }
    if ($result.Result -eq 'duplicate') { return 'duplicate' }
    Write-FileAtomic $path (Set-ArchiveUi $result.Html $bank.Computed) ([System.Text.UTF8Encoding]::new($true)) "$path.bak"
    if ($parsed.Css -eq 'snapshot') { return 'snapshot' }
    return 'operation'
}

# Search, filters and totals of a statement page. Kept as one marked block before </body>
# and replaced when its version changes. It holds no table markup and no footer words: the
# row and footer patterns here and in CRM must find nothing in it.
$Script:ArchiveUiVersion = 'ui1'
$Script:ArchiveUiTemplate = @'
<!-- sms-ui:{{VERSION}} -->
<style id="sms-ui-style">
    .sms-ui { display: flex; flex-wrap: wrap; gap: 8px 12px; align-items: flex-end; margin: 0 0 8px; font-size: 12px; }
    .sms-ui label { display: flex; flex-direction: column; gap: 2px; color: #555; }
    .sms-ui label.chk { flex-direction: row; align-items: center; gap: 4px; }
    .sms-ui input, .sms-ui select { font: inherit; padding: 3px 6px; border: 1px solid #ced4da; border-radius: 4px; background: #fff; box-sizing: border-box; max-width: 100%; }
    .sms-ui input[type=number] { width: 110px; }
    .sms-ui input[type=search] { width: 220px; }
    .sms-ui a { color: #0d6efd; text-decoration: none; }
    .sms-sum  { margin: 0 0 8px; font-size: 12px; color: #333; }
    .sms-wrap { overflow: auto; max-height: calc(100vh - 230px); }
    td.calc   { color: #6c757d; font-style: italic; }
    @media (max-width: 640px) {
      body { margin: 10px; }
      .sms-ui label { width: calc(50% - 6px); }
      .sms-ui label.chk { width: 100%; }
      .sms-ui input, .sms-ui select { width: 100%; }
      .sms-wrap { max-height: 70vh; }
    }
</style>
<script id="sms-ui" data-computed="{{COMPUTED}}">
(function () {
  var cfg = document.getElementById('sms-ui');
  var computed = cfg.getAttribute('data-computed') === '1';
  if (!document.querySelector('meta[name=viewport]')) {
    var vp = document.createElement('meta');
    vp.name = 'viewport';
    vp.content = 'width=device-width, initial-scale=1';
    document.head.appendChild(vp);
  }
  var table = document.querySelector('table');
  if (!table || !table.tBodies.length) return;
  var body = table.tBodies[0];
  function cents(s) {
    s = (s || '').replace(/[\s\u2009\u00a0]/g, '');
    if (!/^-?\d+(\.\d+)?$/.test(s)) return null;
    return Math.round(parseFloat(s) * 100);
  }
  function money(c) {
    var neg = c < 0;
    c = Math.abs(c);
    var whole = Math.floor(c / 100).toString().replace(/\B(?=(\d{3})+(?!\d))/g, '\u2009');
    return (neg ? '-' : '') + whole + '.' + ('0' + (c % 100)).slice(-2);
  }
  var rows = [];
  for (var i = 0; i < body.rows.length; i++) {
    var tr = body.rows[i], c = tr.cells;
    if (c.length < 5) continue;
    var r = { tr: tr, kind: tr.className, day: c[0].textContent.trim().slice(0, 10).replace(/\./g, '-'),
              inc: cents(c[1].textContent), exp: cents(c[2].textContent), text: c[4].textContent.toLowerCase() };
    if (computed && (r.kind === 'credit' || r.kind === 'debit')) {
      c[3].className += ' calc';
      c[3].title = 'Расчётный остаток: предыдущий плюс или минус сумма, банк его не сообщал';
    } else if (r.kind !== 'unknown') {
      c[3].title = 'Остаток, сообщённый банком';
    } else {
      c[3].title = 'Остаток перед следующей операцией по данным банка';
    }
    rows.push(r);
  }
  var wrap = document.createElement('div');
  wrap.className = 'sms-wrap';
  table.parentNode.insertBefore(wrap, table);
  wrap.appendChild(table);
  var bar = document.createElement('div');
  bar.className = 'sms-ui';
  bar.innerHTML =
    '<label>С<input type="date" data-f="from"></label>' +
    '<label>По<input type="date" data-f="to"></label>' +
    '<label>Строки<select data-f="kind"><option value="">все</option><option value="credit">приход</option>' +
    '<option value="debit">расход</option><option value="unknown">сверочные разницы</option>' +
    '<option value="snapshot">сверки остатка</option></select></label>' +
    '<label>Сумма от<input type="number" min="0" step="0.01" data-f="min"></label>' +
    '<label>до<input type="number" min="0" step="0.01" data-f="max"></label>' +
    '<label>Контрагент, комментарий<input type="search" data-f="q"></label>' +
    '<label class="chk"><input type="checkbox" data-f="sure">без сверочных разниц</label>' +
    '<a href="status.html">Состояние шлюза</a>';
  var sum = document.createElement('div');
  sum.className = 'sms-sum';
  wrap.parentNode.insertBefore(bar, wrap);
  wrap.parentNode.insertBefore(sum, wrap);
  var f = {};
  var inputs = bar.querySelectorAll('[data-f]');
  for (var j = 0; j < inputs.length; j++) f[inputs[j].getAttribute('data-f')] = inputs[j];
  var lastDay = '';
  for (var d = 0; d < rows.length; d++) if (rows[d].day > lastDay) lastDay = rows[d].day;
  function kop(v) { return v === '' ? null : Math.round(parseFloat(v) * 100); }
  function apply() {
    var from = f.from.value, to = f.to.value, kind = f.kind.value, q = f.q.value.trim().toLowerCase();
    var min = kop(f.min.value), max = kop(f.max.value), sure = f.sure.checked;
    var shown = 0, inc = 0, exp = 0, gap = 0;
    for (var k = 0; k < rows.length; k++) {
      var r = rows[k], amount = r.inc !== null ? r.inc : r.exp;
      var ok = (!from || r.day >= from) && (!to || r.day <= to) && (!kind || r.kind === kind) &&
               (!sure || r.kind !== 'unknown') && (!q || r.text.indexOf(q) >= 0) &&
               (min === null || (amount !== null && amount >= min)) &&
               (max === null || (amount !== null && amount <= max));
      r.tr.style.display = ok ? '' : 'none';
      if (!ok) continue;
      shown++;
      if (r.kind === 'credit' && r.inc !== null) inc += r.inc;
      if (r.kind === 'debit' && r.exp !== null) exp += r.exp;
      if (r.kind === 'unknown') gap += (r.inc || 0) - (r.exp || 0);
    }
    sum.innerHTML = 'В выборке строк: <b>' + shown + '</b> из ' + rows.length +
      ' · подтверждённый приход <b>' + money(inc) + '</b> · подтверждённый расход <b>' + money(exp) + '</b>' +
      ' · сверочные разницы <b>' + (gap > 0 ? '+' : '') + money(gap) + '</b>' +
      ' · последняя запись ' + (lastDay || '—') + ' · страница обновлена ' + document.lastModified;
  }
  var timer = null;
  bar.addEventListener('input', function () { clearTimeout(timer); timer = setTimeout(apply, 150); });
  bar.addEventListener('change', apply);
  apply();
})();
</script>
<!-- /sms-ui -->
'@

function Set-ArchiveUi {
    param([string]$html, [bool]$computed)
    $block = $Script:ArchiveUiTemplate.Replace('{{VERSION}}', $Script:ArchiveUiVersion).Replace('{{COMPUTED}}', $(if ($computed) { '1' } else { '0' })).Trim()
    $m = [regex]::Match($html, '(?s)<!-- sms-ui:[^>]*-->.*?<!-- /sms-ui -->')
    if ($m.Success) {
        if ($m.Value -ceq $block) { return $html }
        return $html.Substring(0, $m.Index) + $block + $html.Substring($m.Index + $m.Length)
    }
    $end = $html.LastIndexOf('</body>')
    if ($end -lt 0) { return $html }
    return $html.Substring(0, $end) + $block + "`n" + $html.Substring($end)
}

function Update-ArchiveUiAll {
    # At start: every statement page gets the current search/filter block.
    foreach ($bank in $Script:BankArchives.Keys) {
        $path = Join-Path $archiveDir $Script:BankArchives[$bank].File
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $html = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $new = Set-ArchiveUi $html $Script:BankArchives[$bank].Computed
            if ($new -cne $html) {
                Write-FileAtomic $path $new ([System.Text.UTF8Encoding]::new($true)) "$path.bak"
                Write-LogFile "[$(Get-Date -Format 'u')] Statement page $($Script:BankArchives[$bank].File): search block $($Script:ArchiveUiVersion)"
            }
        } catch {
            Write-LogThrottled "ui-$bank" "Could not update the search block of $path : $_"
        }
    }
}

# ── Text archive ─────────────────────────────────────────────────────────────

function Format-ArchiveLine {
    param([hashtable]$message)
    $sender = $message.PhoneName
    if ($message.IsIncomplete) { $sender = "$sender (INCOMPLETE: $($message.ReceivedCount)/$($message.TotalParts))" }
    return "`"$($message.Date) $($message.Time)`"`t`"$sender`"`t`"$($message.Text)`""
}

function Write-ArchiveFile {
    # Appends the line to _sms_archive.txt; true once it is there. Check the whole archive:
    # a batch written before the outbox checkpoint can exceed any fixed-size tail.
    param([hashtable]$message)
    $line = Format-ArchiveLine $message
    try {
        if (Test-Path -LiteralPath $archivePath -PathType Leaf) {
            $text = Read-TextFile $archivePath
            if ($text -split "`r?`n" -ccontains $line) { return $true }
            if ($text -and -not $text.EndsWith("`n")) {
                $reader = [IO.StreamReader]::new($archivePath, [Text.Encoding]::UTF8, $true)
                try { [void]$reader.ReadToEnd(); $encoding = $reader.CurrentEncoding } finally { $reader.Dispose() }
                $at = $text.LastIndexOf("`n") + 1
                $tail = $text.Substring($at).TrimEnd("`r")
                if ($tail -match '^"\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2}"\t"[^"]*"\t".*"$') {
                    $text += "`r`n"
                } else {
                    # Keep the original bytes, including any cut multibyte character.
                    Copy-Item -LiteralPath $archivePath -Destination "$archivePath.tail-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$(New-ShortId)" -ErrorAction Stop
                    $text = $text.Substring(0, $at)
                }
                Write-FileAtomic $archivePath $text $encoding
            }
        }
        Add-Content -LiteralPath $archivePath -Value $line -Encoding UTF8 -ErrorAction Stop
        if ((Read-TextFile $archivePath) -split "`r?`n" -cnotcontains $line) { throw 'appended SMS is not a complete archive record' }
        $Script:Health.LastArchiveAt = Get-Stamp
        $Script:Health.ArchiveError = ''
        return $true
    } catch {
        $Script:Health.ArchiveError = "$_"
        $Script:Health.ArchiveErrorAt = Get-Stamp
        Write-LogThrottled 'archive' "ARCHIVE WRITE FAILED ($archivePath): $_ - kept in the outbox, retrying"
        return $false
    }
}

# ── PDU ──────────────────────────────────────────────────────────────────────

function HexToBytes {
    param([string]$hex)
    $bytes = [byte[]]::new($hex.Length / 2)
    for ($i = 0; $i -lt $hex.Length; $i += 2) {
        $bytes[$i / 2] = [Convert]::ToByte($hex.Substring($i, 2), 16)
    }
    return $bytes
}

function Split-CmglReply {
    # +CMGL entries of a PDU-mode list: SIM index, declared TPDU length and the PDU hex.
    # Complete: the PDU is as long as the modem declared (SMSC part excluded) — a read cut
    # off by the timeout must not pass for a whole, shorter SMS.
    param([string]$reply)
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($m in [regex]::Matches($reply, '\+CMGL:\s*(\d+),(\d+),[^,\r\n]*,(\d+)\s*([0-9A-Fa-f]+)')) {
        $hex = $m.Groups[4].Value
        $declared = [int]$m.Groups[3].Value
        $complete = $false
        if ($hex.Length -ge 2 -and $hex.Length % 2 -eq 0) {
            $complete = ($hex.Length / 2 - 1 - [Convert]::ToInt32($hex.Substring(0, 2), 16)) -eq $declared
        }
        $out.Add(@{ Index = [int]$m.Groups[1].Value; Length = $declared; Pdu = $hex; Complete = $complete })
    }
    return ,$out
}

function Parse-PDU-Message {
    # SMS-DELIVER PDU -> message hashtable, or $null with the reason in $Script:LastParseError.
    # A PDU shorter than its own lengths, or with a broken user data header, is refused: a
    # truncated SMS must not pass for a whole one and a bad part number for a real part.
    param([string]$pdu, [int]$index)
    $Script:LastParseError = ''
    try {
        $pduBytes = [byte[]](HexToBytes $pdu)

        # SMSC length
        $smscLen = $pduBytes[0]
        $pos = 1 + $smscLen  # Skip SMSC
        if ($pos + 2 -gt $pduBytes.Length) { $Script:LastParseError = 'too short after SMSC'; return $null }

        # First octet
        $firstOctet = $pduBytes[$pos]
        $pos++
        $hasUdh = ($firstOctet -band 0x40) -ne 0

        # Sender address length (semi-octets) and type
        $senderLen = $pduBytes[$pos]
        $pos++
        $senderType = $pduBytes[$pos]
        $pos++

        # Determine whether sender is alphanumeric
        $isAlphanumeric = ($senderType -band 0xF0) -in 0xD0, 0xD1
        $senderBytesCount = [int][Math]::Ceiling($senderLen / 2)
        if ($pos + $senderBytesCount -gt $pduBytes.Length) { $Script:LastParseError = 'sender data exceeds length'; return $null }
        # Arrays are assigned in statements: an if-expression would unroll an empty one to $null.
        $senderBytes = [byte[]]::new($senderBytesCount)
        if ($senderBytesCount -gt 0) { [Array]::Copy($pduBytes, $pos, $senderBytes, 0, $senderBytesCount) }
        $pos += $senderBytesCount

        if ($isAlphanumeric) {
            # Number of 7-bit characters = floor(senderLen * 4 / 7); the rest is fill.
            $sender = Decode-7BitGSM $senderBytes ([Math]::Floor($senderLen * 4 / 7)) -TrimFill
            $sender = $sender -replace '[\x00-\x1F\x7F-\x9F]', ''
        } else {
            # Numeric: swapped nibbles
            $sender = ""
            foreach ($b in $senderBytes) {
                $low = $b -band 0x0F
                $high = ($b -shr 4) -band 0x0F
                $sender += $low.ToString('X')
                if ($high -ne 0xF) { $sender += $high.ToString('X') }
            }
            # Add + for international format
            if ($senderType -eq 0x91 -and $sender -match "^\d") {
                $sender = "+$sender"
            }
        }

        # TP-PID, TP-DCS, TP-SCTS (7 bytes), TP-UDL
        if ($pos + 10 -gt $pduBytes.Length) { $Script:LastParseError = 'header exceeds length'; return $null }
        $pos++   # TP-PID
        $dcs = $pduBytes[$pos]
        $pos++
        $isUcs2 = ($dcs -band 0x0C) -eq 0x08
        $is8Bit = ($dcs -band 0x0C) -eq 0x04
        $is7Bit = -not ($isUcs2 -or $is8Bit)

        $scts = $pduBytes[$pos..($pos + 6)]
        $year = "{0:X}{1:X}" -f ($scts[0] -band 0x0F), ($scts[0] -shr 4)
        $month = "{0:X}{1:X}" -f ($scts[1] -band 0x0F), ($scts[1] -shr 4)
        $day = "{0:X}{1:X}" -f ($scts[2] -band 0x0F), ($scts[2] -shr 4)
        $hour = "{0:X}{1:X}" -f ($scts[3] -band 0x0F), ($scts[3] -shr 4)
        $minute = "{0:X}{1:X}" -f ($scts[4] -band 0x0F), ($scts[4] -shr 4)
        $second = "{0:X}{1:X}" -f ($scts[5] -band 0x0F), ($scts[5] -shr 4)
        $date = "20$year.$month.$day"
        $time = $hour + ":" + $minute + ":" + $second
        $pos += 7

        $udl = $pduBytes[$pos]
        $pos++

        # For 7-bit encoding, UDL is in septets (characters); for UCS2/8-bit, it's in octets
        $udlBytes = if ($is7Bit) { [int][Math]::Ceiling($udl * 7 / 8) } else { [int]$udl }
        $remainingBytes = $pduBytes.Length - $pos
        if ($remainingBytes -lt $udlBytes) {
            $Script:LastParseError = "user data needs $udlBytes bytes, $remainingBytes remain"
            return $null
        }
        $ud = [byte[]]::new($udlBytes)
        if ($udlBytes -gt 0) { [Array]::Copy($pduBytes, $pos, $ud, 0, $udlBytes) }

        # Parse UDH
        $multipartInfo = $null
        $textSeptets = [int]$udl
        $bitOffset = 0
        if ($hasUdh -and $ud.Length -gt 0) {
            $udhLen = [int]$ud[0]
            if ($udhLen + 1 -gt $ud.Length) {
                $Script:LastParseError = "header of $udhLen bytes in user data of $($ud.Length)"
                return $null
            }
            $udhData = [byte[]]::new($udhLen)
            if ($udhLen -gt 0) { [Array]::Copy($ud, 1, $udhData, 0, $udhLen) }
            $i = 0
            while ($i -lt $udhData.Length) {
                if ($i + 2 -gt $udhData.Length) { $Script:LastParseError = 'header element cut off'; return $null }
                $iei = $udhData[$i]
                $iedLen = [int]$udhData[$i + 1]
                $i += 2
                if ($i + $iedLen -gt $udhData.Length) { $Script:LastParseError = ('header element 0x{0:X2} overruns the header' -f $iei); return $null }
                if ($iei -eq 0x00 -and $iedLen -eq 3) {
                    $multipartInfo = @{ Ref = [int]$udhData[$i]; Total = [int]$udhData[$i + 1]; Part = [int]$udhData[$i + 2]; Type = "8bit" }
                } elseif ($iei -eq 0x08 -and $iedLen -eq 4) {
                    $ref = ([int]$udhData[$i] -shl 8) -bor $udhData[$i + 1]
                    $multipartInfo = @{ Ref = $ref; Total = [int]$udhData[$i + 2]; Part = [int]$udhData[$i + 3]; Type = "16bit" }
                }
                $i += $iedLen
            }
            if ($multipartInfo -and ($multipartInfo.Total -lt 1 -or $multipartInfo.Part -lt 1 -or $multipartInfo.Part -gt $multipartInfo.Total)) {
                $Script:LastParseError = "part $($multipartInfo.Part) of $($multipartInfo.Total)"
                return $null
            }

            if ($is7Bit) {
                # For 7-bit: UDH occupies ceil((udhLen+1)*8/7) septets, with fill bits for alignment
                $udhSeptets = [int][Math]::Ceiling(($udhLen + 1) * 8 / 7)
                $textSeptets = $udl - $udhSeptets
                if ($textSeptets -lt 0) { $Script:LastParseError = 'header longer than the text'; return $null }
                $bitOffset = $udhSeptets * 7
                # Keep all bytes — decoder will use bit offset to skip UDH
            } else {
                # For UCS2/8-bit: just strip UDH bytes
                $text = [byte[]]::new($ud.Length - $udhLen - 1)
                [Array]::Copy($ud, $udhLen + 1, $text, 0, $text.Length)
                $ud = $text
            }
        }

        # Decode User Data based on DCS
        if ($isUcs2) {
            $decodedText = [Text.Encoding]::BigEndianUnicode.GetString($ud)
        } elseif ($is7Bit) {
            $decodedText = Decode-7BitGSM $ud $textSeptets $bitOffset
        } else {
            $decodedText = [Text.Encoding]::ASCII.GetString($ud)
        }
        # Edges are not trimmed here: a space at the end of one part belongs between it and
        # the next. Messages are trimmed once whole (Process-SingleMessage, New-GroupMessage).
        $decodedText = $decodedText -replace '[\x00-\x1F\x7F-\x9F]', ''

        # Phone name mapping
        $phoneName = $sender
        if ($phoneBook.ContainsKey($sender)) {
            $phoneName = $phoneBook[$sender]
        }

        $message = @{
            Index = $index
            Phone = $sender
            PhoneName = $phoneName
            Date = $date
            Time = $time
            Text = $decodedText
            Raw = $pdu
            Timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            DateTime = $null
        }

        try {
            $message.DateTime = [datetime]::ParseExact("$date $time", "yyyy.MM.dd HH:mm:ss", $null)
        } catch {
            $Script:LastParseError = "invalid SCTS: $date $time"
            return $null
        }

        $message.IsMultipart = $null -ne $multipartInfo
        $message.MultipartInfo = $multipartInfo
        return $message
    } catch {
        $Script:LastParseError = "$_"
        Write-Host "Error parsing PDU: $_"
        return $null
    }
}

function Decode-7BitGSM {
    # -TrimFill: trailing zero septets are fill bits of an address counted in whole octets.
    # In a body the length is exact and septet 0 is '@'.
    param([byte[]]$data, [int]$udl, [int]$bitOffset = 0, [switch]$TrimFill)

    # GSM 03.38 default alphabet indexed by septet value; 0x1B escapes into the extension
    # table. It is not ASCII: '@' is 0x00, '$' 0x02, '_' 0x11, and '[' exists only escaped.
    $alphabet  = '@£$¥èéùìòÇ' + "`n" + 'Øø' + "`r" + 'ÅåΔ_ΦΓΛΩΠΨΣΘΞ' + [char]0x1B +
                 'ÆæßÉ !"#¤%&''()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà'
    $extension = @{ 0x0A = "`f"; 0x14 = '^'; 0x28 = '{'; 0x29 = '}'; 0x2F = '\'
                    0x3C = '['; 0x3D = '~'; 0x3E = ']'; 0x40 = '|'; 0x65 = '€' }

    # 7-bit unpacking with optional bit offset (for skipping UDH in multipart)
    $bits = New-Object System.Collections.BitArray -ArgumentList (,$data)
    $septets = [System.Collections.Generic.List[int]]::new()
    for ($i = 0; $i -lt $udl; $i++) {
        $charBits = 0
        for ($j = 0; $j -lt 7; $j++) {
            $bitIndex = $bitOffset + ($i * 7) + $j
            if ($bitIndex -lt $bits.Length -and $bits[$bitIndex]) {
                $charBits = $charBits -bor (1 -shl $j)
            }
        }
        $septets.Add($charBits)
    }
    if ($TrimFill) {
        while ($septets.Count -gt 0 -and $septets[$septets.Count - 1] -eq 0) {
            $septets.RemoveAt($septets.Count - 1)
        }
    }

    $text = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt $septets.Count; $i++) {
        if ($septets[$i] -ne 0x1B) {
            [void]$text.Append($alphabet[$septets[$i]])
        } elseif ($i + 1 -lt $septets.Count) {
            $i++
            # An unknown extension code reads as its default-alphabet character (GSM 03.38).
            if ($extension.ContainsKey($septets[$i])) { [void]$text.Append($extension[$septets[$i]]) }
            else { [void]$text.Append($alphabet[$septets[$i]]) }
        }
    }
    return $text.ToString()
}

function Get-PduKey {
    param([string]$pdu)
    $pdu = $pdu.ToUpperInvariant()
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try {
        return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::ASCII.GetBytes($pdu))) -replace '-', ''
    } finally {
        $sha.Dispose()
    }
}

function Test-ParseGiveUp {
    # Counts a failed parse of the PDU; true on the MaxParseAttempts-th one, when the SMS is
    # taken off the SIM after all — its raw PDU into the journal first (quarantine). Deleting
    # on the first failure lost a T-Bank SMS on 2026-10-06 whose PDU parses fine.
    param([string]$pduKey)
    $Script:ParseFailures[$pduKey] = 1 + [int]$Script:ParseFailures[$pduKey]
    return $Script:ParseFailures[$pduKey] -ge $Script:MaxParseAttempts
}

function Write-PduJournal {
    # Raw PDUs as read, before any decision to free their SIM slot: log\_pdu_journal.txt, one
    # tab-separated line per event (UTC time, event, SIM index, script version, PDU, note).
    # -Replay reads it back. True when the line is on disk.
    param([string]$kind, [int]$index, [string]$pdu, [string]$note = '')
    try {
        $line = "{0}`t{1}`t{2}`t{3}`t{4}`t{5}`r`n" -f [DateTime]::UtcNow.ToString('o'), $kind, $index,
                $Script:Version, $pdu, ($note -replace '[\t\r\n]', ' ')
        [System.IO.File]::AppendAllText($journalPath, $line, [System.Text.UTF8Encoding]::new($false))
        return $true
    } catch {
        Write-LogThrottled 'journal' "PDU JOURNAL WRITE FAILED ($journalPath): $_"
        return $false
    }
}

# ── Multipart ────────────────────────────────────────────────────────────────

function Get-MessageTime {
    # SCTS of a message or of a group's first part; $null when its date does not parse.
    param([hashtable]$m)
    try { return [datetime]::ParseExact("$($m.Date) $($m.Time)", 'yyyy.MM.dd HH:mm:ss', $null) } catch { return $null }
}

function Test-SameMultipart {
    # A group the part may belong to: same sender, reference (and its 8/16-bit kind) and total.
    param([hashtable]$group, [hashtable]$message)
    $mp = $message.MultipartInfo
    return $group.Phone -eq $message.Phone -and [int]$group.Ref -eq [int]$mp.Ref -and
           [int]$group.TotalParts -eq [int]$mp.Total -and
           (-not $group.RefType -or -not $mp.Type -or $group.RefType -eq $mp.Type)
}

function Find-MultipartGroup {
    # The group of $groups a new part joins: same multipart key, SCTS within GroupWindowMinutes
    # (a reference repeats after 256 messages of a sender), its slot free; the nearest in time
    # if several. The same text in the slot is a re-delivery; another text there is a clash.
    param([hashtable]$groups, [hashtable]$message)
    $partKey = [string]$message.MultipartInfo.Part
    $t = Get-MessageTime $message
    $res = @{ Id = $null; Duplicate = $false; Clash = $false; Ambiguous = $false }
    $bestGap = [double]::MaxValue
    $count = 0
    foreach ($id in @($groups.Keys)) {
        $g = $groups[$id]
        if (-not (Test-SameMultipart $g $message)) { continue }
        $gt = Get-MessageTime $g
        $gap = if ($t -and $gt) { [Math]::Abs(($t - $gt).TotalMinutes) } else { 0 }
        if ($gap -gt $Script:GroupWindowMinutes) { continue }
        if ($g.ReceivedParts.ContainsKey($partKey)) {
            if ($g.ReceivedParts[$partKey] -ceq $message.Text) { $res.Duplicate = $true; return $res }
            $res.Clash = $true
            continue
        }
        $count++
        if ($gap -lt $bestGap) { $bestGap = $gap; $res.Id = $id }
    }
    $res.Ambiguous = $count -gt 1
    return $res
}

function New-GroupMessage {
    # A multipart group as a message: whole when every part came; otherwise with
    # [MISSING PART n] markers and the INCOMPLETE label, which CRM never takes for a payment.
    # Parts of a clashing group are joined unchecked and marked INCOMPLETE as well.
    param([hashtable]$g, [bool]$incomplete)
    $text = ''
    for ($p = 1; $p -le $g.TotalParts; $p++) {
        $k = [string]$p
        if ($g.ReceivedParts.ContainsKey($k)) { $text += $g.ReceivedParts[$k] } else { $text += "[MISSING PART $p]" }
    }
    $text = $text.Trim()
    $count = $g.ReceivedParts.Count
    $note = ''
    if ($g.Conflict) {
        $text += " [INCOMPLETE: multipart conflict, $count/$($g.TotalParts) parts]"
        $note = '⚠ части разных SMS с одним номером склейки: текст собран без проверки'
    } elseif ($incomplete) {
        $text += " [INCOMPLETE: $count/$($g.TotalParts) parts]"
        if ($g.Restoring) { $note = 'пришла опоздавшая часть, SMS всё ещё неполное' }
    } elseif ($g.Restoring) {
        $note = '♻ восстановлено целиком: недостающие части пришли позже, раньше SMS ушло неполным'
    }
    $flagged = $incomplete -or [bool]$g.Conflict
    return @{
        Phone = $g.Phone; PhoneName = $g.PhoneName; Date = $g.Date; Time = $g.Time; Text = $text
        IsMerged = $true; OriginalIndices = @($g.OriginalIndices); IsIncomplete = $flagged
        IsRestored = [bool]$g.Restoring -and -not $flagged
        ReceivedCount = $count; TotalParts = $g.TotalParts; Note = $note
        EventId = $(if ($g.PduKeys) { Get-PduKey (($g.PduKeys.Keys | Sort-Object) -join '|') } else { '' })
        PduKeys = @($g.PduKeys.Keys)
    }
}

function Process-MultipartMessage {
    param([hashtable]$message)
    $mp = $message.MultipartInfo
    $partKey = [string]$mp.Part
    $found = Find-MultipartGroup $Script:PendingMessages $message
    if ($found.Duplicate) { return $null }
    $id = $found.Id
    if (-not $id) {
        # A part of a message already sent incomplete brings its group back; once whole, it
        # goes out again as a restored message (the earlier archive line stays as it was).
        $late = Find-MultipartGroup $Script:FlushedGroups $message
        if ($late.Duplicate) { return $null }
        if ($late.Id) {
            $found = $late
            $id = $late.Id
            $group = $Script:FlushedGroups[$id]
            $Script:FlushedGroups.Remove($id)
            $group.Restoring = $true
            $group.Timestamp = Get-Stamp
            $Script:PendingMessages[$id] = $group
            Write-LogFile "[$(Get-Date -Format 'u')] MULTIPART LATE PART $partKey/$($group.TotalParts) of $id, sent incomplete before"
        }
    }
    if (-not $id) {
        $id = "$($message.Phone)_$($mp.Ref)_$(New-ShortId)"
        $Script:PendingMessages[$id] = @{
            Phone = $message.Phone; PhoneName = $message.PhoneName; Date = $message.Date; Time = $message.Time
            Ref = [int]$mp.Ref; RefType = $mp.Type; TotalParts = [int]$mp.Total
            ReceivedParts = @{}; OriginalIndices = @(); Timestamp = Get-Stamp; LastUpdated = ''
            Conflict = $found.Clash; Restoring = $false
        }
        if ($found.Clash) {
            Write-LogFile "[$(Get-Date -Format 'u')] MULTIPART CONFLICT: another text for part $partKey of $($message.Phone) ref $($mp.Ref) - kept as a separate group $id"
        }
    } elseif ($found.Ambiguous) {
        $Script:PendingMessages[$id].Conflict = $true
        Write-LogFile "[$(Get-Date -Format 'u')] MULTIPART CONFLICT: part $partKey of $($message.Phone) ref $($mp.Ref) fits several groups - joined to the nearest, $id"
    }

    $pending = $Script:PendingMessages[$id]
    if ($pending.PduKeys -isnot [hashtable]) { $pending.PduKeys = @{} }
    if ($message.Raw) { $pending.PduKeys[(Get-PduKey $message.Raw)] = $true }
    $pending.ReceivedParts[$partKey] = $message.Text
    $pending.OriginalIndices = @($pending.OriginalIndices) + $message.Index
    $pending.LastUpdated = Get-Stamp
    Write-Host "Multipart progress: $id - $($pending.ReceivedParts.Count)/$($pending.TotalParts) parts"

    for ($p = 1; $p -le $pending.TotalParts; $p++) {
        if (-not $pending.ReceivedParts.ContainsKey([string]$p)) { return $null }
    }
    $Script:PendingMessages.Remove($id)
    return (New-GroupMessage $pending $false)
}

function Process-SingleMessage {
    param([hashtable]$message)
    return @{
        Phone = $message.Phone
        PhoneName = $message.PhoneName
        Date = $message.Date
        Time = $message.Time
        Text = $message.Text.Trim()
        IsMerged = $false
        OriginalIndices = @($message.Index)
        IsIncomplete = $false
        IsRestored = $false
        Note = ''
        EventId = $(if ($message.Raw) { Get-PduKey $message.Raw } else { '' })
        PduKeys = @($(if ($message.Raw) { Get-PduKey $message.Raw }))
    }
}

function Process-IncompleteMultipart {
    # Groups waiting longer than MaxWaitTime go out with what they have; the group itself is
    # kept in FlushedGroups for a day, so that a part coming later restores it. The caller puts
    # the messages into the outbox before Save-Parts: a crash in between leaves on disk either
    # the group or its message, never neither.
    $incomplete = [System.Collections.ArrayList]@()
    $currentTime = Get-Date
    foreach ($messageId in @($Script:PendingMessages.Keys)) {
        $pending = $Script:PendingMessages[$messageId]
        $started = ConvertFrom-Stamp $pending.Timestamp
        if ($started -and ($currentTime - $started).TotalSeconds -lt $Script:MaxWaitTime) { continue }
        [void]$incomplete.Add((New-GroupMessage $pending $true))
        $pending.FlushedAt = Get-Stamp $currentTime
        $Script:FlushedGroups[$messageId] = $pending
        $Script:PendingMessages.Remove($messageId)
    }
    return ,$incomplete
}

function Cleanup-ProcessedPdus {
    # Pending parts are not dropped by age: Process-IncompleteMultipart flushes them to the
    # archive. Dropping them here while the modem was missing lost parts already off the SIM.
    $currentTime = Get-Date
    foreach ($pduKey in @($Script:ProcessedPdus.Keys)) {
        try {
            $age = ($currentTime - [datetime]::ParseExact($Script:ProcessedPdus[$pduKey], "yyyy-MM-dd HH:mm:ss", $null)).TotalHours
            if ($age -gt $Script:PduMemoryHours) {
                $Script:ProcessedPdus.Remove($pduKey)
            }
        } catch {
            $Script:ProcessedPdus.Remove($pduKey)
        }
    }
    foreach ($id in @($Script:FlushedGroups.Keys)) {
        $at = ConvertFrom-Stamp $Script:FlushedGroups[$id].FlushedAt
        if (-not $at -or ($currentTime - $at).TotalHours -gt $Script:FlushedGroupHours) { $Script:FlushedGroups.Remove($id) }
    }
    # Undelivered jobs have no age/count expiry: retry-notify must retain every channel.
}

# ── State (check\parts.json) ─────────────────────────────────────────────────

function Get-StateObject {
    return @{
        PendingMessages = $Script:PendingMessages
        FlushedGroups = $Script:FlushedGroups
        Outbox = @($Script:Outbox)
        Notifications = @($Script:Notifications)
        FailedNotifications = @($Script:FailedNotifications)
        ProcessedPdus = $Script:ProcessedPdus
        ParseFailures = $Script:ParseFailures
        BankStats = $Script:BankStats
        ModemTopology = $Script:ModemTopology
        Marks = $Script:Marks
        LastUpdate = Get-Stamp
    }
}

function Export-State {
    return (ConvertTo-Json -InputObject (Get-StateObject) -Depth 12)
}

function ConvertTo-Groups {
    # Multipart groups from parts.json. Groups saved before 2026-10-21 are keyed
    # "<phone>_<ref>" and carry no Ref: it is taken from the key.
    param($data)
    $groups = @{}
    if ($data -isnot [hashtable]) { return $groups }
    foreach ($id in @($data.Keys)) {
        $g = $data[$id]
        if ($g -isnot [hashtable]) { continue }
        if (-not $g.ContainsKey('Ref')) {
            $g.Ref = if ($id -match '_(\d+)$') { [int]$Matches[1] } else { -1 }
            $g.RefType = $null; $g.Conflict = $false; $g.Restoring = $false
        }
        if ($g.ReceivedParts -isnot [hashtable]) { $g.ReceivedParts = @{} }
        $g.OriginalIndices = @($g.OriginalIndices | Where-Object { $null -ne $_ })
        $g.TotalParts = [int]$g.TotalParts
        $groups[$id] = $g
    }
    return $groups
}

function Import-State {
    param([string]$json)
    $data = ConvertTo-PlainData ($json | ConvertFrom-Json)
    if ($data -isnot [hashtable]) { throw 'parts.json holds no object' }
    $pending = ConvertTo-Groups $data.PendingMessages
    $flushed = ConvertTo-Groups $data.FlushedGroups
    $marks = @{ LastSmsAt = ''; LastQuarantineAt = ''; HtmlGaveUpAt = ''; HtmlGaveUpBank = '' }
    if ($data.Marks -is [hashtable]) { foreach ($k in $data.Marks.Keys) { $marks[$k] = $data.Marks[$k] } }
    $Script:PendingMessages = $pending
    $Script:FlushedGroups = $flushed
    $Script:Outbox = New-ObjectList $data.Outbox
    $Script:Notifications = New-ObjectList $data.Notifications
    $Script:FailedNotifications = New-ObjectList $data.FailedNotifications
    # Restore taken PDUs so a restart does not take again what is still on the SIM after a
    # failed AT+CMGD.
    $Script:ProcessedPdus = if ($data.ProcessedPdus -is [hashtable]) { $data.ProcessedPdus } else { @{} }
    $Script:ParseFailures = if ($data.ParseFailures -is [hashtable]) { $data.ParseFailures } else { @{} }
    $Script:BankStats = if ($data.BankStats -is [hashtable]) { $data.BankStats } else { @{} }
    $Script:ModemTopology = if ($data.ModemTopology -is [hashtable]) { $data.ModemTopology } else { $null }
    $Script:Marks = $marks
}

function Save-Parts {
    # parts.json holds every SMS read off the SIM and not yet delivered (pending parts and the
    # outbox) plus the hashes of the PDUs taken. Written aside, flushed and swapped in one step
    # (Write-FileAtomic); the previous version stays as parts.json.bak. True only when the
    # new state is on disk: the main loop deletes SMS from the SIM on that alone.
    if ($Script:StateLoadBlocked) { return $false }
    try {
        Write-FileAtomic $pendingPath (Export-State) ([System.Text.UTF8Encoding]::new($true)) "$pendingPath.bak"
        $Script:Health.StateError = ''
        return $true
    } catch {
        Write-Host "Error saving parts: $_"
        $Script:Health.StateError = "$_"
        $Script:Health.StateErrorAt = Get-Stamp
        Write-LogThrottled 'state' "STATE SAVE FAILED ($pendingPath): $_"
        return $false
    }
}

function Load-Parts {
    # The state from parts.json, or from its previous version when the file does not read.
    # Neither reads: preserve both sources and block intake/saves until state is recovered.
    $hadState = $false
    foreach ($path in $pendingPath, "$pendingPath.bak") {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $hadState = $true
        try {
            Import-State ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8))
            $Script:StateLoadBlocked = $false
            if ($path -ne $pendingPath) {
                $Script:Marks.StateRecovery = 'восстановлена предыдущая версия parts.json; требуется сверка с PDU-журналом'
                Write-LogFile "[$(Get-Date -Format 'u')] STATE LOADED FROM BACKUP $path"
            }
            return $true
        } catch {
            Write-Host "Error loading $path : $_"
            Write-LogFile "[$(Get-Date -Format 'u')] STATE LOAD FAILED ($path): $_"
            Copy-Item -LiteralPath $path -Destination "$path.unreadable-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$(New-ShortId)" -ErrorAction Stop
        }
    }
    if ($hadState) {
        $Script:StateLoadBlocked = $true
        $Script:Marks.StateRecovery = 'состояние не восстановлено: parts.json и резервная версия не читаются; приём и сохранение остановлены'
    }
    return $false
}

# ── Delivery: outbox -> archive, HTML statement, notifications ───────────────

function Add-OutboxMessage {
    param([hashtable]$message)
    $message.Id = New-ShortId
    $message.Created = Get-Stamp
    $message.Archived = $false
    $message.HtmlDone = $false
    $message.HtmlAttempts = 0
    $message.Queued = $false
    if (-not $message.ContainsKey('Note')) { $message.Note = '' }
    [void]$Script:Outbox.Add($message)
    $Script:Marks.LastSmsAt = $message.Created
}

function Add-Note {
    param([string]$note, [string]$more)
    if ($note) { return "$note; $more" }
    return $more
}

function Get-TextShape {
    # An SMS with its digits masked: enough to recognise a format, no amounts or accounts.
    param([string]$text)
    $shape = ($text -replace '\d', '9') -replace '9[9 .,\u00A0\u2009]*9', '9'
    return $shape.Substring(0, [Math]::Min(100, $shape.Length))
}

function Add-BankStat {
    param([string]$bank, [string]$class, [string]$text)
    if (-not $Script:BankStats.ContainsKey($bank)) { $Script:BankStats[$bank] = @{ Counts = @{}; UnknownTimes = @(); LastUnknownShape = '' } }
    $s = $Script:BankStats[$bank]
    if ($s.Counts -isnot [hashtable]) { $s.Counts = @{} }
    $s.Counts[$class] = 1 + [int]$s.Counts[$class]
    if ($class -eq 'unknown-format') {
        $s.UnknownTimes = @(@($s.UnknownTimes) + (Get-Stamp) | Select-Object -Last 20)
        $s.LastUnknownShape = Get-TextShape $text
        Write-LogFile "[$(Get-Date -Format 'u')] BANK SMS FORMAT UNKNOWN $bank : $($s.LastUnknownShape)"
    }
}

function Test-TelegramConfigured {
    return $tg_token -and $tg_token -ne "YOUR_BOT_TOKEN" -and $tg_chat_id -and $tg_chat_id -ne "YOUR_CHAT_ID"
}

function Assert-NotificationRules {
    param($rules)
    foreach ($rule in @($rules)) {
        # Older live configs have no notification_rules property; that means no rules.
        if ($null -eq $rule) { continue }
        if (-not $rule.sender -or -not $rule.text_pattern -or [int]$rule.ttl_seconds -le 0 -or [int]$rule.priority -lt 0) {
            throw 'invalid notification_rules entry'
        }
        [void][regex]::new([string]$rule.text_pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(100))
    }
}

function Get-NotificationPolicy {
    param([hashtable]$message)
    # Even an overly broad code rule must not expire money, unknown money formats or fragments.
    if ($message.IsIncomplete -or $message.Text -match 'INCOMPLETE|\[MISSING PART' -or (Test-FinancialText $message.Text)) { return $null }
    if ($Script:BankArchives.Contains([string]$message.PhoneName) -and (ConvertFrom-BankSms $message.PhoneName $message.Text)) { return $null }
    foreach ($rule in @($config.notification_rules)) {
        if (-not $rule -or $rule.sender -ne $message.PhoneName) { continue }
        $rx = [regex]::new([string]$rule.text_pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(100))
        if ($rx.IsMatch($message.Text)) {
            if ([int]$rule.ttl_seconds -le 0) { throw 'notification rule ttl_seconds must be positive' }
            return @{ Priority=[int]$rule.priority; TtlSeconds=[int]$rule.ttl_seconds }
        }
    }
    return $null
}

function New-NotificationJob {
    # One email and one Telegram message (in chunks) for the messages of a sender, fixed when
    # the job is made: a retry sends the same text, and only what did not go through.
    param([string]$sender, [array]$messages)
    $items = @(foreach ($m in $messages) { @{ PhoneName = $m.PhoneName; Date = $m.Date; Time = $m.Time; Text = $m.Text; Note = $m.Note } })
    $tg = Test-TelegramConfigured
    $chunks = @()
    if ($tg) { $chunks = @(foreach ($c in (Split-TelegramText (Format-TelegramText $items))) { @{ Text = $c; Sent = $false } }) }
    $policy = if ($messages.Count -eq 1) { Get-NotificationPolicy $messages[0] } else { $null }
    $expires = ''
    if ($policy) {
        $received = ConvertFrom-Stamp $messages[0].Created
        if (-not $received) { $received = Get-Date }
        $scts = Get-MessageTime $messages[0]
        if ($scts -and $scts -lt $received) { $received = $scts }
        $expires = Get-Stamp ($received.AddSeconds($policy.TtlSeconds))
    }
    return @{
        Id = New-ShortId; Sender = $sender; Created = Get-Stamp; Messages = $items
        Priority = $(if ($policy) { $policy.Priority } else { 0 })
        Email = @{ State = $(if ($email -and $mail_srv) { 'pending' } else { 'off' }); Attempts = 0; NextAt = ''; LastError = ''; ExpiresAt=$expires }
        Telegram = @{ State = $(if ($tg) { 'pending' } else { 'off' }); Attempts = 0; NextAt = ''; LastError = ''; Chunks = $chunks; ExpiresAt=$expires }
    }
}

function Test-Due {
    param([string]$at)
    if (-not $at) { return $true }
    $when = ConvertFrom-Stamp $at
    return (-not $when) -or (Get-Date) -ge $when
}

function Set-RetryState {
    # A failed attempt of a channel: next one after 1, 2, 4 ... 60 minutes; after
    # MaxNotifyAttempts the channel is failed (partial: some Telegram chunks got through).
    # A timed-out request may still have been delivered: a retry can repeat a notification.
    param([hashtable]$channel, [string]$err, [string]$what)
    $channel.Attempts = 1 + [int]$channel.Attempts
    $channel.LastError = $err
    $Script:Health.NotifyError = "${what}: $err"
    $Script:Health.NotifyErrorAt = Get-Stamp
    if ($channel.Attempts -ge $Script:MaxNotifyAttempts) {
        $sent = @($channel.Chunks | Where-Object { $_ -and $_.Sent }).Count
        $channel.State = if ($sent -gt 0) { 'partial' } else { 'failed' }
        Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY GAVE UP: $what after $($channel.Attempts) attempts ($($channel.State)): $err"
        return
    }
    $channel.NextAt = Get-Stamp ((Get-Date).AddMinutes([Math]::Min([Math]::Pow(2, $channel.Attempts - 1), 60)))
    Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY FAILED: $what, attempt $($channel.Attempts)/$($Script:MaxNotifyAttempts), next at $($channel.NextAt): $err"
}

function Send-Notifications {
    # Sends the queued jobs that are due, within the time budget of one loop iteration; the
    # rest waits for the next one instead of holding up the modem polling. True if anything
    # changed. Finished jobs leave the queue; failed ones go to FailedNotifications.
    param([datetime]$deadline)
    $changed = $false
    foreach ($job in @($Script:Notifications | Sort-Object @{Expression={ [int]$_.Priority }; Descending=$true}, Created)) {
        if ((Get-Date) -ge $deadline) { break }
        $e = $job.Email
        if ($e.State -eq 'pending' -and $e.ExpiresAt -and (Test-Due $e.ExpiresAt)) { $e.State = 'expired'; $changed = $true }
        if ($e.State -eq 'pending' -and (Test-Due $e.NextAt)) {
            $changed = $true
            if (Send-SmsEmail -messages $job.Messages) { $e.State = 'sent'; $Script:Health.LastNotifyAt = Get-Stamp }
            else { Set-RetryState $e $Script:LastSendError "email for $($job.Sender)" }
        }
        $t = $job.Telegram
        if ($t.State -eq 'pending' -and $t.ExpiresAt -and (Test-Due $t.ExpiresAt)) { $t.State = 'expired'; $changed = $true }
        if ($t.State -eq 'pending' -and (Test-Due $t.NextAt) -and (Get-Date) -lt $deadline) {
            $changed = $true
            $err = $null
            foreach ($c in $t.Chunks) {
                if ($c.Sent) { continue }
                if ($t.ExpiresAt -and (Test-Due $t.ExpiresAt)) { $t.State = 'expired'; break }
                if ((Get-Date) -ge $deadline) { break }
                # In order: a later chunk does not go before an earlier one that failed.
                if (Send-TelegramChunk $c.Text) { $c.Sent = $true } else { $err = $Script:LastSendError; break }
            }
            if ($t.State -eq 'expired') { $t.ExpiredAt = Get-Stamp }
            elseif (@($t.Chunks | Where-Object { -not $_.Sent }).Count -eq 0) { $t.State = 'sent'; $Script:Health.LastNotifyAt = Get-Stamp }
            elseif ($err) { Set-RetryState $t $err "Telegram for $($job.Sender)" }
        }
        if ($e.State -ne 'pending' -and $t.State -ne 'pending') {
            [void]$Script:Notifications.Remove($job)
            if ($e.State -in 'failed', 'expired' -or $t.State -in 'failed', 'partial', 'expired') {
                $job.FailedAt = Get-Stamp
                [void]$Script:FailedNotifications.Add($job)
            }
        }
    }
    return $changed
}

function Invoke-Delivery {
    # Works the outbox in SMS time order. Text archive first (on a failure the rest waits, so
    # this batch keeps its order); the bank HTML statement, retried up to MaxHtmlAttempts;
    # a notification job per sender after the first HTML attempt (its note says when the
    # format was not recognised). Notifications do not wait for the archive: a code by SMS
    # is needed now. The SMS leaves the outbox when all three are done.
    param([datetime]$deadline)
    $queued = [ordered]@{}
    $changed = $false
    $archiveOk = $true
    foreach ($m in @($Script:Outbox | Sort-Object { "$($_.Date) $($_.Time)" }, { $_.Created })) {
        if ($archiveOk -and -not $m.Archived) {
            if (Write-ArchiveFile $m) { $m.Archived = $true; $changed = $true } else { $archiveOk = $false }
        }
        if (-not $m.HtmlDone) {
            $changed = $true
            try {
                $class = Update-HtmlArchive -message $m
                $m.HtmlDone = $true
                if ($class) {
                    Add-BankStat $m.PhoneName $class $m.Text
                    if ($class -in 'operation', 'snapshot') { $Script:Health.LastHtmlAt = Get-Stamp; $Script:Health.HtmlError = '' }
                    if ($class -eq 'unknown-format') { $m.Note = Add-Note $m.Note '⚠ формат банковской SMS не распознан, в HTML-выписку не попало' }
                    if ($class -eq 'suspicious') { $m.Note = Add-Note $m.Note '⚠ сумма не прочиталась, в HTML-выписку не попало' }
                }
            } catch {
                $m.HtmlAttempts = 1 + [int]$m.HtmlAttempts
                $Script:Health.HtmlError = "$($m.PhoneName): $_"
                $Script:Health.HtmlErrorAt = Get-Stamp
                if ($m.HtmlAttempts -eq 1) {
                    Write-LogFile "[$(Get-Date -Format 'u')] HTML ARCHIVE FAILED for $($m.PhoneName) $($m.Date) $($m.Time): $_ - retrying"
                }
                if ($m.HtmlAttempts -ge $Script:MaxHtmlAttempts) {
                    $m.HtmlDone = $true
                    $Script:Marks.HtmlGaveUpAt = Get-Stamp
                    $Script:Marks.HtmlGaveUpBank = $m.PhoneName
                    Write-LogFile "[$(Get-Date -Format 'u')] HTML ARCHIVE GAVE UP for $($m.PhoneName) after $($m.HtmlAttempts) attempts: $_ | $($m.Date) $($m.Time) $($m.Text)"
                }
            }
        }
        if (-not $m.Queued) {
            $policy = Get-NotificationPolicy $m
            $bucket = if ($policy) { "$($m.PhoneName)|$($m.Id)" } else { $m.PhoneName }
            $m.Queued = $true
            $changed = $true
            if (-not $queued.Contains($bucket)) { $queued[$bucket] = [System.Collections.ArrayList]@() }
            [void]$queued[$bucket].Add($m)
        }
    }
    foreach ($sender in $queued.Keys) {
        $job = New-NotificationJob $queued[$sender][0].PhoneName @($queued[$sender])
        if ($job.Email.State -eq 'pending' -or $job.Telegram.State -eq 'pending') { [void]$Script:Notifications.Add($job) }
    }
    foreach ($m in @($Script:Outbox)) {
        if ($m.Archived -and $m.HtmlDone -and $m.Queued) { [void]$Script:Outbox.Remove($m) }
    }
    if ($changed) { [void](Save-Parts) }
    if ($Script:Notifications.Count -gt 0 -and (Send-Notifications $deadline)) { [void](Save-Parts) }
}

function Invoke-RetryRequest {
    # check\retry-notify (an empty file made by hand) queues the failed notifications again:
    # only the channels and Telegram chunks that did not get through.
    if (-not (Test-Path -LiteralPath $retryFlagPath)) { return }
    $snapshot = Export-State
    $n = 0
    foreach ($job in @($Script:FailedNotifications)) {
        $retry = $false
        foreach ($ch in $job.Email, $job.Telegram) {
            if ($ch.State -in 'failed', 'partial') { $ch.State = 'pending'; $ch.Attempts = 0; $ch.NextAt = ''; $retry = $true }
        }
        if ($retry) { [void]$Script:Notifications.Add($job); [void]$Script:FailedNotifications.Remove($job); $n++ }
    }
    if (-not (Save-Parts)) { Import-State $snapshot; return }
    Remove-Item -LiteralPath $retryFlagPath -Force -ErrorAction SilentlyContinue
    Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY RETRY requested: $n job(s) queued again"
}

function Get-MailFrom {
    # The sender of the notification email: the SMS sender's name as the display name, the
    # address part kept to what an address allows. "Alfa-Bank" stays Alfa-Bank@sms.example.invalid
    # (mail rules may match it); "Some Sender" becomes Some_Sender@sms.example.invalid instead of an
    # invalid address that failed every email of that sender.
    param([string]$sender)
    $local = ($sender -replace '[^A-Za-z0-9+_-]', '_').Trim('_')
    if (-not $local) { $local = 'sms' }
    return New-Object System.Net.Mail.MailAddress("$local@sms.example.invalid", $sender)
}

function Send-SmsEmail {
    param([array]$messages)
    $mes = $null; $smtp = $null
    try {
        if ($messages.Count -eq 0) { return $false }
        $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
        $mes = New-Object Net.Mail.MailMessage
        $mes.From = Get-MailFrom $sender
        $mes.To.Add($email)
        $mes.Subject = "$($messages[0].Date) $($messages[0].Time)"
        $mes.IsBodyHTML = $true
        $senderEscaped = [System.Net.WebUtility]::HtmlEncode($sender)
        $body = "<h3>SMS from " + $senderEscaped + "</h3><ul>"
        foreach ($msg in $messages) {
            $textEscaped = [System.Net.WebUtility]::HtmlEncode($msg.Text)
            $body += "<li><b>$($msg.Date) $($msg.Time)</b>:<br>$textEscaped"
            if ($msg.Note) { $body += "<br><i>$([System.Net.WebUtility]::HtmlEncode($msg.Note))</i>" }
            $body += "</li>"
        }
        $body += "</ul>"
        $mes.Body = $body
        $mes.BodyEncoding = [System.Text.Encoding]::UTF8
        $smtp = New-Object Net.Mail.SmtpClient($mail_srv, $mail_port)
        $smtp.EnableSsl = $true
        $smtp.Timeout = $Script:SmtpTimeoutMs
        $smtp.Credentials = New-Object System.Net.NetworkCredential($login, $pass)
        Write-Host "Sending email for $sender..."
        $smtp.Send($mes)
        Write-Host "Email sent successfully for $sender"
        return $true
    } catch {
        $Script:LastSendError = "$_"
        Write-Host "Failed to send email: $_"
        return $false
    } finally {
        # SmtpClient holds its connection until disposed: the loop never ends, so free it.
        if ($mes) { $mes.Dispose() }
        if ($smtp) { $smtp.Dispose() }
    }
}

function Format-TelegramText {
    param([array]$messages)
    if ($messages.Count -eq 0) { return "" }
    $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
    $senderEscaped = $sender -replace '[&]','&amp;' -replace '[<]','&lt;' -replace '[>]','&gt;'
    $text = "<b>SMS from " + $senderEscaped + "</b>`n"
    foreach ($msg in $messages) {
        $msgText = $msg.Text -replace '[&]','&amp;' -replace '[<]','&lt;' -replace '[>]','&gt;'
        $text += "`n<b>$($msg.Date) $($msg.Time)</b>`n" + $msgText + "`n"
        if ($msg.Note) { $text += "<i>" + ($msg.Note -replace '[&]','&amp;' -replace '[<]','&lt;' -replace '[>]','&gt;') + "</i>`n" }
    }
    return $text
}

function Split-TelegramText {
    # Telegram rejects a message over 4096 chars. Split on line breaks; a single line over
    # the limit is cut by length, never inside an HTML entity or a surrogate pair.
    param([string]$text, [int]$maxLen = 4096)
    $chunks = [System.Collections.Generic.List[string]]::new()
    $chunk = ""
    foreach ($line in $text -split "`n") {
        if ($chunk.Length -gt 0 -and ($chunk.Length + $line.Length + 1) -gt $maxLen) {
            $chunks.Add($chunk)
            $chunk = ""
        }
        while ($line.Length -gt $maxLen) {
            $cut = $maxLen
            $amp = $line.LastIndexOf('&', $cut - 1)
            if ($amp -gt 0 -and $line.IndexOf(';', $amp) -ge $cut) { $cut = $amp }
            if ([char]::IsHighSurrogate($line[$cut - 1])) { $cut-- }
            if ($cut -lt 1) { $cut = 1 }   # a lone surrogate before the entity: an empty cut never ends
            $chunks.Add($line.Substring(0, $cut))
            $line = $line.Substring($cut)
        }
        if ($chunk.Length -gt 0) { $chunk += "`n" }
        $chunk += $line
    }
    if ($chunk.Length -gt 0) { $chunks.Add($chunk) }
    return ,$chunks
}

function Send-TelegramChunk {
    # One sendMessage with a timeout: a hung request must not stop the modem polling.
    param([string]$text)
    $url = "https://api.telegram.org/bot" + $tg_token + "/sendMessage"
    $body = @{ chat_id = $tg_chat_id; text = $text; parse_mode = "HTML" } | ConvertTo-Json
    try {
        Invoke-RestMethod -Uri $url -Method Post -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
            -ContentType "application/json; charset=utf-8" -TimeoutSec $Script:TelegramTimeoutSec | Out-Null
        return $true
    } catch {
        $err = "$_"
        if ($tg_token) { $err = $err.Replace([string]$tg_token, '<token>') }
        $Script:LastSendError = $err
        Write-Host "Failed to send Telegram chunk: $err"
        return $false
    }
}

# ── Modem ────────────────────────────────────────────────────────────────────

function Read-AtReply {
    # Read until the modem sends a final result code (OK, ERROR, +CMS/+CME ERROR) or the
    # timeout elapses. Every command must consume its own final code: a late OK left over from
    # an init command would otherwise end the AT+CMGL read before the message list arrives.
    param($port, [int]$timeoutMs)
    $reply = ""
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $reply += $port.ReadExisting()
        if ($reply -match "\r\n(OK|ERROR|\+CM[ES] ERROR: ?\d+)\r\n") { break }
    }
    return $reply
}

function Get-ListReplyClass {
    # How AT+CMGL went: ok only with the final OK, the list is then complete; error: ERROR or
    # +CMS ERROR, the modem answers but cannot list; incomplete: cut off by the timeout;
    # silent: no answer at all. Only ok refreshes the heartbeat.
    param([string]$reply)
    if ($reply -match "\r\n(\+CM[ES] )?ERROR") { return 'error' }
    if ($reply -match "\r\nOK\r\n") { return 'ok' }
    if ($reply.Trim()) { return 'incomplete' }
    return 'silent'
}

function Remove-ModemMessage {
    # AT+CMGD erases the SMS from the SIM for good: report it deleted only on the modem's OK.
    # A reply that never came is dropped from the buffer so a late OK cannot end the next
    # command's read; the SMS, if still there, is re-read and deleted again (ProcessedPdus).
    param($port, [int]$index, [int]$timeoutMs = 5000)
    $port.Write("AT+CMGD=$index`r")
    $reply = Read-AtReply $port $timeoutMs
    if ($reply -match "\r\nOK\r\n") {
        Write-Host "Deleted message index $index"
        return $true
    }
    if ($reply -match "ERROR") {
        Write-Host "WARNING: Failed to delete index $index : $reply"
        Write-LogFile "[$(Get-Date -Format 'u')] DELETE FAILED index $index : $reply"
    } else {
        $port.DiscardInBuffer()
        Write-Host "WARNING: No reply to deleting index $index"
        Write-LogFile "[$(Get-Date -Format 'u')] DELETE NO REPLY index $index : $reply"
    }
    return $false
}

function Invoke-ModemPass {
    # One read of the modem memory over an open port. Every SMS read goes to disk first —
    # parts.json with pending parts and the outbox of whole messages, its raw PDU into the
    # journal — and only then is deleted from the SIM. If parts.json cannot be written,
    # this pass is undone in memory and nothing is deleted: the SIM keeps the only copy.
    # Archive, HTML and notifications follow from the outbox (Invoke-Delivery). Returns the
    # AT+CMGL reply class (Get-ListReplyClass) for the modem health.
    param($port)
    if ($Script:StateLoadBlocked) { return 'state-blocked' }
    foreach ($cmd in 'AT', 'AT^CURC=0', 'AT+CPMS="ME","ME","ME"', 'AT+CMGF=0', 'AT+CSDH=1') {
        $port.Write("$cmd`r")
        $reply = Read-AtReply $port 2000
        if ($cmd -in 'AT', 'AT+CPMS="ME","ME","ME"', 'AT+CMGF=0' -and (Get-ListReplyClass $reply) -ne 'ok') {
            Write-LogThrottled 'init' "MODEM INIT FAILED: $cmd ($((Get-ListReplyClass $reply)))"
            return 'error'
        }
        if ($cmd -like 'AT+CPMS*' -and $reply -match '\+CPMS:\s*(\d+),(\d+)') {
            $Script:Health.MemUsed = [int]$Matches[1]
            $Script:Health.MemTotal = [int]$Matches[2]
        }
    }
    $port.Write("AT+CMGL=4`r")  # 4 = all messages
    $response = Read-AtReply $port 10000
    $class = Get-ListReplyClass $response
    if ($class -ne 'ok') { return $class }
    $entries = Split-CmglReply $response
    if ([regex]::Matches($response, '(?m)^\+CMGL:').Count -ne $entries.Count) {
        Write-LogThrottled 'cmgl-format' 'MODEM LIST FORMAT INVALID: expected PDU-mode +CMGL entries'
        return 'error'
    }
    Update-CheckFile
    $snapshot = Export-State
    $toDelete = [System.Collections.Generic.List[int]]::new()
    $taken = [System.Collections.Generic.List[string]]::new()
    $seen = @{}
    if ($entries.Count -gt 0) {
        Write-Host "Found PDU messages, processing..."
        Write-LogFile ""
        Write-LogFile "--------------------------------------------------"
        Write-LogFile ""
        Write-LogFile (Get-Date -Format 'u')
        Write-LogFile ""
        Write-LogFile "AT+CMGL Response (raw):"
        Write-LogFile $response
    }
    foreach ($e in $entries) {
        $index = $e.Index
        $pduKey = Get-PduKey $e.Pdu
        $seen[$pduKey] = $true
        if ($Script:ProcessedPdus.ContainsKey($pduKey) -or $taken.Contains($pduKey)) {
            Write-Host "Index $index was taken before and its deletion failed: deleting again"
            $toDelete.Add($index)
            continue
        }
        $messageInfo = $null
        if ($e.Complete) {
            $messageInfo = Parse-PDU-Message $e.Pdu $index
            $reason = $Script:LastParseError
        } else {
            $reason = "PDU of $($e.Pdu.Length / 2) bytes, declared TPDU length $($e.Length)"
        }
        if (-not $messageInfo) {
            $giveUp = Test-ParseGiveUp $pduKey
            $attempt = "$($Script:ParseFailures[$pduKey])/$($Script:MaxParseAttempts)"
            [void](Write-PduJournal 'parse-failed' $index $e.Pdu "$reason; attempt $attempt")
            $outcome = ''
            if ($giveUp) {
                # Quarantine: off the SIM only with its raw PDU on disk, for -Replay later.
                if (Write-PduJournal 'quarantined' $index $e.Pdu $reason) {
                    $taken.Add($pduKey)
                    $toDelete.Add($index)
                    $Script:ParseFailures.Remove($pduKey)
                    $Script:Marks.LastQuarantineAt = Get-Stamp
                    $outcome = ' - deleting, raw PDU kept in the journal'
                } else {
                    $outcome = ' - journal not written, left on the SIM'
                }
            }
            Write-LogFile "[$(Get-Date -Format 'u')] PARSE FAILED index $index ($reason), attempt $attempt$outcome"
            continue
        }
        $Script:ParseFailures.Remove($pduKey)
        [void](Write-PduJournal 'read' $index $e.Pdu)
        $taken.Add($pduKey)
        $toDelete.Add($index)
        Write-LogFile ""
        Write-LogFile "--------------------------------------------------"
        Write-LogFile ""
        Write-LogFile (Get-Date -Format 'u')
        Write-LogFile ""
        Write-LogFile "[$index sms]"
        Write-LogFile "$($messageInfo.Phone)  $($messageInfo.Date)  $($messageInfo.Time) :: $($messageInfo.Text)"
        if ($messageInfo.IsMultipart) {
            $completeMessage = Process-MultipartMessage $messageInfo
            if ($completeMessage) { Add-OutboxMessage $completeMessage }
        } else {
            Add-OutboxMessage (Process-SingleMessage $messageInfo)
        }
    }
    if ($entries.Count -gt 0) {
        Write-LogFile "= = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = "
    }

    # Flush overdue multipart messages only after this pass's parts were added: flushing
    # before AT+CMGL split a message whose missing part arrived in this very read.
    foreach ($m in (Process-IncompleteMultipart)) { Add-OutboxMessage $m }
    # Failures of PDUs no longer on the SIM are forgotten (the list is complete here).
    foreach ($k in @($Script:ParseFailures.Keys)) { if (-not $seen.ContainsKey($k)) { $Script:ParseFailures.Remove($k) } }
    $now = Get-Stamp
    foreach ($k in $taken) { $Script:ProcessedPdus[$k] = $now }

    if (-not (Save-Parts)) {
        Import-State $snapshot
        Write-LogThrottled 'nodelete' "NOTHING DELETED FROM THE SIM: parts.json not written, $($toDelete.Count) SMS stay there"
        return 'ok'
    }
    # Delete processed messages from the modem LAST — once they are in parts.json.
    foreach ($indexToDelete in ($toDelete | Sort-Object -Unique)) {
        [void](Remove-ModemMessage $port $indexToDelete)
    }
    return 'ok'
}

function Invoke-ModemCycle {
    # Opens the port, runs one pass, closes the port. The result feeds Update-ModemHealth.
    param([string]$portName)
    $sp = $null
    try {
        $sp = New-Object System.IO.Ports.SerialPort($portName, 9600)
        $sp.WriteTimeout = 500
        $sp.ReadTimeout = 5000
        $sp.DtrEnable = $true
        try {
            $sp.Open()
        } catch {
            Write-Host "Failed to open port $portName : $_"
            return 'open-failed'
        }
        return (Invoke-ModemPass $sp)
    } catch {
        Write-Host "Error: $_"
        Write-LogFile "[$(Get-Date -Format 'u')] ERROR: $_"
        return 'error'
    } finally {
        if ($sp) {
            if ($sp.IsOpen) { $sp.Close() }
            $sp.Dispose()
        }
    }
}

function Invoke-IdleFlush {
    # No list read this cycle (modem away or failing): overdue multipart groups still go out on time.
    $flushed = Process-IncompleteMultipart
    foreach ($m in $flushed) { Add-OutboxMessage $m }
    if ($flushed.Count -gt 0) { [void](Save-Parts) }
}

function Update-ModemHealth {
    # Failed cycles in a row: the modem missing, the port not opening, AT+CMGL silent,
    # erroring or cut off. Only a complete list resets the count.
    param([string]$result, [string]$port)
    $h = $Script:Health
    if ($result -eq 'ok') {
        if ($h.Streak -gt 0) {
            Write-Host "Modem recovered after $($h.Streak) failed cycles"
            Write-LogFile "[$(Get-Date -Format 'u')] MODEM RECOVERED on $port after $($h.Streak) failed cycles ($($h.Modem))"
        }
        $h.Streak = 0
        $h.LastOkAt = Get-Stamp
    } else {
        $h.Streak++
        if ($result -ne $h.Modem) { Write-LogFile "[$(Get-Date -Format 'u')] MODEM $($result.ToUpper()) (port: $port)" }
        Write-Host "Modem $result (cycle $($h.Streak)), waiting..."
    }
    $h.Modem = $result
    $h.Port = [string]$port
}

# ── USB self-healing ─────────────────────────────────────────────────────────

function Invoke-PnpUtil {
    # pnputil with a time limit: restarting a device that does not stop must not hang the loop.
    param([string[]]$arguments, [int]$timeoutSec = 60)
    $out = [System.IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath 'pnputil.exe' -ArgumentList $arguments -NoNewWindow -PassThru -RedirectStandardOutput $out
        $null = $p.Handle   # PowerShell 5.1 reports no ExitCode unless the handle was taken
        if (-not $p.WaitForExit($timeoutSec * 1000)) {
            try { $p.Kill() } catch { }
            return @{ ExitCode = -2; Output = "no answer in $timeoutSec s, killed" }
        }
        $text = Get-Content -LiteralPath $out -Raw -ErrorAction SilentlyContinue
        return @{ ExitCode = $p.ExitCode; Output = ([string]$text -replace '\s+', ' ').Trim() }
    } catch {
        return @{ ExitCode = -1; Output = "$_" }
    } finally {
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }
}

function Set-ModemPowerPolicy {
    # Disables USB selective suspend for each live VID_12D1 instance not done yet, reads the
    # registry values back and logs the outcome per instance. True when every instance is
    # done; the caller retries the rest later. New instance ids after a re-enumeration are
    # not in $done and get it too.
    param([hashtable]$done)
    $all = $true
    $devs = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
        $_.InstanceId -like "USB\VID_12D1*" -and $_.Status -eq "OK"
    })
    foreach ($d in $devs) {
        $id = $d.InstanceId
        if ($done.ContainsKey($id)) { continue }
        $key = "HKLM:\SYSTEM\CurrentControlSet\Enum\$id\Device Parameters"
        try {
            if (-not (Test-Path $key)) { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
            Set-ItemProperty -Path $key -Name "SelectiveSuspendEnabled" -Value 0 -Type DWord -Force -ErrorAction Stop
            Set-ItemProperty -Path $key -Name "EnhancedPowerManagementEnabled" -Value 0 -Type DWord -Force -ErrorAction Stop
            $p = Get-ItemProperty -Path $key -ErrorAction Stop
            $reg = if ($p.SelectiveSuspendEnabled -eq 0 -and $p.EnhancedPowerManagementEnabled -eq 0) { 'ok' } else { 'FAILED (read back differs)' }
        } catch {
            $reg = "FAILED ($($_.Exception.Message))"
        }
        $wmiTag = 'none'
        try {
            $wmi = Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable -ErrorAction Stop |
                Where-Object { $_.InstanceName -like "*$($id.Replace('\','*'))*" }
            if ($wmi) {
                Set-CimInstance -InputObject $wmi -Property @{ Enable = $false } -ErrorAction Stop
                $wmiTag = 'ok'
            }
        } catch {
            $wmiTag = "FAILED ($($_.Exception.Message))"
        }
        Write-LogFile "[$(Get-Date -Format 'u')] Power policy for $id : registry $reg, wmi $wmiTag"
        if ($reg -eq 'ok') { $done[$id] = $true } else { $all = $false }
    }
    return $all
}

function Update-PowerPolicy {
    # When the modem (re)appears, and every 10 minutes while some instance is not done.
    param([bool]$appeared)
    $now = Get-Date
    if (-not $appeared -and -not ($Script:PowerPolicyRetryAt -and $now -ge $Script:PowerPolicyRetryAt)) { return }
    if (Set-ModemPowerPolicy $Script:PowerPolicyDone) { $Script:PowerPolicyRetryAt = $null }
    else { $Script:PowerPolicyRetryAt = $now.AddMinutes(10) }
}

function Get-ModemTopology {
    # The modem's USB device and the hub it hangs on, walked up from its COM interface; the
    # other devices on that hub are named in the log before the hub is restarted. Kept in
    # parts.json: once the modem has dropped off the bus there is nothing left to walk.
    param([string]$portInstanceId)
    $device = $null
    $cur = $portInstanceId
    for ($i = 0; $i -lt 8; $i++) {
        $parent = (Get-PnpDeviceProperty -InstanceId $cur -KeyName 'DEVPKEY_Device_Parent' -ErrorAction Stop).Data
        if (-not $parent) { return $null }
        if ($device) {
            $kids = @((Get-PnpDeviceProperty -InstanceId $parent -KeyName 'DEVPKEY_Device_Children' -ErrorAction SilentlyContinue).Data)
            return @{ Device = $device; Hub = $parent; Siblings = @($kids | Where-Object { $_ -and $_ -ne $device }); SeenAt = Get-Stamp }
        }
        if ($parent -like 'USB\VID_12D1*' -and $parent -notmatch '&MI_') { $device = $parent }
        $cur = $parent
    }
    return $null
}

function Update-ModemTopology {
    if (-not $Script:ModemPortInstance) { return }
    try {
        $t = Get-ModemTopology $Script:ModemPortInstance
    } catch {
        Write-LogThrottled 'topology' "MODEM USB BRANCH not read: $_"
        return
    }
    if (-not $t) { return }
    $old = $Script:ModemTopology
    if (-not $old -or $old.Device -ne $t.Device -or $old.Hub -ne $t.Hub) {
        Write-LogFile "[$(Get-Date -Format 'u')] MODEM USB BRANCH: device $($t.Device), hub $($t.Hub), also on the hub: $(if ($t.Siblings.Count) { $t.Siblings -join ', ' } else { 'nothing' })"
    }
    $Script:ModemTopology = $t
}

function Invoke-ModemRecovery {
    # By failed cycles in a row (~15 s each): rescan the bus at 4; restart the modem's USB
    # device at 8 while it is still listed; restart the hub it hangs on at 12 (last known
    # topology) — never every hub of the host; again every RecoveryCycle cycles while it lasts.
    param([bool]$visible)
    $streak = $Script:Health.Streak
    if ($streak -le 0) { return }
    $step = (($streak - 1) % $Script:RecoveryCycle) + 1
    $what = "MODEM $($Script:Health.Modem.ToUpper()) ${streak}x"
    $topo = $Script:ModemTopology
    $r = $null
    switch ($step) {
        4 {
            Write-LogFile "[$(Get-Date -Format 'u')] $what (~1 min) - pnputil /scan-devices"
            $r = Invoke-PnpUtil @('/scan-devices')
            $action = 'scan-devices'
        }
        8 {
            if ($visible -and $topo -and $topo.Device) {
                Write-LogFile "[$(Get-Date -Format 'u')] $what (~2 min) - restarting the modem $($topo.Device)"
                $r = Invoke-PnpUtil @('/restart-device', $topo.Device)
                $action = "restart $($topo.Device)"
            }
        }
        12 {
            if ($topo -and $topo.Hub) {
                $also = if ($topo.Siblings -and @($topo.Siblings).Count) { " (also restarts: $(@($topo.Siblings) -join ', '))" } else { '' }
                Write-LogFile "[$(Get-Date -Format 'u')] $what (~3 min) - restarting the modem's hub $($topo.Hub)$also"
                $r = Invoke-PnpUtil @('/restart-device', $topo.Hub)
                $action = "restart $($topo.Hub)"
            } else {
                Write-LogFile "[$(Get-Date -Format 'u')] $what (~3 min) - the modem's USB branch is unknown, no hub restarted"
            }
        }
    }
    if ($r) {
        $ok = $r.ExitCode -eq 0
        $Script:Health.LastRecovery = "$(Get-Stamp): $action - $(if ($ok) { 'ok' } else { "exit $($r.ExitCode)" })"
        Write-LogFile "[$(Get-Date -Format 'u')] pnputil $action : $(if ($ok) { 'ok' } else { "FAILED, exit $($r.ExitCode): $($r.Output)" })"
    }
}

# ── Status: check\status.json for monitoring, archive\status.html to look at ──

function Get-AgeMinutes {
    param([string]$stamp, [datetime]$now)
    $t = ConvertFrom-Stamp $stamp
    if (-not $t) { return $null }
    return [int][Math]::Floor(($now - $t).TotalMinutes)
}

function Get-Problems {
    # What monitoring alerts on (monitoring/Check_SMS.ps1 reads Problems from status.json).
    # Silence alone is no problem: days without SMS are normal.
    param([datetime]$now = (Get-Date))
    $p = [System.Collections.Generic.List[string]]::new()
    $h = $Script:Health
    if ($Script:Marks.StateRecovery) { $p.Add($Script:Marks.StateRecovery) }
    $unarchived = @($Script:Outbox | Where-Object { -not $_.Archived } | ForEach-Object { Get-AgeMinutes $_.Created $now } | Sort-Object -Descending)
    if ($unarchived.Count -and $unarchived[0] -ge 5) { $p.Add("архив SMS не пишется $($unarchived[0]) мин ($($unarchived.Count) SMS ждут): $($h.ArchiveError)") }
    if ($h.StateError) { $p.Add("parts.json не сохраняется с $($h.StateErrorAt), SMS остаются на SIM: $($h.StateError)") }
    $htmlRetry = @($Script:Outbox | Where-Object { -not $_.HtmlDone -and $_.HtmlAttempts -gt 0 })
    if ($htmlRetry.Count) { $p.Add("HTML-выписка не обновляется ($($htmlRetry.Count) SMS в повторе): $($h.HtmlError)") }
    $gaveUp = Get-AgeMinutes $Script:Marks.HtmlGaveUpAt $now
    if ($null -ne $gaveUp -and $gaveUp -lt 1440) { $p.Add("HTML-выписка $($Script:Marks.HtmlGaveUpBank) не обновлена в $($Script:Marks.HtmlGaveUpAt), операция только в _sms_archive.txt") }
    $queuedAges = @($Script:Notifications | ForEach-Object { Get-AgeMinutes $_.Created $now } | Sort-Object -Descending)
    if ($queuedAges.Count -and $queuedAges[0] -ge 30) { $p.Add("уведомления задерживаются $($queuedAges[0]) мин: $($h.NotifyError)") }
    $failed = @($Script:FailedNotifications | Where-Object { $_.Email.State -in 'failed', 'partial' -or $_.Telegram.State -in 'failed', 'partial' })
    if ($failed.Count) { $p.Add("уведомления не доставлены: $($failed.Count) (повторить — пустой файл check\retry-notify)") }
    $q = Get-AgeMinutes $Script:Marks.LastQuarantineAt $now
    if ($null -ne $q -and $q -lt 1440) { $p.Add("SMS не разобралась и снята с SIM в $($Script:Marks.LastQuarantineAt), сырой PDU — log\_pdu_journal.txt (sms.ps1 -Replay)") }
    foreach ($bank in @($Script:BankStats.Keys | Sort-Object)) {
        # A repeated format (twice in a week) is a problem for a day after its last SMS.
        $week = @(@($Script:BankStats[$bank].UnknownTimes) | Where-Object { $a = Get-AgeMinutes $_ $now; $null -ne $a -and $a -lt 10080 })
        $lastAge = if ($week.Count) { Get-AgeMinutes $week[-1] $now } else { $null }
        if ($week.Count -ge 2 -and $lastAge -lt 1440) { $p.Add("у $bank новый формат SMS: $($week.Count) за неделю не попали в HTML-выписку, последний вид: $($Script:BankStats[$bank].LastUnknownShape)") }
    }
    if ($h.MemTotal -and $h.MemUsed -ge $h.MemTotal - 2) { $p.Add("память модема почти заполнена: $($h.MemUsed) из $($h.MemTotal)") }
    return $p.ToArray()
}

function Get-StatusData {
    $now = Get-Date
    $h = $Script:Health
    $oldest = { param($items, $field) $a = @($items | ForEach-Object { Get-AgeMinutes $_.$field $now } | Where-Object { $null -ne $_ } | Sort-Object -Descending); if ($a.Count) { $a[0] } else { $null } }
    $banks = [ordered]@{}
    foreach ($bank in @($Script:BankStats.Keys | Sort-Object)) {
        $s = $Script:BankStats[$bank]
        $banks[$bank] = [ordered]@{
            Counts = $s.Counts
            UnknownLastWeek = @(@($s.UnknownTimes) | Where-Object { $a = Get-AgeMinutes $_ $now; $null -ne $a -and $a -lt 10080 }).Count
            LastUnknownShape = $s.LastUnknownShape
        }
    }
    return [ordered]@{
        Version = $Script:Version
        UpdatedUtc = [DateTime]::UtcNow.ToString('o')
        Updated = Get-Stamp $now
        StartedAt = $h.StartedAt
        Modem = [ordered]@{ State = $h.Modem; Port = $h.Port; LastOkAt = $h.LastOkAt; FailedCycles = $h.Streak
                            LastRecovery = $h.LastRecovery; MemoryUsed = $h.MemUsed; MemoryTotal = $h.MemTotal }
        LastSmsAt = $Script:Marks.LastSmsAt
        Archive = [ordered]@{ LastWriteAt = $h.LastArchiveAt; Error = $h.ArchiveError; ErrorAt = $h.ArchiveErrorAt }
        Html = [ordered]@{ LastWriteAt = $h.LastHtmlAt; Error = $h.HtmlError; ErrorAt = $h.HtmlErrorAt
                           Retrying = @($Script:Outbox | Where-Object { -not $_.HtmlDone -and $_.HtmlAttempts -gt 0 }).Count }
        Pending = [ordered]@{ Count = $Script:PendingMessages.Count; OldestMinutes = (& $oldest $Script:PendingMessages.Values 'Timestamp') }
        Outbox = [ordered]@{ Count = $Script:Outbox.Count; OldestMinutes = (& $oldest $Script:Outbox 'Created') }
        Notifications = [ordered]@{ Queued = $Script:Notifications.Count; OldestMinutes = (& $oldest $Script:Notifications 'Created')
                                    Failed = @($Script:FailedNotifications | Where-Object { $_.Email.State -in 'failed','partial' -or $_.Telegram.State -in 'failed','partial' }).Count
                                    Expired = @($Script:FailedNotifications | Where-Object { $_.Email.State -eq 'expired' -or $_.Telegram.State -eq 'expired' }).Count; LastSentAt = $h.LastNotifyAt
                                    Error = $h.NotifyError; ErrorAt = $h.NotifyErrorAt }
        ParseFailures = $Script:ParseFailures.Count
        LastQuarantineAt = $Script:Marks.LastQuarantineAt
        Banks = $banks
        Problems = @(Get-Problems $now)
    }
}

function Format-StatusHtml {
    param($s)
    $e = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $ago = { param($m) if ($null -eq $m) { '—' } else { "$m мин" } }
    $state = @{ ok = 'отвечает'; missing = 'не найден'; 'open-failed' = 'порт не открывается'; error = 'ошибка AT+CMGL'
                incomplete = 'ответ оборван'; silent = 'молчит'; starting = 'запуск' }
    $modem = $state[[string]$s.Modem.State]
    if (-not $modem) { $modem = $s.Modem.State }
    $mem = if ($s.Modem.MemoryTotal) { "$($s.Modem.MemoryUsed) из $($s.Modem.MemoryTotal)" } else { '—' }
    $rows = @(
        @('Модем', "$modem $(if ($s.Modem.Port) { "($($s.Modem.Port))" })"),
        @('Последний успешный опрос', $s.Modem.LastOkAt),
        @('Неудачных циклов подряд', $s.Modem.FailedCycles),
        @('Последнее восстановление USB', $s.Modem.LastRecovery),
        @('Память модема (SMS)', $mem),
        @('Последняя принятая SMS', $s.LastSmsAt),
        @('Текстовый архив: последняя запись', $s.Archive.LastWriteAt),
        @('Текстовый архив: ошибка', $(if ($s.Archive.Error) { "$($s.Archive.ErrorAt): $($s.Archive.Error)" })),
        @('HTML-выписки: последняя запись', $s.Html.LastWriteAt),
        @('HTML-выписки: ошибка', $(if ($s.Html.Error) { "$($s.Html.ErrorAt): $($s.Html.Error)" })),
        @('Недособранные multipart', "$($s.Pending.Count), старейшее $(& $ago $s.Pending.OldestMinutes)"),
        @('Ждут архива или выписки', "$($s.Outbox.Count), старейшее $(& $ago $s.Outbox.OldestMinutes)"),
        @('Уведомления в очереди', "$($s.Notifications.Queued), старейшее $(& $ago $s.Notifications.OldestMinutes)"),
        @('Уведомления не доставлены', $s.Notifications.Failed),
        @('Истёк срок срочных уведомлений', $s.Notifications.Expired),
        @('Последнее уведомление', $s.Notifications.LastSentAt),
        @('Ошибка уведомлений', $(if ($s.Notifications.Error) { "$($s.Notifications.ErrorAt): $($s.Notifications.Error)" })),
        @('SMS с ошибкой разбора на SIM', $s.ParseFailures),
        @('Последний карантин PDU', $s.LastQuarantineAt)
    )
    $table = ($rows | ForEach-Object { "      <tr><th>$(& $e $_[0])</th><td>$(& $e $(if ($null -ne $_[1] -and "$($_[1])" -ne '') { $_[1] } else { '—' }))</td></tr>" }) -join "`n"
    $names = @{ operation = 'операций'; snapshot = 'сверок'; duplicate = 'повторов'; 'non-financial' = 'не про деньги'
                'unknown-format' = 'формат не распознан'; suspicious = 'сомнительных' }
    $bankRows = foreach ($bank in $s.Banks.Keys) {
        $c = $s.Banks[$bank].Counts
        $parts = foreach ($k in 'operation', 'snapshot', 'duplicate', 'non-financial', 'unknown-format', 'suspicious') { if ($c -and $c[$k]) { "$($names[$k]) $($c[$k])" } }
        "      <tr><th>$(& $e $bank)</th><td>$(& $e (@($parts) -join ', '))</td></tr>"
    }
    $problems = if ($s.Problems.Count) { ($s.Problems | ForEach-Object { "    <li>$(& $e $_)</li>" }) -join "`n" } else { '    <li class="ok">Проблем нет</li>' }
    return @"
<!DOCTYPE html>
<html lang="ru">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta http-equiv="refresh" content="60">
  <title>SMS-шлюз — состояние</title>
  <style>
    body  { font-family: Arial, sans-serif; font-size: 13px; margin: 20px; background: #f8f9fa; color: #222; }
    h1    { font-size: 17px; margin-bottom: 4px; }
    h2    { font-size: 14px; margin: 18px 0 6px; }
    .when { color: #666; font-size: 12px; margin: 0 0 12px; }
    table { border-collapse: collapse; background: white; box-shadow: 0 1px 4px rgba(0,0,0,.1); max-width: 100%; }
    th, td { border: 1px solid #dee2e6; padding: 5px 10px; text-align: left; vertical-align: top; }
    th    { background: #f1f3f5; font-weight: normal; color: #444; white-space: nowrap; }
    td    { word-break: break-word; }
    ul    { padding-left: 20px; }
    li    { margin: 3px 0; color: #842029; }
    li.ok { color: #155724; }
    .back { display: inline-block; margin-bottom: 10px; font-size: 12px; color: #0d6efd; text-decoration: none; }
  </style>
</head>
<body>
  <a href="index.html" class="back">&#8592; Обзор архивов</a>
  <h1>SMS-шлюз — состояние</h1>
  <p class="when">Обновлено $(& $e $s.Updated), запущен $(& $e $s.StartedAt), версия $(& $e $s.Version). Страница обновляется раз в минуту.</p>
  <h2>Проблемы</h2>
  <ul>
$problems
  </ul>
  <h2>Путь SMS</h2>
  <table>
$table
  </table>
  <h2>Банковские SMS — накопительные счётчики из parts.json</h2>
  <table>
$(if ($bankRows) { @($bankRows) -join "`n" } else { '      <tr><td>пока не было</td></tr>' })
  </table>
</body>
</html>
"@
}

function Write-Status {
    try {
        $s = Get-StatusData
        Write-FileAtomic $statusPath (ConvertTo-Json -InputObject $s -Depth 6) ([System.Text.UTF8Encoding]::new($true))
        Write-FileAtomic $statusHtmlPath (Format-StatusHtml $s) ([System.Text.UTF8Encoding]::new($true))
    } catch {
        Write-LogThrottled 'status' "STATUS WRITE FAILED: $_"
    }
}

# ── Maintenance: -Diagnose, -Replay, -RebuildHtml ────────────────────────────

function Test-GatewayRunning {
    # The loop rewrites status.json every ~15 s: fresher than 2 minutes means it is running.
    if (-not (Test-Path -LiteralPath $statusPath)) { return $false }
    try {
        $s = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $u = [DateTime]::Parse($s.UpdatedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        return ([DateTime]::UtcNow - $u).TotalMinutes -lt 2
    } catch { return $false }
}

function Enter-DataLock {
    # OS-owned handle, released even after a killed process. Status freshness is informational.
    $dir = Join-Path $DataRoot 'check'
    New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
    return [IO.File]::Open((Join-Path $dir 'gateway.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
}

function Measure-HtmlArithmetic {
    # Rows whose balance is not the previous one plus income minus expense (snapshots aside).
    param([string]$html)
    $bad = 0
    $prev = $null
    foreach ($m in $Script:RowRegex.Matches((Get-TableBody $html).Text)) {
        $r = ConvertTo-HtmlRow $m
        if ($r.Css -ne 'snapshot' -and $null -ne $prev -and $null -ne $r.Bal -and
            [Math]::Abs($prev + [double]$r.Inc - [double]$r.Exp - $r.Bal) -gt 0.015) { $bad++ }
        if ($null -ne $r.Bal) { $prev = $r.Bal }
    }
    return $bad
}

$Script:DiagnoseFailed = 0
function Write-Check {
    param([string]$state, [string]$text)
    Write-Host ("[{0,-4}] {1}" -f $state, $text)
    if ($state -eq 'FAIL') { $Script:DiagnoseFailed++ }
}

function Invoke-Diagnose {
    # What a deploy needs, checked without the COM port, sending or USB recovery. Secrets are
    # reported as set or not set only, SMS texts not at all. Exit code 1 if anything failed.
    $Script:DiagnoseFailed = 0
    $fileVersion = Get-ScriptVersion (Join-Path $PSScriptRoot 'sms.ps1')
    Write-Check 'INFO' "sms.ps1 version $fileVersion, data folder $DataRoot"

    if (-not (Test-Path -LiteralPath $configPath)) {
        Write-Check 'FAIL' "config.json not found: $configPath"
    } else {
        try {
            $c = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
            foreach ($f in 'email', 'mail_srv', 'mail_port', 'login', 'modemFriendlyName') {
                if ($c.$f) { Write-Check 'OK' "config $f = $($c.$f)" } else { Write-Check 'FAIL' "config $f is not set" }
            }
            if ($c.pass) { Write-Check 'OK' 'config pass is set' } else { Write-Check 'FAIL' 'config pass is not set' }
            try {
                Assert-NotificationRules $c.notification_rules
                Write-Check 'OK' 'config notification_rules are valid (absent means disabled)'
            } catch { Write-Check 'FAIL' "config notification_rules: $_" }
            $tgOk = $c.telegram_bot_token -and $c.telegram_bot_token -ne 'YOUR_BOT_TOKEN' -and $c.telegram_chat_id -and $c.telegram_chat_id -ne 'YOUR_CHAT_ID'
            if ($tgOk) { Write-Check 'OK' 'config Telegram token and chat are set' } else { Write-Check 'WARN' 'config Telegram is not set: notifications by email only' }
        } catch {
            Write-Check 'FAIL' "config.json does not parse: $_"
        }
    }

    foreach ($dir in 'archive', 'check', 'log') {
        $path = Join-Path $DataRoot $dir
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { Write-Check 'FAIL' "folder $dir is missing"; continue }
        $probe = Join-Path $path ".diagnose-$PID.tmp"
        try {
            [System.IO.File]::WriteAllText($probe, 'x')
            Remove-Item -LiteralPath $probe -Force
            Write-Check 'OK' "folder $dir is writable"
        } catch {
            Write-Check 'FAIL' "folder $dir is not writable: $_"
        }
    }

    if (Test-Path -LiteralPath $pendingPath) {
        if (Load-Parts) {
            Write-Check 'OK' ("parts.json: {0} multipart pending, {1} in the outbox, {2} notifications queued, {3} failed, {4} PDUs remembered" -f
                $Script:PendingMessages.Count, $Script:Outbox.Count, $Script:Notifications.Count, $Script:FailedNotifications.Count, $Script:ProcessedPdus.Count)
            if ($Script:FailedNotifications.Count) { Write-Check 'WARN' "failed notifications: create an empty check\retry-notify to send them again" }
        } else {
            Write-Check 'FAIL' 'parts.json and parts.json.bak do not read'
        }
    } else {
        Write-Check 'WARN' 'parts.json not found (first start?)'
    }

    if (Test-Path -LiteralPath $archivePath) {
        try {
            # ReadWrite share: the running gateway may be appending a line right now.
            $head = [byte[]]::new(2)
            $fs = [System.IO.File]::Open($archivePath, 'Open', 'Read', 'ReadWrite')
            try { [void]$fs.Read($head, 0, 2) } finally { $fs.Dispose() }
            $enc = if ($head[0] -eq 0xFF -and $head[1] -eq 0xFE) { 'UTF-16 LE' } else { 'UTF-8' }
            $last = @((Read-FileTail $archivePath 4096) -split "`r?`n" | Where-Object { $_ -match '^"(\d{4}\.\d{2}\.\d{2} [\d:]+)"' })
            $lastAt = if ($last.Count -and $last[-1] -match '^"([^"]+)"') { $Matches[1] } else { '—' }
            Write-Check 'OK' "_sms_archive.txt: $enc, last line $lastAt"
        } catch {
            Write-Check 'FAIL' "_sms_archive.txt : $_"
        }
    } else {
        Write-Check 'WARN' '_sms_archive.txt not found'
    }

    foreach ($bank in $Script:BankArchives.Keys) {
        $file = $Script:BankArchives[$bank].File
        $path = Join-Path $archiveDir $file
        if (-not (Test-Path -LiteralPath $path)) { Write-Check 'FAIL' "$file not found"; continue }
        try {
            $html = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            $rows = $Script:RowRegex.Matches((Get-TableBody $html).Text).Count
            $footer = [regex]::Match($html, 'Операций:\s*\d+.*?Неизвестных:\s*\d+', 'Singleline').Value -replace '\s*&nbsp;\|&nbsp;\s*', ', '
            $ui = [regex]::Match($html, '<!-- sms-ui:([^ ]+) -->').Groups[1].Value
            $bad = Measure-HtmlArithmetic $html
            Write-Check $(if ($footer) { 'OK' } else { 'WARN' }) "$file : $rows rows, $(if ($footer) { $footer } else { 'no footer counters' }), last balance $(Format-Bal (Get-LastHtmlBalance $html)), search block $(if ($ui) { $ui } else { 'none' })"
            if ($bad) { Write-Check 'WARN' "$file : $bad rows where balance <> previous + income - expense (sms.ps1 -RebuildHtml '$bank')" }
        } catch {
            Write-Check 'FAIL' "$file : $_"
        }
    }

    if (Test-Path -LiteralPath $statusPath) {
        try {
            $s = Get-Content -LiteralPath $statusPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $u = [DateTime]::Parse($s.UpdatedUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
            $age = [int]([DateTime]::UtcNow - $u).TotalMinutes
            Write-Check $(if ($age -le 2) { 'OK' } else { 'WARN' }) "running instance: version $($s.Version), status $age min old, modem $($s.Modem.State), last good AT+CMGL $($s.Modem.LastOkAt)"
            if ($s.Version -ne $fileVersion) { Write-Check 'WARN' "the running instance is not this sms.ps1 ($($s.Version) vs $fileVersion): restart the task \sms_to_email" }
            foreach ($p in @($s.Problems)) { if ($p) { Write-Check 'WARN' "problem: $p" } }
        } catch {
            Write-Check 'WARN' "status.json does not read: $_"
        }
    } else {
        Write-Check 'WARN' 'status.json not found: the gateway has not run this version yet'
    }
    if (Test-Path -LiteralPath $journalPath) { Write-Check 'OK' "PDU journal: $([int]((Get-Item -LiteralPath $journalPath).Length / 1KB)) KB" }
    if ($Script:DiagnoseFailed) { Write-Host "$($Script:DiagnoseFailed) check(s) failed"; return 1 }
    return 0
}

function Read-ArchiveSet {
    # Lines of _sms_archive.txt as a set (exact text).
    $set = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if (Test-Path -LiteralPath $archivePath) {
        foreach ($l in (Read-TextFile $archivePath) -split "`r?`n") { if ($l) { [void]$set.Add($l) } }
    }
    return ,$set
}

function Get-ReplayPdus {
    # Raw PDUs, first seen first, each once: from the journal, or from the AT+CMGL dumps of
    # the gateway log (before the journal existed).
    param([string]$from)
    $pdus = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $Script:ReplayDuplicateCount = 0
    if ($from -eq 'log') {
        foreach ($e in (Split-CmglReply (Read-TextFile $logPath))) {
            if (-not $e.Complete) { continue }
            if ($seen.ContainsKey($e.Pdu)) { $Script:ReplayDuplicateCount++; continue }
            $seen[$e.Pdu] = $true
            $pdus.Add(@{ Index = $e.Index; Pdu = $e.Pdu })
        }
    } elseif (Test-Path -LiteralPath $journalPath) {
        foreach ($line in (Read-TextFile $journalPath) -split "`r?`n") {
            $f = $line -split "`t"
            if ($f.Count -lt 5) { continue }
            if ($seen.ContainsKey($f[4])) { $Script:ReplayDuplicateCount++; continue }
            $seen[$f[4]] = $true
            $pdus.Add(@{ Index = [int]$f[2]; Pdu = $f[4] })
        }
    }
    return ,$pdus
}

function Get-ReplayMessages {
    param([string]$from)
    $snapshot = Export-State
    $console = $Script:LogToConsole
    try {
        $Script:LogToConsole = $true
        $pdus = Get-ReplayPdus $from
        $Script:PendingMessages = @{}; $Script:FlushedGroups = @{}
        $messages = [System.Collections.Generic.List[object]]::new()
        $failed = [System.Collections.Generic.List[object]]::new()
        foreach ($p in $pdus) {
            $m = Parse-PDU-Message $p.Pdu $p.Index 6>$null
            if (-not $m) { $failed.Add(@{ PduKey=(Get-PduKey $p.Pdu); Reason=$Script:LastParseError }); continue }
            if ($m.IsMultipart) { $done = Process-MultipartMessage $m 6>$null } else { $done = Process-SingleMessage $m }
            if ($done) { $messages.Add($done) }
        }
        foreach ($g in $Script:PendingMessages.Values) { $messages.Add((New-GroupMessage $g $true)) }
        return @{ Pdus = $pdus.Count; DuplicatePdus=$Script:ReplayDuplicateCount; Messages = $messages; Failed = $failed }
    } finally { Import-State $snapshot; $Script:LogToConsole = $console }
}

function Read-ArchiveRecords {
    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($line in (Read-ArchiveSet)) {
        if ($line -match '^"([^ "]+ [^"]+)"\t"([^"]*)"\t"(.*)"$') {
            $sender = $Matches[2]; $text = $Matches[3]; $dt = $Matches[1]
            $records.Add(@{ Dt=$dt; Sender=($sender -replace ' \(INCOMPLETE: [^)]*\)$', ''); Text=$text
                Incomplete=($sender -match 'INCOMPLETE' -or $text -match 'INCOMPLETE|\[MISSING PART'); Line=$line })
        }
    }
    return ,$records
}

function Get-ArchiveComparison {
    param([hashtable]$message, $records)
    if ($message.ArchiveLine -and @($records | Where-Object { $_.Line -ceq $message.ArchiveLine }).Count) { return 'present' }
    $line = Format-ArchiveLine $message
    if (@($records | Where-Object { $_.Line -ceq $line }).Count) { return 'present' }
    $same = @($records | Where-Object { $_.Dt -eq "$($message.Date) $($message.Time)" -and $_.Sender -eq $message.PhoneName -and -not $_.Incomplete })
    if (-not $same.Count) { return 'missing' }
    $whole = $message.Text -replace '\s', ''
    $pieces = @($same | ForEach-Object { $_.Text -replace '\s', '' } | Where-Object { $_ })
    if (@($pieces | Where-Object { -not $whole.Contains($_) }).Count -eq 0) { return 'other form' }
    return 'differs'
}

function Invoke-Replay {
    param([string]$from, [string]$since, [bool]$apply, [string[]]$keys=@(), [string]$until='')
    $lock = $null
    if ($apply) {
        try { $lock = Enter-DataLock } catch { Write-Host 'Data directory is locked: stop the gateway before -Apply.'; return 2 }
    }
    try { return (Invoke-ReplayCore $from $since $apply $keys $until) }
    catch { Write-Host "Replay failed: $_"; return 1 }
    finally { if ($lock) { $lock.Dispose() } }
}

function Invoke-ReplayCore {
    # Re-parses raw PDUs with the current code, joins multipart, and compares the result with
    # _sms_archive.txt line by line. Dry run lists what is missing; -Apply appends the missing
    # lines and their HTML rows (both idempotent). Never sends a notification.
    param([string]$from, [string]$since, [bool]$apply, [string[]]$keys=@(), [string]$until='')
    Assert-DayRange $since $until
    $replay = Get-ReplayMessages $from
    $records = Read-ArchiveRecords
    $counts = [ordered]@{ present = 0; 'other form' = 0; differs = 0; missing = 0 }
    $missing = [System.Collections.Generic.List[object]]::new()
    $html = [System.Collections.Generic.List[object]]::new()
    foreach ($m in $replay.Messages) {
        if (-not (Test-MessageSelection $m $since $until $keys)) { continue }
        $state = Get-ArchiveComparison $m $records
        $counts[$state]++
        if ($state -ne 'present') {
            Write-Host "  ${state}: $($m.Date) $($m.Time) $($m.PhoneName)$(if ($m.IsIncomplete) { ' (incomplete)' }) | $($m.Text.Substring(0, [Math]::Min(60, $m.Text.Length)))"
        }
        if ($state -eq 'missing') { $missing.Add($m) }
        if ($state -in 'missing', 'present') { $html.Add($m) }
    }
    Write-Host "PDUs: $($replay.Pdus) ($from), not parsed: $($replay.Failed.Count), messages: $(($counts.Values | Measure-Object -Sum).Sum) - $(($counts.Keys | ForEach-Object { "$_ $($counts[$_])" }) -join ', ')"
    Write-Host "  other form: the archive has this time and sender, as fragments or with other spacing; differs: it has another text there. Only missing ones are written by -Apply."
    if (-not $apply) { if ($missing.Count) { Write-Host 'Dry run: nothing written (-Apply writes the missing lines).' }; return 0 }
    $written = 0; $htmlErrors = 0
    foreach ($m in $missing) {
        if (-not (Write-ArchiveFile $m)) { Write-Host 'archive write failed, stopped'; return 1 }
        $written++
    }
    foreach ($m in $html) {
        try { [void](Update-HtmlArchive -message $m -Reconcile) }
        catch { $htmlErrors++; Write-Host "  HTML not updated for $($m.Date) $($m.Time): $_" }
    }
    Write-Host "Written to the archive: $written; HTML errors: $htmlErrors"
    if ($htmlErrors -or $replay.Failed.Count) { return 1 }
    return 0
}

function Repair-HtmlTable {
    # The whole statement re-derived: rows in date order (one second keeps file order),
    # repeated rows with a reported balance once, unknown-operation rows recomputed from the
    # reported balances, computed balances re-summed. $extra entries (SMS from
    # _sms_archive.txt) are matched one to one with the rows of the same kind and amount
    # within two minutes (computed: same comment too): a matched row gets the balance the bank
    # reported in the SMS — rows written before 2026-07-24 carry a balance the old code
    # computed instead — and an SMS without a row is added.
    param([string]$html, [bool]$computed, [array]$extra = @())
    $body = Get-TableBody $html
    $ms = $Script:RowRegex.Matches($body.Text)
    $leftover = $Script:RowRegex.Replace($body.Text, '').Trim()
    if ($leftover) { throw "markup outside the rows: $($leftover.Substring(0, [Math]::Min(80, $leftover.Length)))" }
    $items = [System.Collections.Generic.List[object]]::new()
    $stats = @{ Rows = $ms.Count; Duplicates = 0; Added = 0; Corrected = 0; UnknownBefore = 0; Moved = 0; Ambiguous = 0 }
    $seq = 0
    $prevDt = ''
    foreach ($m in $ms) {
        $r = ConvertTo-HtmlRow $m
        $seq++
        if ([string]::CompareOrdinal($r.Dt, $prevDt) -lt 0) { $stats.Moved++ } else { $prevDt = $r.Dt }
        if ($r.Css -eq 'unknown') { $stats.UnknownBefore++; continue }
        $r.Seq = $seq
        try { $r.Time = [datetime]::ParseExact($r.Dt, 'yyyy.MM.dd HH:mm:ss', $null) } catch { $r.Time = $null }
        $items.Add($r)
    }
    $byAmount = @{}
    foreach ($r in $items) {
        $k = "$($r.Css)|$([Math]::Round([double]$r.Inc + [double]$r.Exp, 2))"
        if (-not $byAmount.ContainsKey($k)) { $byAmount[$k] = [System.Collections.Generic.List[object]]::new() }
        $byAmount[$k].Add($r)
    }
    foreach ($x in $extra) {
        $t = [datetime]::ParseExact($x.Dt, 'yyyy.MM.dd HH:mm:ss', $null)
        $twin = $null
        $candidates = [System.Collections.Generic.List[object]]::new()
        foreach ($r in @($byAmount["$($x.Css)|$([Math]::Round([double]$x.Inc + [double]$x.Exp, 2))"])) {
            if (-not $r -or $r.Matched -or -not $r.Time) { continue }
            $gap = [Math]::Abs(($r.Time - $t).TotalSeconds)
            if ($gap -gt 120) { continue }
            if ($x.EventId -and $r.EventId -and $r.EventId -cne $x.EventId) { continue }
            if ($computed -and $r.Comment -cne $x.Comment) { continue }
            $candidates.Add($r)
        }
        $identified = @($candidates | Where-Object { $x.EventId -and $_.EventId -ceq $x.EventId })
        if ($x.EventId -and -not $identified.Count -and @($items | Where-Object { $_.EventId -ceq $x.EventId }).Count) {
            # The known event disagrees with the new parser's fields; do not add another ID.
            $stats.Ambiguous++; continue
        }
        $exact = @($candidates | Where-Object { $_.Dt -eq $x.Dt -and (Get-NormalizedComment $_.Comment) -ceq (Get-NormalizedComment $x.Comment) })
        if ($identified.Count -eq 1) { $twin = $identified[0] }
        elseif ($exact.Count -eq 1) { $twin = $exact[0] }
        elseif ($computed -and -not $x.EventId -and $exact.Count -gt 1) { continue } # identical real operations already present
        elseif ($candidates.Count -eq 1) { $twin = $candidates[0] }
        elseif ($candidates.Count -gt 1) { $stats.Ambiguous++; continue }
        if ($twin) {
            $twin.Matched = $true
            if ((Get-RowKind $twin $computed) -eq 'anchor' -and $null -ne $x.Bal -and
                ($null -eq $twin.Bal -or [Math]::Abs($twin.Bal - $x.Bal) -gt 0.005)) {
                $twin.Bal = $x.Bal
                $twin.Raw = $null
                $stats.Corrected++
            }
            continue
        }
        $seq++
        $x.Seq = 1000000 + $seq
        $x.Matched = $true
        $items.Add($x)
        $stats.Added++
    }
    $sorted = [System.Collections.Generic.List[object]]::new()
    foreach ($r in @($items | Sort-Object @{ Expression = { $_.Dt } }, @{ Expression = { $_.Seq } })) {
        $dup = $false
        for ($k = $sorted.Count - 1; $k -ge 0 -and $sorted[$k].Dt -eq $r.Dt; $k--) {
            if (Test-SameEntry $sorted[$k] $r $computed) { $dup = $true; break }
        }
        if ($dup) { $stats.Duplicates++ } else { $sorted.Add($r) }
    }
    $seg = Resolve-HtmlSegment $null $sorted $computed
    $text = "`n      " + ($seg.Rows -join "`n      ") + "`n    "
    $out = $html.Substring(0, $body.Start) + $text + $html.Substring($body.End)
    $ops = @($sorted | Where-Object { $_.Css -eq 'credit' -or $_.Css -eq 'debit' }).Count
    $out = [regex]::Replace($out, 'Операций:\s*\d+', "Операций: $ops")
    $out = [regex]::Replace($out, 'Неизвестных:\s*\d+', "Неизвестных: $($seg.Unknown)")
    $stats.UnknownAfter = $seg.Unknown
    $stats.RowsAfter = $seg.Rows.Count
    return @{ Html = $out; Stats = $stats }
}

function Get-NormalizedComment {
    param([string]$text)
    return ([Net.WebUtility]::HtmlDecode($text) -replace '\s+', ' ').Trim()
}

function Invoke-RebuildHtml {
    param([string]$which, [bool]$fromArchive, [bool]$apply)
    $lock = $null
    if ($apply) {
        try { $lock = Enter-DataLock } catch { Write-Host 'Data directory is locked: stop the gateway before -Apply.'; return 2 }
    }
    try { return (Invoke-RebuildHtmlCore $which $fromArchive $apply) }
    catch { Write-Host "Rebuild failed: $_"; return 1 }
    finally { if ($lock) { $lock.Dispose() } }
}

function Invoke-RebuildHtmlCore {
    # -RebuildHtml <bank|all> [-FromArchive] [-Apply]. Dry run writes the rebuilt page to
    # check\rebuild-preview\ (not served by Apache) and prints what changes; -Apply keeps a
    # dated copy of the page (<page>.bak-yyyyMMdd-HHmmss) and swaps the rebuilt one in.
    param([string]$which, [bool]$fromArchive, [bool]$apply)
    $banks = if ($which -eq 'all') { @($Script:BankArchives.Keys) } else { @($which) }
    foreach ($b in $banks) { if (-not $Script:BankArchives.Contains($b)) { Write-Host "Unknown bank '$b': $(@($Script:BankArchives.Keys) -join ', ') or all"; return 2 } }
    $lines = @()
    if ($fromArchive -and (Test-Path -LiteralPath $archivePath)) {
        $lines = @((Read-TextFile $archivePath) -split "`r?`n" | ForEach-Object {
            if ($_ -match '^"(\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2})"\t"([^"]*)"\t"(.*)"$') { @{ Dt = $Matches[1]; Sender = $Matches[2]; Text = $Matches[3] } }
        })
    }
    $previewDir = Join-Path $DataRoot 'check\rebuild-preview'
    New-Item -ItemType Directory -Force -Path $previewDir | Out-Null
    $errors = 0
    foreach ($bank in $banks) {
        $cfg = $Script:BankArchives[$bank]
        $path = Join-Path $archiveDir $cfg.File
        if (-not (Test-Path -LiteralPath $path)) { Write-Host "$($cfg.File): not found"; $errors++; continue }
        $html = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
        $extra = @(foreach ($l in $lines) {
            if ($l.Sender -ne $bank) { continue }
            $parsed = ConvertFrom-BankSms $bank $l.Text
            if ($parsed -and ($parsed.Css -eq 'snapshot' -or $parsed.Amount -gt 0)) { New-HtmlEntry $parsed $l.Dt $cfg.Computed }
        })
        $r = Repair-HtmlTable $html $cfg.Computed $extra
        $out = Set-ArchiveUi $r.Html $cfg.Computed
        $s = $r.Stats
        if ($s.Ambiguous) { $errors++; Write-Host "  ambiguous SMS matches: $($s.Ambiguous); balances left unchanged" }
        Write-Host ("{0}: rows {1} -> {2}, unknown rows {3} -> {4}, repeated rows dropped {5}, rows out of date order {6}, balances corrected from SMS {7}, added from the archive {8}, inconsistent rows {9} -> {10}" -f
            $cfg.File, $s.Rows, $s.RowsAfter, $s.UnknownBefore, $s.UnknownAfter, $s.Duplicates, $s.Moved, $s.Corrected, $s.Added,
            (Measure-HtmlArithmetic $html), (Measure-HtmlArithmetic $out))
        $preview = Join-Path $previewDir $cfg.File
        [System.IO.File]::WriteAllText($preview, $out, [System.Text.UTF8Encoding]::new($true))
        Write-Host "  preview: $preview"
        if ($apply) {
            $backup = "$path.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$(New-ShortId)"
            Copy-Item -LiteralPath $path -Destination $backup
            Write-FileAtomic $path $out ([System.Text.UTF8Encoding]::new($true))
            Write-Host "  written; previous page kept as $backup"
        }
    }
    if ($errors) { return 1 }
    return 0
}

function Get-SmsExplanation {
    param([hashtable]$message, $contract=$null)
    $parsed = $null
    $class = 'non-bank'
    if ($message.IsIncomplete -or $message.Text -match 'INCOMPLETE|\[MISSING PART') {
        $class = if ($message.Text -match 'multipart conflict') { 'ambiguous' } else { 'incomplete' }
    } elseif ($Script:BankArchives.Contains([string]$message.PhoneName)) {
        $parsed = ConvertFrom-BankSms $message.PhoneName $message.Text
        if ($parsed) {
            $class = if ($parsed.Css -eq 'snapshot') { 'snapshot' } elseif ($parsed.Amount -gt 0) { 'operation' } else { 'suspicious' }
        } else { $class = if (Test-FinancialText $message.Text) { 'unknown-format' } else { 'non-financial' } }
    }
    $crm = 'not-an-operation'
    if ($class -eq 'operation') {
        $crm = 'sms-parser; verify CRM import separately'
        if (-not $contract) { $contract = Get-BankContract }
        $excluded = @($contract.cases | Where-Object { $_.bank -eq $message.PhoneName -and $_.gateway -and -not $_.crm -and $_.gateway.css -eq $parsed.Css -and $_.gateway.comment -ceq $parsed.Comment })
        if ($excluded.Count) { $crm = 'HTML-only; intentionally excluded from CRM SMS parser' }
    }
    return [ordered]@{
        EventId=$message.EventId; PduKeys=@($message.PduKeys); Sender=$message.Phone; Alias=$message.PhoneName
        Date="$($message.Date) $($message.Time)"; TimestampTrusted=([bool](Get-MessageTime $message) -and -not $message.ArchiveOnly)
        TimestampEvidence=$(if ($message.ArchiveOnly) { 'archive timestamp; SCTS provenance unknown' } else { 'valid SCTS; not independently verified' })
        Text=$message.Text
        Multipart=[ordered]@{ Merged=[bool]$message.IsMerged; Received=$message.ReceivedCount; Total=$message.TotalParts; Note=$message.Note }
        Classification=$class; Parsed=$parsed; CrmRoute=$crm
        HtmlExclusion=$(if ($class -notin 'operation','snapshot') { $class } else { '' })
    }
}

function Get-BankContract {
    $path = Join-Path $PSScriptRoot 'tests\fixtures\bank-sms-contract.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'bank-sms-contract.json is required for audit/explain; use a checkout with tests/fixtures' }
    return (Read-TextFile $path | ConvertFrom-Json)
}

function Get-HtmlEvidence {
    param([hashtable]$message, $explanation, [hashtable]$cache=@{})
    if ($explanation.Classification -notin 'operation','snapshot') { return 'not-required' }
    $bank = $Script:BankArchives[[string]$message.PhoneName]
    $path = Join-Path $archiveDir $bank.File
    if (-not $cache.ContainsKey($path)) {
        try {
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $cache[$path]=@{ State='missing-page' } }
            else {
                $body = Get-TableBody (Read-TextFile $path)
                $cache[$path]=@{ Rows=@($Script:RowRegex.Matches($body.Text) | ForEach-Object { ConvertTo-HtmlRow $_ }) }
            }
        } catch { $cache[$path]=@{ State='unreadable-page' } }
    }
    if ($cache[$path].State) { return $cache[$path].State }
    $rows = $cache[$path].Rows
    $entry = New-HtmlEntry $explanation.Parsed $explanation.Date $bank.Computed
    $identified = @($rows | Where-Object { $message.EventId -and $_.EventId -ceq $message.EventId })
    $matches = @($rows | Where-Object {
        $_.Css -eq $entry.Css -and $_.Dt -eq $entry.Dt -and
        (Get-NormalizedComment $_.Comment) -ceq (Get-NormalizedComment $entry.Comment) -and
        [Math]::Abs([double]$_.Inc - [double]$entry.Inc) -lt 0.005 -and
        [Math]::Abs([double]$_.Exp - [double]$entry.Exp) -lt 0.005 -and
        ($bank.Computed -or ($null -eq $_.Bal -and $null -eq $entry.Bal) -or ($null -ne $_.Bal -and $null -ne $entry.Bal -and [Math]::Abs($_.Bal - $entry.Bal) -lt 0.005))
    })
    if ($identified.Count -eq 1) { if ($matches -contains $identified[0]) { return 'present' }; return 'differs' }
    if ($identified.Count -gt 1 -or $matches.Count -gt 1) { return 'ambiguous' }
    if ($matches.Count -eq 1) { return 'present' }
    return 'missing-operation'
}

function Test-MessageSelection {
    param([hashtable]$message, [string]$since, [string]$until, [string[]]$keys)
    if ($since -and $message.Date -lt $since) { return $false }
    if ($until -and $message.Date -gt $until) { return $false }
    if ($keys.Count -and -not @($message.PduKeys | Where-Object { $_ -in $keys }).Count) { return $false }
    return $true
}

function Assert-DayRange {
    param([string]$since, [string]$until)
    foreach ($day in $since, $until) {
        if ($day) { [void][datetime]::ParseExact($day, 'yyyy.MM.dd', [Globalization.CultureInfo]::InvariantCulture) }
    }
    if ($since -and $until -and $since -gt $until) { throw '-Since must not be after -Until' }
}

function Get-PipelineAudit {
    param([string]$from='journal', [string]$since='', [string]$until='', [string[]]$keys=@())
    Assert-DayRange $since $until
    $replay = Get-ReplayMessages $from
    $records = Read-ArchiveRecords
    $state = $null; $stateStatus = 'missing'
    if (Test-Path -LiteralPath $pendingPath -PathType Leaf) {
        try {
            $state = ConvertTo-PlainData (Read-TextFile $pendingPath | ConvertFrom-Json)
            if ($state -isnot [hashtable]) { throw 'state is not an object' }
            $stateStatus = 'loaded'
        }
        catch { $stateStatus = 'unreadable' }
    }
    $results = [Collections.Generic.List[object]]::new()
    $plan = [Collections.Generic.List[object]]::new()
    $messages = [Collections.Generic.List[object]]::new()
    foreach ($m in $replay.Messages) { $messages.Add($m) }
    $contract = Get-BankContract
    $htmlCache = @{}
    # Accepted work can survive only in parts.json if the journal write failed.
    $savedMessages = @($state.Outbox) + @($state.PendingMessages.Values | Where-Object { $_ -is [hashtable] } | ForEach-Object { New-GroupMessage $_ $true })
    foreach ($m in $savedMessages) {
        if (-not $m -or @($messages | Where-Object {
            ($m.EventId -and $_.EventId -eq $m.EventId) -or (Format-ArchiveLine $_) -ceq (Format-ArchiveLine $m)
        }).Count) { continue }
        $m.StateOnly = $true
        $messages.Add($m)
    }
    # Archive-only records remain visible; their journal provenance is unknown.
    foreach ($r in $records) {
        if (@($messages | Where-Object { (Format-ArchiveLine $_) -ceq $r.Line }).Count) { continue }
        $d, $t = $r.Dt -split ' '
        $messages.Add(@{ PhoneName=$r.Sender; Date=$d; Time=$t; Text=$r.Text; IsIncomplete=$r.Incomplete; ArchiveOnly=$true; ArchiveLine=$r.Line })
    }
    foreach ($m in $messages) {
        if (-not (Test-MessageSelection $m $since $until $keys)) { continue }
        $e = Get-SmsExplanation $m $contract
        $archive = Get-ArchiveComparison $m $records
        $html = Get-HtmlEvidence $m $e $htmlCache
        $inQueue = @($state.Outbox | Where-Object { $_ -and (($m.EventId -and $_.EventId -eq $m.EventId) -or (Format-ArchiveLine $_) -ceq (Format-ArchiveLine $m)) }).Count
        $parts = @($state.PendingMessages.Values | Where-Object { @($_.PduKeys.Keys | Where-Object { $_ -in $m.PduKeys }).Count }).Count
        $e.Journal = $(if ($m.ArchiveOnly -or $m.StateOnly) { 'not-found' } else { 'present' })
        $e.SavedOutbox = $inQueue; $e.SavedPartGroups = $parts; $e.Archive = $archive; $e.Html = $html
        $results.Add($e)
        $safe = $e.Classification -notin 'ambiguous','incomplete','suspicious' -and $archive -notin 'differs','other form'
        if ($safe -and ($archive -eq 'missing' -or $html -in 'missing-operation','missing-page')) {
            $action = if ($m.StateOnly) { 'Resume saved outbox; incomplete groups require review' } elseif ($m.ArchiveOnly) { 'RebuildHtml -FromArchive' } else { 'Replay' }
            $plan.Add([ordered]@{ EventId=$m.EventId; PduKeys=@($m.PduKeys); Date=$e.Date; Bank=$m.PhoneName
                Action=$action; MissingArchive=($archive -eq 'missing'); MissingHtml=($html -in 'missing-operation','missing-page'); Apply=$false })
        }
    }
    return [ordered]@{ Source=$from; Pdus=$replay.Pdus; DuplicatePdus=$replay.DuplicatePdus; State=$stateStatus; StateRecovery=$state.Marks.StateRecovery
        ParseFailures=@($replay.Failed); Messages=@($results); Plan=@($plan)
        Note='Observed evidence only; balance differences do not prove a missing transaction. Review the plan before applying selected repairs.' }
}

function ConvertFrom-CandidateRule {
    param($rule, [hashtable]$message)
    if ($rule.bank -ne $message.PhoneName) { return $null }
    if ($rule.css -notin 'credit','debit','snapshot') { throw 'candidate css must be credit, debit or snapshot' }
    $rx = [regex]::new([string]$rule.text_pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(100))
    $m = $rx.Match($message.Text)
    if (-not $m.Success) { return $null }
    $amount = ConvertFrom-CellNumber ($m.Groups['amount'].Value -replace ',', '.')
    $balance = ConvertFrom-CellNumber ($m.Groups['balance'].Value -replace ',', '.')
    if ($rule.css -ne 'snapshot' -and -not ($amount -gt 0)) { throw 'candidate has no positive named amount' }
    if ($rule.css -eq 'snapshot' -and $null -eq $balance) { throw 'candidate snapshot has no named balance' }
    return @{ Css=[string]$rule.css; Amount=$amount; Bal=$balance; Comment=$m.Groups['comment'].Value }
}

function Get-CandidatePreview {
    param([string]$path, [hashtable]$message)
    $rule = Read-TextFile $path | ConvertFrom-Json
    $checks = @(foreach ($c in (Get-BankContract).cases) {
        $sample = @{ PhoneName=$c.bank; Text=$c.text }
        $p = ConvertFrom-CandidateRule $rule $sample
        $matched = [bool]$p
        if (-not $p) { $p = ConvertFrom-BankSms $c.bank $c.text }
        $ok = (-not $p -and -not $c.gateway) -or ($p -and $c.gateway -and $p.Css -eq $c.gateway.css -and
            [Math]::Abs([double]$p.Amount - [double]$c.gateway.amount) -lt 0.005 -and
            (($null -eq $p.Bal -and $null -eq $c.gateway.balance) -or ($null -ne $p.Bal -and $null -ne $c.gateway.balance -and [Math]::Abs($p.Bal - $c.gateway.balance) -lt 0.005)) -and
            $p.Comment -ceq $c.gateway.comment)
        @{ Case=$c.id; CandidateMatched=$matched; ContractPassed=[bool]$ok; Parsed=$p }
    })
    return @{ Selected=(ConvertFrom-CandidateRule $rule $message); Contract=$checks
        ContractPassed=(@($checks | Where-Object { -not $_.ContractPassed }).Count -eq 0); Installed=$false }
}

function Get-MessageExplanation {
    param([string]$selection, [string]$from='journal', [string]$candidate='')
    $m = $null
    if ($selection -match '^archive:(\d+)$') {
        $n = [int]$Matches[1]
        $records = @((Read-ArchiveRecords) | Sort-Object Dt, Sender, Text)
        if ($n -lt 1 -or $n -gt $records.Count) { throw 'archive record number is outside the archive' }
        $r = $records[$n-1]; $d, $t = $r.Dt -split ' '
        $m = @{ PhoneName=$r.Sender; Date=$d; Time=$t; Text=$r.Text; IsIncomplete=$r.Incomplete; ArchiveOnly=$true }
    } else {
        $replay = Get-ReplayMessages $from
        $found = @($replay.Messages | Where-Object { $selection -in $_.PduKeys })
        if ($found.Count -ne 1) {
            $failure = @($replay.Failed | Where-Object PduKey -eq $selection)
            if ($failure.Count) { return @{ PduKey=$selection; Classification='parse-error'; TimestampTrusted=$false; Reason=$failure[0].Reason } }
            throw 'PDU hash must select exactly one reconstructed message'
        }
        $m = $found[0]
    }
    $explanation = Get-SmsExplanation $m
    if ($candidate) { $explanation.Candidate = Get-CandidatePreview $candidate $m }
    return $explanation
}

if ($dotSourced) { return }

$Script:LogToConsole = $maintenance
if ($maintenance) { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 }
if (@(@($Diagnose,$Replay,$Audit,[bool]$Explain,[bool]$RebuildHtml) | Where-Object { $_ }).Count -gt 1) { Write-Host 'Choose one maintenance mode.'; exit 2 }
if (($Audit -or $Explain) -and $Apply) { Write-Host 'Audit and Explain are read-only; -Apply is not supported.'; exit 2 }
if ($Audit -or $Explain) {
    try {
        $result = if ($Audit) { Get-PipelineAudit $From $Since $Until $PduKey } else { Get-MessageExplanation $Explain $From $CandidateRule }
        ConvertTo-Json -InputObject $result -Depth 14
        exit 0
    } catch { Write-Host "Analysis failed: $_"; exit 1 }
}
if ($Diagnose) { exit (Invoke-Diagnose) }
if ($Replay) { exit (Invoke-Replay $From $Since $Apply $PduKey $Until) }
if ($RebuildHtml) { exit (Invoke-RebuildHtml $RebuildHtml $FromArchive $Apply) }

# Initialization
try { $gatewayLock = Enter-DataLock } catch { Write-Host 'Data directory is locked by another gateway or maintenance process.'; exit 2 }
try {
$Script:Version = Get-ScriptVersion $PSCommandPath
Assert-NotificationRules $config.notification_rules
[void](Load-Parts)
Update-ArchiveUiAll
Write-Host "=== PDU SMS PROCESSOR STARTED (version $($Script:Version)) ==="
Write-LogFile "[$(Get-Date -Format 'u')] STARTED version $($Script:Version): $($Script:PendingMessages.Count) multipart pending, $($Script:Outbox.Count) in the outbox, $($Script:Notifications.Count) notifications queued"

# Main loop: modem pass (when the modem is there), USB recovery, delivery, status; ~15 s.
while ($true) {
    $started = Get-Date
    try {
        if ($Script:StateLoadBlocked) { Write-Status; Start-Sleep -Seconds 15; continue }
        Write-Host "[$($started.ToString('HH:mm:ss'))] Checking for messages... (Pending: $($Script:PendingMessages.Count), outbox: $($Script:Outbox.Count), notifications: $($Script:Notifications.Count))"
        Cleanup-ProcessedPdus
        Invoke-RetryRequest
        $appeared = $Script:Health.Streak -gt 0 -or $Script:Health.Modem -eq 'starting'
        $portName = Get-ModemPort
        if ($portName) {
            if ($appeared -or -not $Script:ModemTopology) { Update-ModemTopology }
            Update-PowerPolicy $appeared
            $result = Invoke-ModemCycle $portName
        } else {
            $result = 'missing'
        }
        # A pass that did not get the list did not flush overdue multipart groups either.
        if ($result -ne 'ok') { Invoke-IdleFlush }
        Update-ModemHealth $result $portName
        Invoke-ModemRecovery ([bool]$portName)
        Invoke-Delivery ($started.AddSeconds($Script:NotifyBudgetSec))
        Write-Status
    } catch {
        Write-Host "Loop error: $_"
        Write-LogThrottled 'loop' "LOOP ERROR: $_ $($_.InvocationInfo.PositionMessage)"
    }
    Write-Host "wait 15 sec ..."
    Start-Sleep -Seconds 15
}
} finally { $gatewayLock.Dispose() }
