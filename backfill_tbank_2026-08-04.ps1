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

$html = [System.IO.File]::ReadAllText($HtmlPath, [System.Text.Encoding]::UTF8)
if ($html -match '<tr class="') {
    throw "$HtmlPath уже содержит операции — повторный прогон удвоил бы историю"
}

# Take the functions from the working script instead of reimplementing them.
$src   = Join-Path $PSScriptRoot 'sms.ps1'
$text  = [System.IO.File]::ReadAllText($src, [System.Text.Encoding]::UTF8)
$from  = $text.IndexOf('function Format-Bal')
$to    = $text.IndexOf('function Write-ArchiveFile')
if ($from -lt 0 -or $to -lt 0) { throw "в $src не найден блок HTML-функций" }
# Update-HtmlArchive builds archive paths from $PSScriptRoot, and inside Invoke-Expression
# that variable is empty. Point it at a scratch directory holding a copy of the archive.
$Script:ArchiveRoot = Join-Path ([IO.Path]::GetTempPath()) "tbank-backfill-$PID"
$workHtml = Join-Path $Script:ArchiveRoot 'archive\tbank_archive.html'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $workHtml) | Out-Null
Copy-Item -LiteralPath $HtmlPath $workHtml -Force
Invoke-Expression $text.Substring($from, $to - $from).Replace('$PSScriptRoot', '$Script:ArchiveRoot')

# By the sender field: "T-Bank" inside the text of another bank's SMS is not a T-Bank operation.
$lines = Get-Content -LiteralPath $ArchiveTxt | Where-Object { $_ -match '^"[^"]*"\t"T-Bank"\t' }
"строк T-Bank в архиве: $($lines.Count)"

foreach ($line in $lines) {
    # Fields are split by tabs (none inside an SMS); only the outer quotes are the format's.
    $parts = $line -split "`t" | ForEach-Object { $_ -replace '^"|"$', '' }
    if ($parts.Count -lt 3) { continue }
    $d, $t = $parts[0] -split ' ', 2
    Update-HtmlArchive -message @{
        PhoneName = $parts[1]
        Text      = $parts[2]
        Date      = $d
        Time      = $t
    }
}

$html = [System.IO.File]::ReadAllText($workHtml, [System.Text.Encoding]::UTF8)
Remove-Item -LiteralPath $Script:ArchiveRoot -Recurse -Force
# Update-HtmlArchive indents relative to the row it inserts before, so replaying an empty
# archive leaves a ragged left edge. The other archives are aligned to six spaces.
$html = [regex]::Replace($html, '(?m)^\s+(<tr class=")', '      $1')
# Footer: the same wording the other archives use.
$stamp = (Get-Date -Format 'yyyy-MM-dd HH:mm')
$html = $html -replace '(Операций: \d+ &nbsp;\|&nbsp; Неизвестных: \d+)(?!\s*&nbsp;\|&nbsp; Создано)',
                       "`$1`n    &nbsp;|&nbsp; Создано: $stamp"
[System.IO.File]::WriteAllText($HtmlPath, $html, [System.Text.Encoding]::UTF8)

$rows = ([regex]::Matches($html, '<tr class="(\w+)">') | Group-Object { $_.Groups[1].Value } |
         ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ' '
"строк в архиве: $rows"
"итоговый остаток: $(Get-LastHtmlBalance $html)"
