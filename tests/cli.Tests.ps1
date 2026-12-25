BeforeAll {
    $root = Join-Path $TestDrive 'data'
    $gateway = Join-Path $PSScriptRoot '..\sms.ps1'
    foreach ($directory in 'archive','check','log') {
        [void][IO.Directory]::CreateDirectory((Join-Path $root $directory))
    }
    . $gateway -DataRoot $root
    foreach ($bank in $Script:BankArchives.Values) {
        [IO.File]::WriteAllText((Join-Path $archiveDir $bank.File), '<html><body><table><tbody></tbody></table></body></html>')
    }
    [IO.File]::WriteAllText($configPath, '{"modemFriendlyName":"fake","archive_only":true}')
    Write-ArchiveFile @{ PhoneName='Demo'; Date='2026.10.05'; Time='11:36:00'; Text='sample' } | Out-Null
}

Describe 'Командная строка Windows PowerShell' {
    It 'запускает диагностику в отдельном процессе Windows PowerShell' {
        $output = & "$PSHOME\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $gateway -DataRoot $root -Diagnose
        $LASTEXITCODE | Should -Be 0
        ($output -join "`n") | Should -Match 'version [A-F0-9]{12}'
        Test-Path -LiteralPath $retryFlagPath | Should -BeFalse
        Test-Path -LiteralPath $checkPath | Should -BeFalse
    }

    It 'возвращает код <expected> для <mode>' -ForEach @(
        @{ mode='-Audit'; argv=@{Audit=$true}; expected=0; pattern='"Coverage"' }
        @{ mode='-Explain archive:1'; argv=@{Explain='archive:1'}; expected=0; pattern='"Alias":\s*"Demo"' }
        @{ mode='-PreviewRetry'; argv=@{PreviewRetry=$true}; expected=0; pattern='"TelegramChunks"' }
        @{ mode='-QueueRetry -Apply'; argv=@{QueueRetry=$true; Apply=$true}; expected=1; pattern='no eligible deliveries' }
        @{ mode='-Audit -Diagnose'; argv=@{Audit=$true; Diagnose=$true}; expected=2; pattern='Choose one' }
        @{ mode='-Audit -Apply'; argv=@{Audit=$true; Apply=$true}; expected=2; pattern='not supported' }
    ) {
        $output = & $gateway -DataRoot $root @argv 6>&1
        $LASTEXITCODE | Should -Be $expected
        ($output -join "`n") | Should -Match $pattern
        Test-Path -LiteralPath $retryFlagPath | Should -BeFalse
        Test-Path -LiteralPath $checkPath | Should -BeFalse
    }

    It 'все исполняемые скрипты имеют BOM, корректный UTF-8 и CRLF' {
        $base = Split-Path $PSScriptRoot -Parent
        foreach ($folder in $base, $PSScriptRoot, (Join-Path $base 'scripts')) {
            foreach ($file in Get-ChildItem -LiteralPath $folder -Filter '*.ps1' -File) {
                $bytes = [IO.File]::ReadAllBytes($file.FullName)
                [BitConverter]::ToString($bytes,0,3) | Should -Be 'EF-BB-BF' -Because $file.Name
                $text = [Text.UTF8Encoding]::new($true,$true).GetString($bytes)
                [regex]::IsMatch($text,'(?<!\r)\n|\r(?!\n)') | Should -BeFalse -Because $file.Name
            }
        }
    }
}
