#Requires -RunAsAdministrator
param([Parameter(Mandatory)][string]$DataRoot)

$ErrorActionPreference = 'Stop'
$name = 'SmsToEmail-Rust'
$exe = Join-Path $PSScriptRoot 'SmsToEmail.exe'
$data = Get-Item -LiteralPath $DataRoot
if (-not $data.PSIsContainer -or $data.FullName.StartsWith('\\')) {
    throw 'Use an existing local data directory.'
}
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
    throw 'Run this script from the installed application directory.'
}
if (Get-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction SilentlyContinue) {
    throw "The task '$name' already exists. Review it before registering a replacement."
}

$arguments = '--headless --data-dir "{0}"' -f $data.FullName
$action = New-ScheduledTaskAction -Execute $exe -Argument $arguments -WorkingDirectory $PSScriptRoot
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount
$settings = New-ScheduledTaskSettingsSet -Disable -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([timespan]::Zero) -RestartCount 3 -RestartInterval ([timespan]::FromMinutes(1))
$task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'SMS to Email Rust gateway, independent of user sign-in'

# Enable after the old gateway has released the data directory and modem.
Register-ScheduledTask -TaskPath '\' -TaskName $name -InputObject $task
