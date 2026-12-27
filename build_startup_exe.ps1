<#
.SYNOPSIS
    Recompiles StartupScript.exe from AllScripts\StartupScript.ahk with configured icon and base AutoHotkey v2 binary.

.DESCRIPTION
    Task Scheduler launches the compiled StartupScript.exe at user logon.
    Rerun this script whenever StartupScript.ahk source code or included modules change.

.PARAMETER Relaunch
    Reloads the running fleet with the new build, or starts it through Task Scheduler (or directly), then waits until every script is up.
    Works from a shell that is not elevated. Exits with code 1 and shows a bottom-right badge when the fleet did not come up.

.PARAMETER InstallTask
    Registers the "AHK Startup Script" task in Windows Task Scheduler automatically after compilation.
#>

param(
    [switch]$Relaunch,
    [switch]$InstallTask
)

$ErrorActionPreference = "Stop"

$root     = $PSScriptRoot
$compiler = Join-Path $env:ProgramFiles "AutoHotkey\Compiler\Ahk2Exe.exe"
$src      = Join-Path $root "AllScripts\StartupScript.ahk"
$out      = Join-Path $root "AllScripts\StartupScript.exe"
$icon     = Join-Path $root "StartupScript.ico"
$base     = Join-Path $env:ProgramFiles "AutoHotkey\v2\AutoHotkey64.exe"

