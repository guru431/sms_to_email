param([ValidateRange(1,60)][int]$TimeoutSec = 60, [switch]$Full)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$manifest = Join-Path $root 'Cargo.toml'
$build = cargo test --manifest-path $manifest --locked --no-run --message-format json
if ($LASTEXITCODE) {
    $build | ForEach-Object { ($_ | ConvertFrom-Json).message.rendered }
    throw 'Rust test build failed'
}
$tests = @($build | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.profile.test -and $_.executable })
if (-not $tests.Count) { throw 'No Rust tests' }
foreach ($test in $tests) {
    $info = [Diagnostics.ProcessStartInfo]::new($test.executable)
    if ($Full) { $info.Arguments = '--include-ignored' }
    $info.UseShellExecute = $false
    $process = [Diagnostics.Process]::Start($info)
    try {
        if (-not $process.WaitForExit($TimeoutSec * 1000)) {
            $process.Kill()
            throw 'Rust test timeout'
        }
        if ($process.ExitCode) { throw 'Rust tests failed' }
    } finally { $process.Dispose() }
}
