# Windows SMS gateway: USB modem HUAWEI E173 (AT commands, PDU mode) -> text and HTML
# archives, email and Telegram. Tests dot-source this file for its functions: no config.json
# and no main loop then. The maintenance switches open no COM port and send nothing.
param(
    [switch]$Diagnose,                  # check config, folders, state, archives and version
    [switch]$PreviewRetry,              # show unsent notification channels without sending
    [switch]$QueueRetry,                # preview or create a request for the running gateway
    [string[]]$JobId = @(),
    [ValidateSet('Email', 'Telegram')]
    [string[]]$Channel = @(),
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
if (-not $dotSourced) {
    $modes = @('Diagnose', 'Replay', 'Audit', 'Explain', 'RebuildHtml', 'PreviewRetry', 'QueueRetry')
    $selected = @($modes | Where-Object { $PSBoundParameters[$_] })
    if ($selected.Count -gt 1) { Write-Host 'Choose one maintenance mode.'; exit 2 }
    $allowed = switch ($selected) {
        'Replay' { 'From', 'Since', 'Until', 'PduKey', 'Apply' }
        'Audit' { 'From', 'Since', 'Until', 'PduKey' }
        'Explain' { 'From', 'CandidateRule' }
        'RebuildHtml' { 'FromArchive', 'Apply' }
        'PreviewRetry' { 'JobId', 'Channel' }
        'QueueRetry' { 'JobId', 'Channel', 'Apply' }
    }
    foreach ($argName in $PSBoundParameters.Keys) {
        if ($argName -notin $selected -and $argName -ne 'DataRoot' -and $argName -notin $allowed) {
            Write-Host "-$argName is not supported in the selected mode."; exit 2
        }
    }
}
$maintenance = $Diagnose -or $QueueRetry -or $PreviewRetry -or $Replay -or $Audit -or [bool]$Explain -or [bool]$RebuildHtml

function Read-GatewayJsonText {
    param([string]$path)
    try { return (Read-TextFile $path -Strict) }
    catch { throw "$([IO.Path]::GetFileName($path)): cannot read UTF-8 file" }
}

function ConvertFrom-GatewayJson {
    param([string]$json, [string]$name)
    try {
        if ($json -notmatch '^\s*\{') { throw 'object expected' }
        $parsed = ConvertFrom-Json -InputObject $json -ErrorAction Stop
        if ($parsed -isnot [pscustomobject]) { throw 'object expected' }
        return (ConvertTo-PlainData $parsed)
    } catch { throw "${name}: invalid JSON object" }
}

function Read-GatewayJsonFile {
    param([string]$path)
    return (ConvertFrom-GatewayJson (Read-GatewayJsonText $path) ([IO.Path]::GetFileName($path)))
}

$configPath = Join-Path $DataRoot "config.json"

# File paths
$Script:LogSegmentBytes = 32MB
$logPath = Join-Path $DataRoot "\log\_sms_log.txt"
$journalPath = Join-Path $DataRoot "\log\_pdu_journal.txt"
$checkPath = Join-Path $DataRoot "\check\_sms_work.txt"
$pendingPath = Join-Path $DataRoot "\check\parts.json"
$statusPath = Join-Path $DataRoot "\check\status.json"
$retryFlagPath = Join-Path $DataRoot "\check\retry-notify"
$archiveDir = Join-Path $DataRoot "archive"
$backupDir = Join-Path $DataRoot 'check\backups'
$archivePath = Join-Path $archiveDir "_sms_archive.txt"
$statusHtmlPath = Join-Path $archiveDir "status.html"

# Phone number to name mapping
$Script:phoneBook = [hashtable]::new([StringComparer]::Ordinal)
$Script:phoneBook['A-Business'] = 'Alfa-Bank'
$Script:phoneBook['T-Bank'] = 'T-Bank'
$Script:phoneBook['ETBANK.RU'] = 'IP-Business'
$Script:phoneBook['900'] = 'Sberbank'
$Script:phoneBook['77677283'] = 'MCHS'
$Script:phoneBook['778467'] = 'MTS'
$Script:BankSenderType = [hashtable]::new([StringComparer]::Ordinal)
$Script:BankSenderType['900'] = 'Numeric'
foreach ($address in 'A-Business','T-Bank','ETBANK.RU') { $Script:BankSenderType[$address] = 'Alphanumeric' }

# Bank statements in archive\. Computed: the bank sends no balance with an operation, so the
# balance of an operation row is the previous one plus or minus the amount (IP-Business).
$Script:BankArchives = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
$Script:BankArchives['Alfa-Bank'] = @{ File = 'alfa_bank_archive.html'; Computed = $false }
$Script:BankArchives['Sberbank'] = @{ File = 'sberbank_archive.html'; Computed = $false }
$Script:BankArchives['IP-Business'] = @{ File = 'ip_business_archive.html'; Computed = $true }
$Script:BankArchives['T-Bank'] = @{ File = 'tbank_archive.html'; Computed = $false }
$Script:BusinessBankName = 'IP-Business'
$Script:SenderDomain = 'sms.example.invalid'

# State kept in check\parts.json (Save-Parts / Load-Parts)
$Script:PendingMessages = @{}     # multipart groups being collected, by group id
$Script:FlushedGroups = @{}       # groups sent incomplete, kept a day for parts that come late
$Script:Outbox = [System.Collections.Generic.List[object]]::new()         # read, not yet archived/queued
$Script:Notifications = [System.Collections.Generic.List[object]]::new()  # email/Telegram jobs
$Script:FailedNotifications = [System.Collections.Generic.List[object]]::new()
$Script:NotificationHistory = [System.Collections.Generic.List[object]]::new()
$Script:NotificationHistoryLimit = 2048
$Script:PendingJournal = @{}
# PDU hash -> when it was taken off the SIM into parts.json. A PDU still on the SIM because
# AT+CMGD did not go through is re-read on the next pass: it is deleted again, not taken twice.
$Script:ProcessedPdus = @{}
$Script:ParseFailures = @{}       # PDU hash -> failed parses; the SMS stays on the SIM meanwhile
$Script:BankStats = @{}           # bank -> how its SMS were classified (Update-HtmlArchive)
$Script:ModemTopology = $null     # the modem's USB device and hub, for the USB recovery
$Script:Marks = @{ LastSmsAt = ''; LastQuarantineAt = ''; HtmlGaveUp = @{} }

$Script:MaxWaitTime = 300         # seconds a multipart group waits for its parts
$Script:GroupWindowMinutes = 60   # parts of one SMS: SCTS this close (segments may differ a bit)
$Script:FlushedGroupHours = 24    # how long a group sent incomplete can still be restored
$Script:PduMemoryHours = 168      # a week: far longer than any modem outage before a retry
$Script:MaxParseAttempts = 3
$Script:DeleteBudgetSec = 15      # limit modem deletes so ready notifications can run every cycle
$Script:MaxHtmlAttempts = 20      # ~5 min of retries of a failing bank statement update
$Script:MaxNotifyAttempts = 8     # backoff 1, 2, 4 ... 60 min: about three hours in all
$Script:NotifyBudgetSec = 60      # sending per loop iteration, then the modem is polled again
$Script:SmtpTimeoutMs = 30000
$Script:TelegramTimeoutSec = 20
$Script:RecoveryCycle = 240       # USB recovery steps repeat hourly while the modem stays bad

# Not saved: the health of this run (status.json) and the log throttle
$Script:Health = @{
    StartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Modem = 'starting'; Port = ''
    AtProbes = 0; UsbActions = 0
    Streak = 0; LastOkAt = ''; LastRecovery = ''; MemUsed = $null; MemTotal = $null
    IncompletePdus = 0; DeleteFailures = 0; DeferredDeletes = 0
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
$Script:AtNeedsSync = $false
$Script:StateDirty = $false
$Script:PowerPolicyDone = @{}
$Script:PowerPolicyRetryAt = $null
$Script:Version = 'unknown'
$Script:StateLoadBlocked = $false
$Script:StateUsingBackup = $false
$Script:LastDeleteIndex = -1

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
    try { return (Get-FileHash -Algorithm SHA256 -LiteralPath $path -ErrorAction Stop).Hash.Substring(0, 12) } catch { return 'unknown' }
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

function Get-ArchiveBackup {
    param([string]$path, [string]$suffix = '.bak')
    [void][IO.Directory]::CreateDirectory($backupDir)
    return (Join-Path $backupDir ([IO.Path]::GetFileName($path) + $suffix))
}

function Write-FileAtomic {
    param([string]$path, [string]$text, [Text.Encoding]$encoding, [string]$backup = '', [switch]$CreateOnly)
    # Never stage partial pages in the web root. Create-only requests can have multiple producers.
    $tmp = if ($CreateOnly) { "$path.$(New-ShortId).tmp" }
           elseif ([IO.Path]::GetDirectoryName($path) -eq $archiveDir) { Get-ArchiveBackup $path '.tmp' }
           else { "$path.tmp" }
    $stream = [IO.File]::Open($tmp, 'Create', 'Write', 'None')
    try {
        try {
            $writer = [IO.StreamWriter]::new($stream, $encoding)
            try { $writer.Write($text); $writer.Flush(); $stream.Flush($true) }
            finally { $writer.Dispose() }
        } finally { $stream.Dispose() }
        for ($attempt = 1; ; $attempt++) {
            try {
                if ($CreateOnly -or -not [IO.File]::Exists($path)) { [IO.File]::Move($tmp, $path) }
                elseif ($backup) { [IO.File]::Replace($tmp, $path, $backup) }
                else { [IO.File]::Replace($tmp, $path, [NullString]::Value) }
                return
            } catch [IO.IOException], [UnauthorizedAccessException] {
                if ($attempt -ge 4 -or $CreateOnly) { throw }
                Start-Sleep -Milliseconds 40
            }
        }
    } catch {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
        throw
    }
}

function Open-SharedFile {
    param([string]$path)
    return [IO.File]::Open($path, 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
}

function Read-FileTail {
    # The last $bytes of a text file, decoded by its BOM: _sms_archive.txt is UTF-16 LE.
    param([string]$path, [int]$bytes = 65536)
    $stream = Open-SharedFile $path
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
    param([string]$path, [switch]$Strict)
    $reader = [IO.StreamReader]::new((Open-SharedFile $path), [Text.UTF8Encoding]::new($false, [bool]$Strict), -not $Strict)
    try { return $reader.ReadToEnd().TrimStart([char]0xFEFF) } finally { $reader.Dispose() }
}

function Get-ModemPort {
    # Search modem by friendly name, then by USB VID. Only "(COMn)" in a device name is a port:
    # the VID search also finds the modem's mass-storage and modem-class devices, and their
    # names taken for a port (Jul, Oct 2026) reset the missing count the USB self-healing needs.
    foreach ($search in { Get-PnpDevice -Status OK -FriendlyName $modemFriendlyName -ErrorAction SilentlyContinue },
                        { Get-PnpDevice -Status OK | Where-Object { $_.InstanceId -like "USB\VID_12D1*" } |
                            Sort-Object { if ($_.Name -match 'PC UI') { 0 } elseif ($_.Name -match 'Application|Diagnostic') { 2 } else { 1 } } }) {
        foreach ($d in & $search) {
            if ($d.Name -match '\((COM\d+)\)') {
                $Script:ModemPortInstance = $d.InstanceId
                return $Matches[1]
            }
        }
    }
    $Script:ModemPortInstance = $null
    return $null
}

function Update-CheckFile {
    # Write a fresh UTC timestamp so Check_SMS can verify freshness instead of merely
    # testing for existence. Called only after a complete AT+CMGL list (final OK).
    try {
        Write-FileAtomic $checkPath ((Get-Date).ToUniversalTime().ToString('o') + "`r`n") ([Text.Encoding]::ASCII)
    } catch {
        Write-Host "Warning: Could not update check file: $_"
    }
}

function Move-FullLog {
    param([string]$path)
    $info = [IO.FileInfo]::new($path)
    if ($info.Exists -and $info.Length -ge $Script:LogSegmentBytes) {
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmssfffffff')
        [IO.File]::Move($path, "$path.$stamp-$(New-ShortId)")
    }
}

function Get-LogSegments {
    param([string]$path)
    $dir = [IO.Path]::GetDirectoryName($path)
    if (-not [IO.Directory]::Exists($dir)) { return }
    $pattern = [IO.Path]::GetFileName($path) + '.*'
    [IO.Directory]::EnumerateFiles($dir, $pattern) | Where-Object { $_ -match '\.\d{21}-[0-9a-f]{12}$' } | Sort-Object
    if (Test-Path -LiteralPath $path) { $path }
}

function Write-LogFile {
    param([string]$content)
    if ($Script:LogToConsole) { Write-Host $content; return }
    try {
        Move-FullLog $logPath
        Add-Content -LiteralPath $logPath -Value $content -Encoding UTF8 -ErrorAction Stop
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

$Script:AmountTolerance = 0.005d
$Script:BalanceTolerance = 0.015d

function Format-Bal {
    param($v)
    if ($null -eq $v) { return '—' }   # balance not known yet: no bank snapshot so far
    return ([Math]::Round([decimal]$v, 2, [MidpointRounding]::AwayFromZero).ToString('N2', [System.Globalization.CultureInfo]::InvariantCulture) `
            -replace ',', [char]0x2009)   # thin space as thousand separator
}

function Get-LastHtmlBalance {
    param([string]$html)
    $m = [regex]::new(
        '<td class="num">(-?[\d\u2009 ]+\.\d{2})</td>',
        [System.Text.RegularExpressions.RegexOptions]::RightToLeft
    ).Match($html)
    if (-not $m.Success) { return $null }
    return [decimal]($m.Groups[1].Value -replace '[\u2009 ]', '')
}

function New-UnknownRow {
    param([string]$dt, [decimal]$diff, [decimal]$bal)
    $inv  = [System.Globalization.CultureInfo]::InvariantCulture
    $sign = if ($diff -gt 0) { "+$($diff.ToString('0.00', $inv))" } `
            else              { $diff.ToString('0.00', $inv) }
    $iStr = if ($diff -gt 0) { Format-Bal $diff    } else { '' }
    $eStr = if ($diff -lt 0) { Format-Bal (-$diff) } else { '' }
    return "<tr class=`"unknown`"><td>$(ConvertTo-HtmlText $dt)</td><td class=`"num income`">$iStr</td><td class=`"num expense`">$eStr</td><td class=`"num`">$(Format-Bal $bal)</td><td>&#x26A0; Неизвестная операция ($sign)</td></tr>"
}

function New-HtmlRow {
    # $commentHtml is page markup already: SMS text passes ConvertTo-HtmlText first.
    param([string]$css, [string]$dt, $bal, [decimal]$inc, [decimal]$exp, [string]$commentHtml, [string]$eventId = '')
    $iStr = if ($inc -gt 0) { Format-Bal $inc } else { '' }
    $eStr = if ($exp -gt 0) { Format-Bal $exp } else { '' }
    $tag = if ($eventId -match '^[a-zA-Z0-9_-]+$') { "<!-- sms-event:$eventId -->" } else { '' }
    return "$tag<tr class=`"$css`"><td>$(ConvertTo-HtmlText $dt)</td><td class=`"num income`">$iStr</td><td class=`"num expense`">$eStr</td><td class=`"num`">$(Format-Bal $bal)</td><td>$commentHtml</td></tr>"
}

# One table row of a statement page. The comment cell may not contain another row: a broken
# row must not swallow the next one.
$Script:RowRegex = [regex]::new('(?s)(?:<!-- sms-event:(?<EventId>[a-zA-Z0-9_-]+) -->\s*)?<tr class="([^"]*)">\s*<td>([^<]*)</td>\s*<td class="num income">([^<]*)</td>\s*<td class="num expense">([^<]*)</td>\s*<td class="num">([^<]*)</td>\s*<td>((?:(?!</td>|<tr).)*)</td>\s*</tr>')

function ConvertFrom-CellNumber {
    param([string]$text)
    $t = $text -replace '[\s\u2009\u00A0]', ''
    $v = 0d
    if ($t -and [decimal]::TryParse($t, [System.Globalization.NumberStyles]::Float,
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

function Get-HtmlRows {
    param([string]$html)
    $body = Get-TableBody $html
    foreach ($match in $Script:RowRegex.Matches($body.Text)) { ConvertTo-HtmlRow $match }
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
    $sameId = $a.EventId -and $b.EventId -and $a.EventId -ceq $b.EventId
    if (-not (Test-HtmlEntryFields $a $b)) { return $false }
    if ((Get-RowKind $a $computed) -ne 'anchor') { return [bool]$sameId }
    if ($null -eq $a.Bal -or $null -eq $b.Bal) { return [bool]($sameId -and $null -eq $a.Bal -and $null -eq $b.Bal) }
    return [Math]::Abs($a.Bal - $b.Bal) -le $Script:AmountTolerance
}

function Test-HtmlEntryFields {
    param([hashtable]$a, [hashtable]$b)
    if ($a.Css -ne $b.Css -or $a.Dt -ne $b.Dt) { return $false }
    if ([Math]::Abs([decimal]$a.Inc - [decimal]$b.Inc) -gt $Script:AmountTolerance) { return $false }
    if ([Math]::Abs([decimal]$a.Exp - [decimal]$b.Exp) -gt $Script:AmountTolerance) { return $false }
    return (Get-NormalizedComment $a.Comment) -ceq (Get-NormalizedComment $b.Comment)
}

function Get-OpeningBalance {
    param($row)
    if ($null -ne $row.Bal) {
        return [Math]::Round(([decimal]$row.Bal - [decimal]$row.Inc + [decimal]$row.Exp), 2, [MidpointRounding]::AwayFromZero)
    }
}

function Resolve-SameSecond {
    param([array]$rows, $running, [bool]$computed)
    if ($computed) {
        $snapshots = @($rows | Where-Object Css -eq 'snapshot')
        if ($snapshots.Count -ne 1 -or $null -eq $running -or $null -eq $snapshots[0].Bal) { return $rows }
        $total = [decimal]$running
        foreach ($row in $rows) {
            if ($row.Css -eq 'snapshot') { $before = $total }
            else { $total += [decimal]$row.Inc - [decimal]$row.Exp }
        }
        $balance = $snapshots[0].Bal
        if ([Math]::Abs($before - $balance) -gt $Script:BalanceTolerance -and
            [Math]::Abs($total - $balance) -lt [Math]::Abs($before - $balance)) {
            return @($rows | Where-Object Css -ne 'snapshot') + $snapshots
        }
        return $rows
    }
    # Search only this second. Preserve the original order on ambiguity or excessive branching.
    if ($rows.Count -gt 64 -or @($rows | Where-Object { $null -eq $_.Bal }).Count) { return $rows }
    $opening = @(foreach ($r in $rows) { Get-OpeningBalance $r })
    $state = @{ Visits=0; Solutions=0; Order=$null }
    $walk = {
        param($balance, [array]$order)
        $state.Visits++
        if ($order.Count -eq $rows.Count) { $state.Solutions++; $state.Order = $order; return }
        for ($i = 0; $i -lt $rows.Count; $i++) {
            if ($state.Solutions -gt 1 -or $state.Visits -gt 512) { return }
            if ($i -in $order -or ($null -ne $balance -and $opening[$i] -ne $balance)) { continue }
            & $walk $rows[$i].Bal ($order + $i)
        }
    }
    & $walk $running @()
    if ($state.Solutions -eq 0 -and $null -ne $running) { & $walk $null @() }
    if ($state.Solutions -eq 1 -and $state.Visits -le 512) { return $rows[$state.Order] }
    return $rows
}

function Resolve-HtmlSegment {
    # Rows from an insertion point to the next anchor, re-derived from the balance before
    # them ($running): unknown rows dropped and made anew from the gaps (pre-operation balance
    # of an anchor vs the running one), computed balances re-summed. Rows that do not change
    # keep their markup. Returns the row markup, the unknown rows made and the last balance.
    param($running, [array]$items, [bool]$computed)
    $out = [System.Collections.Generic.List[string]]::new()
    $unknown = 0
    $items = @($items | Where-Object Css -ne 'unknown')
    for ($position = 0; $position -lt $items.Count; $position++) {
        $it = $items[$position]
        if ($position -eq 0 -or $items[$position-1].Dt -ne $it.Dt) {
            $end = $position
            while ($end + 1 -lt $items.Count -and $items[$end+1].Dt -eq $it.Dt) { $end++ }
            if ($end -gt $position) {
                $ordered = @(Resolve-SameSecond $items[$position..$end] $running $computed)
                [array]::Copy($ordered, 0, $items, $position, $ordered.Count)
                $it = $items[$position]
            }
        }
        $kind = Get-RowKind $it $computed
        $inc = [decimal]$it.Inc
        $exp = [decimal]$it.Exp
        if ($kind -eq 'anchor') {
            $pre = Get-OpeningBalance $it
            if ($null -ne $running -and $null -ne $pre -and [Math]::Abs($pre - $running) -gt $Script:BalanceTolerance) {
                $out.Add((New-UnknownRow $it.Dt ([Math]::Round([decimal]($pre - $running), 2, [MidpointRounding]::AwayFromZero)) $pre))
                $unknown++
            }
            if ($it.Raw) { $out.Add($it.Raw) } else { $out.Add((New-HtmlRow $it.Css $it.Dt $it.Bal $inc $exp $it.Comment $it.EventId)) }
            $running = $it.Bal
        } elseif ($kind -eq 'computed') {
            $bal = if ($null -eq $running) { $null } else { [Math]::Round([decimal]($running + $inc - $exp), 2, [MidpointRounding]::AwayFromZero) }
            $same = ($null -eq $bal -and $null -eq $it.Bal) -or
                    ($null -ne $bal -and $null -ne $it.Bal -and [Math]::Abs($bal - $it.Bal) -lt $Script:AmountTolerance)
            if ($it.Raw -and $same) { $out.Add($it.Raw) } else { $out.Add((New-HtmlRow $it.Css $it.Dt $bal $inc $exp $it.Comment $it.EventId)) }
            $running = $bal
        } else {
            $out.Add($it.Raw)
        }
    }
    return @{ Rows = $out; Unknown = $unknown; Running = $running }
}

function Get-FooterCounters {
    param([string]$html)
    $tableEnd = $html.LastIndexOf('</table>', [StringComparison]::OrdinalIgnoreCase)
    if ($tableEnd -ge 0) {
        $base = $tableEnd + '</table>'.Length
        $blocks = [regex]::Matches($html.Substring($base), '(?is)<div(?:\s+class=["'']footer["''])?>\s*(?<counters>Операций:\s*(?<ops>\d+)\s*(?:&nbsp;|\||\s)*Неизвестных:\s*(?<unknown>\d+))(?=\s|<|&|$)[^<]*</div>')
        $ops = 0; $unknown = 0
        if ($blocks.Count -eq 1 -and [int]::TryParse($blocks[0].Groups['ops'].Value, [ref]$ops) -and
            [int]::TryParse($blocks[0].Groups['unknown'].Value, [ref]$unknown)) {
            $c = $blocks[0].Groups['counters']
            return @{ Operations = $ops; Unknown = $unknown; Start = $base + $c.Index; Text = $c.Value }
        }
    }
    Write-Warning 'Statement footer counters missing or ambiguous.'
    return $null
}

function Update-FooterCounters {
    param([string]$html, [int]$opsDelta, [int]$unknownDelta, [switch]$Absolute)
    if (-not $Absolute -and -not ($opsDelta -or $unknownDelta)) { return $html }
    $footer = Get-FooterCounters $html
    if (-not $footer) { return $html }
    $ops = $opsDelta; $unknown = $unknownDelta
    if (-not $Absolute) { $ops += $footer.Operations; $unknown += $footer.Unknown }
    $counters = $footer.Text -replace 'Операций:\s*\d+', "Операций: $([Math]::Max(0, $ops))" `
                             -replace 'Неизвестных:\s*\d+', "Неизвестных: $([Math]::Max(0, $unknown))"
    return $html.Substring(0, $footer.Start) + $counters + $html.Substring($footer.Start + $footer.Text.Length)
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
    if ($entry.EventId) {
        $identified = @($ms | Where-Object { $_.Groups['EventId'].Value -ceq $entry.EventId })
        if ($identified.Count -eq 1 -and (Test-SameEntry (ConvertTo-HtmlRow $identified[0]) $entry $computed)) {
            return @{ Html = $html; Result = 'duplicate' }
        }
        if ($identified.Count) { throw 'statement event ID conflicts with an existing row' }
    }
    $n = $ms.Count
    $p = $n
    while ($p -gt 0 -and [string]::CompareOrdinal($ms[$p - 1].Groups[2].Value.Trim(), $entry.Dt) -gt 0) { $p-- }
    for ($i = $p - 1; $i -ge 0 -and $ms[$i].Groups[2].Value.Trim() -eq $entry.Dt; $i--) {
        if (Test-SameEntry (ConvertTo-HtmlRow $ms[$i]) $entry $computed) { return @{ Html = $html; Result = 'duplicate' } }
    }
    $insert = $p
    while ($p -gt 0 -and $ms[$p - 1].Groups[2].Value.Trim() -eq $entry.Dt) { $p-- }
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
        if ($i -ge $insert -and (Get-RowKind $row $computed) -eq 'anchor') { break }
    }
    $dropped = @($window | Where-Object { $_.Css -eq 'unknown' }).Count
    $window.Insert(($insert - $p), $entry)
    $seg = Resolve-HtmlSegment $running $window.ToArray() $computed
    $window.RemoveAt(($insert - $p))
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

function New-ParsedBankOperation {
    param([string]$css, [string]$amount, [string]$balance, [string]$comment)
    $value = ConvertFrom-CellNumber ($amount -replace ',', '.')
    $rest = ConvertFrom-CellNumber ($balance -replace ',', '.')
    if ($null -eq $value) { return $null }
    if ($balance -and $null -eq $rest) { return $null }
    return @{ Css = $css; Amount = $value; Bal = $rest; Comment = $comment }
}

function Get-ContractBank {
    param([string]$name)
    if ($name -ceq $Script:BusinessBankName) { return 'IP-Business' }
    return $name
}

function ConvertFrom-BankSms {
    # The bank rules: an SMS of a known bank -> @{ Css = credit|debit|snapshot; Amount; Bal
    # (reported, $null if the bank gives none); Comment (plain text) }, or $null. CRM parses the
    # same SMS by its own rules (a downstream CRM parser): both are pinned to the formats in
    # tests/fixtures/bank-sms-contract.json.
    param([string]$sender, [string]$text)
    $text = $text.Trim()
    switch -CaseSensitive (Get-ContractBank $sender) {
        'Alfa-Bank' {
            if ([regex]::Matches($text, '(?i)ostatok').Count -gt 1 -or
                [regex]::Matches($text, '(?i)postupilo|spisa(?:no|nie)').Count -gt 1) { return $null }
            # The payee's account came as "schet *0002" until June 2026, now as "schet 0002"
            # or "schet (RecipientAccount)"; some operations name no counterparty at all.
            $acc = '(?:\s+schet\s+(?:\*?\d+|\(RecipientAccount\)))?'
            if ($text -match "(?i)Postupilo\s+([\d.]+)\s+schet\s+\*?\d+\s+ot\s+(.*?)$acc\.\s*Ostatok\s+(-?\d+(?:[.,]\d{1,2})?)\s*$") {
                return (New-ParsedBankOperation 'credit' $Matches[1] $Matches[3] "Поступление от $($Matches[2].Trim())")
            }
            if ($text -match '(?i)Postupilo\s+([\d.]+)\s+schet\s+\*?\d+.*?\.\s*Ostatok\s+(-?\d+(?:[.,]\d{1,2})?)\s*$') {
                return (New-ParsedBankOperation 'credit' $Matches[1] $Matches[2] 'Поступление')
            }
            if ($text -match "(?i)Spisa(?:no|nie)\s+([\d.]+)\s+schet\s+\*?\d+.*?\bv\s+adres\s+(.*?)$acc\.\s*Ostatok\s+(-?\d+(?:[.,]\d{1,2})?)\s*$") {
                return (New-ParsedBankOperation 'debit' $Matches[1] $Matches[3] "Списание: $($Matches[2].Trim())")
            }
            if ($text -match '(?i)Spisa(?:no|nie)\s+([\d.]+)\s+schet\s+\*?\d+.*?\.\s*Ostatok\s+(-?\d+(?:[.,]\d{1,2})?)\s*$') {
                return (New-ParsedBankOperation 'debit' $Matches[1] $Matches[2] 'Списание')
            }
            return $null
        }
        'Sberbank' {
            if ([regex]::Matches($text, '(?i)\bБаланс\b\s*:?\s*-?\d').Count -gt 1) { return $null }
            $num = '(?:\d{1,3}(?:[\xA0\u2009\u202F ]\d{3})+|\d+)(?:[.,]\d{1,2})?'
            $currency = '(?:руб(?:\.|лей)?|RUB\.?|р\.?|₽\.?)'
            $rub = "(?:\s*$currency)?(?=\s|$)"
            $ap = "($num)$rub"
            $money = "($num)\s*$currency(?=\s)"
            $bp = "Баланс:?\s*(-?$num)$rub\s*$"
            $css = $null; $comment = ''
            if     ($text -match "(?i)\bЗачисление\s+$ap\s+от\s+(.+?)\s+$bp") { $css = 'credit'; $comment = "Зачисление от $($Matches[2].Trim())"; $bal = $Matches[3] }
            elseif ($text -match "(?i)\bЗачисление\s+$ap\s+$bp" -or $text -match "(?i)\bЗачисление\s+$money.*?\s+$bp") { $css = 'credit'; $comment = 'Зачисление' }
            elseif ($text -match "(?i)\bПеревод\s+$ap\s+от\s+.+?\s+$bp")      { $css = 'credit'; $comment = 'Перевод (входящий)' }
            elseif ($text -match "(?i)\bВыдача\s+$ap\s+$bp" -or $text -match "(?i)\bВыдача\s+$money.*?\s+$bp") { $css = 'debit';  $comment = 'Выдача в банкомате' }
            elseif ($text -match "(?i)\bСписание\s+$ap\s+$bp")                 { $css = 'debit';  $comment = 'Списание' }
            elseif ($text -match "(?i)\b(?:оплата|плата)\s+уведомлений\b.*?\s+$money.*?\s+$bp") { $css = 'debit'; $comment = 'Плата за уведомления' }
            if (-not $css) { return $null }
            if ($comment -notlike 'Зачисление от *') { $bal = $Matches[2] }
            return (New-ParsedBankOperation $css $Matches[1] $bal $comment)
        }
        'IP-Business' {
            if ([regex]::Matches($text, '(?i)\b(?:Остаток|Зачисление|Списание)\s+-?\d').Count -gt 1) { return $null }
            if ($text -match '(?i)(Зачисление|Списание)\s+([\d.]+)\s+RUB\.\s+Контрагент\s+(.*?)\.?\s*$') {
                $credit = $Matches[1] -like 'З*' -or $Matches[1] -like 'з*'
                $cp = $Matches[3].Trim() -replace '\.$', ''
                if ($credit) { return (New-ParsedBankOperation 'credit' $Matches[2] '' "Поступление от $cp") }
                return (New-ParsedBankOperation 'debit' $Matches[2] '' "Списание: $cp")
            }
            if ($text -match '(?i)\bОстаток\s+(\d+(?:\.\d{1,2})?)\s+RUB\.?\s*$') {
                return (New-ParsedBankOperation 'snapshot' '0' $Matches[1] '')
            }
            return $null
        }
        'T-Bank' {
            if ([regex]::Matches($text, '(?i)доступно').Count -gt 1 -or
                [regex]::Matches($text, '(?i)пополнение|снятие').Count -gt 1) { return $null }
            # Working account of the managers, not a client-facing one: top-ups from other
            # accounts and ATM withdrawals. There is no counterparty field in these SMS —
            # "Др. банк" and "Банкомат Т-Банка" name the channel, not the payer.
            # Amount and balance arrive both as "RUB" and as "₽" (wording changed in Mar 2026).
            $cur = '(?:RUB|₽)'
            $num = '([\d\xA0 .,]+?)'
            if ($text -match "(?i)Пополнение\.\s*Сч[её]т\s+\S+\.\s*$num\s*$cur\..*?Доступно\s+$num\s*$cur\.?\s*$") {
                return (New-ParsedBankOperation 'credit' $Matches[1] $Matches[2] 'Пополнение (перевод с другого счёта)')
            }
            if ($text -match "(?i)Снятие,\s*(?:сч[её]т\s+карты|карт[аы])\s*\*?(\d+)\.\s*$num\s*$cur\..*?Доступно\s+$num\s*$cur\.?\s*$") {
                return (New-ParsedBankOperation 'debit' $Matches[2] $Matches[3] "Снятие наличных, карта *$($Matches[1])")
            }
            return $null
        }
    }
    return $null
}

$rxTimeout = [TimeSpan]::FromMilliseconds(100)
$Script:Finance = @{
    Date = [regex]::new('(?<!\d)\d{1,4}[./-]\d{1,2}[./-]\d{2,4}(?!\d)|\b(?:с|по|от|до|на|за)\s+(?:0[1-9]|[12]\d|3[01])\.(?:0[1-9]|1[0-2])(?=\s|[.,;]|$)', 'IgnoreCase', $rxTimeout)
    Balance = [regex]::new('ostatok|остаток|баланс|доступно', 'IgnoreCase', $rxTimeout)
    Code = [regex]::new('никому не (?:говорите|сообщайте).{0,80}код|код(?:\s+\d+)?\s+(?:для\s+)?подтвержден|одноразовый\s+код', 'IgnoreCase', $rxTimeout)
    Action = [regex]::new('postupilo|spisan|зачислен|списан|пополнен|снятие|перевод|выдача|покупка|оплата', 'IgnoreCase', $rxTimeout)
    Money = [regex]::new('\d(?:[.,]\d{1,2})?\s*(?:р\b|р\.|руб|rub|₽|USD\b|EUR\b)|\d[.,]\d{2}\b', 'IgnoreCase', $rxTimeout)
}

function Test-FinancialText {
    param([string]$text)
    $rx = $Script:Finance
    try {
        $text = $rx.Date.Replace($text, ' ')
        if (-not $rx.Balance.IsMatch($text) -and ($rx.Code.IsMatch($text) -or -not $rx.Action.IsMatch($text))) { return $false }
        return $rx.Money.IsMatch($text)
    } catch [Text.RegularExpressions.RegexMatchTimeoutException] {
        # A timeout must not make a possible payment eligible for OTP expiration.
        return $true
    }
}

function Test-IncompleteSms {
    param([string]$sender, [string]$text)
    return $sender -match '\bINCOMPLETE\b' -or $text -match '\[\s*(?:INCOMPLETE\b|MISSING PART\b)'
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
    if (-not $bank -or $message.IsIncomplete -or (Test-IncompleteSms $message.PhoneName $message.Text)) { return '' }
    $parsed = ConvertFrom-BankSms $message.PhoneName $message.Text
    if (-not $parsed) {
        if (Test-FinancialText $message.Text) { return 'unknown-format' }
        return 'non-financial'
    }
    if ($parsed.Css -ne 'snapshot' -and -not ($parsed.Amount -gt 0)) { return 'suspicious' }
    $path = Join-Path $archiveDir $bank.File
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "statement page $($bank.File) not found" }
    $html = Read-TextFile $path
    $entry = New-HtmlEntry $parsed "$($message.Date) $($message.Time)" $bank.Computed
    $entry.EventId = if ($message.EventId) { $message.EventId } else { $message.Id }
    if ($Reconcile) {
        $repair = Repair-HtmlTable $html $bank.Computed @($entry)
        if ($repair.Stats.Ambiguous) { throw 'ambiguous HTML operation: manual reconciliation required' }
        $result = @{ Html = $repair.Html; Result = $(if ($repair.Stats.Added -or $repair.Stats.Corrected) { 'added' } else { 'duplicate' }) }
    } else { $result = Add-HtmlEntry $html $entry $bank.Computed }
    if ($result.Result -eq 'duplicate') { return 'duplicate' }
    Write-FileAtomic $path (Set-ArchiveUi $result.Html $bank.Computed) ([System.Text.UTF8Encoding]::new($true)) (Get-ArchiveBackup $path)
    $Script:Marks.HtmlGaveUp.Remove($message.PhoneName)
    if ($parsed.Css -eq 'snapshot') { return 'snapshot' }
    return 'operation'
}

# Search, filters and totals of a statement page. Kept as one marked block before </body>
# and replaced when its version changes. It holds no table markup and no footer words: the
# row and footer patterns here and in CRM must find nothing in it.
$Script:ArchiveUiVersion = 'ui2'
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
  function kop(v) { var n = Number(v); return v.trim() && isFinite(n) ? Math.round(n * 100) : null; }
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
    sum.textContent = 'В выборке строк: ';
    function total(value, suffix) {
      var b = document.createElement('b');
      b.textContent = value;
      sum.appendChild(b);
      sum.appendChild(document.createTextNode(suffix));
    }
    total(shown, ' из ' + rows.length + ' · подтверждённый приход ');
    total(money(inc), ' · подтверждённый расход ');
    total(money(exp), ' · сверочные разницы ');
    total((gap > 0 ? '+' : '') + money(gap),
      ' · последняя запись ' + (lastDay || '—') + ' · страница обновлена ' + document.lastModified);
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
    $end = $html.LastIndexOf('</body>', [StringComparison]::OrdinalIgnoreCase)
    if ($end -lt 0) { return $html }
    return $html.Substring(0, $end) + $block + "`n" + $html.Substring($end)
}

function Update-ArchiveUiAll {
    # At start: every statement page gets the current search/filter block.
    foreach ($bank in $Script:BankArchives.Keys) {
        $path = Join-Path $archiveDir $Script:BankArchives[$bank].File
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $html = Read-TextFile $path
            $new = Set-ArchiveUi $html $Script:BankArchives[$bank].Computed
            if ($new -cne $html) {
                Write-FileAtomic $path $new ([System.Text.UTF8Encoding]::new($true)) (Get-ArchiveBackup $path)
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
        $encoding = [Text.Encoding]::UTF8
        if ([IO.File]::Exists($archivePath)) {
            $reader = [IO.StreamReader]::new((Open-SharedFile $archivePath), [Text.UTF8Encoding]::new($false), $true)
            try { $text = $reader.ReadToEnd(); $encoding = $reader.CurrentEncoding } finally { $reader.Dispose() }
            if ($text -and -not $text.EndsWith("`n")) {
                # An internal quote is indistinguishable from an end quote. Keep the original
                # bytes and restore only complete lines. The outbox will append the full SMS.
                $tailBackup = Get-ArchiveBackup $archivePath ".tail-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$(New-ShortId)"
                $text = $text.Substring(0, $text.LastIndexOf("`n") + 1)
                Write-FileAtomic $archivePath $text $encoding $tailBackup
            }
            if ($text -split "`r?`n" -ccontains $line) { return $true }
        }
        $bytes = $encoding.GetBytes($line + "`r`n")
        $stream = [IO.File]::Open($archivePath, 'Append', 'Write', 'Read')
        try {
            if ($stream.Length -eq 0) {
                $bom = $encoding.GetPreamble()
                $stream.Write($bom, 0, $bom.Length)
            }
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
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
    foreach ($m in [regex]::Matches($reply, '(?m)^\+CMGL:[ \t]*(\d+),\d+,[^,\r\n]*,(\d+)[ \t]*\r?\n((?:[0-9A-Fa-f]{2})+)[ \t]*\r?$')) {
        $hex = $m.Groups[3].Value
        $index = 0; $declared = 0
        if (-not [int]::TryParse($m.Groups[1].Value, [ref]$index) -or
            -not [int]::TryParse($m.Groups[2].Value, [ref]$declared)) { continue }
        $complete = $declared -gt 0 -and ($hex.Length / 2 - 1 - [Convert]::ToInt32($hex.Substring(0, 2), 16)) -eq $declared
        $out.Add(@{ Index = $index; Length = $declared; Pdu = $hex; Complete = $complete })
    }
    return ,$out
}

function Test-CmglListFormat {
    param([string]$reply, $entries)
    # Each header/body pair must match as a unit. Unrecognised or duplicate slots make
    # the entire list unsafe for deleting because the index-to-PDU mapping is unclear.
    # Split-CmglReply still requires every header and PDU to be adjacent in the original reply.
    $lines = @($reply -split '\r\n|\r|\n' | Where-Object {
        $_.Trim() -and $_ -cnotmatch '^(?:\+CMTI:|RING$|\^(?:RSSI|MODE|BOOT|DSFLOWRPT|SRVST|SIMST):)'
    })
    $first = if ($lines.Count -and $lines[0] -ceq 'AT+CMGL=4') { 1 } else { 0 }
    if ($lines.Count -ne ($entries.Count * 2 + $first + 1) -or $lines[-1] -cne 'OK') { return $false }
    $indices = [System.Collections.Generic.HashSet[int]]::new()
    for ($i = 0; $i -lt $entries.Count; $i++) {
        if ($lines[$first + 2 * $i] -cnotmatch '^\+CMGL:' -or
            $lines[$first + 2 * $i + 1].TrimEnd() -cne $entries[$i].Pdu -or
            -not $indices.Add($entries[$i].Index)) { return $false }
    }
    return $true
}

function Parse-PDU-Message {
    # SMS-DELIVER PDU -> message hashtable, or $null with the reason in $Script:LastParseError.
    # A PDU shorter than its own lengths, or with a broken user data header, is refused: a
    # truncated SMS must not pass for a whole one and a bad part number for a real part.
    param([string]$pdu, [int]$index)
    $Script:LastParseError = ''
    try {
        if ($pdu -cnotmatch '^(?:[0-9A-Fa-f]{2})+$') { $Script:LastParseError = 'PDU is not hexadecimal octets'; return $null }
        $pduBytes = [byte[]](HexToBytes $pdu)

        # SMSC length
        $smscLen = $pduBytes[0]
        $pos = 1 + $smscLen  # Skip SMSC
        if ($pos + 3 -gt $pduBytes.Length) { $Script:LastParseError = 'too short after SMSC'; return $null }

        # First octet
        $firstOctet = $pduBytes[$pos]
        $pos++
        if (($firstOctet -band 0x03) -ne 0) { $Script:LastParseError = 'PDU is not SMS-DELIVER'; return $null }
        $hasUdh = ($firstOctet -band 0x40) -ne 0

        # Sender address length (semi-octets) and type
        $senderLen = $pduBytes[$pos]
        $pos++
        $senderType = $pduBytes[$pos]
        $pos++

        # Determine whether sender is alphanumeric
        $isAlphanumeric = ($senderType -band 0x70) -eq 0x50
        $senderBytesCount = [int][Math]::Ceiling($senderLen / 2)
        if ($pos + $senderBytesCount -gt $pduBytes.Length) { $Script:LastParseError = 'sender data exceeds length'; return $null }
        # Arrays are assigned in statements: an if-expression would unroll an empty one to $null.
        $senderBytes = [byte[]]::new($senderBytesCount)
        if ($senderBytesCount -gt 0) { [Array]::Copy($pduBytes, $pos, $senderBytes, 0, $senderBytesCount) }
        $pos += $senderBytesCount

        if ($isAlphanumeric) {
            # Number of 7-bit characters = floor(senderLen * 4 / 7); the rest is fill.
            $trim = $senderLen -gt 0 -and $senderLen % 2 -eq 0 -and ($senderLen * 4) % 7 -eq 0
            $sender = Decode-7BitGSM $senderBytes ([Math]::Floor($senderLen * 4 / 7)) -TrimFill:$trim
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

        # Trust the original address only. Cleaning a display name must never turn it into a bank.
        $kind = if ($isAlphanumeric) { 'Alphanumeric' } else { 'Numeric' }
        $verified = $Script:BankSenderType[$sender] -eq $kind -and ($senderType -band 0x80) -and
            ($isAlphanumeric -or (($senderType -band 0x70) -ne 0x70 -and $sender.TrimStart('+').Length -eq $senderLen))
        $phoneName = $phoneBook[$sender]
        $sender = ($sender -replace '["\x00-\x1F\x7F-\x9F]', '').Trim()
        if (-not $sender) { $sender = 'UNKNOWN' }
        if (-not $phoneName) { $phoneName = $sender }
        if (-not $verified -and ($phoneName -in $Script:BankArchives.Keys -or $phoneName -in
            'IP-Business','Alfa','Альфа','Альфа-Банк','Sber','Сбер','Сбербанк','TBank','Т-Банк','Тинькофф')) {
            $phoneName = "UNVERIFIED:$sender"
        }

        # TP-PID, TP-DCS, TP-SCTS (7 bytes), TP-UDL
        if ($pos + 10 -gt $pduBytes.Length) { $Script:LastParseError = 'header exceeds length'; return $null }
        $pos++   # TP-PID
        $dcs = $pduBytes[$pos]
        $pos++
        # TS 23.038 §4: MWI activity (bit 3) is not an alphabet selector.
        $group = $dcs -shr 4
        if ($group -le 7 -and ($dcs -band 0x20)) { $Script:LastParseError = 'compressed DCS unsupported'; return $null }
        $isUcs2 = $group -eq 14 -or ($group -le 7 -and ($dcs -band 0x0C) -eq 8)
        $is8Bit = ($group -eq 15 -and ($dcs -band 4)) -or ($group -le 7 -and ($dcs -band 0x0C) -eq 4)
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
        $zoneTens = $scts[6] -band 0x07
        $zoneOnes = $scts[6] -shr 4
        $quarters = 10 * $zoneTens + $zoneOnes
        if ($zoneOnes -gt 9 -or $quarters -gt 56) { $Script:LastParseError = 'invalid SCTS time zone'; return $null }
        if ($scts[6] -band 0x08) { $quarters = -$quarters }
        try {
            $sctsTime = [datetime]::ParseExact("$date $time", 'yyyy.MM.dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
            $sctsUtc = $sctsTime.AddMinutes(-15 * $quarters).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
        } catch {
            $Script:LastParseError = "invalid SCTS: $date $time"
            return $null
        }
        $pos += 7

        $udl = $pduBytes[$pos]
        $pos++

        # For 7-bit encoding, UDL is in septets (characters); for UCS2/8-bit, it's in octets
        $udlBytes = if ($is7Bit) { [int][Math]::Ceiling($udl * 7 / 8) } else { [int]$udl }
        $remainingBytes = $pduBytes.Length - $pos
        if ($remainingBytes -ne $udlBytes) {
            $Script:LastParseError = "user data needs $udlBytes bytes, $remainingBytes remain"
            return $null
        }
        $ud = [byte[]]::new($udlBytes)
        if ($udlBytes -gt 0) { [Array]::Copy($pduBytes, $pos, $ud, 0, $udlBytes) }

        # Parse UDH
        $multipartInfo = $null
        $textSeptets = [int]$udl
        $bitOffset = 0
        if ($hasUdh) {
            if (-not $ud.Length) { $Script:LastParseError = 'UDHI set without user data'; return $null }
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
                if (($iei -eq 0x00 -and $iedLen -ne 3) -or ($iei -eq 0x08 -and $iedLen -ne 4)) {
                    $Script:LastParseError = 'invalid concatenation header length'; return $null
                }
                if ($iei -in 0x00, 0x08 -and $multipartInfo) {
                    $Script:LastParseError = 'multiple concatenation headers'; return $null
                }
                if ($iei -eq 0x00) {
                    $multipartInfo = @{ Ref = [int]$udhData[$i]; Total = [int]$udhData[$i + 1]; Part = [int]$udhData[$i + 2]; Type = "8bit" }
                } elseif ($iei -eq 0x08) {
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

        # Keep split UTF-16 code units as numbers, so JSON never contains an isolated surrogate.
        $edge = @{}
        # Decode User Data based on DCS
        if ($isUcs2) {
            if ($ud.Length % 2) { $Script:LastParseError = 'odd UCS2 user data length'; return $null }
            if ($multipartInfo -and $ud.Length) {
                if ($multipartInfo.Part -gt 1 -and $ud[0] -in (0xDC..0xDF)) {
                    $edge.Low = 256 * $ud[0] + $ud[1]
                    $ud[0] = 0xff; $ud[1] = 0xfd
                }
                if ($multipartInfo.Part -lt $multipartInfo.Total -and $ud[-2] -in (0xD8..0xDB)) {
                    $edge.High = 256 * $ud[-2] + $ud[-1]
                    $ud[-2] = 0xff; $ud[-1] = 0xfd
                }
            }
            try { $decodedText = [Text.UnicodeEncoding]::new($true, $false, $true).GetString($ud) }
            catch { $Script:LastParseError = 'invalid UCS2 user data'; return $null }
        } elseif ($is7Bit) {
            $decodedText = Decode-7BitGSM $ud $textSeptets $bitOffset
        } else {
            $decodedText = [Text.Encoding]::ASCII.GetString($ud)
        }
        # Edges are not trimmed here: a space at the end of one part belongs between it and
        # the next. Messages are trimmed once whole (Process-SingleMessage, New-GroupMessage).
        $decodedText = $decodedText -replace '[\t\r\n]+', ' ' -replace '[\x00-\x1F\x7F-\x9F]', ''

        $message = @{
            Edge = $edge
            Index = $index
            Phone = $sender
            PhoneName = $phoneName
            Date = $date
            Time = $time
            Text = $decodedText
            Raw = $pdu
            Timestamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
            DateTime = $sctsTime
            SctsUtc = $sctsUtc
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
        if ($septets.Count -gt 0 -and $septets[$septets.Count - 1] -eq 0) {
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
    param([string]$kind, [int]$index, [string]$pdu, [string]$note = '', [string]$pass = '', $evidence = $null)
    try {
        Move-FullLog $journalPath
        $raw = if ($kind -in 'read', 'parse-failed', 'quarantined', 'truncated') { $pdu } else { '' }
        $detail = if ($evidence) { ConvertTo-Json -InputObject $evidence -Depth 7 -Compress } else { '' }
        $line = "{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}`t{8}`r`n" -f (Get-Date).ToUniversalTime().ToString('o'), $kind, $index,
                $Script:Version, $raw, ($note -replace '[\t\r\n]', ' '), $pass, $detail, (Get-PduKey $pdu)
        $bytes = [Text.Encoding]::UTF8.GetBytes($line)
        $file = [IO.File]::Open($journalPath, [IO.FileMode]::Append, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        try {
            $file.Write($bytes, 0, $bytes.Length)
            if ($kind -in 'read','quarantined') { $file.Flush($true) }
        } finally { $file.Dispose() }
        return $true
    } catch {
        Write-LogThrottled 'journal' "PDU JOURNAL WRITE FAILED ($journalPath): $_"
        return $false
    }
}

function ConvertTo-MultipartHistoryEvidence {
    param($data)
    if ($data.Ref -notmatch '^\d{1,5}$' -or $data.RefType -notin '8bit','16bit' -or
        $data.Part -notmatch '^\d{1,3}$' -or $data.Total -notmatch '^\d{1,3}$') { return $null }
    $candidates = foreach ($c in $data.Candidates) {
        if ($c.GroupKey -isnot [string] -or $c.GroupKey -notmatch '^[0-9a-f]{40}$' -or $c.Source -notin 'pending','flushed' -or
            $c.Reason -notin 'outside-scts-window','compatible','duplicate-part','same-text-other-time','occupied-by-other-text') { continue }
        [ordered]@{
            GroupKey=[string]$c.GroupKey; Source=[string]$c.Source; Reason=[string]$c.Reason
            SctsGapSeconds=$(if ($c.SctsGapSeconds -is [double] -or $c.SctsGapSeconds -is [long] -or $c.SctsGapSeconds -is [int]) { $c.SctsGapSeconds })
            OccupiedParts=@($c.OccupiedParts | Where-Object { $_ -is [string] -and $_ -match '^\d{1,3}$' })
            PduKeys=@($c.PduKeys | Where-Object { $_ -is [string] -and $_ -match '^[0-9a-f]{40}$' })
        }
    }
    return [ordered]@{
        Ref=[int]$data.Ref; RefType=[string]$data.RefType; Part=[int]$data.Part; Total=[int]$data.Total
        Ambiguous=$data.Ambiguous -eq $true
        SelectedGroup=$(if ($data.SelectedGroup -is [string] -and $data.SelectedGroup -match '^[0-9a-f]{40}$') { [string]$data.SelectedGroup } else { '' })
        Candidates=@($candidates | Where-Object { $_ })
    }
}

function Get-PduHistory {
    param([string]$pduKey)
    $rows = [System.Collections.Generic.List[object]]::new()
    $confirmed = 'unknown'; $deleted = 'unknown'
    foreach ($segment in (Get-LogSegments $journalPath)) {
        $reader = [IO.StreamReader]::new((Open-SharedFile $segment))
        try { while ($null -ne ($line = $reader.ReadLine())) {
            $f = $line -split "`t", 9
            if ($f.Count -lt 5) { continue }
            $key = if ($f.Count -ge 9) { $f[8] } elseif ($f[4] -match '^(?:[0-9a-f]{2})+$') { Get-PduKey $f[4] }
            if ($key -ne $pduKey) { continue }
            $utc = [datetimeoffset]::MinValue; $index = 0
            if (-not [datetimeoffset]::TryParse($f[0], [ref]$utc) -or -not [int]::TryParse($f[2], [ref]$index)) { continue }
            $stage = $f[1]
            if ($stage -eq 'parse-failed' -and $f[5] -match '\bdeclared TPDU length\b') { $stage = 'truncated' }
            if ($stage -notin 'read','parse-failed','truncated','quarantined','reread','queued','multipart','state-saved','state-save-failed','delete-requested','deleted','delete-rejected','delete-unconfirmed') { continue }
            $pass = if ($f[6] -match '^[0-9a-f]{32}$') { $f[6] } else { '' }
            $reason = if ($stage -in 'parse-failed','quarantined') {
                switch -Regex ($f[5]) {
                    'SCTS' { 'invalid-scts'; break }
                    'header|part \d+ of' { 'invalid-header'; break }
                    'user data|UCS2' { 'invalid-user-data'; break }
                    'not SMS-DELIVER' { 'wrong-message-type'; break }
                    default { 'decode-failed' }
                }
            } elseif ($stage -eq 'truncated') { 'pdu-length-mismatch' }
            $row = [ordered]@{ Utc=$utc.UtcDateTime.ToString('o'); Pass=$pass; Stage=$stage; Index=$index; Reason=$reason }
            if ($stage -eq 'truncated' -and $f[5] -match '^PDU of (\d{1,9}) bytes, declared TPDU length (\d{1,10})(?:;|$)') {
                $row.PduBytes = [long]$Matches[1]; $row.DeclaredTpduBytes = [long]$Matches[2]
            }
            if ($f[7] -and $stage -eq 'read') {
                try { $row.Multipart = ConvertTo-MultipartHistoryEvidence ($f[7] | ConvertFrom-Json -ErrorAction Stop) } catch { }
            }
            $rows.Add($row)
            if ($stage -in 'read','quarantined','state-saved','deleted') { $confirmed = $stage }
            if ($stage -in 'delete-requested','delete-unconfirmed') { $deleted = 'unknown' }
            if ($stage -eq 'delete-rejected') { $deleted = 'rejected' }
            if ($stage -eq 'deleted') { $deleted = 'confirmed' }
        } } finally { $reader.Dispose() }
    }
    return @{ Observations=$rows.ToArray(); LastConfirmedStage=$confirmed; LastDeleteResult=$deleted }
}

function Flush-PendingJournal {
    if (-not $Script:PendingJournal.Count) { return }
    $before = $Script:PendingJournal.Count
    foreach ($k in @($Script:PendingJournal.Keys)) {
        $entry = $Script:PendingJournal[$k]
        if (-not (Write-PduJournal 'read' $entry.Index $entry.Pdu 'retried from parts.json' $entry.Pass $entry.Evidence)) { break }
        if ($entry.Stage -in 'queued','multipart') { [void](Write-PduJournal $entry.Stage $entry.Index $entry.Pdu '' $entry.Pass) }
        [void](Write-PduJournal 'state-saved' $entry.Index $entry.Pdu '' $entry.Pass)
        $Script:PendingJournal.Remove($k)
    }
    if ($Script:PendingJournal.Count -ne $before) { $Script:StateDirty = $true; [void](Save-Parts) }
}

# ── Multipart ────────────────────────────────────────────────────────────────

function Get-MessageTime {
    # Timeline comparisons use one UTC instant. Existing stored messages have no zone;
    # their archive wall time retains the old host-local interpretation.
    param([hashtable]$m)
    try {
        if ($m.SctsUtc) {
            if ($m.SctsUtc -is [datetime]) { return $m.SctsUtc.ToUniversalTime() }
            return [datetime]::Parse([string]$m.SctsUtc, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)
        }
        return [datetime]::ParseExact("$($m.Date) $($m.Time)", 'yyyy.MM.dd HH:mm:ss', $null).ToUniversalTime()
    } catch { return $null }
}

function Test-SameMultipart {
    # A group the part may belong to: same sender, reference (and its 8/16-bit kind) and total.
    param([hashtable]$group, [hashtable]$message)
    $mp = $message.MultipartInfo
    return $group.Phone -ceq $message.Phone -and $group.PhoneName -ceq $message.PhoneName -and [int]$group.Ref -eq [int]$mp.Ref -and
           [int]$group.TotalParts -eq [int]$mp.Total -and
           (-not $group.RefType -or -not $mp.Type -or $group.RefType -eq $mp.Type)
}

function Find-MultipartCandidates {
    # Assess pending and already flushed groups together before deciding that a part can
    # complete an operation. A nearest time orders candidates but cannot settle ambiguity.
    param([hashtable]$message)
    $partKey = [string]$message.MultipartInfo.Part
    $t = Get-MessageTime $message
    $key = if ($message.Raw) { Get-PduKey $message.Raw }
    foreach ($source in 'pending', 'flushed') {
        $groups = if ($source -eq 'pending') { $Script:PendingMessages } else { $Script:FlushedGroups }
        foreach ($id in $groups.Keys) {
            $g = $groups[$id]
            if (-not (Test-SameMultipart $g $message)) { continue }
            $gt = Get-MessageTime $g
            $gap = if ($t -and $gt) { [Math]::Abs(($t - $gt).TotalSeconds) } else { $null }
            $reason = if ($null -ne $gap -and $gap -gt $Script:GroupWindowMinutes * 60) { 'outside-scts-window' }
            elseif (-not $g.ReceivedParts.ContainsKey($partKey)) { 'compatible' }
            elseif ($g.ReceivedParts[$partKey] -ceq $message.Text -and
                (-not $g.Edges -or ($g.Edges[$partKey].High -eq $message.Edge.High -and $g.Edges[$partKey].Low -eq $message.Edge.Low))) {
                if (($key -and $g.PduKeys -and $g.PduKeys.ContainsKey($key)) -or $gap -eq 0) { 'duplicate-part' }
                else { 'same-text-other-time' }
            } else { 'occupied-by-other-text' }
            [pscustomobject]@{ Id=$id; Group=$g; Source=$source; Gap=$gap; Reason=$reason }
        }
    }
}

function New-GroupMessage {
    # A multipart group as a message: whole when every part came; otherwise with
    # [MISSING PART n] markers and the INCOMPLETE label, which CRM never takes for a payment.
    # Parts of a clashing group are joined unchecked and marked INCOMPLETE as well.
    param([hashtable]$g, [bool]$incomplete)
    $text = ''
    $high = $null
    for ($p = 1; $p -le $g.TotalParts; $p++) {
        $k = [string]$p
        $edge = if ($g.Edges) { $g.Edges[$k] }
        $piece = if ($g.ReceivedParts.ContainsKey($k)) { $g.ReceivedParts[$k] } else { "[MISSING PART $p]" }
        if ($high -and $edge.Low) {
            $text = $text.Substring(0, $text.Length - 1) + [char]$high + [char]$edge.Low
            $piece = $piece.Substring(1)
        } elseif ($high -or $edge.Low) { $incomplete = $true }
        $text += $piece
        $high = $edge.High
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
        Phone = $g.Phone; PhoneName = $g.PhoneName; Date = $g.Date; Time = $g.Time; SctsUtc = $g.SctsUtc; Text = $text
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
    $candidates = @(Find-MultipartCandidates $message | Sort-Object @{Expression={ if ($null -eq $_.Gap) { [double]::MaxValue } else { $_.Gap } }}, Source, Id)
    $fits = @($candidates | Where-Object Reason -eq 'compatible')
    $clashes = @($candidates | Where-Object Reason -in 'occupied-by-other-text','same-text-other-time')
    $duplicates = @($candidates | Where-Object Reason -eq 'duplicate-part')
    $selected = $fits | Select-Object -First 1
    $conflict = $fits.Count -gt 1 -or $clashes.Count -gt 0
    $message.MultipartEvidence = [ordered]@{
        Ref=$mp.Ref; RefType=$mp.Type; Part=$mp.Part; Total=$mp.Total; Ambiguous=($conflict -and -not $duplicates.Count)
        SelectedGroup=$(if ($selected -and -not $duplicates.Count) { Get-PduKey $selected.Id } else { '' })
        Candidates=@($candidates | ForEach-Object {
            [ordered]@{ GroupKey=(Get-PduKey $_.Id); Source=$_.Source; SctsGapSeconds=$_.Gap; Reason=$_.Reason
                OccupiedParts=@($_.Group.ReceivedParts.Keys | Sort-Object); PduKeys=@($_.Group.PduKeys.Keys | Sort-Object) }
        })
    }
    if ($duplicates.Count) { return $null }
    if ($conflict) { foreach ($candidate in @($fits) + @($clashes)) { $candidate.Group.Conflict = $true } }
    $id = $selected.Id
    if ($selected.Source -eq 'flushed') {
        $group = $selected.Group
        $Script:FlushedGroups.Remove($id)
        $group.Restoring = $true
        $group.Timestamp = Get-Stamp
        $Script:PendingMessages[$id] = $group
        Write-LogFile "[$(Get-Date -Format 'u')] MULTIPART LATE PART $partKey/$($group.TotalParts) of $id, sent incomplete before"
    }
    if (-not $id) {
        $id = "$($message.Phone)_$($mp.Ref)_$(New-ShortId)"
        $Script:PendingMessages[$id] = @{
            Phone = $message.Phone; PhoneName = $message.PhoneName; Date = $message.Date; Time = $message.Time; SctsUtc = $message.SctsUtc
            Ref = [int]$mp.Ref; RefType = $mp.Type; TotalParts = [int]$mp.Total
            ReceivedParts = @{}; OriginalIndices = @(); Timestamp = Get-Stamp; LastUpdated = ''
            Conflict = $conflict; Restoring = $false
        }
        if ($conflict) {
            Write-LogFile "[$(Get-Date -Format 'u')] MULTIPART CONFLICT: another text for part $partKey of $($message.Phone) ref $($mp.Ref) - kept as a separate group $id"
        }
    } elseif ($conflict) {
        Write-LogFile "[$(Get-Date -Format 'u')] MULTIPART CONFLICT: part $partKey of $($message.Phone) ref $($mp.Ref) has competing groups, joined to $id with a conflict marker"
    }

    $pending = $Script:PendingMessages[$id]
    if ($pending.PduKeys -isnot [hashtable]) { $pending.PduKeys = @{} }
    if ($message.Raw) { $pending.PduKeys[(Get-PduKey $message.Raw)] = $true }
    if ($message.Edge.Count) {
        if (-not $pending.Edges) { $pending.Edges = @{} }
        $pending.Edges[$partKey] = $message.Edge
    }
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
        SctsUtc = $message.SctsUtc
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

function Get-OverdueMultipart {
    # Groups waiting longer than MaxWaitTime go out with what they have; the group itself is
    # kept in FlushedGroups for a day, so that a part coming later restores it. The caller puts
    # the messages into the outbox before Save-Parts: a crash in between leaves on disk either
    # the group or its message, never neither.
    $currentTime = Get-Date
    foreach ($messageId in @($Script:PendingMessages.Keys)) {
        $pending = $Script:PendingMessages[$messageId]
        $started = ConvertFrom-Stamp $pending.Timestamp
        if ($started -and ($currentTime - $started).TotalSeconds -lt $Script:MaxWaitTime) { continue }
        $messageId
    }
}

function Process-IncompleteMultipart {
    param([string[]]$ids = @(Get-OverdueMultipart))
    $incomplete = [System.Collections.ArrayList]@()
    $currentTime = Get-Date
    foreach ($messageId in $ids) {
        $pending = $Script:PendingMessages[$messageId]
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
    param([hashtable]$seen)
    $currentTime = Get-Date
    # An old hash may still name an SMS on the SIM after an outage. Only a complete,
    # non-truncated list authorises aging hashes for absent messages.
    if ($null -ne $seen) {
        foreach ($pduKey in @($Script:ProcessedPdus.Keys)) {
            if ($seen.ContainsKey($pduKey)) { continue }
            $at = ConvertFrom-Stamp $Script:ProcessedPdus[$pduKey]
            if (-not $at -or ($currentTime - $at).TotalHours -gt $Script:PduMemoryHours) { $Script:ProcessedPdus.Remove($pduKey); $Script:StateDirty = $true }
        }
    }
    foreach ($id in @($Script:FlushedGroups.Keys)) {
        $at = ConvertFrom-Stamp $Script:FlushedGroups[$id].FlushedAt
        if (-not $at -or ($currentTime - $at).TotalHours -gt $Script:FlushedGroupHours) { $Script:FlushedGroups.Remove($id); $Script:StateDirty = $true }
    }
    # Undelivered jobs have no age/count expiry: retry-notify must retain every channel.
}

# ── State (check\parts.json) ─────────────────────────────────────────────────

function Get-StoredFailure {
    param([hashtable]$job)
    if ($job.SummaryOnly -or $job.Email.State -in 'pending','failed','partial' -or
        $job.Telegram.State -in 'pending','failed','partial') { return $job }
    # Keep the per-job counts and evidence used by preview/audit, without the expired code.
    $receipt = Get-DeliveryReceipt $job
    $receipt.Telegram.Chunks = @()
    $receipt.Email.Attempts = $job.Email.Attempts
    $receipt.Telegram.Attempts = $job.Telegram.Attempts
    return @{ Id=$job.Id; Created=$job.Created; FailedAt=$job.FailedAt; SummaryOnly=$true
        EventIds=$receipt.EventIds; Email=$receipt.Email; Telegram=$receipt.Telegram }
}

function Get-StateObject {
    return @{
        PendingMessages = $Script:PendingMessages
        FlushedGroups = $Script:FlushedGroups
        Outbox = @($Script:Outbox)
        Notifications = @($Script:Notifications)
        FailedNotifications = @(foreach ($job in $Script:FailedNotifications) { Get-StoredFailure $job })
        NotificationHistory = @($Script:NotificationHistory)
        PendingJournal = $Script:PendingJournal
        ProcessedPdus = $Script:ProcessedPdus
        ParseFailures = $Script:ParseFailures
        BankStats = $Script:BankStats
        ModemTopology = $Script:ModemTopology
        Marks = $Script:Marks
        LastUpdate = Get-Stamp
    }
}

function Export-State {
    return (ConvertTo-Json -InputObject (Get-StateObject) -Depth 12 -Compress)
}

function ConvertTo-Groups {
    # Multipart groups from parts.json. Groups saved before 2026-10-21 are keyed
    # "<phone>_<ref>" and carry no Ref: it is taken from the key.
    param($data)
    $groups = @{}
    foreach ($id in @($data.Keys)) {
        $g = $data[$id]
        if ($g -isnot [hashtable] -or $g.ReceivedParts -isnot [hashtable] -or
            $g.TotalParts -isnot [int] -or $g.TotalParts -lt 1 -or $g.TotalParts -gt 255 -or
            -not (ConvertFrom-Stamp $g.Timestamp)) { throw 'invalid multipart group' }
        foreach ($field in 'Phone', 'PhoneName', 'Date', 'Time', 'LastUpdated') {
            if ($g[$field] -isnot [string] -or -not $g[$field]) { throw "invalid multipart group field $field" }
        }
        Assert-SmsTime $g
        if ($g.ContainsKey('Edges')) {
            if ($g.Edges -isnot [hashtable]) { throw 'invalid multipart edges' }
            foreach ($k in $g.Edges.Keys) {
                $edge = $g.Edges[$k]
                if ($edge -isnot [hashtable] -or -not $g.ReceivedParts[$k] -or
                    ($edge.High -and ($edge.High -isnot [int] -or $edge.High -lt 0xd800 -or $edge.High -gt 0xdbff -or [int]$k -ge $g.TotalParts)) -or
                    ($edge.Low -and ($edge.Low -isnot [int] -or $edge.Low -lt 0xdc00 -or $edge.Low -gt 0xdfff -or [int]$k -le 1))) { throw 'invalid multipart edge' }
            }
        }
        foreach ($part in $g.ReceivedParts.Keys) {
            $number = 0
            if (-not [int]::TryParse($part, [ref]$number) -or $number -lt 1 -or $number -gt $g.TotalParts -or
                [string]$number -ne $part -or $g.ReceivedParts[$part] -isnot [string]) { throw 'invalid multipart part' }
        }
        if (-not $g.ReceivedParts.Count) { throw 'multipart group has no saved parts' }
        if (-not $g.ContainsKey('Ref')) {
            if ($id -notmatch '_(\d{1,5})$') { throw 'invalid legacy multipart reference' }
            $g.Ref = [int]$Matches[1]
            $g.RefType = $null; $g.Conflict = $false; $g.Restoring = $false
        }
        if ($g.Ref -isnot [int] -or $g.Ref -lt 0 -or $g.Ref -gt 65535) { throw 'invalid multipart reference' }
        foreach ($field in 'PduKeys', 'PartEvidence') {
            if ($g.ContainsKey($field) -and $g[$field] -isnot [hashtable]) { throw "invalid multipart group field $field" }
        }
        if ($g.ContainsKey('OriginalIndices') -and $null -ne $g.OriginalIndices -and
            $g.OriginalIndices -isnot [collections.IList]) { throw 'invalid multipart indices' }
        $g.OriginalIndices = @($g.OriginalIndices | Where-Object { $null -ne $_ })
        $groups[$id] = $g
    }
    return $groups
}

function Assert-SmsTime {
    param($message)
    $dt = [datetime]::MinValue
    if (-not [datetime]::TryParseExact("$($message.Date) $($message.Time)", 'yyyy.MM.dd HH:mm:ss',
        [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$dt)) { throw 'invalid SMS date/time' }
}

function Assert-StateMessage {
    param($message)
    if ($message -isnot [hashtable]) { throw 'invalid saved message' }
    Assert-SmsTime $message
    foreach ($field in 'PhoneName', 'Date', 'Time', 'Text', 'Note') {
        if ($message[$field] -isnot [string]) { throw "invalid saved message field $field" }
    }
}

function Assert-NotificationJob {
    param($job)
    if ($job -isnot [hashtable] -or $job.Id -isnot [string] -or -not $job.Id -or
        -not (ConvertFrom-Stamp $job.Created)) { throw 'invalid notification job' }
    if ($job.SummaryOnly) {
        if ($job.SummaryOnly -isnot [bool] -or $job.EventIds -isnot [collections.IList] -or
            $job.Email.State -notin 'off','sent','expired','declined' -or $job.Telegram.State -notin 'off','sent','expired','declined') {
            throw 'invalid notification summary'
        }
    } elseif ($job.Messages -isnot [collections.IList] -or -not $job.Messages.Count) {
        throw 'invalid notification job'
    }
    foreach ($message in $job.Messages) { Assert-StateMessage $message }
    foreach ($key in 'Email', 'Telegram') {
        $ch = $job[$key]
        if ($ch -isnot [hashtable] -or $ch.State -notin 'off', 'pending', 'sent', 'failed', 'partial', 'expired', 'declined' -or
            $ch.Attempts -isnot [int] -or $ch.Attempts -lt 0) { throw "invalid notification channel $key" }
    }
    if ($job.Telegram.Chunks -isnot [collections.IList]) { throw 'invalid Telegram chunks' }
    foreach ($chunk in $job.Telegram.Chunks) {
        if ($chunk -isnot [hashtable] -or $chunk.Text -isnot [string] -or $chunk.Sent -isnot [bool]) { throw 'invalid Telegram chunk' }
    }
    if ($job.Telegram.State -in 'pending', 'failed', 'partial' -and -not $job.Telegram.Chunks.Count) { throw 'missing Telegram chunks' }
}

function Assert-DeliveryReceipt {
    param($receipt)
    if ($receipt -isnot [hashtable] -or $receipt.JobId -notmatch '^[\w-]{1,128}$' -or
        -not (ConvertFrom-Stamp $receipt.Created) -or $receipt.EventIds -isnot [collections.IList] -or
        -not $receipt.EventIds.Count) { throw 'invalid delivery receipt' }
    foreach ($id in $receipt.EventIds) { if ($id -isnot [string] -or $id -notmatch '^[\w-]{1,128}$') { throw 'invalid receipt event ID' } }
    foreach ($key in 'Email','Telegram') {
        $channel = $receipt[$key]
        if ($channel -isnot [hashtable] -or $channel.State -notin 'off','pending','sent','failed','partial','expired','declined' -or
            $channel.Outcome -notin 'disabled','confirmed','unknown','queued','expired','declined') { throw 'invalid receipt channel' }
        foreach ($field in 'AttemptedAtUtc','ConfirmedAtUtc','ExpiredAtUtc','DeclinedOn') {
            $stamp = [datetimeoffset]::MinValue
            if ($channel[$field] -and (-not [datetimeoffset]::TryParse([string]$channel[$field], [ref]$stamp))) { throw 'invalid receipt timestamp' }
        }
    }
    foreach ($field in 'ConfirmedChunks','TotalChunks') {
        if ($receipt.Telegram[$field] -isnot [int] -or $receipt.Telegram[$field] -lt 0) { throw 'invalid receipt chunk count' }
    }
}

function ConvertFrom-GatewayState {
    param([string]$json, [string]$name = 'parts.json')
    $data = ConvertFrom-GatewayJson $json $name
    try {
        # Pre-outbox releases always wrote PendingMessages and LastUpdate.
        if ($data.PendingMessages -isnot [hashtable] -or -not (ConvertFrom-Stamp $data.LastUpdate)) {
            throw 'missing state fields PendingMessages or LastUpdate'
        }
        $deliveryFields = 'FlushedGroups', 'Outbox', 'Notifications', 'FailedNotifications', 'ParseFailures', 'BankStats', 'Marks'
        if (@($deliveryFields | Where-Object { $data.ContainsKey($_) }).Count) {
            foreach ($field in $deliveryFields + 'ProcessedPdus') {
                if (-not $data.ContainsKey($field)) { throw "missing state field $field" }
            }
        }
        foreach ($field in 'FlushedGroups', 'ProcessedPdus', 'ParseFailures', 'BankStats', 'Marks', 'PendingJournal') {
            if ($data.ContainsKey($field) -and $data[$field] -isnot [hashtable]) { throw "invalid state field $field" }
            if (-not $data.ContainsKey($field)) { $data[$field] = @{} }
        }
        foreach ($field in 'Outbox', 'Notifications', 'FailedNotifications', 'NotificationHistory') {
            if ($data.ContainsKey($field) -and $data[$field] -isnot [collections.IList]) { throw "invalid state field $field" }
            if (-not $data.ContainsKey($field)) { $data[$field] = New-ObjectList @() }
        }
        if ($data.Marks.ContainsKey('HtmlGaveUp') -and $data.Marks.HtmlGaveUp -isnot [hashtable]) { throw 'invalid HTML marks' }
        $data.PendingMessages = ConvertTo-Groups $data.PendingMessages
        $data.FlushedGroups = ConvertTo-Groups $data.FlushedGroups
        if ($null -ne $data.ModemTopology -and -not (Test-ModemTopology $data.ModemTopology)) { throw 'invalid modem topology' }
        foreach ($stamp in $data.ProcessedPdus.Values) {
            if ($stamp -isnot [string] -or -not (ConvertFrom-Stamp $stamp)) { throw 'invalid processed PDU stamp' }
        }
        foreach ($item in $data.PendingJournal.Values) {
            if ($item -isnot [hashtable] -or $item.Pdu -isnot [string] -or $item.Pdu -notmatch '^(?:[0-9A-F]{2})+$' -or
                $item.Index -isnot [int] -or $item.Pass -isnot [string]) { throw 'invalid pending PDU journal record' }
        }
        foreach ($message in $data.Outbox) {
            Assert-StateMessage $message
            if (-not (ConvertFrom-Stamp $message.Created) -or $message.Id -isnot [string] -or -not $message.Id -or
                $message.Archived -isnot [bool] -or $message.HtmlDone -isnot [bool] -or $message.Queued -isnot [bool] -or
                $message.HtmlAttempts -isnot [int] -or $message.HtmlAttempts -lt 0) { throw 'invalid Outbox message state' }
        }
        if (@($data.Notifications | Where-Object SummaryOnly).Count) { throw 'active notification missing payload' }
        $ids = @{}
        foreach ($job in @($data.Notifications) + @($data.FailedNotifications)) {
            Assert-NotificationJob $job
            if ($ids.ContainsKey($job.Id)) { throw 'duplicate notification job ID' }
            $ids[$job.Id] = $true
            # The owner declined email for this old SMTP outage. Migrate each legacy job once;
            # new failures and the associated, already delivered Telegram channels are separate.
            $created = ConvertFrom-Stamp $job.Created
            if ($job.Email.State -in 'failed', 'pending' -and $job.Telegram.State -eq 'sent' -and
                $created -ge [datetime]'2026-11-02' -and $created -lt [datetime]'2026-11-14') {
                $job.Email.State = 'declined'
                $job.Email.DeclinedOn = '2026-11-22'
            }
        }
        foreach ($receipt in $data.NotificationHistory) { Assert-DeliveryReceipt $receipt }
    } catch {
        # Validation errors above use field names only. Do not forward parser or file content.
        throw "${name}: invalid gateway state"
    }
    return $data
}

function Read-GatewayStateFile {
    param([string]$path)
    return (ConvertFrom-GatewayState (Read-GatewayJsonText $path) ([IO.Path]::GetFileName($path)))
}

function Import-State {
    param([string]$json, [hashtable]$data)
    if (-not $data) { $data = ConvertFrom-GatewayState $json }
    $marks = @{ LastSmsAt = ''; LastQuarantineAt = ''; HtmlGaveUp = @{} }
    foreach ($k in $data.Marks.Keys) { $marks[$k] = $data.Marks[$k] }
    $Script:PendingMessages = $data.PendingMessages
    $Script:FlushedGroups = $data.FlushedGroups
    $Script:Outbox = New-ObjectList $data.Outbox
    $Script:Notifications = New-ObjectList $data.Notifications
    $Script:FailedNotifications = New-ObjectList $data.FailedNotifications
    $Script:NotificationHistory = New-ObjectList $data.NotificationHistory
    $Script:PendingJournal = $data.PendingJournal
    # Restore taken PDUs so a restart does not take again what is still on the SIM after a
    # failed AT+CMGD.
    $Script:ProcessedPdus = if ($data.ProcessedPdus -is [hashtable]) { $data.ProcessedPdus } else { @{} }
    $Script:ParseFailures = if ($data.ParseFailures -is [hashtable]) { $data.ParseFailures } else { @{} }
    $Script:BankStats = if ($data.BankStats -is [hashtable]) { $data.BankStats } else { @{} }
    $Script:ModemTopology = if ($data.ModemTopology -is [hashtable]) { $data.ModemTopology } else { $null }
    if ($marks.HtmlGaveUpAt -and $marks.HtmlGaveUpBank) { $marks.HtmlGaveUp[$marks.HtmlGaveUpBank] = $marks.HtmlGaveUpAt }
    $marks.Remove('HtmlGaveUpAt'); $marks.Remove('HtmlGaveUpBank')
    $Script:Marks = $marks
}

function Save-Parts {
    # parts.json holds every SMS read off the SIM and not yet delivered (pending parts and the
    # outbox) plus the hashes of the PDUs taken. Written aside, flushed and swapped in one step
    # (Write-FileAtomic); the previous version stays as parts.json.bak. True only when the
    # new state is on disk: the main loop deletes SMS from the SIM on that alone.
    if ($Script:StateLoadBlocked) { return $false }
    try {
        $backup = if ($Script:StateUsingBackup) { '' } else { "$pendingPath.bak" }
        Write-FileAtomic $pendingPath (Export-State) ([System.Text.UTF8Encoding]::new($true)) $backup
        $Script:StateUsingBackup = $false
        $Script:StateDirty = $false
        $Script:Health.StateError = ''
        return $true
    } catch {
        Write-Host "Error saving parts: $_"
        $Script:StateDirty = $true
        $Script:Health.StateError = "$_"
        $Script:Health.StateErrorAt = Get-Stamp
        Write-LogThrottled 'state' "STATE SAVE FAILED ($pendingPath): $_"
        return $false
    }
}

function Load-Parts {
    # The state from parts.json, or from its previous version when the file does not read.
    # Neither reads: preserve both sources and block intake/saves until state is recovered.
    param([switch]$Inspect)
    $hadState = $false
    $preservationFailed = $false
    $Script:StateUsingBackup = $false
    foreach ($path in $pendingPath, "$pendingPath.bak") {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $hadState = $true
        try {
            Import-State -data (Read-GatewayStateFile $path)
            $Script:StateLoadBlocked = $preservationFailed
            if ($path -ne $pendingPath) {
                $Script:StateUsingBackup = $true
                $Script:Marks.StateRecovery = 'восстановлена предыдущая версия parts.json; требуется сверка с PDU-журналом'
                if ($preservationFailed) { $Script:Marks.StateRecovery += '; повреждённый файл не удалось скопировать, сохранение остановлено' }
                if (-not $Inspect) { Write-LogFile "[$(Get-Date -Format 'u')] STATE LOADED FROM BACKUP $path" }
            }
            return $true
        } catch {
            Write-Host "Error loading $path : $_"
            if (-not $Inspect) {
                Write-LogFile "[$(Get-Date -Format 'u')] STATE LOAD FAILED ($path): $_"
                try {
                    Copy-Item -LiteralPath $path -Destination "$path.unreadable-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$(New-ShortId)" -ErrorAction Stop
                } catch {
                    $preservationFailed = $true
                    Write-LogFile "[$(Get-Date -Format 'u')] STATE COPY FAILED: could not preserve $([IO.Path]::GetFileName($path))"
                }
            }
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
    $text = $text -replace '(?i)\b(?:https?://|www\.)\S+', '<url>' -replace '\b(?=[\p{L}\d_-]*\d)(?=[\p{L}\d_-]*\p{L})[\p{L}\d_-]{6,}\b', '<code>'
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

function Get-NotificationChannels {
    param([hashtable]$settings)
    $port = 0
    $smtp = [bool]($settings.email -and $settings.mail_srv -and $settings.login -and $settings.pass -and
        [int]::TryParse([string]$settings.mail_port, [ref]$port) -and $port -ge 1 -and $port -le 65535)
    $telegram = [bool]($settings.telegram_bot_token -and $settings.telegram_bot_token -ne 'YOUR_BOT_TOKEN' -and
        $settings.telegram_chat_id -and $settings.telegram_chat_id -ne 'YOUR_CHAT_ID')
    return @{ Email = $smtp -and -not $settings.archive_only; Telegram = $telegram -and -not $settings.archive_only }
}

function Read-GatewayConfig {
    $settings = Read-GatewayJsonFile $configPath
    if ($settings.ContainsKey('archive_only') -and $settings.archive_only -isnot [bool]) { throw 'config.json: archive_only must be true or false' }
    if ($settings.modemFriendlyName -isnot [string] -or -not $settings.modemFriendlyName) { throw 'config.json: modemFriendlyName is required' }
    $port = 0
    if ($settings.ContainsKey('mail_port') -and $null -ne $settings.mail_port -and [string]$settings.mail_port -ne '' -and (-not [int]::TryParse([string]$settings.mail_port, [ref]$port) -or $port -lt 1 -or $port -gt 65535)) {
        throw 'config.json: invalid SMTP port'
    }
    if ($settings.ContainsKey('email') -and $null -ne $settings.email -and [string]$settings.email -ne '') {
        try {
            if ($settings.email -isnot [string]) { throw 'not a string' }
            [Net.Mail.MailAddressCollection]::new().Add($settings.email)
        } catch { throw 'config.json: invalid email address' }
    }
    if ($settings.ContainsKey('notification_rules') -and $null -eq $settings.notification_rules) { throw 'config.json: invalid notification_rules entry' }
    $channels = Get-NotificationChannels $settings
    if (-not $settings.archive_only -and -not $channels.Email -and -not $channels.Telegram) {
        throw 'config.json: configure SMTP or Telegram, or explicitly enable archive_only'
    }
    try { Assert-NotificationRules $settings.notification_rules }
    catch { throw 'config.json: invalid notification_rules entry' }
    return $settings
}

function Assert-NotificationRules {
    param($rules)
    if ($null -eq $rules) { return }  # older configs omit notification_rules
    if ($rules -isnot [collections.IList]) { throw 'notification_rules must be an array' }
    foreach ($rule in $rules) {
        if ($rule -isnot [hashtable] -or $rule.sender -isnot [string] -or -not $rule.sender.Trim() -or
            $rule.text_pattern -isnot [string] -or -not $rule.text_pattern.Trim() -or
            ($rule.ttl_seconds -isnot [int] -and $rule.ttl_seconds -isnot [long]) -or [int]$rule.ttl_seconds -le 0 -or
            ($rule.priority -isnot [int] -and $rule.priority -isnot [long]) -or [int]$rule.priority -lt 0) {
            throw 'invalid notification_rules entry'
        }
        [void][regex]::new([string]$rule.text_pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(100))
    }
}

function Get-NotificationPolicy {
    param([hashtable]$message)
    $rules = @($config.notification_rules | Where-Object { $_.sender -ceq $message.PhoneName })
    if (-not $rules.Count) { return $null }
    # Even an overly broad code rule must not expire money, unknown money formats or fragments.
    try {
        if ($message.IsIncomplete -or $message.Text -match 'INCOMPLETE|\[MISSING PART' -or (Test-FinancialText $message.Text)) { return $null }
        if ($Script:BankArchives.Contains([string]$message.PhoneName) -and (ConvertFrom-BankSms $message.PhoneName $message.Text)) { return $null }
        foreach ($rule in $rules) {
            $rx = [regex]::new([string]$rule.text_pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromMilliseconds(100))
            if ($rx.IsMatch($message.Text)) {
                if ([int]$rule.ttl_seconds -le 0) { throw 'notification rule ttl_seconds must be positive' }
                return @{ Priority=[int]$rule.priority; TtlSeconds=[int]$rule.ttl_seconds }
            }
        }
    } catch {
        Write-LogThrottled 'notification-policy' "NOTIFY POLICY: could not evaluate message $($message.Id); delivering without expiration"
    }
    return $null
}

function New-NotificationJob {
    # One email and one Telegram message (in chunks) for the messages of a sender, fixed when
    # the job is made: a retry sends the same text, and only what did not go through.
    param([string]$sender, [array]$messages, [hashtable]$policy)
    $items = @(foreach ($m in $messages) {
        @{ PhoneName = [string]$m.PhoneName; Date = [string]$m.Date; Time = [string]$m.Time
           Text = [string]$m.Text; Note = [string]$m.Note; EventId = [string]$m.EventId }
    })
    $tg = -not $config.archive_only -and (Test-TelegramConfigured)
    $chunks = @()
    if ($tg) { $chunks = @(foreach ($c in (Split-TelegramText (Format-TelegramText $items))) { @{ Text = $c; Sent = $false } }) }
    if (-not $PSBoundParameters.ContainsKey('policy') -and $messages.Count -eq 1) { $policy = Get-NotificationPolicy $messages[0] }
    $expires = ''
    if ($policy) {
        $received = ConvertFrom-Stamp $messages[0].Created
        if (-not $received) { $received = Get-Date }
        $received = $received.ToUniversalTime()
        $scts = Get-MessageTime $messages[0]
        if ($scts -and $scts.ToUniversalTime() -lt $received) { $received = $scts.ToUniversalTime() }
        $expires = $received.AddSeconds($policy.TtlSeconds).ToString('o')
    }
    return @{
        Id = New-ShortId; Sender = $sender; Created = Get-Stamp; Messages = $items
        Priority = $(if ($policy) { $policy.Priority } else { 0 })
        Email = @{ State = $(if (-not $config.archive_only -and $email -and $mail_srv) { 'pending' } else { 'off' }); Attempts = 0; NextAt = ''; LastError = ''; ExpiresAt=$expires }
        Telegram = @{ State = $(if ($tg) { 'pending' } else { 'off' }); Attempts = 0; NextAt = ''; LastError = ''; Chunks = $chunks; ExpiresAt=$expires }
    }
}

function Get-DeliveryReceipt {
    param([hashtable]$job)
    if ($job.SummaryOnly) {
        return @{ JobId=$job.Id; Created=$job.Created; EventIds=$job.EventIds; Email=$job.Email; Telegram=$job.Telegram }
    }
    $receipt = @{
        JobId = $job.Id; Created = $job.Created
        EventIds = @($job.Messages | ForEach-Object { $_.EventId } | Where-Object { $_ } | Select-Object -Unique)
    }
    foreach ($key in 'Email', 'Telegram') {
        $channel = $job[$key]
        $outcome = switch ($channel.State) {
            'sent' { 'confirmed' }
            'off' { 'disabled' }
            'expired' { 'expired' }
            'declined' { 'declined' }
            default {
                if ($channel.AttemptedAtUtc -or $channel.Attempts -or $channel.State -in 'failed', 'partial') { 'unknown' } else { 'queued' }
            }
        }
        $receipt[$key] = @{
            State = $channel.State; Outcome = $outcome; AttemptedAtUtc = $channel.AttemptedAtUtc
            ConfirmedAtUtc = $channel.ConfirmedAtUtc; ExpiredAtUtc = $channel.ExpiredAtUtc; DeclinedOn = $channel.DeclinedOn
        }
    }
    $receipt.Telegram.ConfirmedChunks = @($job.Telegram.Chunks | Where-Object { $_.Sent }).Count
    $receipt.Telegram.TotalChunks = @($job.Telegram.Chunks).Count
    return $receipt
}

function Save-DeliveryReceipt {
    param([hashtable]$job)
    $receipt = Get-DeliveryReceipt $job
    if (-not $receipt.EventIds.Count) { return }
    for ($i = $Script:NotificationHistory.Count - 1; $i -ge 0; $i--) {
        if ($Script:NotificationHistory[$i].JobId -eq $receipt.JobId) { $Script:NotificationHistory.RemoveAt($i); break }
    }
    $Script:NotificationHistory.Add($receipt)
    if ($Script:NotificationHistory.Count -gt $Script:NotificationHistoryLimit) { $Script:NotificationHistory.RemoveAt(0) }
}

function Get-DeliveryEvidence {
    param([hashtable]$message, [hashtable]$state)
    if (-not $message.EventId -or -not $state) { return }
    $seen = @{}
    foreach ($job in @(@($state.Notifications) + @($state.FailedNotifications) | Where-Object { $_ })) {
        if ($message.EventId -notin $job.EventIds -and $message.EventId -notin @($job.Messages | ForEach-Object { $_.EventId })) { continue }
        $seen[$job.Id] = $true
        Get-DeliveryReceipt $job
    }
    foreach ($receipt in $state.NotificationHistory) {
        if ($receipt.JobId -and -not $seen.ContainsKey($receipt.JobId) -and $message.EventId -in $receipt.EventIds) {
            # Only the receipt schema is public, even if the local state was edited by hand.
            $result = @{ JobId=$receipt.JobId; Created=$receipt.Created; EventIds=@($receipt.EventIds) }
            foreach ($key in 'Email', 'Telegram') {
                $result[$key] = @{}
                foreach ($field in 'State', 'Outcome', 'AttemptedAtUtc', 'ConfirmedAtUtc', 'ExpiredAtUtc', 'DeclinedOn', 'ConfirmedChunks', 'TotalChunks') {
                    if ($receipt[$key].ContainsKey($field)) { $result[$key][$field] = $receipt[$key][$field] }
                }
            }
            $result
        }
    }
}

function Test-Due {
    param([string]$at)
    if (-not $at) { return $true }
    $when = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($at, [string[]]@('o','yyyy-MM-ddTHH:mm:ss.FFFFFFFK'), [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind', [ref]$when)) {
        $when = ConvertFrom-Stamp $at  # legacy local time
    }
    return (-not $when) -or (Get-Date).ToUniversalTime() -ge $when.ToUniversalTime()
}

function Set-RetryState {
    # A failed attempt of a channel: next one after 1, 2, 4 ... 60 minutes; after
    # MaxNotifyAttempts the channel is failed (partial: some Telegram chunks got through).
    # A timed-out request may still have been delivered: a retry can repeat a notification.
    param([hashtable]$channel, [string]$err, [string]$what)
    $channel.LastError = $err
    $channel.LastErrorAt = Get-Stamp
    if ($Script:RetryAfterSec -gt 0 -and [int]$channel.RateLimits -lt $Script:MaxNotifyAttempts) {
        $channel.RateLimits = 1 + [int]$channel.RateLimits
        $channel.NextAt = (Get-Date).ToUniversalTime().AddSeconds($Script:RetryAfterSec).ToString('o')
        Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY RATE LIMITED: $what until $($channel.NextAt): $err"
        return
    }
    $channel.Attempts = 1 + [int]$channel.Attempts
    if ($channel.Attempts -ge $Script:MaxNotifyAttempts) {
        $sent = @($channel.Chunks | Where-Object { $_ -and $_.Sent }).Count
        $channel.State = if ($sent -gt 0) { 'partial' } else { 'failed' }
        Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY GAVE UP: $what after $($channel.Attempts) attempts ($($channel.State)): $err"
        return
    }
    $channel.NextAt = (Get-Date).ToUniversalTime().AddMinutes([Math]::Min([Math]::Pow(2, $channel.Attempts - 1), 60)).ToString('o')
    Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY FAILED: $what, attempt $($channel.Attempts)/$($Script:MaxNotifyAttempts), next at $($channel.NextAt): $err"
}

function Send-Notifications {
    param([datetime]$deadline)
    $changed = $false
    $jobs = @($Script:Notifications | Sort-Object @{Expression={ [int]$_.Priority }; Descending=$true},
        { $_.Created }, { $Script:Notifications.IndexOf($_) })
    $mailDue = $email -and $mail_srv -and @($jobs | Where-Object { $_.Email.State -eq 'pending' -and (Test-Due $_.Email.NextAt) }).Count
    foreach ($key in 'Telegram','Email') {
        $telegram = $key -eq 'Telegram'
        $enabled = if ($telegram) { Test-TelegramConfigured } else { $mailDue }
        $stop = $deadline
        if ($telegram -and $mailDue) {
            $reserve = [Math]::Min(30.0, ($deadline - (Get-Date)).TotalSeconds / 2)
            if ($reserve -ge 5) { $stop = $deadline.AddSeconds(-$reserve) }
        }
        foreach ($job in $jobs) {
            $channel = $job[$key]
            if ($channel.State -ne 'pending') { continue }
            if ($telegram -and $channel.Chunks.Count -and -not @($channel.Chunks | Where-Object { -not $_.Sent }).Count) {
                $channel.State = 'sent'; $changed = $true
                continue
            }
            if ($channel.ExpiresAt -and (Test-Due $channel.ExpiresAt)) {
                $channel.State = 'expired'
                $channel.ExpiredAtUtc = (Get-Date).ToUniversalTime().ToString('o')
                $changed = $true
                continue
            }
            if (-not $enabled -or -not (Test-Due $channel.NextAt)) { continue }
            $pieces = @($channel.Chunks | Where-Object { $_ -and -not $_.Sent })
            if (-not $telegram) { $pieces = @($job) }
            foreach ($piece in $pieces) {
                if (($stop - (Get-Date)).TotalSeconds -lt 5) { break }
                $old = $channel.AttemptedAtUtc
                $channel.AttemptedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
                if (-not (Save-Parts)) { $channel.AttemptedAtUtc = $old; return $changed }
                $left = ($stop - (Get-Date)).TotalMilliseconds
                $changed = $true
                if ($channel.ExpiresAt -and (Test-Due $channel.ExpiresAt)) {
                    $channel.AttemptedAtUtc = $old
                    $channel.State = 'expired'
                    $channel.ExpiredAtUtc = (Get-Date).ToUniversalTime().ToString('o')
                    break
                }
                if ($left -lt 5000) { $channel.AttemptedAtUtc = $old; [void](Save-Parts); break }
                $Script:RetryAfterSec = 0
                $Script:LastSendError = ''
                if ($telegram) {
                    $seconds = [int][Math]::Floor([Math]::Min([double]$Script:TelegramTimeoutSec, $left / 1000))
                    $ok = Send-TelegramChunk $piece.Text -timeoutSec $seconds
                } else {
                    $ms = [int][Math]::Floor([Math]::Min([double]$Script:SmtpTimeoutMs, $left))
                    $ok = Send-SmsEmail -messages $job.Messages -timeoutMs $ms
                }
                if (-not $ok) {
                    Set-RetryState $channel $Script:LastSendError "$key for $($job.Sender)"
                    # Don't spend the rest of the pass on the same failing transport.
                    $enabled = $false
                    break
                }
                $channel.LastError = ''; $channel.RateLimits = 0
                $Script:Health.LastNotifyAt = Get-Stamp
                if ($telegram) { $piece.Sent = $true }
                if (-not $telegram -or -not @($channel.Chunks | Where-Object { -not $_.Sent }).Count) {
                    $channel.State = 'sent'
                    $channel.ConfirmedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
                }
                if ($telegram -and $channel.Chunks.Count -gt 1 -and -not (Save-Parts)) { return $true }
            }
        }
    }
    $Script:Health.NotifyError = ''; $Script:Health.NotifyErrorAt = ''
    foreach ($job in $jobs) {
        foreach ($key in 'Email','Telegram') {
            $channel = $job[$key]
            if ($channel.State -eq 'pending' -and $channel.LastError) {
                $Script:Health.NotifyError = "$key $(Get-DeliveryErrorSummary $channel.LastError)"
                $Script:Health.NotifyErrorAt = $channel.LastErrorAt
            }
        }
        if ($job.Email.State -eq 'pending' -or $job.Telegram.State -eq 'pending') { continue }
        Save-DeliveryReceipt $job
        [void]$Script:Notifications.Remove($job)
        $changed = $true
        if ($job.Email.State -in 'failed','expired','declined' -or $job.Telegram.State -in 'failed','partial','expired','declined') {
            $job.FailedAt = Get-Stamp
            $Script:FailedNotifications.Add((Get-StoredFailure $job))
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
    $snapshot = if ($Script:Outbox.Count) { Export-State } else { $null }
    $queued = [ordered]@{}
    $policies = @{}
    $changed = $false
    $archiveOk = $true
    $canQueue = $config.archive_only -or ($email -and $mail_srv) -or (Test-TelegramConfigured)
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
                    if ($class -in 'operation', 'snapshot') {
                        $Script:Health.LastHtmlAt = Get-Stamp
                    }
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
                    $Script:Marks.HtmlGaveUp[$m.PhoneName] = Get-Stamp
                    Write-LogFile "[$(Get-Date -Format 'u')] HTML ARCHIVE GAVE UP for $($m.PhoneName) after $($m.HtmlAttempts) attempts: $_ | $($m.Date) $($m.Time) $($m.Text)"
                }
            }
        }
        if (-not $m.Queued -and $canQueue) {
            $policy = Get-NotificationPolicy $m
            $bucket = if ($policy) { "$($m.PhoneName)|$($m.Id)" } else { $m.PhoneName }
            if (-not $queued.Contains($bucket)) {
                $queued[$bucket] = [System.Collections.ArrayList]@()
                $policies[$bucket] = $policy
            }
            [void]$queued[$bucket].Add($m)
        }
    }
    if (-not @($Script:Outbox | Where-Object { -not $_.HtmlDone -and $_.HtmlAttempts -gt 0 }).Count) {
        $Script:Health.HtmlError = ''; $Script:Health.HtmlErrorAt = ''
    }
    foreach ($bucket in $queued.Keys) {
        $members = @($queued[$bucket])
        if (-not $config.archive_only) {
            try {
                $job = New-NotificationJob $members[0].PhoneName $members -policy $policies[$bucket]
                if ($job.Email.State -ne 'pending' -and $job.Telegram.State -ne 'pending') { continue }
                [void]$Script:Notifications.Add($job)
            } catch {
                Write-LogThrottled 'notification-job' "NOTIFY JOB FAILED: could not queue message $($members[0].Id)"
                continue
            }
        }
        foreach ($m in $members) { $m.Queued = $true }
        $changed = $true
    }
    foreach ($m in @($Script:Outbox)) {
        if ($m.Archived -and $m.HtmlDone -and $m.Queued) { [void]$Script:Outbox.Remove($m); $changed = $true }
    }
    if ($changed -and -not (Save-Parts)) { Import-State $snapshot; return }
    if (-not $config.archive_only -and $Script:Notifications.Count -gt 0 -and (Send-Notifications $deadline)) { [void](Save-Parts) }
}

function Get-RetryPlan {
    param($jobs, [string[]]$ids = @(), [string[]]$channels = @(), [hashtable]$available)
    foreach ($job in $jobs) {
        if ($ids.Count -and $job.Id -notin $ids) { continue }
        foreach ($key in 'Email', 'Telegram') {
            if ($channels.Count -and $key -notin $channels) { continue }
            $ch = $job[$key]
            $unsent = if ($key -eq 'Telegram') { @($ch.Chunks | Where-Object { -not $_.Sent }).Count } else { 1 }
            $reason = if ($ch.State -eq 'expired' -or ($ch.State -in 'failed', 'partial' -and $ch.ExpiresAt -and (Test-Due $ch.ExpiresAt))) { 'expired' }
                      elseif ($ch.State -notin 'failed', 'partial') { $ch.State }
                      elseif ($available -and -not $available[$key]) { 'channel-unavailable' }
                      elseif (-not $unsent) { 'sent' }
                      else { 'eligible' }
            [pscustomobject][ordered]@{
                JobId = $job.Id; Created = $job.Created; Channel = $key; State = $ch.State
                Reason = $reason; WouldSend = $(if ($reason -eq 'eligible') { $unsent } else { 0 })
            }
        }
    }
}

function Get-RetryPreview {
    param([string[]]$ids, [string[]]$channels)
    $state = $null
    $readErrors = @()
    foreach ($path in $pendingPath, "$pendingPath.bak") {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try {
            $state = Read-GatewayStateFile $path
            break
        } catch {
            $readErrors += $_.Exception.Message
        }
    }
    if (-not $state -and $readErrors.Count) {
        throw "cannot read saved notification state: $($readErrors -join '; ')"
    }
    $settings = if (Test-Path -LiteralPath $configPath -PathType Leaf) { Read-GatewayJsonFile $configPath } else { @{} }
    $available = Get-NotificationChannels $settings
    $plan = @(Get-RetryPlan $state.FailedNotifications $ids $channels $available)
    return [ordered]@{
        Source = $(if ($state) { [IO.Path]::GetFileName($path) } else { 'no saved state' })
        Email = [int](($plan | Where-Object Channel -eq 'Email' | Measure-Object -Property WouldSend -Sum).Sum)
        TelegramChunks = [int](($plan | Where-Object Channel -eq 'Telegram' | Measure-Object -Property WouldSend -Sum).Sum)
        MissingJobIds = @($ids | Where-Object { $_ -notin $state.FailedNotifications.Id })
        Jobs = $plan
    }
}

function New-RetryRequest {
    param([string[]]$ids, [string[]]$channels, [bool]$apply)
    $preview = Get-RetryPreview $ids $channels
    $eligible = @($preview.Jobs | Where-Object Reason -eq 'eligible')
    $selected = @($eligible | Select-Object -ExpandProperty JobId -Unique)
    $preview.Queued = $false
    if (-not $apply -and -not $ids.Count -and -not $channels.Count) { return $preview }
    if ($preview.MissingJobIds.Count -or @($ids | Where-Object { $_ -notin $selected }).Count -or
        @($channels | Where-Object { $_ -notin $eligible.Channel }).Count -or -not $eligible.Count) {
        throw 'selection includes missing or ineligible jobs/channels, or no eligible deliveries'
    }
    if ($apply) {
        if ($preview.Source -ne 'parts.json') { throw 'cannot queue a retry from backup' }
        [void](Read-GatewayConfig)
        $request = @{ JobIds=$selected; Channels=@($eligible | Select-Object -ExpandProperty Channel -Unique) }
        Write-FileAtomic $retryFlagPath ($request | ConvertTo-Json -Compress) ([Text.UTF8Encoding]::new($false)) -CreateOnly
        $preview.Queued = $true
    }
    return $preview
}

function Invoke-RetryRequest {
    if (-not (Test-Path -LiteralPath $retryFlagPath)) { $Script:Health.RetryError = ''; return }
    try {
        $request = @{}
        $json = Read-GatewayJsonText $retryFlagPath
        $file = [IO.FileInfo]::new($retryFlagPath)
        $requestId = Get-PduKey "$($file.CreationTimeUtc.Ticks)|$($file.LastWriteTimeUtc.Ticks)|$json"
        $processed = $Script:Marks.RetryProcessed -eq $requestId
        if ($json.Trim()) {
            $request = ConvertFrom-GatewayJson $json 'retry-notify'
            if (-not $request.Count) { throw 'empty retry-notify selection' }
        }
        foreach ($key in $request.Keys) {
            if ($key -notin 'JobIds', 'Channels' -or $request[$key] -isnot [collections.IList] -or -not $request[$key].Count) {
                throw 'invalid retry-notify selection'
            }
            foreach ($value in $request[$key]) {
                if ($value -isnot [string] -or -not $value -or ($key -eq 'Channels' -and $value -notin 'Email', 'Telegram')) {
                    throw 'invalid retry-notify selection'
                }
            }
        }
    } catch {
        $Script:Health.RetryError = 'invalid check\retry-notify selection'
        Write-LogThrottled 'retry-request' 'NOTIFY RETRY: invalid check\retry-notify selection'
        return
    }
    $available = if ($config) { Get-NotificationChannels $config } else { $null }
    $plan = @(Get-RetryPlan $Script:FailedNotifications @($request.JobIds | Where-Object { $_ }) @($request.Channels | Where-Object { $_ }) $available |
        Where-Object Reason -eq 'eligible')
    $n = 0
    if (-not $processed -and $plan.Count) {
        $snapshot = Export-State
        $Script:Marks.RetryProcessed = $requestId
        $selected = @{}
        foreach ($row in $plan) { $selected[$row.JobId] = @($selected[$row.JobId] | Where-Object { $_ }) + $row.Channel }
        foreach ($job in @($Script:FailedNotifications)) {
            if (-not $selected.ContainsKey($job.Id)) { continue }
            foreach ($key in $selected[$job.Id]) {
                $ch = $job[$key]
                $ch.State = 'pending'; $ch.Attempts = 0; $ch.NextAt = ''; $ch.RateLimits = 0; $ch.LastError = ''
            }
            [void]$Script:Notifications.Add($job)
            [void]$Script:FailedNotifications.Remove($job)
            $n++
        }
        if (-not (Save-Parts)) { Import-State $snapshot; return }
    }
    if (-not $processed -and -not $plan.Count) {
        $Script:Marks.RetryProcessed = $requestId
        if (-not (Save-Parts)) { $Script:Marks.Remove('RetryProcessed'); return }
    }
    if (-not $processed) { Write-LogFile "[$(Get-Date -Format 'u')] NOTIFY RETRY requested: $n job(s) queued again" }
    try {
        Remove-Item -LiteralPath $retryFlagPath -Force -ErrorAction Stop
        $Script:Health.RetryError = ''
    } catch {
        $Script:Health.RetryError = 'cannot remove processed check\retry-notify'
        Write-LogThrottled 'retry-delete' "NOTIFY RETRY: $($Script:Health.RetryError)"
    }
}

function Get-MailFrom {
    # The sender of the notification email: the SMS sender's name as the display name, the
    # address part kept to what an address allows. "Alfa-Bank" stays Alfa-Bank@sms.example.invalid
    # (mail rules may match it); "Some Sender" becomes Some_Sender@sms.example.invalid instead of an
    # invalid address that failed every email of that sender.
    param([string]$sender)
    $local = ($sender -replace '[^A-Za-z0-9+_-]', '_').Trim('_')
    if ($local.Length -gt 64) { $local = $local.Substring(0, 64).Trim('_') }
    if (-not $local) { $local = 'sms' }
    return New-Object System.Net.Mail.MailAddress("$local@$Script:SenderDomain", $sender)
}

function Protect-SendError {
    param([string]$text)
    $text = $text -replace '(?i)/bot[^/\s]+/', '/bot<token>/'
    foreach ($secret in $tg_token, $login, $pass) {
        if ($secret) {
            $text = $text.Replace([string]$secret, '<redacted>')
            $text = $text -replace [regex]::Escape([Uri]::EscapeDataString([string]$secret)), '<redacted>'
        }
    }
    return ($text -replace '[\r\n\t]+', ' ').Trim()
}

function Get-DeliveryErrorSummary {
    param([string]$text)
    if (-not $text) { return '' }
    if ($text -cmatch '^(Email|Telegram) (error [45]\d\d|DNS|TLS|timeout|delivery error)$') { return $text }
    switch -Regex (Protect-SendError $text) {
        '\b([45]\d\d)\b' { return "error $($Matches[1])" }
        'timeout|timed out|истекло время' { return 'timeout' }
        'TLS|SSL|certificat|сертификат' { return 'TLS' }
        'DNS|resolve|разрешить' { return 'DNS' }
        default { return 'delivery error' }
    }
}

function Format-EmailBody {
    param([array]$messages)
    $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
    $senderEscaped = [System.Net.WebUtility]::HtmlEncode($sender)
    $body = "<h3>SMS from " + $senderEscaped + "</h3><ul>"
    foreach ($msg in $messages) {
        $textEscaped = [System.Net.WebUtility]::HtmlEncode($msg.Text)
        $body += "<li><b>$([Net.WebUtility]::HtmlEncode($msg.Date)) $([Net.WebUtility]::HtmlEncode($msg.Time))</b>:<br>$textEscaped"
        if ($msg.Note) { $body += "<br><i>$([System.Net.WebUtility]::HtmlEncode($msg.Note))</i>" }
        $body += "</li>"
    }
    $body += "</ul>"
    return $body
}

function New-GatewaySmtpClient {
    return [Net.Mail.SmtpClient]::new($mail_srv, $mail_port)
}

function Send-SmsEmail {
    param([array]$messages, [int]$timeoutMs = $Script:SmtpTimeoutMs)
    $mes = $null; $smtp = $null
    try {
        if ($messages.Count -eq 0) { return $false }
        $sender = $messages[0].PhoneName -replace '[\x00-\x1F\x7F-\x9F]', ''
        $mes = New-Object Net.Mail.MailMessage
        $mes.From = Get-MailFrom $sender
        $mes.To.Add($email)
        $mes.Subject = "$($messages[0].Date) $($messages[0].Time)"
        $mes.IsBodyHTML = $true
        $mes.Body = Format-EmailBody $messages
        $mes.BodyEncoding = [System.Text.Encoding]::UTF8
        $smtp = New-GatewaySmtpClient
        $smtp.EnableSsl = $true
        $smtp.Timeout = $timeoutMs
        $smtp.Credentials = New-Object System.Net.NetworkCredential($login, $pass)
        Write-Host "Sending email for $sender..."
        $smtp.Send($mes)
        Write-Host "Email sent successfully for $sender"
        return $true
    } catch {
        $details = for ($e = $_.Exception; $e; $e = $e.InnerException) { $e.Message }
        $Script:LastSendError = Protect-SendError ($details -join ' / ')
        Write-Host "Failed to send email: $Script:LastSendError"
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
        $text += "`n<b>$([Net.WebUtility]::HtmlEncode($msg.Date)) $([Net.WebUtility]::HtmlEncode($msg.Time))</b>`n" + $msgText + "`n"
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
    return ,@($chunks | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function Send-TelegramChunk {
    # One sendMessage with a timeout: a hung request must not stop the modem polling.
    param([string]$text, [int]$timeoutSec = $Script:TelegramTimeoutSec)
    $url = "https://api.telegram.org/bot" + $tg_token + "/sendMessage"
    $body = @{ chat_id = $tg_chat_id; text = $text; parse_mode = "HTML" } | ConvertTo-Json
    $Script:RetryAfterSec = 0
    $failure = 'invalid Telegram response'
    $status = 0
    $response = $null
    try {
        $response = Invoke-RestMethod -Uri $url -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
            -ContentType "application/json; charset=utf-8" -TimeoutSec $timeoutSec -ErrorAction Stop
        if ($response -is [pscustomobject] -and $response.ok -is [bool] -and $response.ok) { return $true }
    } catch {
        $failure = $_.Exception.Message
        $http = $_.Exception.Response
        $status = [int]$http.StatusCode
        $details = $_.ErrorDetails.Message
        try {
            if ($http -and -not $details) {
                $reader = [IO.StreamReader]::new($http.GetResponseStream())
                try { $details = $reader.ReadToEnd() } finally { $reader.Dispose() }
            }
            if ($details) { $response = ConvertFrom-Json -InputObject $details -ErrorAction Stop }
        } catch { } finally { if ($http -is [IDisposable]) { $http.Dispose() } }
    }
    if ($response.error_code -is [int]) { $status = $response.error_code }
    if ($response.description -is [string]) { $failure = $response.description }
    if ($status -eq 429) {
        $delay = $response.parameters.retry_after
        $Script:RetryAfterSec = if ($delay -is [int] -and $delay -gt 0) { $delay } else { 60 }
    }
    if ($status) { $failure = "Telegram $status $failure" }
    $Script:LastSendError = Protect-SendError $failure
    Write-Host "Failed to send Telegram chunk: $Script:LastSendError"
    return $false
}

# ── Modem ────────────────────────────────────────────────────────────────────

function Read-AtReply {
    # Read until the modem sends a final result code (OK, ERROR, +CMS/+CME ERROR) or the
    # timeout elapses. Every command must consume its own final code: a late OK left over from
    # an init command would otherwise end the AT+CMGL read before the message list arrives.
    param($port, [int]$timeoutMs, [string]$requiredPrefix = '')
    $reply = ""
    $deadline = (Get-Date).AddMilliseconds($timeoutMs)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $reply += $port.ReadExisting()
        if ($requiredPrefix) {
            $marker = $reply.IndexOf($requiredPrefix, [StringComparison]::Ordinal)
            if ($marker -lt 0) { continue }
            if ($reply.Substring($marker) -match "\r\n(OK|ERROR|\+CM[ES] ERROR:[^\r\n]*)\r\n") { return $reply.Substring($marker) }
        } elseif ($reply -match "\r\n(OK|ERROR|\+CM[ES] ERROR:[^\r\n]*)\r\n") { break }
    }
    if ($requiredPrefix) { return '' }
    return $reply
}

function Get-ListReplyClass {
    # How AT+CMGL went: ok only with the final OK, the list is then complete; error: ERROR or
    # +CMS ERROR, the modem answers but cannot list; incomplete: cut off by the timeout;
    # silent: no answer at all. Only ok refreshes the heartbeat.
    param([string]$reply)
    if ($reply -match "\r\n(?:ERROR|\+CM[ES] ERROR:[^\r\n]*)\r\n") { return 'error' }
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
    $result = Get-ListReplyClass $reply
    if ($result -eq 'ok') {
        Write-Host "Deleted message index $index"
        return $true
    }
    if ($result -eq 'error') {
        Write-Host "WARNING: Failed to delete index $index : $reply"
        Write-LogFile "[$(Get-Date -Format 'u')] DELETE FAILED index $index : $reply"
    } else {
        $port.DiscardInBuffer()
        $Script:AtNeedsSync = $true
        Write-Host "WARNING: No reply to deleting index $index"
        Write-LogFile "[$(Get-Date -Format 'u')] DELETE NO REPLY index $index : $reply"
    }
    return $false
}

function Invoke-ModemPass {
    # One read of the modem memory over an open port. Every SMS read goes to disk first —
    # parts.json with pending parts and the outbox of whole messages, its raw PDU into the
    # journal or the durable pending journal — and only then is deleted from the SIM. If parts.json cannot be written,
    # this pass is undone in memory and nothing is deleted: the SIM keeps the only copy.
    # Archive, HTML and notifications follow from the outbox (Invoke-Delivery). Returns the
    # AT+CMGL reply class (Get-ListReplyClass) for the modem health.
    param($port)
    if ($Script:StateLoadBlocked) { return 'state-blocked' }
    if ($Script:AtNeedsSync) {
        # A bare stale OK can arrive after a timed-out command. Re-establish the reply
        # boundary with a command-specific value before sending the usual commands.
        $Script:Health.AtProbes++
        $port.Write("AT+CMGF?`r")
        $sync = Read-AtReply $port 2000 "`r`n+CMGF:"
        if ($sync -notmatch '^\r\n\+CMGF:[ \t]*[01]\r\n' -or (Get-ListReplyClass $sync) -ne 'ok') { return 'error' }
        $Script:AtNeedsSync = $false
    }
    foreach ($cmd in 'AT', 'AT^CURC=0', 'AT+CPMS="ME","ME","ME"', 'AT+CMGF=0') {
        $port.Write("$cmd`r")
        $reply = Read-AtReply $port 2000
        $class = Get-ListReplyClass $reply
        if ($class -in 'incomplete', 'silent') { $Script:AtNeedsSync = $true }
        $optional = $cmd -eq 'AT^CURC=0'
        if ($class -ne 'ok' -and -not ($optional -and $class -eq 'error')) {
            Write-LogThrottled 'init' "MODEM INIT FAILED: $cmd ($class)"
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
    if ($class -in 'incomplete', 'silent') { $Script:AtNeedsSync = $true }
    if ($class -ne 'ok') { return $class }
    $entries = Split-CmglReply $response
    if (-not (Test-CmglListFormat $response $entries)) {
        Write-LogThrottled 'cmgl-format' 'MODEM LIST FORMAT INVALID: expected PDU-mode +CMGL entries'
        return 'error'
    }
    Update-CheckFile
    $dirty = @($entries | Where-Object { $_.Complete }).Count -gt 0 -or
        (-not $entries.Count -and $Script:ParseFailures.Count -gt 0)
    $snapshot = if ($dirty) { Export-State }
    $pass = [guid]::NewGuid().ToString('N')
    $toDelete = [System.Collections.Generic.List[object]]::new()
    $taken = @{}
    $seen = @{}
    $failed = @{}
    $Script:Health.IncompletePdus = 0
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
        if (-not $e.Complete) {
            $Script:Health.IncompletePdus++
            $lengthNote = "PDU of $($e.Pdu.Length / 2) bytes, declared TPDU length $($e.Length)"
            [void](Write-PduJournal 'truncated' $index $e.Pdu $lengthNote $pass)
            continue
        }
        $seen[$pduKey] = $true
        if ($Script:ProcessedPdus.ContainsKey($pduKey) -or $taken.ContainsKey($pduKey)) {
            Write-Host "Index $index was taken before and its deletion failed: deleting again"
            $Script:ProcessedPdus[$pduKey] = Get-Stamp
            $toDelete.Add($e)
            [void](Write-PduJournal 'reread' $index $e.Pdu '' $pass)
            continue
        }
        $messageInfo = Parse-PDU-Message $e.Pdu $index
        $reason = $Script:LastParseError
        if (-not $messageInfo) {
            if ($failed.ContainsKey($pduKey)) { continue }
            $failed[$pduKey] = $true
            $giveUp = Test-ParseGiveUp $pduKey
            $attempt = "$($Script:ParseFailures[$pduKey])/$($Script:MaxParseAttempts)"
            [void](Write-PduJournal 'parse-failed' $index $e.Pdu "$reason; attempt $attempt" $pass)
            $outcome = ''
            if ($giveUp) {
                # Quarantine: off the SIM only with its raw PDU on disk, for -Replay later.
                if (Write-PduJournal 'quarantined' $index $e.Pdu $reason $pass) {
                    $taken[$pduKey] = $e
                    $toDelete.Add($e)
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
        $taken[$pduKey] = $e
        $toDelete.Add($e)
        Write-LogFile ""
        Write-LogFile "--------------------------------------------------"
        Write-LogFile ""
        Write-LogFile (Get-Date -Format 'u')
        Write-LogFile ""
        Write-LogFile "[$index sms]"
        Write-LogFile "$($messageInfo.Phone)  $($messageInfo.Date)  $($messageInfo.Time) :: $($messageInfo.Text)"
        if ($messageInfo.IsMultipart) {
            $completeMessage = Process-MultipartMessage $messageInfo
        } else {
            $completeMessage = Process-SingleMessage $messageInfo
        }
        if ($completeMessage) { Add-OutboxMessage $completeMessage }
        $stage = if ($completeMessage) { 'queued' } else { 'multipart' }
        if (Write-PduJournal 'read' $index $e.Pdu '' $pass $messageInfo.MultipartEvidence) {
            [void](Write-PduJournal $stage $index $e.Pdu '' $pass)
        } else {
            $Script:PendingJournal[$pduKey] = @{ Index=$index; Pdu=$e.Pdu; Pass=$pass; Evidence=$messageInfo.MultipartEvidence; Stage=$stage }
        }
    }
    if ($entries.Count -gt 0) {
        Write-LogFile "= = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = = "
    }

    # Flush overdue multipart messages only after this pass's parts were added: flushing
    # before AT+CMGL split a message whose missing part arrived in this very read.
    $due = @(Get-OverdueMultipart)
    if ($due.Count) {
        if (-not $snapshot) { $snapshot = Export-State }
        foreach ($m in (Process-IncompleteMultipart $due)) { Add-OutboxMessage $m }
        $dirty = $true
    }
    if (-not $Script:Health.IncompletePdus) {
        # With no truncated row concealing the identity of an SMS, expire absent hashes.
        foreach ($k in @($Script:ParseFailures.Keys)) { if (-not $seen.ContainsKey($k)) { $Script:ParseFailures.Remove($k) } }
        Cleanup-ProcessedPdus $seen
    }
    $now = Get-Stamp
    foreach ($k in $taken.Keys) { $Script:ProcessedPdus[$k] = $now }

    if (($dirty -or $Script:StateDirty -or $Script:StateUsingBackup) -and -not (Save-Parts)) {
        if ($snapshot) { Import-State $snapshot }
        foreach ($e in $taken.Values) { [void](Write-PduJournal 'state-save-failed' $e.Index $e.Pdu '' $pass) }
        Write-LogThrottled 'nodelete' "NOTHING DELETED FROM THE SIM: parts.json not written, $($toDelete.Count) SMS stay there"
        return 'ok'
    }
    foreach ($e in $taken.Values) { [void](Write-PduJournal 'state-saved' $e.Index $e.Pdu '' $pass) }
    # Delete processed messages from the modem LAST — once they are in parts.json.
    $endDelete = (Get-Date).AddSeconds($Script:DeleteBudgetSec)
    $attempted = 0; $deleteFailed = $false
    foreach ($e in ($toDelete | Sort-Object @{Expression={ $_.Index -le $Script:LastDeleteIndex }}, @{Expression={ $_.Index }})) {
        $leftMs = [int]($endDelete - (Get-Date)).TotalMilliseconds
        if ($leftMs -lt 100) { break }
        $attempted++
        $Script:LastDeleteIndex = $e.Index
        [void](Write-PduJournal 'delete-requested' $e.Index $e.Pdu '' $pass)
        $deleted = Remove-ModemMessage $port $e.Index ([Math]::Min(5000, $leftMs))
        if (-not $deleted) { $deleteFailed = $true }
        $kind = if ($deleted) { 'deleted' } elseif ($Script:AtNeedsSync) { 'delete-unconfirmed' } else { 'delete-rejected' }
        [void](Write-PduJournal $kind $e.Index $e.Pdu '' $pass)
        if ($Script:AtNeedsSync) { break }
    }
    $Script:Health.DeferredDeletes = $toDelete.Count - $attempted
    $Script:Health.DeleteFailures = if ($deleteFailed) { $Script:Health.DeleteFailures + 1 } else { 0 }
    return 'ok'
}

function New-GatewayPort {
    param([string]$portName)
    return [IO.Ports.SerialPort]::new($portName, 9600)
}

function Invoke-ModemCycle {
    # Opens the port, runs one pass, closes the port. The result feeds Update-ModemHealth.
    param([string]$portName)
    $sp = $null
    try {
        $sp = New-GatewayPort $portName
        $sp.WriteTimeout = 500
        $sp.ReadTimeout = 5000
        $sp.DtrEnable = $true
        try {
            $sp.Open()
            $sp.DiscardInBuffer()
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
            try { if ($sp.IsOpen) { $sp.Close() } } catch { Write-LogThrottled 'port-close' "PORT CLOSE FAILED: $_" }
            try { $sp.Dispose() } catch { Write-LogThrottled 'port-dispose' "PORT DISPOSE FAILED: $_" }
        }
    }
}

function Invoke-IdleFlush {
    $due = @(Get-OverdueMultipart)
    if (-not $due.Count) { return }
    $snapshot = Export-State
    foreach ($m in (Process-IncompleteMultipart $due)) { Add-OutboxMessage $m }
    if (-not (Save-Parts)) { Import-State $snapshot }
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

function Test-ModemTopology {
    param($topology)
    return $topology -is [hashtable] -and $topology.Device -is [string] -and $topology.Hub -is [string] -and
        $topology.Device -match '^USB\\VID_12D1&[A-Z0-9_&.-]+\\[A-Z0-9_&.-]+\z' -and
        $topology.Hub -match '^USB\\(?:VID_[0-9A-F]{4}&[A-Z0-9_&.-]+|ROOT_HUB[A-Z0-9_]*)\\[A-Z0-9_&.-]+\z'
}

function Invoke-PnpUtil {
    param([string[]]$arguments, [int]$timeoutSec = 60)
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\pnputil.exe'))
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage)
    $info.Arguments = ($arguments | ForEach-Object { '"{0}"' -f $_ }) -join ' '
    $p = $null
    try {
        $p = [Diagnostics.Process]::Start($info)
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit($timeoutSec * 1000)) {
            try { $p.Kill() } catch { }
            return @{ ExitCode = -2; Output = "no answer in $timeoutSec s, killed" }
        }
        $text = $out.Result + ' ' + $err.Result
        return @{ ExitCode = $p.ExitCode; Output = ($text -replace '\s+', ' ').Trim() }
    } catch { return @{ ExitCode = -1; Output = "$_" } }
    finally { if ($p) { $p.Dispose() } }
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
            if (-not (Test-Path -LiteralPath $key -ErrorAction Stop)) { New-Item -Path $key -Force -ErrorAction Stop | Out-Null }
            Set-ItemProperty -LiteralPath $key -Name "SelectiveSuspendEnabled" -Value 0 -Type DWord -Force -ErrorAction Stop
            Set-ItemProperty -LiteralPath $key -Name "EnhancedPowerManagementEnabled" -Value 0 -Type DWord -Force -ErrorAction Stop
            $p = Get-ItemProperty -LiteralPath $key -ErrorAction Stop
            $reg = if ($p.SelectiveSuspendEnabled -eq 0 -and $p.EnhancedPowerManagementEnabled -eq 0) { 'ok' } else { 'FAILED (read back differs)' }
        } catch {
            $reg = "FAILED ($($_.Exception.Message))"
        }
        $wmiTag = 'none'
        try {
            $wmi = Get-CimInstance -Namespace root\WMI -ClassName MSPower_DeviceEnable -ErrorAction Stop |
                Where-Object { $_.InstanceName -eq $id -or $_.InstanceName.StartsWith($id + '_', [StringComparison]::OrdinalIgnoreCase) }
            foreach ($item in $wmi) {
                Set-CimInstance -InputObject $item -Property @{ Enable = $false } -ErrorAction Stop
                $wmiTag = 'ok'
            }
        } catch {
            $wmiTag = "FAILED ($($_.Exception.Message))"
        }
        Write-LogFile "[$(Get-Date -Format 'u')] Power policy for $id : registry $reg, wmi $wmiTag"
        if ($reg -eq 'ok' -and $wmiTag -in 'ok','none') { $done[$id] = $true } else { $all = $false }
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
    if (-not (Test-ModemTopology $t)) { return }
    $t.PortInstance = $Script:ModemPortInstance
    $old = $Script:ModemTopology
    if (-not $old -or $old.Device -ne $t.Device -or $old.Hub -ne $t.Hub) {
        Write-LogFile "[$(Get-Date -Format 'u')] MODEM USB BRANCH: device $($t.Device), hub $($t.Hub), also on the hub: $(if ($t.Siblings.Count) { $t.Siblings -join ', ' } else { 'nothing' })"
    }
    $Script:ModemTopology = $t
    $Script:StateDirty = $true
}

function Update-ActiveModem {
    param([string]$previousInstance, [bool]$appeared)
    $current = $Script:ModemPortInstance
    $changed = $current -ne $previousInstance
    if ($changed) { $Script:PowerPolicyDone.Clear() }
    $old = $Script:ModemTopology
    if ($old -and $old.PortInstance -ne $current) { $Script:ModemTopology = $null; $Script:StateDirty = $true }
    if ($appeared -or $changed -or -not $Script:ModemTopology) { Update-ModemTopology }
    if ($old -and $old.PortInstance -ne $current) { [void](Save-Parts) }
    Update-PowerPolicy ($appeared -or $changed)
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
    if (-not (Test-ModemTopology $topo)) { $topo = $null }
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
        $Script:Health.UsbActions++
        if ($step -in 8, 12) {
            $Script:PowerPolicyDone.Clear()
            $Script:PowerPolicyRetryAt = Get-Date
        }
        $Script:Health.LastRecovery = "$(Get-Stamp): $action - $(if ($ok) { 'ok' } else { "exit $($r.ExitCode)" })"
        Write-LogFile "[$(Get-Date -Format 'u')] pnputil $action : $(if ($ok) { 'ok' } else { "FAILED, exit $($r.ExitCode): $($r.Output)" })"
    }
}

# ── Status: check\status.json for monitoring, archive\status.html to look at ──

$Script:AlertThresholds = @{
    DeleteCycles=2; ArchiveMinutes=5; QueueMinutes=30; QuarantineMinutes=1440
    UnknownWindowMinutes=10080; UnknownCount=2; UnknownRecentMinutes=1440
    FreeSlots=2; FreshMinutes=2
}

function Get-IntakeProblems {
    param([datetime]$now = (Get-Date))
    $h = $Script:Health
    if ($h.IncompletePdus) { "модем передал неполные PDU ($($h.IncompletePdus)); SMS остались для повторного опроса" }
    if ($h.DeleteFailures -ge $Script:AlertThresholds.DeleteCycles) { "модем не подтверждает удаление SMS ($($h.DeleteFailures) опросов подряд, отложено $($h.DeferredDeletes))" }
    if ($Script:PendingJournal.Count) { "запись PDU-журнала отложена ($($Script:PendingJournal.Count)); сырые данные сохранены в parts.json" }
}

function Get-AgeMinutes {
    param([string]$stamp, [datetime]$now)
    $t = ConvertFrom-Stamp $stamp
    if (-not $t) { return $null }
    return [int][Math]::Floor(($now - $t).TotalMinutes)
}

function Get-ProblemCategories {
    # Stable keys let monitoring track concurrent faults independently of changing counts.
    # Silence alone is no problem: days without SMS are normal.
    param([datetime]$now = (Get-Date))
    $problems = [ordered]@{}
    $add = {
        param($category, $message)
        if (-not $problems.Contains($category)) { $problems[$category] = [Collections.Generic.List[string]]::new() }
        $problems[$category].Add($message)
    }
    $h = $Script:Health
    if ($h.RetryError) { & $add 'notifications' $h.RetryError }
    if ($Script:Marks.StateRecovery) { & $add 'state' $Script:Marks.StateRecovery }
    $unarchived = @($Script:Outbox | Where-Object { -not $_.Archived } | ForEach-Object { Get-AgeMinutes $_.Created $now } | Sort-Object -Descending)
    if ($unarchived.Count -and $unarchived[0] -ge $Script:AlertThresholds.ArchiveMinutes) { & $add 'archive' "архив SMS не пишется $($unarchived[0]) мин ($($unarchived.Count) SMS ждут): $($h.ArchiveError)" }
    if ($h.StateError) { & $add 'state' "parts.json не сохраняется с $($h.StateErrorAt), SMS остаются на SIM: $($h.StateError)" }
    $htmlRetry = @($Script:Outbox | Where-Object { -not $_.HtmlDone -and $_.HtmlAttempts -gt 0 })
    if ($htmlRetry.Count) { & $add 'html' "HTML-выписка не обновляется ($($htmlRetry.Count) SMS в повторе): $($h.HtmlError)" }
    foreach ($bank in $Script:Marks.HtmlGaveUp.Keys) {
        & $add 'html' "HTML-выписка $bank не обновлена в $($Script:Marks.HtmlGaveUp[$bank]), операция только в _sms_archive.txt"
    }
    $queuedAges = @($Script:Notifications | ForEach-Object { Get-AgeMinutes $_.Created $now } | Sort-Object -Descending)
    if ($queuedAges.Count -and $queuedAges[0] -ge $Script:AlertThresholds.QueueMinutes) { & $add 'notifications' "уведомления задерживаются $($queuedAges[0]) мин: $(Get-DeliveryErrorSummary $h.NotifyError)" }
    $pendingDelivery = @($Script:Outbox | Where-Object { -not $_.Queued })
    if ($pendingDelivery.Count -and -not $config.archive_only -and -not ($email -and $mail_srv) -and -not (Test-TelegramConfigured)) {
        & $add 'notifications' "нет настроенного канала уведомлений, SMS ожидают отправки: $($pendingDelivery.Count)"
    }
    elseif (-not $config.archive_only -and @($pendingDelivery | Where-Object {
        (Get-AgeMinutes $_.Created $now) -ge $Script:AlertThresholds.QueueMinutes
    }).Count) { & $add 'notifications' 'не удаётся поставить SMS в очередь уведомлений' }
    $failed = @(Get-RetryPlan $Script:FailedNotifications | Where-Object Reason -eq 'eligible' | Select-Object -ExpandProperty JobId -Unique)
    if ($failed.Count) { & $add 'notifications' "уведомления не доставлены: $($failed.Count) (просмотр — sms.ps1 -PreviewRetry)" }
    $q = Get-AgeMinutes $Script:Marks.LastQuarantineAt $now
    if ($null -ne $q -and $q -lt $Script:AlertThresholds.QuarantineMinutes) { & $add 'parse' "SMS не разобралась и снята с SIM в $($Script:Marks.LastQuarantineAt), сырой PDU — log\_pdu_journal.txt (sms.ps1 -Replay)" }
    foreach ($bank in @($Script:BankStats.Keys | Sort-Object)) {
        # A repeated format (twice in a week) is a problem for a day after its last SMS.
        $week = @(@($Script:BankStats[$bank].UnknownTimes) | Where-Object { $a = Get-AgeMinutes $_ $now; $null -ne $a -and $a -lt $Script:AlertThresholds.UnknownWindowMinutes })
        $lastAge = if ($week.Count) { Get-AgeMinutes $week[-1] $now } else { $null }
        if ($week.Count -ge $Script:AlertThresholds.UnknownCount -and $lastAge -lt $Script:AlertThresholds.UnknownRecentMinutes) { & $add 'bank-format' "у $bank новый формат SMS: $($week.Count) за неделю не попали в HTML-выписку, последний вид: $(Get-TextShape $Script:BankStats[$bank].LastUnknownShape)" }
    }
    if ($h.MemTotal -and $h.MemUsed -ge $h.MemTotal - $Script:AlertThresholds.FreeSlots) { & $add 'modem' "память модема почти заполнена: $($h.MemUsed) из $($h.MemTotal)" }
    $lastPoll = ConvertFrom-Stamp $h.LastOkAt
    $started = ConvertFrom-Stamp $h.StartedAt
    if (($lastPoll -and $now - $lastPoll -ge [timespan]::FromMinutes($Script:AlertThresholds.FreshMinutes)) -or
        (-not $lastPoll -and $h.Streak -gt 0 -and $started -and $now - $started -ge [timespan]::FromMinutes($Script:AlertThresholds.FreshMinutes))) {
        & $add 'modem' "нет успешного опроса модема, состояние $($h.Modem), неудачных циклов: $($h.Streak)"
    }
    foreach ($problem in (Get-IntakeProblems $now)) { if ($problem) { & $add 'intake' $problem } }
    return $problems
}

function Get-Problems {
    param([datetime]$now = (Get-Date))
    foreach ($group in (Get-ProblemCategories $now).Values) { foreach ($problem in $group) { $problem } }
}

function Get-FileSize {
    param([string]$path)
    $info = [IO.FileInfo]::new($path)
    if ($info.Exists) { return $info.Length }
    return 0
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
            UnknownLastWeek = @(@($s.UnknownTimes) | Where-Object { $a = Get-AgeMinutes $_ $now; $null -ne $a -and $a -lt $Script:AlertThresholds.UnknownWindowMinutes }).Count
            LastUnknownShape = Get-TextShape $s.LastUnknownShape
        }
    }
    $categories = Get-ProblemCategories $now
    $retry = @(Get-RetryPlan $Script:FailedNotifications)
    return [ordered]@{
        Version = $Script:Version
        FileBytes = [ordered]@{ State=(Get-FileSize $pendingPath); Log=(Get-FileSize $logPath); Journal=(Get-FileSize $journalPath) }
        UpdatedUtc = $now.ToUniversalTime().ToString('o')
        Updated = Get-Stamp $now
        StartedAt = $h.StartedAt
        Modem = [ordered]@{ State = $h.Modem; Port = $h.Port; LastOkAt = $h.LastOkAt; FailedCycles = $h.Streak
                            LastRecovery = $h.LastRecovery; AtProbes = $h.AtProbes; UsbActions = $h.UsbActions; MemoryUsed = $h.MemUsed; MemoryTotal = $h.MemTotal }
        LastSmsAt = $Script:Marks.LastSmsAt
        Archive = [ordered]@{ LastWriteAt = $h.LastArchiveAt; Error = $h.ArchiveError; ErrorAt = $h.ArchiveErrorAt }
        Html = [ordered]@{ GaveUp = $Script:Marks.HtmlGaveUp; LastWriteAt = $h.LastHtmlAt; Error = $h.HtmlError; ErrorAt = $h.HtmlErrorAt
                           Retrying = @($Script:Outbox | Where-Object { -not $_.HtmlDone -and $_.HtmlAttempts -gt 0 }).Count }
        Pending = [ordered]@{ Count = $Script:PendingMessages.Count; OldestMinutes = (& $oldest $Script:PendingMessages.Values 'Timestamp') }
        Outbox = [ordered]@{ Count = $Script:Outbox.Count; OldestMinutes = (& $oldest $Script:Outbox 'Created') }
        Notifications = [ordered]@{ Queued = $Script:Notifications.Count; OldestMinutes = (& $oldest $Script:Notifications 'Created')
                                    Failed = @($retry | Where-Object Reason -eq 'eligible' | Select-Object -ExpandProperty JobId -Unique).Count
                                    Expired = @($retry | Where-Object Reason -eq 'expired' | Select-Object -ExpandProperty JobId -Unique).Count
                                    Declined = @($retry | Where-Object Reason -eq 'declined' | Select-Object -ExpandProperty JobId -Unique).Count; LastSentAt = $h.LastNotifyAt
                                    Error = Get-DeliveryErrorSummary $h.NotifyError; ErrorAt = $h.NotifyErrorAt }
        ParseFailures = $Script:ParseFailures.Count
        LastQuarantineAt = $Script:Marks.LastQuarantineAt
        Banks = $banks
        Problems = @(foreach ($group in $categories.Values) { foreach ($problem in $group) { $problem } })
        ProblemCategories = $categories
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
        @('Повтор уведомлений отклонён', $s.Notifications.Declined),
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

function Enter-DataLock {
    # OS-owned handle, released even after a killed process. Status freshness is informational.
    $dir = Join-Path $DataRoot 'check'
    [void][IO.Directory]::CreateDirectory($dir)
    return [IO.File]::Open((Join-Path $dir 'gateway.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
}

function Measure-HtmlArithmetic {
    # Snapshot differences require an explicit reconciliation row as well.
    param([string]$html)
    $bad = 0
    $prev = $null
    foreach ($m in $Script:RowRegex.Matches((Get-TableBody $html).Text)) {
        $r = ConvertTo-HtmlRow $m
        if ($null -ne $prev -and $null -ne $r.Bal -and
            [Math]::Abs($prev + [decimal]$r.Inc - [decimal]$r.Exp - $r.Bal) -gt $Script:BalanceTolerance) { $bad++ }
        $prev = $r.Bal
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

    Write-Check 'INFO' "TLS protocol: $([Net.ServicePointManager]::SecurityProtocol)"
    $sitePath = Join-Path $DataRoot 'site.json'
    if (Test-Path -LiteralPath $sitePath) {
        foreach ($key in (Read-GatewayJsonFile $sitePath).Keys) {
            if ($key -notin 'phone_aliases','sender_domain','business_bank_name','business_archive_file') { Write-Check 'WARN' "site.json: unknown key $key" }
        }
    }
    if (-not (Test-Path -LiteralPath $configPath)) {
        Write-Check 'FAIL' "config.json not found: $configPath"
    } else {
        try {
            foreach ($key in (Read-GatewayJsonFile $configPath).Keys) {
                if ($key -notin 'email','mail_srv','mail_port','login','pass','modemFriendlyName','telegram_bot_token',
                    'telegram_chat_id','archive_only','notification_rules') { Write-Check 'WARN' "config.json: unknown key $key" }
            }
            $c = Read-GatewayConfig
            $channels = Get-NotificationChannels $c
            Write-Check 'OK' 'config modemFriendlyName is set and notification_rules are valid'
            if ($c.archive_only) { Write-Check 'OK' 'config archive_only is enabled' }
            if ($c.mail_port -eq 465) { Write-Check 'WARN' 'SMTP port 465 normally requires implicit TLS. SmtpClient requires STARTTLS.' }
            if (-not $c.archive_only -and -not $channels.Email -and ($c.mail_srv -or $c.email -or $c.login -or $c.pass -or $c.mail_port)) {
                Write-Check 'WARN' 'SMTP partially configured'
            }
            if (-not $c.archive_only -and -not $channels.Telegram -and
                (($c.telegram_bot_token -and $c.telegram_bot_token -ne 'YOUR_BOT_TOKEN') -or
                ($c.telegram_chat_id -and $c.telegram_chat_id -ne 'YOUR_CHAT_ID'))) { Write-Check 'WARN' 'Telegram partially configured' }
            if ($channels.Email) { Write-Check 'OK' 'config SMTP settings and config pass is set' }
            if ($channels.Telegram) { Write-Check 'OK' 'config Telegram token and chat are set' }
        } catch {
            Write-Check 'FAIL' "$_"
        }
    }

    foreach ($dir in 'archive', 'check', 'log') {
        $path = Join-Path $DataRoot $dir
        if (-not (Test-Path -LiteralPath $path -PathType Container)) { Write-Check 'FAIL' "folder $dir is missing"; continue }
        $probe = Join-Path $path ".diagnose-$PID.tmp"
        try {
            [System.IO.File]::WriteAllText($probe, 'x')
            Remove-Item -LiteralPath $probe -Force -ErrorAction Stop
            Write-Check 'OK' "folder $dir is writable"
        } catch {
            Write-Check 'FAIL' "folder $dir is not writable: $_"
        }
    }

    if ((Test-Path -LiteralPath $pendingPath) -or (Test-Path -LiteralPath "$pendingPath.bak")) {
        if (Load-Parts -Inspect) {
            if ($Script:StateUsingBackup) { Write-Check 'WARN' 'parts.json: read backup; check recovery evidence before using this state' }
            if ($Script:Marks.StateRecovery) { Write-Check 'WARN' 'parts.json: unresolved Marks.StateRecovery' }
            $retry = @(Get-RetryPlan $Script:FailedNotifications)
            Write-Check 'OK' ("parts.json: {0} multipart pending, {1} in the outbox, {2} notifications queued, {3} failed, {4} PDUs remembered" -f
                $Script:PendingMessages.Count, $Script:Outbox.Count, $Script:Notifications.Count,
                @($retry | Where-Object Reason -eq 'eligible' | Select-Object -ExpandProperty JobId -Unique).Count, $Script:ProcessedPdus.Count)
            if (@($retry | Where-Object Reason -eq 'eligible').Count) { Write-Check 'WARN' 'failed notifications: inspect with sms.ps1 -PreviewRetry' }
            $expired = @($retry | Where-Object Reason -eq 'expired').Count
            $declined = @($retry | Where-Object Reason -eq 'declined').Count
            if ($expired -or $declined) { Write-Check 'INFO' "notification channels expired: $expired, declined: $declined" }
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
            $fs = Open-SharedFile $archivePath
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
            $html = Read-TextFile $path
            $rows = $Script:RowRegex.Matches((Get-TableBody $html).Text).Count
            $counters = Get-FooterCounters $html
            $footer = if ($counters) { "Операций: $($counters.Operations), Неизвестных: $($counters.Unknown)" } else { '' }
            $ui = [regex]::Match($html, '<!-- sms-ui:([^ ]+) -->').Groups[1].Value
            $bad = Measure-HtmlArithmetic $html
            Write-Check $(if ($footer) { 'OK' } else { 'WARN' }) "$file : $rows rows, $(if ($footer) { $footer } else { 'no footer counters' }), last balance $(Format-Bal (Get-LastHtmlBalance $html)), search block $(if ($ui) { $ui } else { 'none' })"
            if ($bad) { Write-Check 'WARN' "$file : $bad rows where balance <> previous + income - expense (sms.ps1 -RebuildHtml '$bank')" }
        } catch {
            Write-Check 'FAIL' "$file : $_"
        }
    }

    if (Test-Path -LiteralPath $checkPath) {
        try {
            $beat = [datetime]::ParseExact((Read-TextFile $checkPath).Trim(), 'o', [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind')
            if ($beat.Kind -ne 'Utc') { throw 'UTC expected' }
            if ([Math]::Abs(((Get-Date).ToUniversalTime() - $beat).TotalMinutes) -gt $Script:AlertThresholds.FreshMinutes) {
                Write-Check 'FAIL' 'heartbeat: stale or in the future'
            } else { Write-Check 'OK' 'heartbeat: fresh' }
        } catch { Write-Check 'FAIL' 'heartbeat: invalid UTC timestamp' }
    } else { Write-Check 'WARN' 'heartbeat: _sms_work.txt missing' }
    if (Test-Path -LiteralPath $statusPath) {
        try {
            $s = Read-GatewayJsonFile $statusPath
            $utc = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
            $u = [datetime]::MinValue
            $now = Get-Date
            $fresh = $false
            if (-not [datetime]::TryParse([string]$s.UpdatedUtc, [Globalization.CultureInfo]::InvariantCulture, $utc, [ref]$u)) {
                Write-Check 'FAIL' 'running status: invalid UpdatedUtc'
            } else {
                $age = ($now.ToUniversalTime() - $u).TotalMinutes
                if ($age -lt -$Script:AlertThresholds.FreshMinutes) { Write-Check 'FAIL' 'running status: UpdatedUtc is in the future' }
                elseif ($age -gt $Script:AlertThresholds.FreshMinutes) { Write-Check 'FAIL' "running status: stale ($([math]::Round($age)) min old)" }
                else { $fresh = $true; Write-Check 'OK' 'running status: fresh' }
            }
            if ($s.Version -eq $fileVersion) { Write-Check 'OK' "running instance: version $fileVersion" }
            else { Write-Check 'FAIL' 'running instance: version differs from sms.ps1; restart the task \sms_to_email' }
            $last = ConvertFrom-Stamp $s.Modem.LastOkAt
            $pollAge = if ($last) { ($now - $last).TotalMinutes }
            $modem = if ($s.Modem.State -in 'ok', 'missing', 'open-failed', 'error', 'incomplete', 'silent', 'starting') { $s.Modem.State } else { 'unknown' }
            if ($modem -eq 'ok' -and $last -and [math]::Abs($pollAge) -le $Script:AlertThresholds.FreshMinutes) {
                Write-Check 'OK' "modem: last successful AT+CMGL $(Get-Stamp $last)"
            } else { Write-Check 'FAIL' "modem: $modem, no recent successful AT+CMGL" }
            if ($fresh) { foreach ($p in @($s.Problems)) { if ($p) { Write-Check 'WARN' "problem: $p" } } }
        } catch {
            Write-Check 'FAIL' 'status.json: unreadable or invalid status'
        }
    } else {
        Write-Check 'WARN' 'status.json not found: the gateway has not run this version yet'
    }
    if (Test-Path -LiteralPath $journalPath) { Write-Check 'OK' "PDU journal: $([int]((Get-Item -LiteralPath $journalPath).Length / 1KB)) KB" }
    if ($Script:DiagnoseFailed) { Write-Host "$($Script:DiagnoseFailed) check(s) failed"; return 1 }
    return 0
}

function Get-ReplayPdus {
    param([string]$from)
    $inputPath = if ($from -eq 'log') { $logPath } else { $journalPath }
    $pdus = [Collections.Generic.List[object]]::new()
    $issues = [Collections.Generic.List[object]]::new()
    $seen = @{}; $duplicates = 0
    $truncated = @{}
    foreach ($segment in (Get-LogSegments $inputPath)) {
        $reader = $null
        $i = 0
        try {
            $reader = [IO.StreamReader]::new((Open-SharedFile $segment))
            while ($null -ne ($line = $reader.ReadLine())) {
                $i++
                if (-not $line.Trim()) { continue }
                $entry = $null
                if ($from -eq 'log') {
                    if ($line -notmatch '^\s*\+CMGL:') { continue }
                    $next = $reader.ReadLine()
                    $entry = Split-CmglReply "$line`r`n$next`r`n" | Select-Object -First 1
                    if ($entry) { $i++ }
                } else {
                    $f = $line -split "`t", 9
                    $index = 0
                    if ($f.Count -ge 5 -and [int]::TryParse($f[2], [ref]$index) -and $index -ge 0) {
                        if ($f[1] -eq 'truncated' -and -not $f[4] -and $f[8] -match '^[a-f0-9]{40}$') {
                            $bytes = if ($f[5] -match '^PDU of (\d{1,5}) bytes, declared TPDU length') { [int]$Matches[1] } else { 0 }
                            $truncated[$f[8]] = @{ Index=$index; Bytes=$bytes }
                            continue
                        }
                        if ($f[1] -in 'multipart','queued','reread','state-saved','state-save-failed','delete-requested','deleted','delete-rejected','delete-unconfirmed' -and
                            $f[8] -match '^[a-f0-9]{40}$') { continue }
                        if ($f[1] -in 'read','parse-failed','quarantined','truncated' -and $f[4] -match '^(?:[a-f0-9]{2})+$') {
                            $complete = $f[1] -ne 'truncated' -and $f[5] -notmatch 'PDU of \d+ bytes, declared TPDU length \d+'
                            $entry = @{ Index=$index; Pdu=$f[4]; Complete=$complete }
                        }
                    }
                }
                if (-not $entry) {
                    $issues.Add(@{ Source=$from; Segment=[IO.Path]::GetFileName($segment); Line=$i; Kind='invalid-record' })
                    continue
                }
                $pdu = $entry.Pdu.ToUpperInvariant()
                if (-not $entry.Complete) {
                    $truncated[(Get-PduKey $pdu)] = @{ Index=$entry.Index; Prefix=$pdu }
                    continue
                }
                # Only a later full read of the same slot can resolve a partial observation.
                if ($truncated.Count) {
                    $fullKey = Get-PduKey $pdu
                    foreach ($key in @($truncated.Keys)) {
                        $part = $truncated[$key]
                        if ($part.Index -ne $entry.Index) { continue }
                        # Older truncated rows only carry the byte count and hash.
                        if ($key -eq $fullKey -or
                            ($part.Prefix -and $pdu.StartsWith($part.Prefix, [StringComparison]::Ordinal)) -or
                            ($part.Bytes -and 2 * $part.Bytes -lt $pdu.Length -and
                                (Get-PduKey $pdu.Substring(0, 2 * $part.Bytes)) -eq $key)) {
                            $truncated.Remove($key)
                        }
                    }
                }
                if ($seen.ContainsKey($pdu)) { $duplicates++; continue }
                $seen[$pdu] = $true
                $pdus.Add(@{ Index=$entry.Index; Pdu=$pdu })
            }
        } catch { $issues.Add(@{ Source=$from; Segment=[IO.Path]::GetFileName($segment); Line=$null; Kind='read-failed' }) }
        finally { if ($reader) { $reader.Dispose() } }
    }
    $failures = @(foreach ($key in $truncated.Keys) { @{ PduKey=$key; Reason='incomplete modem read'; Date=$null } })
    return @{ Pdus=$pdus; Duplicates=$duplicates; Failures=$failures; Issues=$issues }
}

function Get-ReplayMessages {
    param([string]$from)
    $snapshot = Export-State
    $console = $Script:LogToConsole
    try {
        $Script:LogToConsole = $true
        $source = Get-ReplayPdus $from
        $Script:PendingMessages = @{}; $Script:FlushedGroups = @{}
        $messages = [System.Collections.Generic.List[object]]::new()
        $multipart = @{}
        $failed = New-ObjectList $source.Failures
        foreach ($p in $source.Pdus) {
            $m = Parse-PDU-Message $p.Pdu $p.Index 6>$null
            if (-not $m) { $failed.Add(@{ PduKey=(Get-PduKey $p.Pdu); Reason='PDU parse failed'; Date=$null }); continue }
            if ($m.IsMultipart) {
                $done = Process-MultipartMessage $m 6>$null
                if ($m.MultipartEvidence) { $multipart[(Get-PduKey $p.Pdu)] = $m.MultipartEvidence }
            } else { $done = Process-SingleMessage $m }
            if ($done) { $messages.Add($done) }
        }
        foreach ($g in $Script:PendingMessages.Values) { $messages.Add((New-GroupMessage $g $true)) }
        return @{ Pdus=$source.Pdus.Count; DuplicatePdus=$source.Duplicates; Messages=$messages; Failed=$failed; Issues=$source.Issues; Multipart=$multipart }
    } finally { Import-State $snapshot; $Script:LogToConsole = $console }
}

function Read-ArchiveRecords {
    param([Collections.Generic.List[object]]$issues)
    $records = [Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $archivePath)) { return ,$records }
    try { $lines = (Read-TextFile $archivePath) -split "`r?`n" }
    catch {
        if ($null -ne $issues) { $issues.Add(@{Source='archive'; Line=$null; Kind='read-failed'}) }
        else { throw 'Cannot read the text archive' }
        return ,$records
    }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if (-not $line) { continue }
        $m = [regex]::Match($line, '^"(\d{4}\.\d{2}\.\d{2} \d{2}:\d{2}:\d{2})"\t"([^\t]*)"\t"(.*)"$')
        $stamp = [datetime]::MinValue
        if ($m.Success -and [datetime]::TryParseExact($m.Groups[1].Value, 'yyyy.MM.dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$stamp)) {
            $sender = $m.Groups[2].Value; if (-not $sender) { $sender = 'UNKNOWN' }; $body = $m.Groups[3].Value
            $records.Add(@{ Dt=$m.Groups[1].Value; Sender=($sender -replace ' \(INCOMPLETE: [^)]*\)$', ''); Text=$body
                Incomplete=(Test-IncompleteSms $sender $body); Line=$line; LineNumber=$i + 1 })
        } elseif ($null -ne $issues) { $issues.Add(@{Source='archive'; Line=$i + 1; Kind='invalid-record'}) }
    }
    return ,$records
}

function New-ArchiveIndex {
    param($records, $knownMessages = @())
    $known = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in $knownMessages) { [void]$known.Add((Format-ArchiveLine $m)) }
    $lines = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $slots = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($record in $records) {
        [void]$lines.Add($record.Line)
        if ($record.Incomplete -or $known.Contains($record.Line)) { continue }
        $key = "$($record.Dt)|$($record.Sender)"
        if (-not $slots.ContainsKey($key)) { $slots[$key] = [Collections.Generic.List[string]]::new() }
        $slots[$key].Add(($record.Text -replace '\s', ''))
    }
    return @{ Lines=$lines; Slots=$slots }
}

function Get-ArchiveComparison {
    param([hashtable]$message, $index)
    $line = if ($message.ArchiveLine) { $message.ArchiveLine } else { Format-ArchiveLine $message }
    if ($index.Lines.Contains($line)) { return 'present' }
    $pieces = $index.Slots["$($message.Date) $($message.Time)|$($message.PhoneName)"]
    if (-not $pieces) { return 'missing' }
    $whole = $message.Text -replace '\s', ''
    foreach ($piece in $pieces) { if (-not $whole.Contains($piece)) { return 'differs' } }
    return 'other form'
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

function Get-SavedMessageCounts {
    param($message, $state)
    $outbox = 0; $parts = 0
    foreach ($queued in $state.Outbox) {
        if (($message.EventId -and $queued.EventId -eq $message.EventId) -or
            ((-not $message.EventId -or -not $queued.EventId) -and (Format-ArchiveLine $queued) -ceq (Format-ArchiveLine $message)) -or
            @($queued.PduKeys | Where-Object { $_ -and $_ -in $message.PduKeys }).Count) { $outbox++ }
    }
    foreach ($group in $state.PendingMessages.Values) {
        if (@($group.PduKeys.Keys | Where-Object { $_ -in $message.PduKeys }).Count) { $parts++ }
    }
    return @{ Outbox=$outbox; Parts=$parts }
}

function Invoke-ReplayCore {
    param([string]$from, [string]$since, [bool]$apply, [string[]]$keys=@(), [string]$until='')
    Assert-DayRange $since $until
    $replay = Get-ReplayMessages $from
    $issues = New-ObjectList $replay.Issues
    $index = New-ArchiveIndex (Read-ArchiveRecords $issues) $replay.Messages
    $messages = @($replay.Messages | Where-Object { Test-MessageSelection $_ $since $until $keys })
    $saved = Read-AuditState
    if ($saved.Status -eq 'unreadable') { Write-Host 'Review unreadable parts.json before replay.'; return 1 }
    foreach ($m in $messages) {
        $counts = Get-SavedMessageCounts $m $saved.State
        if ($counts.Outbox -or $counts.Parts) {
            Write-Host "  $($m.EventId) Resume saved outbox; incomplete groups require review"
            return 1
        }
    }
    $keyResults = @(Get-ReplayKeyResults $replay $messages $keys)
    $failures = @(Get-SelectedReplayFailures $replay $keys $since $until)
    $pending = $failures.Count -gt 0 -or @($keyResults | Where-Object State -ne 'selected').Count -gt 0
    Write-Host "PDUs: $($replay.Pdus) ($from), selected parse failures: $($failures.Count), source-wide parse failures without a verified date: $($replay.Failed.Count), selected messages: $($messages.Count)"
    foreach ($result in $keyResults) { Write-Host "  $($result.PduKey): $($result.State)" }
    foreach ($issue in $issues) { Write-Host "  Review source $($issue.Source), line $($issue.Line): $($issue.Kind)" }
    $cache = @{}
    $html = Get-ReplayHtmlPlan $replay.Messages $messages $index $cache
    $archiveWrites = [Collections.Generic.List[object]]::new()
    $writeLines = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in $messages) {
        $archive = Get-ArchiveComparison $m $index
        $explanation = Get-SmsExplanation $m -SkipCrmRoute
        $htmlState = if ($html.Evidence.ContainsKey([string]$m.EventId)) { $html.Evidence[[string]$m.EventId] } else { Get-HtmlEvidence $m $explanation $cache }
        $plan = Get-RepairAction $m $explanation $archive $htmlState ($issues.Count -gt 0) $html.Writes[[string]$m.EventId]
        $archiveWrite = $archive -eq 'missing' -and $issues.Count -eq 0 -and $explanation.Classification -notin 'ambiguous','suspicious'
        if ($archiveWrite -and $writeLines.Add((Format-ArchiveLine $m))) { $archiveWrites.Add($m) }
        if ($plan) { Write-Host "  $($m.EventId) $($explanation.Date) $($m.PhoneName) | TSV: $archive | HTML: $htmlState $($plan.HtmlWrite) | $($plan.Action)" }
        if ($htmlState -in 'missing-page', 'unreadable-page', 'ambiguous', 'differs' -or
            $archive -eq 'differs' -or ($htmlState -eq 'missing-operation' -and -not $html.Writes[[string]$m.EventId]) -or
            ($keys.Count -and $archive -eq 'other form') -or $explanation.Classification -in 'ambiguous','suspicious') { $pending = $true }
    }
    if (-not $apply) { Write-Host 'Preview completed.'; return [int]($pending -or $issues.Count -gt 0) }
    if ($issues.Count) { return 1 }
    foreach ($m in $archiveWrites) {
        if (-not (Write-ArchiveFile $m)) { Write-Host 'Archive write failed, stopped.'; return 1 }
    }
    $htmlApplied = @{}
    if ($saved.State -and $html.Pages.Count) { Import-State -data $saved.State }
    foreach ($page in $html.Pages) {
        try {
            Write-FileAtomic $page.Path $page.Html ([Text.UTF8Encoding]::new($true)) (Get-ArchiveBackup $page.Path)
            $cache.Remove($page.Bank)
            if ($saved.State) { Clear-StatementAlert $page.Bank }
            foreach ($id in $page.EventIds) { $htmlApplied[$id] = 'written' }
        } catch {
            foreach ($id in $page.EventIds) { $htmlApplied[$id] = 'write-failed' }
            Write-Host "Statement update failed for $($page.Bank)."; $pending = $true
        }
    }
    foreach ($result in $keyResults) {
        if ($result.State -ne 'selected') { continue }
        $m = $result.Message
        $tsv = Get-ArchiveComparison $m $index
        if ($writeLines.Contains((Format-ArchiveLine $m))) { $tsv = 'written' }
        $htmlState = if ($htmlApplied[$m.EventId]) { $htmlApplied[$m.EventId] }
                     else { Get-HtmlEvidence $m (Get-SmsExplanation $m -SkipCrmRoute) $cache }
        Write-Host "  $($result.PduKey): TSV $tsv; HTML $htmlState"
    }
    Write-Host "Written to the archive: $($archiveWrites.Count)"
    if ($pending) { return 1 }
    return 0
}

function Get-HtmlAmountKey {
    param($row)
    return "$($row.Css)|$(Format-Bal ([decimal]$row.Inc))|$(Format-Bal ([decimal]$row.Exp))"
}

function Get-HtmlExactKey {
    param($row)
    return "$(Get-HtmlAmountKey $row)|$($row.Dt)|$(Get-NormalizedComment $row.Comment)"
}

function Protect-HtmlBalance {
    # A time/comment match alone must not replace a confirmed operation with its successor.
    param($match, [array]$rows, [bool]$computed)
    $row = $match.Row; $entry = $match.Entry
    if ((Get-RowKind $row $computed) -ne 'anchor' -or $null -eq $row.Bal -or $null -eq $entry.Bal -or
        [Math]::Abs($row.Bal - $entry.Bal) -le $Script:AmountTolerance) { return }
    $previous = $match.RowIndex - 1
    while ($previous -ge 0 -and $rows[$previous].Css -eq 'unknown') { $previous-- }
    $opening = Get-OpeningBalance $row
    $continues = ($entry.Dt -ge $row.Dt -and (Get-OpeningBalance $entry) -eq $row.Bal) -or
        ($entry.Dt -le $row.Dt -and $opening -eq $entry.Bal)
    if ($continues) {
        $match.Match = 'missing'; $match.Separate = $true
    } elseif ($row.EventId -or ($previous -ge 0 -and $null -ne $rows[$previous].Bal -and
        [Math]::Abs($opening - $rows[$previous].Bal) -le $Script:BalanceTolerance)) {
        $match.Match = 'ambiguous'
        $match.CandidateIndices = @($match.RowIndex)
        $match.Candidates = @($row)
    } else { return }
    $match.Row = $null; $match.RowIndex = -1
}

function Get-HtmlEntryMatches {
    # IDs and exact fields reserve all known pairs before a weaker window match is tried.
    # One row satisfies one occurrence; distinct IDs keep same-second IP fees distinct.
    param([array]$rows, [array]$entries, [bool]$computed, [switch]$ExactOnly)
    $byId = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $byExact = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    $byAmount = @{}
    $reserved = [Collections.Generic.HashSet[int]]::new()
    for ($i = 0; $i -lt $rows.Count; $i++) {
        $row = $rows[$i]
        if ($row.Css -eq 'unknown') { continue }
        $exactKey = Get-HtmlExactKey $row
        $amountKey = Get-HtmlAmountKey $row
        if (-not $byExact.ContainsKey($exactKey)) { $byExact[$exactKey] = [System.Collections.Generic.List[int]]::new() }
        if (-not $byAmount.ContainsKey($amountKey)) { $byAmount[$amountKey] = [System.Collections.Generic.List[int]]::new() }
        $byExact[$exactKey].Add($i)
        $byAmount[$amountKey].Add($i)
        if ($row.EventId) {
            if (-not $byId.ContainsKey($row.EventId)) { $byId[$row.EventId] = [System.Collections.Generic.List[int]]::new() }
            $byId[$row.EventId].Add($i)
        }
    }

    $matches = @(for ($i = 0; $i -lt $entries.Count; $i++) {
        @{ Entry = $entries[$i]; Row = $null; Match = 'missing'; Index = $i; RowIndex = -1; Candidates = @(); CandidateIndices = @() }
    })
    $seenIds = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($m in $matches) {
        $x = $m.Entry
        if (-not $x.EventId) { continue }
        if ($seenIds.ContainsKey($x.EventId)) {
            $first = $seenIds[$x.EventId]
            if (Test-SameEntry $first.Entry $x $computed) { $m.Match = 'duplicate' }
            else { $m.Match = 'ambiguous'; $first.Match = 'ambiguous' }
            continue
        }
        $seenIds[$x.EventId] = $m
        if (-not $byId.ContainsKey($x.EventId)) { continue }
        $indices = $byId[$x.EventId]
        foreach ($i in $indices) { [void]$reserved.Add($i) }
        if ($indices.Count -ne 1 -or -not (Test-HtmlEntryFields $x $rows[$indices[0]])) {
            $m.Match = 'ambiguous'
            $m.CandidateIndices = @($indices)
            $m.Candidates = @($indices | ForEach-Object { $rows[$_] })
            if ($indices.Count -eq 1) { $m.RowIndex = $indices[0]; $m.Row = $rows[$m.RowIndex] }
            continue
        }
        $m.Match = 'id'; $m.RowIndex = $indices[0]; $m.Row = $rows[$m.RowIndex]
    }

    foreach ($m in $matches) {
        $x = $m.Entry
        $m.ExactKey = Get-HtmlExactKey $x
        $m.Priority = 2
        if ($m.Match -eq 'id') { $m.Priority = 0; continue }
        if ((Get-RowKind $x $computed) -ne 'anchor' -or $null -eq $x.Bal -or -not $byExact.ContainsKey($m.ExactKey)) { continue }
        foreach ($i in $byExact[$m.ExactKey]) {
            if (Test-SameEntry $x $rows[$i] $computed) { $m.Priority = 1; break }
        }
    }
    $ordered = $matches | Sort-Object { $_.Priority }, { -not $_.Entry.Selected }, { -not $_.Entry.EventId }, { $_.Entry.EventId }, { $_.Index }
    foreach ($m in $ordered) {
        $x = $m.Entry
        $exactKey = $m.ExactKey
        $anchor = (Get-RowKind $x $computed) -eq 'anchor'
        if ($m.Match -ne 'missing' -or -not $byExact.ContainsKey($exactKey)) { continue }
        $exact = @(foreach ($i in $byExact[$exactKey]) {
            $r = $rows[$i]
            if ($reserved.Contains($i) -or ($r.EventId -and $x.EventId)) {
                if (Test-SameEntry $x $r $computed) { $m.Match = 'duplicate'; $m.Row = $r; $m.RowIndex = $i }
                continue
            }
            $i
        })
        if ($m.Match -ne 'missing') { continue }
        if ($anchor -and $exact.Count) {
            $sameBalance = @($exact | Where-Object { Test-SameEntry $x $rows[$_] $computed })
            if ($sameBalance.Count) { $exact = $sameBalance }
            elseif ($exact.Count -gt 1 -or @($ordered | Where-Object {
                $_.Match -eq 'missing' -and $_.Index -ne $m.Index -and $_.ExactKey -ceq $exactKey -and
                $_.Entry.Bal -ne $x.Bal
            }).Count) {
                $m.Match = 'ambiguous'
                $m.CandidateIndices = @($exact)
                $m.Candidates = @($exact | ForEach-Object { $rows[$_] })
                foreach ($i in $exact) { [void]$reserved.Add($i) }
                continue
            }
        }
        if ($exact.Count) {
            $m.Match = 'exact'; $m.RowIndex = $exact[0]; $m.Row = $rows[$m.RowIndex]
            Protect-HtmlBalance $m $rows $computed
            if ($m.RowIndex -ge 0) { [void]$reserved.Add($m.RowIndex) }
        }
    }
    if ($ExactOnly) { return $matches }

    $windowUses = @{}
    foreach ($m in $matches) {
        if ($m.Match -ne 'missing' -or $m.Separate) { continue }
        $x = $m.Entry
        $t = ConvertFrom-Stamp ($x.Dt -replace '\.', '-')
        if (-not $t) { throw 'invalid statement entry date' }
        $bucket = $byAmount[(Get-HtmlAmountKey $x)]
        if ($null -eq $bucket) { continue }
        $m.Candidates = @(foreach ($i in $bucket) {
            $r = $rows[$i]
            if ($reserved.Contains($i) -or ($x.EventId -and $r.EventId)) { continue }
            if ($computed -and (Get-NormalizedComment $r.Comment) -cne (Get-NormalizedComment $x.Comment)) { continue }
            $time = ConvertFrom-Stamp ($r.Dt -replace '\.', '-')
            if (-not $time -or [Math]::Abs(($time - $t).TotalSeconds) -gt 120) { continue }
            $windowUses[$i] = 1 + $windowUses[$i]
            $i
        })
    }
    foreach ($m in $matches) {
        if ($m.Match -ne 'missing' -or -not $m.Candidates.Count) { continue }
        if ($m.Candidates.Count -eq 1 -and $windowUses[$m.Candidates[0]] -eq 1 -and
            (Get-NormalizedComment $m.Entry.Comment) -ceq (Get-NormalizedComment $rows[$m.Candidates[0]].Comment)) {
            $m.Match = 'window'; $m.RowIndex = $m.Candidates[0]; $m.Row = $rows[$m.RowIndex]
        } else { $m.Match = 'ambiguous' }
        $m.CandidateIndices = @($m.Candidates)
        $m.Candidates = @($m.Candidates | ForEach-Object { $rows[$_] })
        if ($m.Match -eq 'window') { Protect-HtmlBalance $m $rows $computed }
    }
    return $matches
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
    if ($leftover) { throw 'unexpected markup outside statement rows' }
    $items = [System.Collections.Generic.List[object]]::new()
    $stats = @{ Rows = $ms.Count; Duplicates = 0; Added = 0; Corrected = 0; Tagged = 0; UnknownBefore = 0; Moved = 0; Ambiguous = 0 }
    $seq = 0
    $prevDt = ''
    foreach ($m in $ms) {
        $r = ConvertTo-HtmlRow $m
        $seq++
        if ([string]::CompareOrdinal($r.Dt, $prevDt) -lt 0) { $stats.Moved++ } else { $prevDt = $r.Dt }
        if ($r.Css -eq 'unknown') { $stats.UnknownBefore++; continue }
        $r.Seq = $seq
        $items.Add($r)
    }
    $matches = @(Get-HtmlEntryMatches $items.ToArray() $extra $computed)
    foreach ($m in $matches) {
        if ($m.Match -eq 'ambiguous') { $stats.Ambiguous++; continue }
        if ($m.Match -eq 'duplicate') { continue }
        $x = $m.Entry
        $twin = $m.Row
        if ($twin) {
            if (-not $twin.EventId -and $x.EventId -and $m.Match -eq 'exact') {
                $twin.EventId = $x.EventId
                $twin.Raw = $null
                $stats.Tagged++
            }
            if ((Get-RowKind $twin $computed) -eq 'anchor' -and $null -ne $x.Bal -and
                ($null -eq $twin.Bal -or [Math]::Abs($twin.Bal - $x.Bal) -gt $Script:AmountTolerance)) {
                $twin.Bal = $x.Bal
                $twin.Raw = $null
                $stats.Corrected++
            }
            continue
        }
        $seq++
        $added = $x.Clone()
        $added.Seq = $seq
        $items.Add($added)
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
    $out = Update-FooterCounters $out $ops $seg.Unknown -Absolute
    $stats.UnknownAfter = $seg.Unknown
    $stats.RowsAfter = $seg.Rows.Count
    $changes = @(Get-HtmlStatementDiff $html $out $matches)
    return @{ Html = $out; Stats = $stats; Matches = $matches; Changes = $changes; Changed = ($changes.Count -gt 0 -or $stats.Moved -gt 0) }
}

function Get-NormalizedComment {
    param([string]$text)
    return ([Net.WebUtility]::HtmlDecode($text) -replace '\s+', ' ').Trim()
}

function Get-StatementRowView {
    param($row)
    if ($row) {
        return [ordered]@{ EventId = $row.EventId; Kind = $row.Css; DateTime = $row.Dt; Income = $row.Inc; Expense = $row.Exp; Balance = $row.Bal }
    }
}

function Get-HtmlStatementDiff {
    param([string]$before, [string]$after, [array]$matches)
    $oldRows = @(Get-HtmlRows $before)
    $newRows = @(Get-HtmlRows $after)
    $byRaw = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    for ($i = 0; $i -lt $newRows.Count; $i++) {
        $raw = $newRows[$i].Raw
        if (-not $byRaw.ContainsKey($raw)) { $byRaw[$raw] = [Collections.Generic.Queue[int]]::new() }
        $byRaw[$raw].Enqueue($i)
    }
    $used = [Collections.Generic.HashSet[int]]::new()
    $oldChanges = @(for ($i = 0; $i -lt $oldRows.Count; $i++) {
        $r = $oldRows[$i]
        if ($byRaw.ContainsKey($r.Raw) -and $byRaw[$r.Raw].Count) { [void]$used.Add($byRaw[$r.Raw].Dequeue()) }
        else { $r.Seq = $i + 1; $r }
    })
    $newChanges = @(for ($i = 0; $i -lt $newRows.Count; $i++) {
        if (-not $used.Contains($i)) { $newRows[$i] }
    })
    $reasons = @{}
    foreach ($m in $matches) {
        if ($m.Row -and $m.Row.Seq) { $reasons[$m.Row.Seq] = $m.Match }
    }
    $paired = [Collections.Generic.HashSet[int]]::new()
    foreach ($prior in $oldChanges) {
        $exact = Get-HtmlExactKey $prior
        $twins = [System.Collections.Generic.List[int]]::new()
        $sameIds = [System.Collections.Generic.List[int]]::new()
        for ($i = 0; $i -lt $newChanges.Count; $i++) {
            if ($paired.Contains($i)) { continue }
            $next = $newChanges[$i]
            if ($prior.EventId -and $next.EventId) {
                if ($prior.EventId -ceq $next.EventId) { $sameIds.Add($i) }
            } elseif ($exact -ceq (Get-HtmlExactKey $next)) { $twins.Add($i) }
        }
        if ($sameIds.Count) { $twins = $sameIds }
        $old = Get-StatementRowView $prior
        if ($twins.Count -eq 1) {
            [void]$paired.Add($twins[0])
            $next = $newChanges[$twins[0]]
            if ($prior.EventId -ceq $next.EventId -and (Test-HtmlEntryFields $prior $next) -and $prior.Bal -eq $next.Bal) { continue }
            $reason = if ($reasons.ContainsKey($prior.Seq)) { $reasons[$prior.Seq] } else { 'balance reconstruction' }
            [ordered]@{ Change = 'updated'; Reason = $reason; Before = $old; After = (Get-StatementRowView $next) }
        } else {
            $reason = if ($prior.Css -eq 'unknown') { 'recomputed difference' } else { 'duplicate row' }
            [ordered]@{ Change = 'removed'; Reason = $reason; Before = $old; After = $null }
        }
    }
    for ($i = 0; $i -lt $newChanges.Count; $i++) {
        if ($paired.Contains($i)) { continue }
        $next = $newChanges[$i]
        $reason = if ($next.Css -eq 'unknown') { 'recomputed difference' } else { 'archive SMS' }
        [ordered]@{ Change = 'added'; Reason = $reason; Before = $null; After = (Get-StatementRowView $next) }
    }
    foreach ($m in $matches) {
        if ($m.Match -eq 'ambiguous') {
            [ordered]@{ Change = 'ambiguous'; Reason = 'competing statement rows or conflicting ID'; Before = @($m.Candidates | ForEach-Object { Get-StatementRowView $_ }); After = (Get-StatementRowView $m.Entry) }
        }
    }
}

function Clear-StatementAlert {
    param([string]$bank)
    if (-not $Script:Marks.HtmlGaveUp.ContainsKey($bank)) { return }
    $Script:Marks.HtmlGaveUp.Remove($bank)
    if (-not (Save-Parts)) { throw 'cannot save statement recovery mark' }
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
    $repairState = $apply -and (Test-Path -LiteralPath $pendingPath -PathType Leaf)
    if ($repairState -and (-not (Load-Parts -Inspect) -or $Script:StateUsingBackup)) { throw 'cannot safely update statement marks' }
    $banks = if ($which -eq 'all') { @($Script:BankArchives.Keys) } else { @($which) }
    foreach ($b in $banks) { if (-not $Script:BankArchives.Contains($b)) { Write-Host "Unknown bank '$b': $(@($Script:BankArchives.Keys) -join ', ') or all"; return 2 } }
    $lines = @()
    $issues = [Collections.Generic.List[object]]::new()
    if ($fromArchive) { $lines = Read-ArchiveRecords $issues }
    if ($issues.Count) {
        foreach ($issue in $issues) { Write-Host "Review source $($issue.Source), line $($issue.Line): $($issue.Kind)" }
        return 1
    }
    $previewDir = Join-Path $DataRoot 'check\rebuild-preview'
    [void][IO.Directory]::CreateDirectory($previewDir)
    $errors = 0
    foreach ($bank in $banks) {
        $cfg = $Script:BankArchives[$bank]
        $path = Join-Path $archiveDir $cfg.File
        if (-not (Test-Path -LiteralPath $path)) { Write-Host "$($cfg.File): not found"; $errors++; continue }
        $html = Read-TextFile $path
        $extra = @(foreach ($l in $lines) {
            if ($l.Sender -cne $bank -or $l.Incomplete -or (Test-IncompleteSms $l.Sender $l.Text)) { continue }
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
        $diff = [ordered]@{ Bank = $bank; DifferencesAdded = @($r.Changes | Where-Object { $_.Change -eq 'added' -and $_.After.Kind -eq 'unknown' }).Count
            DifferencesRemoved = @($r.Changes | Where-Object { $_.Change -eq 'removed' -and $_.Before.Kind -eq 'unknown' }).Count
            Changes = $r.Changes }
        Write-Host ($diff | ConvertTo-Json -Depth 6 -Compress)
        $preview = Join-Path $previewDir $cfg.File
        [System.IO.File]::WriteAllText($preview, $out, [System.Text.UTF8Encoding]::new($true))
        Write-Host "  preview: $preview"
        if ($apply -and -not $s.Ambiguous) {
            $backup = Get-ArchiveBackup $path ".bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')-$(New-ShortId)"
            Copy-Item -LiteralPath $path -Destination $backup -ErrorAction Stop
            if ((Get-FileHash -LiteralPath $backup -ErrorAction Stop).Hash -cne (Get-FileHash -LiteralPath $path -ErrorAction Stop).Hash) {
                throw 'statement backup verification failed'
            }
            Write-FileAtomic $path $out ([System.Text.UTF8Encoding]::new($true))
            if ($repairState) { Clear-StatementAlert $bank }
            Write-Host "  written; previous page kept as $backup"
        }
    }
    if ($errors) { return 1 }
    return 0
}

function Get-SmsExplanation {
    param([hashtable]$message, $contract=$null, [switch]$SkipCrmRoute)
    $parsed = $null
    $class = 'non-bank'
    if ($message.IsIncomplete -or (Test-IncompleteSms $message.PhoneName $message.Text)) {
        $class = if ($message.Text -match 'multipart conflict') { 'ambiguous' } else { 'incomplete' }
    } elseif ($Script:BankArchives.Contains([string]$message.PhoneName)) {
        $parsed = ConvertFrom-BankSms $message.PhoneName $message.Text
        if ($parsed) {
            $class = if ($parsed.Css -eq 'snapshot') { 'snapshot' } elseif ($parsed.Amount -gt 0) { 'operation' } else { 'suspicious' }
        } else { $class = if (Test-FinancialText $message.Text) { 'unknown-format' } else { 'non-financial' } }
    }
    $crm = 'not-an-operation'
    if ($class -in 'operation','snapshot' -and -not $SkipCrmRoute) {
        $crm = 'unverified format; verify CRM import separately'
        if (-not $contract) { $contract = Get-BankContract }
        $format = $message.Text.Trim() -replace '\s+', ' '
        $contractBank = Get-ContractBank $message.PhoneName
        $examples = @($contract.cases | Where-Object { $_.bank -eq $contractBank -and ($_.text.Trim() -replace '\s+', ' ') -ceq $format })
        if ($examples.Count -eq 1) {
            $crm = if ($examples[0].crm) { 'sms-parser; verify CRM import separately' } else { 'HTML-only; excluded from CRM SMS parser' }
        }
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

function Get-StatementPage {
    param([string]$name, [hashtable]$cache)
    if ($cache.ContainsKey($name)) { return $cache[$name] }
    $bank = $Script:BankArchives[$name]
    $path = Join-Path $archiveDir $bank.File
    $page = @{ Bank=$name; Path=$path; Computed=$bank.Computed; State=''; Rows=@() }
    try {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $page.State = 'missing-page' }
        else {
            $page.Html = Read-TextFile $path
            $body = Get-TableBody $page.Html
            if ($Script:RowRegex.Replace($body.Text, '').Trim()) { throw 'invalid statement rows' }
            $page.Rows = @(Get-HtmlRows $page.Html)
        }
    } catch { $page.State = 'unreadable-page' }
    $cache[$name] = $page
    return $page
}

function Get-StatementEntry {
    param([hashtable]$message, $explanation, [bool]$computed)
    if ($explanation.Classification -notin 'operation','snapshot') { return }
    $entry = New-HtmlEntry $explanation.Parsed $explanation.Date $computed
    $entry.EventId = [string]$message.EventId
    $entry.Message = $message
    return $entry
}

function Get-StatementMatchState {
    param($match, [bool]$computed)
    if ($match.Match -eq 'ambiguous') { if ($match.Row) { return 'differs' }; return 'ambiguous' }
    if (-not $match.Row) { return 'missing-operation' }
    if ($match.Match -eq 'duplicate') { return 'duplicate-operation' }
    $row = $match.Row; $entry = $match.Entry
    if (-not (Test-HtmlEntryFields $row $entry)) { return 'differs' }
    if ((Get-RowKind $row $computed) -eq 'anchor' -and (($null -eq $row.Bal) -ne ($null -eq $entry.Bal) -or
        ($null -ne $row.Bal -and [Math]::Abs($row.Bal - $entry.Bal) -ge $Script:AmountTolerance))) { return 'differs' }
    return 'present'
}

function Get-HtmlEvidence {
    param([hashtable]$message, $explanation, [hashtable]$cache=@{})
    if ($explanation.Classification -notin 'operation','snapshot') { return 'not-required' }
    $page = Get-StatementPage $message.PhoneName $cache
    if ($page.State) { return $page.State }
    $entry = Get-StatementEntry $message $explanation $page.Computed
    $match = Get-HtmlEntryMatches $page.Rows @($entry) $page.Computed -ExactOnly | Select-Object -First 1
    return (Get-StatementMatchState $match $page.Computed)
}

function Get-ReplayHtmlPlan {
    param($allMessages, $selectedMessages, $index, [hashtable]$cache)
    $selected = @{}; $banks = @{}; $evidence = @{}; $writes = @{}
    foreach ($m in $selectedMessages) {
        if ($Script:BankArchives.Contains([string]$m.PhoneName)) { $banks[$m.PhoneName] = $true }
        $selected[[string]$m.EventId] = $true
    }
    $pages = [Collections.Generic.List[object]]::new()
    foreach ($name in $banks.Keys) {
        $page = Get-StatementPage $name $cache
        if ($page.State) { continue }
        $entries = @(foreach ($m in $allMessages) {
            if ($m.PhoneName -cne $name) { continue }
            $entry = Get-StatementEntry $m (Get-SmsExplanation $m -SkipCrmRoute) $page.Computed
            if ($entry) { $entry.Selected = $selected.ContainsKey($entry.EventId); $entry }
        })
        $content = $page.Html
        $matches = @(Get-HtmlEntryMatches $page.Rows $entries $page.Computed -ExactOnly)
        $affected = [Collections.Generic.List[string]]::new()
        try {
            # Assign identities to reserved rows before any insertion changes the table.
            foreach ($match in $matches) {
                $entry = $match.Entry; $id = $entry.EventId
                if (-not $selected.ContainsKey($id)) { continue }
                $state = Get-StatementMatchState $match $page.Computed
                $evidence[$id] = $state
                if ($state -ne 'present' -or $match.Row.EventId -or (Get-ArchiveComparison $entry.Message $index) -in 'differs','other form') { continue }
                $body = Get-TableBody $content
                $rowMatches = $Script:RowRegex.Matches($body.Text)
                $at = $body.Start + $rowMatches[$match.RowIndex].Index
                $content = $content.Insert($at, "<!-- sms-event:$id -->")
                $writes[$id] = 'link-legacy-row'; $affected.Add($id)
            }
            foreach ($match in $matches) {
                $entry = $match.Entry; $id = $entry.EventId
                if (-not $selected.ContainsKey($id) -or $evidence[$id] -ne 'missing-operation' -or
                    (Get-ArchiveComparison $entry.Message $index) -in 'differs','other form') { continue }
                $change = Add-HtmlEntry $content $entry $page.Computed
                if ($change.Result -eq 'duplicate') { $evidence[$id] = 'duplicate-operation'; continue }
                $content = $change.Html
                $writes[$id] = 'add-operation'; $affected.Add($id)
            }
        } catch {
            $page.State = 'unreadable-page'
            foreach ($entry in $entries) { $evidence[$entry.EventId] = $page.State; $writes.Remove($entry.EventId) }
            continue
        }
        if ($affected.Count) { $pages.Add(@{ Path=$page.Path; Bank=$name; Html=$content; EventIds=$affected }) }
    }
    return @{ Pages=$pages; Evidence=$evidence; Writes=$writes }
}

function Test-MessageSelection {
    param([hashtable]$message, [string]$since, [string]$until, [string[]]$keys)
    if ($since -and $message.Date -lt $since) { return $false }
    if ($until -and $message.Date -gt $until) { return $false }
    if ($keys.Count -and -not @($message.PduKeys | Where-Object { $_ -in $keys }).Count) { return $false }
    return $true
}

function Get-SelectedReplayFailures {
    param($replay, [string[]]$keys, [string]$since, [string]$until)
    foreach ($failure in $replay.Failed) {
        if (($keys.Count -and $failure.PduKey -in $keys) -or (-not $keys.Count -and -not ($since -or $until))) { $failure }
    }
}

function Get-ReplayKeyResults {
    param($replay, $messages, [string[]]$keys)
    if (-not $keys.Count) { return }
    $all = @{}; $selected = @{}; $failed = @{}
    foreach ($m in $replay.Messages) { foreach ($key in $m.PduKeys) { if ($key) { $all[$key] = $true } } }
    foreach ($m in $messages) { foreach ($key in $m.PduKeys) { if ($key) { $selected[$key] = $m } } }
    foreach ($f in $replay.Failed) { $failed[$f.PduKey] = $f.Reason }
    foreach ($key in ($keys | Select-Object -Unique)) {
        $status = if ($selected[$key]) { 'selected' } elseif ($all[$key]) { 'outside selected dates' }
                  elseif ($failed[$key]) { $failed[$key] } else { 'not found' }
        @{ PduKey=$key; State=$status; Message=$selected[$key] }
    }
}

function Get-RepairAction {
    param([hashtable]$message, $explanation, [string]$archive, [string]$html, [bool]$partial, [string]$htmlWrite)
    $saved = $message.StateOnly -or $explanation.SavedOutbox -gt 0 -or $explanation.SavedPartGroups -gt 0
    $missingArchive = $archive -eq 'missing'
    $missingHtml = $html -in 'missing-operation','missing-page'
    if ($archive -eq 'present' -and $html -in 'present','not-required','duplicate-operation' -and -not $htmlWrite) { return }
    $automatic = $false
    $action = if ($partial) { 'Review source errors before applying repairs' }
    elseif ($archive -in 'differs','other form' -or $explanation.Classification -in 'ambiguous','suspicious') { 'Review contradictory evidence' }
    elseif ($html -in 'missing-page','unreadable-page') {
        if ($saved) { 'Restore verified HTML page from backup, then resume saved outbox and repeat Audit' }
        else { 'Restore verified HTML page from backup, then repeat Audit' }
    }
    elseif ($html -in 'ambiguous','differs') { 'Review statement row identity and bank-reported fields' }
    elseif ($saved) { 'Resume saved outbox; incomplete groups require review' }
    elseif ($explanation.Classification -eq 'incomplete') { $automatic = $missingArchive; 'Replay: preserve INCOMPLETE history in TSV' }
    elseif ($message.ArchiveOnly) { $automatic = $true; 'RebuildHtml -FromArchive' }
    else { $automatic = $true; 'Replay' }
    return [ordered]@{ EventId=$message.EventId; PduKeys=@($message.PduKeys); Date=$explanation.Date; Bank=$message.PhoneName
        Action=$action; MissingArchive=$missingArchive; MissingHtml=$missingHtml; HtmlWrite=$htmlWrite; Automatic=$automatic; Apply=$false }
}

function Assert-DayRange {
    param([string]$since, [string]$until)
    foreach ($day in $since, $until) {
        if ($day) { [void][datetime]::ParseExact($day, 'yyyy.MM.dd', [Globalization.CultureInfo]::InvariantCulture) }
    }
    if ($since -and $until -and $since -gt $until) { throw '-Since must not be after -Until' }
}

function Read-AuditState {
    if (-not (Test-Path -LiteralPath $pendingPath)) {
        if (Test-Path -LiteralPath "$pendingPath.bak") { return @{ Status='unreadable'; State=$null } }
        return @{ Status='missing'; State=$null }
    }
    try { return @{ Status='loaded'; State=(Read-GatewayStateFile $pendingPath) } }
    catch { return @{ Status='unreadable'; State=$null } }
}

function Get-StatementAudit {
    param($messages, [string]$since, [string]$until, [string[]]$keys, [hashtable]$cache)
    $entriesByBank = @{}; $ids = @{}
    foreach ($m in $messages) {
        $name = [string]$m.PhoneName
        if (-not $Script:BankArchives.Contains($name)) { continue }
        if ($m.EventId -and (Test-MessageSelection $m $since $until $keys)) { $ids[$m.EventId] = $true }
        $entry = Get-StatementEntry $m $m.Explanation $Script:BankArchives[$name].Computed
        if (-not $entry) { continue }
        $entry.Selected = $keys.Count -gt 0 -and $m.EventId -and $ids.ContainsKey($m.EventId)
        if (-not $entriesByBank.ContainsKey($name)) { $entriesByBank[$name] = [Collections.Generic.List[object]]::new() }
        $entriesByBank[$name].Add($entry)
    }
    foreach ($name in $Script:BankArchives.Keys) {
        $page = Get-StatementPage $name $cache
        $matched = @{}; $idCounts = @{}; $selectedRows = @{}
        foreach ($entry in $entriesByBank[$name]) { $entry.Message.HtmlEvidence = $page.State }
        if ($page.State) { continue }
        $entries = $entriesByBank[$name]
        if ($entries) {
            foreach ($match in (Get-HtmlEntryMatches $page.Rows $entries.ToArray() $page.Computed -ExactOnly)) {
                $status = Get-StatementMatchState $match $page.Computed
                $match.Entry.Message.HtmlEvidence = $status
                $selected = $match.Entry.EventId -and $ids.ContainsKey($match.Entry.EventId)
                if ($match.RowIndex -ge 0) {
                    if ($status -ne 'duplicate-operation') { $matched[$match.RowIndex] = $status }
                    if ($selected) { $selectedRows[$match.RowIndex] = $true }
                }
                if ($status -eq 'ambiguous') {
                    foreach ($i in $match.CandidateIndices) {
                        $matched[$i] = 'ambiguous'
                        if ($selected) { $selectedRows[$i] = $true }
                    }
                }
            }
        }
        foreach ($row in $page.Rows) { if ($row.EventId) { $idCounts[$row.EventId] = 1 + $idCounts[$row.EventId] } }
        for ($i = 0; $i -lt $page.Rows.Count; $i++) {
            $row = $page.Rows[$i]
            $day = ($row.Dt -split ' ', 2)[0]
            if (($since -and $day -lt $since) -or ($until -and $day -gt $until) -or
                ($keys.Count -and -not $selectedRows[$i] -and (-not $row.EventId -or -not $ids.ContainsKey($row.EventId)))) { continue }
            $kind = switch ($row.Css) {
                { $_ -in 'credit','debit' } { 'operation' }
                'snapshot' { 'snapshot' }
                'unknown' { 'reconciling-difference' }
                default { 'other' }
            }
            $status = if ($row.EventId -and $idCounts[$row.EventId] -gt 1) { 'duplicate-id' }
                      elseif ($matched.ContainsKey($i)) { $matched[$i] }
                      elseif ($kind -in 'operation','snapshot') { 'source-not-found' } else { 'derived-or-informational' }
            [ordered]@{ Bank=$name; Row=$i + 1; Date=$row.Dt; EventId=$row.EventId; Kind=$kind; State=$status
                LegacyIdentity=(-not $row.EventId -and $kind -in 'operation','snapshot'); Income=$row.Inc; Expense=$row.Exp; Balance=$row.Bal }
        }
    }
}

function Get-PipelineAudit {
    param([string]$from='journal', [string]$since='', [string]$until='', [string[]]$keys=@())
    Assert-DayRange $since $until
    $replay = Get-ReplayMessages $from
    $issues = New-ObjectList $replay.Issues
    $records = Read-ArchiveRecords $issues
    $saved = Read-AuditState; $state = $saved.State
    if ($saved.Status -eq 'unreadable') { $issues.Add(@{ Source='state'; Line=$null; Kind='invalid-state' }) }
    $results = [Collections.Generic.List[object]]::new()
    $plan = [Collections.Generic.List[object]]::new()
    $messages = [Collections.Generic.List[object]]::new()
    $contract = Get-BankContract
    $htmlCache = @{}
    $ids = @{}
    $lineCounts = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    foreach ($m in $replay.Messages) {
        if (-not (Test-MessageSelection $m $since $until @())) { continue }
        $messages.Add($m)
        $line = Format-ArchiveLine $m
        $lineCounts[$line] = 1 + $lineCounts[$line]
        if ($m.EventId) { $ids[$m.EventId] = $true }
    }
    $savedMessages = @($state.Outbox) + @(foreach ($group in $state.PendingMessages.Values) { New-GroupMessage $group $true })
    foreach ($m in $savedMessages) {
        if (-not $m -or -not (Test-MessageSelection $m $since $until @())) { continue }
        $line = Format-ArchiveLine $m
        if (($m.EventId -and $ids.ContainsKey($m.EventId)) -or (-not $m.EventId -and $lineCounts.ContainsKey($line))) { continue }
        $m.StateOnly = $true
        $messages.Add($m)
        $lineCounts[$line] = 1 + $lineCounts[$line]
        if ($m.EventId) { $ids[$m.EventId] = $true }
    }
    $index = New-ArchiveIndex $records $messages
    foreach ($r in $records) {
        $d, $t = $r.Dt -split ' '
        if (($since -and $d -lt $since) -or ($until -and $d -gt $until)) { continue }
        if ($lineCounts[$r.Line] -gt 0) { $lineCounts[$r.Line]--; continue }
        $messages.Add(@{ PhoneName=$r.Sender; Date=$d; Time=$t; Text=$r.Text; IsIncomplete=$r.Incomplete; ArchiveOnly=$true; ArchiveLine=$r.Line })
    }
    foreach ($m in $messages) { $m.Explanation = Get-SmsExplanation $m $contract }
    $htmlEvidence = @(Get-StatementAudit $messages $since $until $keys $htmlCache)
    foreach ($m in $messages) {
        if (-not (Test-MessageSelection $m $since $until $keys)) { continue }
        $e = $m.Explanation
        $archive = Get-ArchiveComparison $m $index
        $html = if ($m.HtmlEvidence) { $m.HtmlEvidence } else { 'not-required' }
        $counts = Get-SavedMessageCounts $m $state
        $e.Journal = $(if ($m.ArchiveOnly -or $m.StateOnly) { 'not-found' } else { 'present' })
        $e.SavedOutbox = $counts.Outbox; $e.SavedPartGroups = $counts.Parts; $e.Archive = $archive; $e.Html = $html
        $e.Delivery = @(Get-DeliveryEvidence $m $state)
        $results.Add($e)
        $action = Get-RepairAction $m $e $archive $html ($issues.Count -gt 0)
        if ($action) { $plan.Add($action) }
    }
    $bankPages = @(foreach ($name in $Script:BankArchives.Keys) {
        $page = $htmlCache[$name]
        @{ Bank=$name; State=$(if ($page.State) { $page.State } else { 'loaded' }) }
    })
    return [ordered]@{ Source=$from; Pdus=$replay.Pdus; DuplicatePdus=$replay.DuplicatePdus; State=$saved.Status; StateRecovery=$state.Marks.StateRecovery
        Coverage=$(if ($issues.Count) { 'partial' } else { 'readable-sources' }); SourceIssues=@($issues)
        ParseFailures=@(Get-SelectedReplayFailures $replay $keys $since $until); SourceFailuresWithUnknownDate=$replay.Failed.Count
        Messages=@($results); Plan=@($plan); HtmlPages=$bankPages; HtmlEvidence=$htmlEvidence
        Note='Rows without a source may predate the available journal and TSV. Review the evidence before applying a repair.' }
}

function ConvertFrom-CandidateRule {
    param($rule, [hashtable]$message)
    if ((Get-ContractBank $rule.bank) -cne (Get-ContractBank $message.PhoneName)) { return $null }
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
    $rule = Read-GatewayJsonFile $path
    $checks = @(foreach ($c in (Get-BankContract).cases) {
        $sample = @{ PhoneName=$c.bank; Text=$c.text }
        $p = ConvertFrom-CandidateRule $rule $sample
        $matched = [bool]$p
        if (-not $p) { $p = ConvertFrom-BankSms $c.bank $c.text }
        $ok = (-not $p -and -not $c.gateway) -or ($p -and $c.gateway -and $p.Css -eq $c.gateway.css -and
            [Math]::Abs([decimal]$p.Amount - [decimal]$c.gateway.amount) -lt $Script:AmountTolerance -and
            (($null -eq $p.Bal -and $null -eq $c.gateway.balance) -or ($null -ne $p.Bal -and $null -ne $c.gateway.balance -and [Math]::Abs($p.Bal - $c.gateway.balance) -lt $Script:AmountTolerance)) -and
            $p.Comment -ceq $c.gateway.comment)
        @{ Case=$c.id; CandidateMatched=$matched; ContractPassed=[bool]$ok; Parsed=$p }
    })
    return @{ Selected=(ConvertFrom-CandidateRule $rule $message); Contract=$checks
        ContractPassed=(@($checks | Where-Object { -not $_.ContractPassed }).Count -eq 0); Installed=$false }
}

function Get-MessageExplanation {
    param([string]$selection, [string]$from='journal', [string]$candidate='')
    $m = $null
    $history = $null; $replay = $null
    if ($selection -match '^archive:(\d+)$') {
        $n = [int]$Matches[1]
        $records = @((Read-ArchiveRecords) | Sort-Object { $_.Dt }, { $_.Sender }, { $_.Text }, { $_.LineNumber })
        if ($n -lt 1 -or $n -gt $records.Count) { throw 'archive record number is outside the archive' }
        $r = $records[$n-1]; $d, $t = $r.Dt -split ' '
        $m = @{ PhoneName=$r.Sender; Date=$d; Time=$t; Text=$r.Text; IsIncomplete=$r.Incomplete; ArchiveOnly=$true }
    } else {
        $replay = Get-ReplayMessages $from
        try { $history = Get-PduHistory $selection } catch { $history = @{ LastConfirmedStage='unknown'; State='unreadable' } }
        $found = @($replay.Messages | Where-Object { $selection -in $_.PduKeys })
        if ($found.Count -ne 1) {
            $failure = @($replay.Failed | Where-Object PduKey -eq $selection)
            if ($found.Count -gt 1 -or $failure.Count -or $history.Observations.Count) {
                return @{ PduKey=$selection; Classification=$(if ($found.Count -gt 1) { 'ambiguous' } elseif ($failure.Count) { 'parse-error' } else { 'unreconstructed' })
                    TimestampTrusted=$false; Reason=$failure[0].Reason; PduHistory=$history; MultipartReplay=$replay.Multipart[$selection]
                    Events=@($found | ForEach-Object { $_.EventId }); SourceIssues=@($replay.Issues) }
            }
            throw 'PDU hash must select exactly one reconstructed message'
        }
        $m = $found[0]
    }
    $explanation = Get-SmsExplanation $m
    if ($replay) {
        $explanation.PduHistory = $history
        $explanation.MultipartReplay = $replay.Multipart[$selection]
        $explanation.SourceIssues = @($replay.Issues)
    }
    $saved = Read-AuditState
    $explanation.Delivery = @(Get-DeliveryEvidence $m $saved.State)
    $explanation.DeliveryStateFile = $saved.Status
    if ($candidate) { $explanation.Candidate = Get-CandidatePreview $candidate $m }
    return $explanation
}

function Import-SiteSettings {
    $path = Join-Path $DataRoot 'site.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $site = Read-GatewayJsonFile $path
    $name = 'IP-Business'
    if ($site.ContainsKey('business_bank_name')) {
        $name = $site.business_bank_name
        if ($name -isnot [string] -or $name -notmatch '^[\p{L}\p{N}][\p{L}\p{N} _-]{0,63}$' -or
            ($name -cne 'IP-Business' -and $name -in $Script:BankArchives.Keys)) {
            throw 'site.json: invalid business_bank_name'
        }
    }
    $bank = $Script:BankArchives['IP-Business']
    if ($site.ContainsKey('business_archive_file')) {
        if ($site.business_archive_file -isnot [string] -or $site.business_archive_file -notmatch '^ip_[a-z0-9_-]+_archive\.html$') {
            throw 'site.json: invalid business_archive_file'
        }
        $bank.File = $site.business_archive_file
    }
    if ($name -ne 'IP-Business') {
        foreach ($sender in @($phoneBook.Keys | Where-Object { $phoneBook[$_] -eq 'IP-Business' })) {
            $phoneBook[$sender] = $name
        }
        $Script:BankArchives.Remove('IP-Business')
        $Script:BankArchives.Insert(2, $name, $bank)
        $Script:BusinessBankName = $name
    }
    if ($site.ContainsKey('phone_aliases')) {
        if ($site.phone_aliases -isnot [hashtable]) { throw 'site.json: phone_aliases must be an object' }
        foreach ($sender in $site.phone_aliases.Keys) {
            $alias = $site.phone_aliases[$sender]
            if ($sender -match '["\x00-\x1f\x7f-\x9f]' -or $alias -isnot [string] -or -not $alias.Trim() -or $alias -match '["\x00-\x1f\x7f-\x9f]' -or
                $Script:BankSenderType.ContainsKey($sender) -or $alias.Trim() -in $Script:BankArchives.Keys -or $alias.Trim() -eq 'IP-Business') { throw 'site.json: invalid phone_aliases entry' }
            $phoneBook[$sender] = $alias
        }
    }
    if ($site.ContainsKey('sender_domain')) {
        if ($site.sender_domain -isnot [string] -or $site.sender_domain -notmatch '^[a-z0-9-]+(?:\.[a-z0-9-]+)+$') {
            throw 'site.json: invalid sender_domain'
        }
        $Script:SenderDomain = $site.sender_domain
    }
}

if ($dotSourced) { return }

$protocol = [Net.ServicePointManager]::SecurityProtocol
if ([int]$protocol -ne 0 -and -not ($protocol -band [Net.SecurityProtocolType]::Tls12)) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

try { Import-SiteSettings } catch { Write-Host "$_"; exit 1 }

$Script:LogToConsole = $maintenance
if ($maintenance) { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 }
if ($Audit -or $Explain) {
    try {
        $result = if ($Audit) { Get-PipelineAudit $From $Since $Until $PduKey } else { Get-MessageExplanation $Explain $From $CandidateRule }
        ConvertTo-Json -InputObject $result -Depth 14
        exit 0
    } catch { Write-Host "Analysis failed: $_"; exit 1 }
}
if ($QueueRetry) {
    try { ConvertTo-Json -InputObject (New-RetryRequest $JobId $Channel $Apply) -Depth 6; exit 0 }
    catch { Write-Host "Retry request failed: $_"; exit 1 }
}
if ($PreviewRetry) {
    try { ConvertTo-Json -InputObject (Get-RetryPreview $JobId $Channel) -Depth 6; exit 0 }
    catch { Write-Host "Retry preview failed: $_"; exit 1 }
}
if ($Diagnose) { exit (Invoke-Diagnose) }
if ($Replay) { exit (Invoke-Replay $From $Since $Apply $PduKey $Until) }
if ($RebuildHtml) { exit (Invoke-RebuildHtml $RebuildHtml $FromArchive $Apply) }

# Initialization
try { $config = Read-GatewayConfig } catch { Write-Host "$_"; exit 1 }
$channels = Get-NotificationChannels $config
$email = if ($channels.Email) { $config.email }
$mail_srv = if ($channels.Email) { $config.mail_srv }
$mail_port = $config.mail_port
$login = $config.login
$pass = $config.pass
$modemFriendlyName = $config.modemFriendlyName
$tg_token = if ($channels.Telegram) { $config.telegram_bot_token }
$tg_chat_id = if ($channels.Telegram) { $config.telegram_chat_id }
try { $gatewayLock = Enter-DataLock } catch { Write-Host 'Data directory is locked by another gateway or maintenance process.'; exit 2 }
try {
$Script:Version = Get-ScriptVersion $PSCommandPath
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
        Flush-PendingJournal
        Invoke-RetryRequest
        $appeared = $Script:Health.Modem -in 'missing','starting'
        $previousInstance = $Script:ModemPortInstance
        $portName = Get-ModemPort
        if ($portName) {
            Update-ActiveModem $previousInstance $appeared
            $result = Invoke-ModemCycle $portName
        } else {
            $result = 'missing'
        }
        # A pass that did not get the list did not flush overdue multipart groups either.
        if ($result -ne 'ok') { Invoke-IdleFlush }
        Update-ModemHealth $result $portName
        Write-Status
        $usbActions = $Script:Health.UsbActions
        Invoke-ModemRecovery ([bool]$portName)
        if ($Script:Health.UsbActions -ne $usbActions) { Write-Status }
        Invoke-Delivery ((Get-Date).AddSeconds($Script:NotifyBudgetSec))
        Write-Status
    } catch {
        Write-Host "Loop error: $_"
        Write-LogThrottled 'loop' "LOOP ERROR: $_ $($_.InvocationInfo.PositionMessage)"
    }
    Write-Host "wait 15 sec ..."
    Start-Sleep -Seconds 15
}
} finally { $gatewayLock.Dispose() }