# Shows the fleet's bottom-right badge, because the tray runs this script in a hidden window where printed errors are lost.
# NOTE: The badge takes no focus, closes itself and runs in its own process, so nothing waits for it.
function Show-ReloadFailure {
    param([string]$Headline, [string]$Detail)
    try {
        $quoted = foreach ($line in $Headline, $Detail) {
            $text = $line -replace '"', "'" -replace '\s+', ' '
            if ($text.Length -gt 90) { $text = $text.Substring(0, 90) + "..." }
            '"' + $text.TrimEnd('\') + '"'
        }
        $helper = '"' + (Join-Path $root "scripts\show_badge.ahk") + '"'
        Start-Process -FilePath $base -ArgumentList (@('/ErrorStdOut', $helper) + $quoted)
    } catch {
        # A badge that cannot start must not replace the real error.
    }
}

# Covers every terminating error of a reload, which would otherwise end the hidden window without a trace.
trap {
    if ($Relaunch) { Show-ReloadFailure "[RELOAD] Build Stopped On An Error" $_.Exception.Message }
    break
}

if (-not (Test-Path $compiler)) { throw "Ahk2Exe.exe not found at ${compiler}: is AutoHotkey installed?" }
if (-not (Test-Path $src))      { throw "Source script not found: $src" }
if (-not (Test-Path $icon))     { throw "Icon not found: $icon" }
if (-not (Test-Path $base))     { throw "Base AutoHotkey binary not found: $base" }

$stdoutFile = Join-Path $env:TEMP "ahk2exe_build_out.txt"
$stderrFile = Join-Path $env:TEMP "ahk2exe_build_err.txt"

# Compiles beside the target and swaps the result in only on success, so no running script has to stop for a build.
# NOTE: Windows allows renaming a running executable but not overwriting it.
function Publish-Exe {
    param([string]$Source, [string]$Target, [string]$Icon)
    $stem   = $Target -replace '\.exe$', ''
    $staged = "$stem.new.exe"
    $compileArgs = @("/in", "`"$Source`"", "/out", "`"$staged`"", "/base", "`"$base`"")
    if ($Icon) { $compileArgs += @("/icon", "`"$Icon`"") }
    $compileArgs += @("/silent", "verbose")   # Required: /silent prevents opening interactive GUI dialog
    Remove-Item $staged -Force -ErrorAction SilentlyContinue
    $proc = Start-Process -FilePath $compiler -ArgumentList $compileArgs -Wait -PassThru -NoNewWindow `
        -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
    if ($proc.ExitCode -ne 0) { return $proc.ExitCode }
    if (-not (Test-Path $staged)) { return 1 }
    Get-Item "$stem.old[0-9]*.exe" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    $previous = "$stem.old$([DateTime]::Now.Ticks).exe"
    if (Test-Path $Target) { Move-Item $Target $previous }
    try {
        Move-Item $staged $Target
    } catch {
        # Put the previous build back, so the next sign-in still finds an executable.
        if (Test-Path $previous) { Move-Item $previous $Target }
        throw
    }
    return 0
}

$exitCode = Publish-Exe $src $out $icon
if ($exitCode -ne 0) {
    Write-Host "Compile FAILED (exit $exitCode):" -ForegroundColor Red
    $errOut = Get-Content $stdoutFile -ErrorAction SilentlyContinue | Out-String
    $errErr = Get-Content $stderrFile -ErrorAction SilentlyContinue | Out-String
    Write-Host $errOut
    Write-Host $errErr -ForegroundColor Red

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    [System.Windows.Forms.MessageBox]::Show("StartupScript compilation failed (exit code $exitCode):`n`n$errOut`n$errErr", "AutoHotkey Build Error", "OK", "Error")
    exit 1
}

$size = [math]::Round((Get-Item $out).Length / 1KB, 1)
Write-Host "OK -> $out ($size KB)" -ForegroundColor Green

# Compile WirelessShare.exe to give it a distinct Windows 11 taskbar process identity
$wsSrc = Join-Path $root "AllScripts\WirelessShare.ahk"
$wsOut = Join-Path $root "AllScripts\WirelessShare.exe"
if (Test-Path $wsSrc) {
    $exitCode = Publish-Exe $wsSrc $wsOut
    if ($exitCode -eq 0) {
        $wsSize = [math]::Round((Get-Item $wsOut).Length / 1KB, 1)
        Write-Host "OK -> $wsOut ($wsSize KB)" -ForegroundColor Green
    } else {
        Write-Host "WirelessShare compilation warning (exit $exitCode)" -ForegroundColor Yellow
    }
}

# If -InstallTask requested explicitly, register the Task Scheduler task now
if ($InstallTask) {
    Write-Host "Registering task in Windows Task Scheduler..." -ForegroundColor Cyan
    & (Join-Path $root "setup_startup_task.ps1")
}

if ($Relaunch) {
    Write-Host "Relaunching StartupScript..." -ForegroundColor Cyan
    $task = Get-ScheduledTask -TaskName "AHK Startup Script" -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Host "[SETUP] 'AHK Startup Script' task not found in Task Scheduler." -ForegroundColor Yellow
        Write-Host "Registering task automatically via setup_startup_task.ps1..." -ForegroundColor Cyan
        & (Join-Path $root "setup_startup_task.ps1")
        $task = Get-ScheduledTask -TaskName "AHK Startup Script" -ErrorAction SilentlyContinue
    }

    # Window titles and one registered message reach the elevated launcher from a shell that is not elevated.
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
public static class FleetWindows {
    private delegate bool EnumProc(IntPtr hwnd, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc callback, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr hwnd, StringBuilder text, int max);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr hwnd, StringBuilder text, int max);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern uint RegisterWindowMessageW(string name);
    [DllImport("user32.dll")] private static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);

    public class Script { public IntPtr Handle; public int ProcessId; public string Title; }

    // Returns the hidden main window of every running AutoHotkey script.
    public static List<Script> Scripts() {
        var found = new List<Script>();
        EnumWindows(delegate(IntPtr hwnd, IntPtr unused) {
            var text = new StringBuilder(1024);
            GetClassNameW(hwnd, text, text.Capacity);
            if (text.ToString() == "AutoHotkey") {
                uint processId;
                GetWindowThreadProcessId(hwnd, out processId);
                text.Length = 0;
                GetWindowTextW(hwnd, text, text.Capacity);
                found.Add(new Script { Handle = hwnd, ProcessId = (int)processId, Title = text.ToString() });
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    // Request 0 reloads and answers 1, request 1 answers 1 plus the scripts that are down, and 0 means no answer.
    public static int Ask(IntPtr hwnd, int request) {
        IntPtr result;
        uint msg = RegisterWindowMessageW("AHK_FleetRequest_v1");
        if (SendMessageTimeoutW(hwnd, msg, (IntPtr)request, IntPtr.Zero, 2, 5000, out result) == IntPtr.Zero) return 0;
        return (int)result;
    }
}
'@

    function Get-Launcher { [FleetWindows]::Scripts() | Where-Object { $_.Title -eq $out } | Select-Object -First 1 }
    function Start-Fleet {
        if ($task) {
            Start-ScheduledTask -TaskName "AHK Startup Script"
        } else {
            Write-Host "[INFO] Starting process directly as fallback." -ForegroundColor Yellow
            Write-Host "Tip: Run .\Install_Startup_Task.bat anytime to enable auto-start on Windows boot." -ForegroundColor Gray
            Start-Process -FilePath $out -WorkingDirectory (Split-Path $out)
        }
    }

    $launcher = Get-Launcher
    $oldPid = 0
    if ($launcher) { $oldPid = $launcher.ProcessId }

    # A launcher answers only once its launch loop is over, so give one that is still starting a few seconds.
    $accepted = $false
    for ($i = 0; $launcher -and -not $accepted -and $i -lt 10; $i++) {
        if ($i) { Start-Sleep -Seconds 1 }
        $accepted = [FleetWindows]::Ask($launcher.Handle, 0) -eq 1
    }

    if ($accepted) {
        Write-Host "The running launcher accepted the reload request."
    } else {
        # A new launcher is started only when none is running, because an older one taking too long to exit can leave no script running.
        if ($launcher -and $task -and $task.State -eq "Running") {
            Stop-ScheduledTask -TaskName "AHK Startup Script"
            for ($i = 0; $i -lt 20 -and (Get-Launcher); $i++) { Start-Sleep -Milliseconds 500 }
        }
        if (Get-Launcher) {
            Write-Host "The running launcher did not accept the reload request. Press Win+Ctrl+Alt+R once to load the new build." -ForegroundColor Yellow
            Show-ReloadFailure "[RELOAD] Reload Not Accepted" "Press Win+Ctrl+Alt+R once to load the new build"
            exit 1
        }
        Start-Fleet
    }

    # Success means a new launcher answers that none of its scripts are down.
    $processName = [System.IO.Path]::GetFileNameWithoutExtension($out)
    $deadline = (Get-Date).AddSeconds(120)
    $lastSeen = Get-Date
    $retried  = $false
    $answer   = 0
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 500
        if (Get-Process -Name $processName -ErrorAction SilentlyContinue) {
            $lastSeen = Get-Date
        } elseif (-not $retried -and ((Get-Date) - $lastSeen).TotalSeconds -gt 10) {
            Write-Host "No launcher is running, so starting one more time." -ForegroundColor Yellow
            Start-Fleet
            $retried = $true
        }
        $launcher = Get-Launcher
        if (-not $launcher -or $launcher.ProcessId -eq $oldPid) { continue }
        $answer = [FleetWindows]::Ask($launcher.Handle, 1)
        if ($answer -eq 1) {
            Write-Host "OK -> fleet running, launcher pid $($launcher.ProcessId), every script up." -ForegroundColor Green
            exit 0
        }
    }
    $problem = if ($answer -gt 1) { "$($answer - 1) script(s) did not start" } else { "The new launcher did not come up within 120 s" }
    Write-Host "$problem. See AllScripts\Logs\StartupScript.log." -ForegroundColor Red
    Show-ReloadFailure "[RELOAD] $problem" "See AllScripts\Logs\StartupScript.log"
    exit 1
} else {
    Write-Host "Not relaunched automatically. The new build loads at the next reload or sign-in."
}

