param([string]$InnoCompiler)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$manifest = Join-Path $root 'Cargo.toml'
if (-not $InnoCompiler) {
    $InnoCompiler = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
    if (-not $InnoCompiler) {
        $InnoCompiler = @(
            "$env:ProgramFiles\Inno Setup 7\ISCC.exe"
            "$env:LOCALAPPDATA\Programs\Inno Setup 7\ISCC.exe"
            "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
            "$([Environment]::GetFolderPath('ProgramFilesX86'))\Inno Setup 6\ISCC.exe"
        ) | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    }
}
if (-not $InnoCompiler) { throw 'Specify -InnoCompiler with the path to ISCC.exe.' }
$metadata = cargo metadata --manifest-path $manifest --no-deps --format-version 1 --locked
if ($LASTEXITCODE) { throw 'Cargo metadata failed' }
$metadata = $metadata | ConvertFrom-Json
$version = $metadata.packages[0].version
$hostLine = rustc -vV | Select-String -Pattern '^host: x86_64-pc-windows-(gnu|msvc)$'
if (-not $hostLine) { throw 'Use an x86_64 Windows Rust toolchain.' }
cargo build --manifest-path $manifest --release --locked
if ($LASTEXITCODE) { throw 'Rust build failed' }
$out = [IO.Directory]::CreateDirectory((Join-Path $root 'out')).FullName
$binary = Join-Path $out 'SmsToEmail.exe'
Copy-Item -LiteralPath (Join-Path $metadata.target_directory 'release\SmsToEmail.exe') -Destination $binary -Force
& $InnoCompiler /Q "/O$out" "/DAppVersion=$version" "/DBinary=$binary" (Join-Path $root 'installer\SmsToEmail.iss')
if ($LASTEXITCODE) { throw 'Installer build failed' }
Get-FileHash -Algorithm SHA256 -LiteralPath $binary, (Join-Path $out "SmsToEmail-$version-Setup-x64.exe")
