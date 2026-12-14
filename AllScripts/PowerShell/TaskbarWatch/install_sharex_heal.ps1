# One-time install of the ShareX self-heal task. Run from an ADMIN PowerShell:
#   pwsh -File <this folder>\install_sharex_heal.ps1
# Re-run it after editing sharex_heal.ps1 to push the change to the elevated copy.
#
# Security: the task runs with highest privileges, so everything it executes (script and launcher) is copied into
# C:\ProgramData\ShareXHeal, a folder only administrators can write. Code in a user-writable folder must never be
# what an elevated task runs.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Run this from an elevated PowerShell. Nothing was changed.'; exit 1 }

$src = Join-Path $PSScriptRoot 'sharex_heal.ps1'
$launcherSrc = Join-Path $PSScriptRoot '..\run_silent.exe'
$dst = 'C:\ProgramData\ShareXHeal'
if (-not (Test-Path $src) -or -not (Test-Path $launcherSrc)) { Write-Host 'Missing sharex_heal.ps1 or ..\run_silent.exe. Nothing was changed.'; exit 1 }

New-Item -ItemType Directory -Path $dst -Force | Out-Null
# Lock the folder first, then copy, so the files are never writable by non-admins.
icacls $dst /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' 'Users:(OI)(CI)RX' | Out-Null
Copy-Item $src (Join-Path $dst 'sharex_heal.ps1') -Force
Copy-Item $launcherSrc (Join-Path $dst 'run_silent.exe') -Force

# run_silent.exe is a GUI-subsystem launcher, so Task Scheduler never creates a console window.
$act = New-ScheduledTaskAction -Execute (Join-Path $dst 'run_silent.exe') -Argument '"C:\Program Files\PowerShell\7\pwsh.exe" -NoProfile -ExecutionPolicy Bypass -File "C:\ProgramData\ShareXHeal\sharex_heal.ps1"'
$trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 15)
$set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 3) -MultipleInstances IgnoreNew
$pri = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName 'ShareXHeal' -Action $act -Trigger $trg -Settings $set -Principal $pri -Description 'Restart ShareX only if stuck at high CPU (ShareX issue 9202)' -Force | Select-Object TaskName,State
Write-Host 'Installed. Log: C:\ProgramData\ShareXHeal\heal.log'
