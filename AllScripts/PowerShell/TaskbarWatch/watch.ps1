# Taskbar and Logi watchdog. Read-only: logs one CSV row per run and never stops or changes any process.
# Runs from Task Scheduler every 15 minutes through run_silent.exe so no console window appears.
$logDir = Join-Path $PSScriptRoot '..\..\Logs\TaskbarWatch'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$logDir = (Resolve-Path $logDir).Path
trap { ('{0} {1}' -f (Get-Date -Format s), ($_ | Out-String)) | Add-Content (Join-Path $logDir 'error.log'); exit 1 }
$csv = Join-Path $logDir 'watch.csv'
$state = Join-Path $logDir 'state.txt'
$header = 'time,logi_agent_pid,logi_agent_cpu_pct_5s,logi_agent_started,explorer_pid,explorer_started,new_explorer_crashes,new_explorer_hangs,top_proc,top_proc_cpu_pct,free_ram_mb,alert,disk_latency_ms,disk_latency_disk,commit_used_mb,commit_free_mb'
if (-not (Test-Path $csv)) {
  $header | Set-Content $csv
} elseif ((Get-Content $csv -TotalCount 1) -ne $header) {
  # Upgrade an older header in place and leave the new columns blank on old rows.
  @($header) + @(Get-Content $csv | Select-Object -Skip 1) | Set-Content $csv
}
$now = Get-Date
$since = if (Test-Path $state) { [datetime](Get-Content $state -Raw).Trim() } else { $now.AddMinutes(-15) }

# Per-process CPU % over a 5 second window (percent of one core).
$s1 = @{}; Get-Process | ForEach-Object { try { $s1[$_.Id] = $_.TotalProcessorTime.TotalSeconds } catch {} }
$timer = [Diagnostics.Stopwatch]::StartNew()
# The disk counter blocks for the 5 second window and averages latency per disk over it.
$disk = $null
try {
  $disk = (Get-Counter '\PhysicalDisk(*)\Avg. Disk sec/Transfer' -SampleInterval 5 -ErrorAction Stop).CounterSamples |
    Where-Object InstanceName -ne '_total' | Sort-Object CookedValue -Descending | Select-Object -First 1
} catch { Start-Sleep 5 }
$elapsed = $timer.Elapsed.TotalSeconds
$rows = Get-Process | ForEach-Object {
  try { if ($s1.ContainsKey($_.Id)) { [pscustomobject]@{ Name=$_.Name; Id=$_.Id; Pct=[math]::Round((($_.TotalProcessorTime.TotalSeconds - $s1[$_.Id]) / $elapsed) * 100, 1); Start=$_.StartTime } } } catch {}
}
$agent = $rows | Where-Object Name -eq 'logioptionsplus_agent' | Select-Object -First 1
$top = $rows | Where-Object { $_.Name -notin 'Idle','System' } | Sort-Object Pct -Descending | Select-Object -First 1
$exp = Get-Process explorer -ErrorAction SilentlyContinue | Select-Object -First 1

$evts = Get-WinEvent -FilterHashtable @{LogName='Application'; Id=1000,1002; StartTime=$since} -ErrorAction SilentlyContinue
$crashes = @($evts | Where-Object { $_.Id -eq 1000 -and $_.Message -match 'Explorer\.EXE' }).Count
$hangs = @($evts | Where-Object { $_.Id -eq 1002 -and $_.Message -match 'Explorer' }).Count
$os = Get-CimInstance Win32_OperatingSystem
$free = [int]($os.FreePhysicalMemory / 1024)
$commitFree = [int]($os.FreeVirtualMemory / 1024)
$commitUsed = [int](($os.TotalVirtualMemorySize - $os.FreeVirtualMemory) / 1024)
$diskMs = if ($disk) { [math]::Round($disk.CookedValue * 1000, 1) } else { '' }
# Instance names look like "1 c:" and are quoted for the CSV.
$diskName = if ($disk) { '"{0}"' -f $disk.InstanceName } else { '' }

$alert = @()
if ($agent -and $agent.Pct -gt 50) { $alert += 'LOGI_AGENT_HIGH_CPU' }
if (-not $agent) { $alert += 'LOGI_AGENT_NOT_RUNNING' }
if ($crashes -gt 0) { $alert += 'EXPLORER_CRASH' }
if ($hangs -gt 0) { $alert += 'EXPLORER_HANG' }

$line = '{0},{1},{2},{3},{4},{5},{6},{7},{8},{9},{10},{11},{12},{13},{14},{15}' -f $now.ToString('s'),
  $(if ($agent) { $agent.Id } else { '' }), $(if ($agent) { $agent.Pct } else { '' }), $(if ($agent) { $agent.Start.ToString('s') } else { '' }),
  $(if ($exp) { $exp.Id } else { '' }), $(if ($exp) { $exp.StartTime.ToString('s') } else { '' }),
  $crashes, $hangs, $top.Name, $top.Pct, $free, ($alert -join '|'), $diskMs, $diskName, $commitUsed, $commitFree
Add-Content $csv $line
$now.ToString('s') | Set-Content $state

# Keep the log small: last 3000 rows (about 31 days at 15 minute spacing).
$all = Get-Content $csv
if ($all.Count -gt 3001) { @($all[0]) + $all[-3000..-1] | Set-Content $csv }
