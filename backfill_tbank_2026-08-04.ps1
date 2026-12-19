# One-off: fill the freshly created T-Bank HTML archive with the operations that are
# already sitting in _sms_archive.txt (Oct 2025 … Aug 2026).
#
# The pipeline learned to parse T-Bank on 2026-08-04, so every earlier message was written
# to the text archive and nowhere else. This script replays them through THE SAME
# Update-HtmlArchive from sms.ps1 — no second copy of the parsing rules, otherwise the
# backfilled rows would drift from the rows written from now on.
#
# Idempotent by refusing to run twice: a non-empty archive is left alone. The rows are built
# in a scratch copy and -HtmlPath is written once at the end, so a run that fails halfway
# leaves the archive empty and can simply be repeated.
param(
    [string]$ArchiveTxt = (Join-Path $PSScriptRoot 'archive\_sms_archive.txt'),
    [string]$HtmlPath   = (Join-Path $PSScriptRoot 'archive\tbank_archive.html')
)
$ErrorActionPreference = 'Stop'

$HtmlPath = Convert-Path -LiteralPath $HtmlPath
$targetRoot = [IO.Directory]::GetParent([IO.Path]::GetDirectoryName($HtmlPath)).FullName
. (Join-Path $PSScriptRoot 'sms.ps1') -DataRoot $targetRoot
$targetLock = Enter-DataLock
$workRoot = $null
try {
    $html = Read-TextFile $HtmlPath
    if ($html -match '<tr class="') {
        throw "$HtmlPath уже содержит операции — повторный прогон удвоил бы историю"
    }

    # Reuse the gateway's parser with archive paths pointing at a scratch copy.
    $workBase = Join-Path $PSScriptRoot '.tmp'
    $workDir = New-Item -ItemType Directory -Path $workBase -Force
    if ($workDir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Scratch directory is a reparse point' }
    $workRoot = Join-Path $workBase ('tbank-backfill-' + [guid]::NewGuid().ToString('N'))
    $workHtml = Join-Path $workRoot 'archive\tbank_archive.html'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $workHtml) | Out-Null
    Copy-Item -LiteralPath $HtmlPath $workHtml -Force
    . (Join-Path $PSScriptRoot 'sms.ps1') -DataRoot $workRoot

    # By the sender field: "T-Bank" inside the text of another bank's SMS is not a T-Bank operation.
    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $ArchiveTxt | Where-Object { $_ -match '^"[^"]*"\t"T-Bank"\t' })
    "строк T-Bank в архиве: $($lines.Count)"

    foreach ($line in $lines) {
        # Fields are split by tabs (none inside an SMS); only the outer quotes are the format's.
        $parts = $line -split "`t" | ForEach-Object { $_ -replace '^"|"$', '' }
        if ($parts.Count -lt 3) { continue }
        $stamp = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($parts[0], 'yyyy.MM.dd HH:mm:ss',
                [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$stamp)) {
            Write-Warning 'Skipping T-Bank archive record with an invalid timestamp.'
            continue
        }
        $d, $t = $parts[0] -split ' ', 2
        Update-HtmlArchive -message @{
            PhoneName = $parts[1]
            Text      = $parts[2]
            Date      = $d
            Time      = $t
        } | Out-Null
    }

    $html = Read-TextFile $workHtml
    $statementRows = [regex]::Matches($html, '<tr class="(\w+)">')
    if ($statementRows.Count -eq 0) { throw "Backfill stopped: no T-Bank statement rows generated from $ArchiveTxt" }

    # Align statement rows and add the historical backfill timestamp to the footer.
    $html = [regex]::Replace($html, '(?m)^\s+(<tr class=")', '      $1')
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
    $html = $html -replace '(Операций: \d+ &nbsp;\|&nbsp; Неизвестных: \d+)(?!\s*&nbsp;\|&nbsp; Создано)',
                           "`$1`n    &nbsp;|&nbsp; Создано: $stamp"
    Write-FileAtomic $HtmlPath $html ([Text.UTF8Encoding]::new($true))

    $rows = ($statementRows | Group-Object { $_.Groups[1].Value } |
             ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' '
    "строк в архиве: $rows"
    "итоговый остаток: $(Get-LastHtmlBalance $html)"
} finally {
    $targetLock.Dispose()
    if ($workRoot -and (Test-Path -LiteralPath $workRoot)) { Remove-Item -LiteralPath $workRoot -Recurse -Force }
}
