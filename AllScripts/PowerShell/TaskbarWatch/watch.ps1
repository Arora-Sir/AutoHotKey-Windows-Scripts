# Taskbar and Logi watchdog. Read-only: logs one CSV row per run and never stops or changes any process.
# Runs from Task Scheduler every 15 minutes through run_silent.exe so no console window appears.
$logDir = Join-Path $PSScriptRoot '..\..\Logs\TaskbarWatch'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$logDir = (Resolve-Path $logDir).Path
trap { ('{0} {1}' -f (Get-Date -Format s), ($_ | Out-String)) | Add-Content (Join-Path $logDir 'error.log'); exit 1 }
$csv = Join-Path $logDir 'watch.csv'
$state = Join-Path $logDir 'state.txt'
if (-not (Test-Path $csv)) {
  'time,logi_agent_pid,logi_agent_cpu_pct_5s,logi_agent_started,explorer_pid,explorer_started,new_explorer_crashes,new_explorer_hangs,top_proc,top_proc_cpu_pct,free_ram_mb,alert' | Set-Content $csv
}
$now = Get-Date
$since = if (Test-Path $state) { [datetime](Get-Content $state -Raw).Trim() } else { $now.AddMinutes(-15) }

# Per-process CPU % over a 5 second window (percent of one core).
$s1 = @{}; Get-Process | ForEach-Object { try { $s1[$_.Id] = $_.TotalProcessorTime.TotalSeconds } catch {} }
Start-Sleep 5
$rows = Get-Process | ForEach-Object {
  try { if ($s1.ContainsKey($_.Id)) { [pscustomobject]@{ Name=$_.Name; Id=$_.Id; Pct=[math]::Round((($_.TotalProcessorTime.TotalSeconds - $s1[$_.Id]) / 5) * 100, 1); Start=$_.StartTime } } } catch {}
}
$agent = $rows | Where-Object Name -eq 'logioptionsplus_agent' | Select-Object -First 1
$top = $rows | Where-Object { $_.Name -notin 'Idle','System' } | Sort-Object Pct -Descending | Select-Object -First 1
$exp = Get-Process explorer -ErrorAction SilentlyContinue | Select-Object -First 1

$evts = Get-WinEvent -FilterHashtable @{LogName='Application'; Id=1000,1002; StartTime=$since} -ErrorAction SilentlyContinue
$crashes = @($evts | Where-Object { $_.Id -eq 1000 -and $_.Message -match 'Explorer\.EXE' }).Count
$hangs = @($evts | Where-Object { $_.Id -eq 1002 -and $_.Message -match 'Explorer' }).Count
$free = [int]((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1024)

$alert = @()
if ($agent -and $agent.Pct -gt 50) { $alert += 'LOGI_AGENT_HIGH_CPU' }
if (-not $agent) { $alert += 'LOGI_AGENT_NOT_RUNNING' }
if ($crashes -gt 0) { $alert += 'EXPLORER_CRASH' }
if ($hangs -gt 0) { $alert += 'EXPLORER_HANG' }

$line = '{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11}' -f $now.ToString('s'),
  $(if ($agent) { $agent.Id } else { '' }), $(if ($agent) { $agent.Pct } else { '' }), $(if ($agent) { $agent.Start.ToString('s') } else { '' }),
  $(if ($exp) { $exp.Id } else { '' }), $(if ($exp) { $exp.StartTime.ToString('s') } else { '' }),
  $crashes, $hangs, $top.Name, $top.Pct, $free, ($alert -join '|')
Add-Content $csv $line
$now.ToString('s') | Set-Content $state

# Keep the log small: last 3000 rows (about 31 days at 15 minute spacing).
$all = Get-Content $csv
if ($all.Count -gt 3001) { @($all[0]) + $all[-3000..-1] | Set-Content $csv }
