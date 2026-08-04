# One-off: fill the freshly created T-Bank HTML archive with the operations that are
# already sitting in _sms_archive.txt (Oct 2025 … Aug 2026).
#
# The pipeline learned to parse T-Bank on 2026-08-04, so every earlier message was written
# to the text archive and nowhere else. This script replays them through THE SAME
# Update-HtmlArchive from sms.ps1 — no second copy of the parsing rules, otherwise the
# backfilled rows would drift from the rows written from now on.
#
# Idempotent by refusing to run twice: a non-empty archive is left alone.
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
# that variable is empty. Point it at the parent of the target archive/ directory, so the
# function writes exactly into -HtmlPath.
$Script:ArchiveRoot = Split-Path -Parent (Split-Path -Parent (Resolve-Path $HtmlPath))
Invoke-Expression $text.Substring($from, $to - $from).Replace('$PSScriptRoot', '$Script:ArchiveRoot')

$lines = Get-Content -LiteralPath $ArchiveTxt | Where-Object { $_ -match '"T-Bank"' }
"строк T-Bank в архиве: $($lines.Count)"

foreach ($line in $lines) {
    $parts = $line -split "`t"
    if ($parts.Count -lt 3) { continue }
    $stamp = $parts[0].Trim('"')
    $d, $t = $stamp -split ' ', 2
    Update-HtmlArchive -message @{
        PhoneName = $parts[1].Trim('"')
        Text      = $parts[2].Trim('"')
        Date      = $d
        Time      = $t
    }
}

$html = [System.IO.File]::ReadAllText($HtmlPath, [System.Text.Encoding]::UTF8)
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
