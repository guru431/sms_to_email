param(
    [string]$Path = 'tests',
    [ValidateRange(1,3600)][int]$TimeoutSec = 60,
    [switch]$Worker
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if ($Worker) {
    $module = Get-Module -ListAvailable Pester | Where-Object Version -ge ([version]'5.5.0') | Select-Object -First 1
    if ($module) { Import-Module $module.Path }
    else {
        $local = Join-Path $root '.tmp\Pester\5.7.1\Pester.psd1'
        if (-not (Test-Path -LiteralPath $local)) { throw 'Install Pester 5.5 or later for Windows PowerShell.' }
        Import-Module $local -MinimumVersion 5.5.0
    }
    $result = Invoke-Pester -Path (Join-Path $root $Path) -PassThru
    foreach ($test in $result.Tests) {
        if ($test.Duration.TotalSeconds -gt 1) {
            Write-Warning ("Slow test {0:N2}s {1}" -f $test.Duration.TotalSeconds, $test.ExpandedName)
        }
    }
    if (-not $result.PassedCount -or $result.Result -ne 'Passed') { exit 1 }
    exit 0
}

if ($Path -match '"') { throw 'Invalid test path' }
$arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $PSCommandPath),'-Worker','-Path',('"{0}"' -f $Path))
$info = [Diagnostics.ProcessStartInfo]::new("$PSHOME\powershell.exe", ($arguments -join ' '))
$info.UseShellExecute = $false
$workerProcess = [Diagnostics.Process]::Start($info)
try {
    if (-not $workerProcess.WaitForExit($TimeoutSec * 1000)) {
        $workerProcess.Kill()
        throw "Pester timeout after $TimeoutSec seconds"
    }
    $workerProcess.WaitForExit()
    if ($workerProcess.ExitCode -ne 0) { exit 1 }
} finally { $workerProcess.Dispose() }
git -C $root diff --check
if ($LASTEXITCODE) { exit $LASTEXITCODE }
git -C $root diff --cached --check
exit $LASTEXITCODE
