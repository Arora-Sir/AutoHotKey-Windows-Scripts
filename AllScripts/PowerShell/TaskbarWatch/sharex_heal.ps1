# ShareX self-heal. Restarts ShareX only when it is stuck at high CPU (known compositor loop bug, ShareX/ShareX#9202).
# Runs elevated because ShareX itself runs elevated. install_sharex_heal.ps1 copies this file into an admin-only
# folder (C:\ProgramData\ShareXHeal) and registers the task. Edit the copy in this repo, then re-run the installer.
$dir = $PSScriptRoot
$log = Join-Path $dir 'heal.log'
$stateFile = Join-Path $dir 'hot_count.txt'
function Write-HealLog($m) { '{0} {1}' -f (Get-Date -Format s), $m | Add-Content $log }
trap { Write-HealLog "ERROR $_"; exit 1 }

Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class IdleTime {
  [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO p);
  public static double IdleMinutes() {
    LASTINPUTINFO i = new LASTINPUTINFO(); i.cbSize = (uint)Marshal.SizeOf(i); GetLastInputInfo(ref i);
    uint now = unchecked((uint)Environment.TickCount);
    return unchecked(now - i.dwTime) / 60000.0;
  }
}
'@

$p = Get-Process ShareX -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $p) { Set-Content $stateFile 0; exit 0 }

$a = $p.TotalProcessorTime.TotalSeconds; Start-Sleep 5; $p.Refresh()
$pct = ($p.TotalProcessorTime.TotalSeconds - $a) / 5 * 100
$count = if (Test-Path $stateFile) { [int](Get-Content $stateFile) } else { 0 }
if ($pct -lt 80) { Set-Content $stateFile 0; exit 0 }

$count++; Set-Content $stateFile $count
Write-HealLog ('ShareX hot {0}% (consecutive runs: {1})' -f [int]$pct, $count)
if ($count -lt 2) { exit 0 }

# Never interrupt the user: restart only when the PC has been idle for 10 minutes or more.
$idle = [IdleTime]::IdleMinutes()
if ($idle -lt 10) { Write-HealLog ('skip: user active (idle {0:N1} min)' -f $idle); exit 0 }
if (Get-Process ffmpeg -ErrorAction SilentlyContinue) { Write-HealLog 'skip: ffmpeg running (recording or encoding)'; exit 0 }

# Safety cap: at most 3 restarts per day.
$today = (Get-Date).ToString('yyyy-MM-dd')
$done = @(Get-Content $log -ErrorAction SilentlyContinue | Where-Object { $_ -like "$today*" -and $_ -match 'RESTARTED' }).Count
if ($done -ge 3) { Write-HealLog 'skip: daily restart cap reached'; exit 0 }

Stop-Process -Id $p.Id -Force
Start-Sleep 3
Start-ScheduledTask -TaskName 'ShareX_Admin'
Start-Sleep 8
$n = Get-Process ShareX -ErrorAction SilentlyContinue | Select-Object -First 1
Write-HealLog ('RESTARTED ShareX old PID {0}, new PID {1}' -f $p.Id, $(if ($n) { $n.Id } else { 'NONE' }))
Set-Content $stateFile 0
