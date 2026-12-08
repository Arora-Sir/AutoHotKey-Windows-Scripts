#Requires AutoHotkey v2.0
; Suppress individual child tray icon so only StartupScript.ahk's master icon is visible.
#NoTrayIcon
; v2: #Persistent removed as a directive, replaced by the Persistent() function (see LocalPaths.ahk for the empirical note on why).
Persistent()
SendMode("Input")
SetWorkingDir(A_ScriptDir)
#Include *i %A_ScriptDir%\LocalPaths.ahk ; Include local custom paths if present (ignored by Git)
; v2: SharedHelpers.ahk included directly (not just transitively through LocalPaths.ahk, which is
; gitignored/optional) so this script keeps its fleet control handler even if LocalPaths.ahk is ever
; absent. Its own independent HandleFleetControlMessage copy (previously here) was removed: having both
; this include and that copy in the same merged script broke load with "function declaration conflicts
; with an existing Func". See LocalPaths.ahk for the full explanation.
#Include %A_ScriptDir%\SharedHelpers.ahk
#SingleInstance force
DetectHiddenWindows(true)

; Generic multi-app watchdog.
; Polls every CheckIntervalMs and relaunches any app configured in WATCHDOG_APPS (defined in LocalPaths.ahk, gitignored: keeps personal folder paths out of git) that isn't currently running.
; One always-running process polls all configured apps via FastProcessExist (SharedHelpers.ahk), because the built-in ProcessExist(name) took about 2 s per call on this PC and kept the loop near 100% busy. This is used instead of one blocking ProcessWaitClose sub-process per app (the latter would require N instances of this same script file, which collides both with #SingleInstance's path-only dedup and with StartupScript.ahk's own WinClose dedup, so it isn't a clean fit here).
; Lower CheckIntervalMs instead of switching designs if faster reaction is ever needed.
;
; Loop+Sleep rather than SetTimer deliberately: a SetTimer-based version does not stay resident reliably for a script this minimal (the process exits right after auto-execute completes, before the timer ever fires).
; A real blocking loop, matching the pattern the original TrafficMonitorWatchdog.ahk used, stays running correctly.
;
; This whole polling approach replaced an earlier attempt using Task Scheduler's own RestartOnFailure action: it correctly detected a crash's failure exit code but never actually queued the restart: unreliable in practice, not just here.
CheckIntervalMs := 10000

global g_IsWatchdogSessionEnding := false

OnMessage(0x0011, Watchdog_WM_QUERYENDSESSION)
OnMessage(0x0016, Watchdog_WM_ENDSESSION)
OnExit(Watchdog_OnExit)

Watchdog_WM_QUERYENDSESSION(wParam, lParam, *) {
    global g_IsWatchdogSessionEnding
    g_IsWatchdogSessionEnding := true
    ExitApp()
    return true
}

Watchdog_WM_ENDSESSION(wParam, lParam, *) {
    global g_IsWatchdogSessionEnding
    g_IsWatchdogSessionEnding := true
    ExitApp()
}

Watchdog_OnExit(ExitReason, ExitCode) {
    global g_IsWatchdogSessionEnding
    g_IsWatchdogSessionEnding := true
}

if !IsObject(WATCHDOG_APPS)
    WATCHDOG_APPS := [] ; no LocalPaths.ahk / nothing configured -> idle, watches nothing

; PID of the Explorer process that owns the desktop shell. A second explorer.exe (a separate-process folder window) must never be mistaken for it.
ShellExplorerPid() {
    hwnd := DllCall("GetShellWindow", "Ptr")
    if (!hwnd)
        return 0
    DllCall("GetWindowThreadProcessId", "Ptr", hwnd, "UInt*", &pid := 0)
    return pid
}

TrafficMonitorHungCount := 0
LastExplorerPid := ShellExplorerPid()

; NOTE: A restart normally takes 4 to 20 seconds, and one CopyClip restart took 149 seconds with nothing recorded to explain it.
; NOTE: The log holds restarts of apps that were running before, lookups over 5 seconds and passes over 20 seconds.
WatchdogLog(msg) {
    try {
        DirCreate(A_ScriptDir "\Logs")
        FileAppend(FormatTime(, "yyyy-MM-dd HH:mm:ss") " " msg "`n", A_ScriptDir "\Logs\Watchdog.log")
    }
}
WasRunning := Map()
PreviousPassStart := A_TickCount

Loop
{
    if (g_IsWatchdogSessionEnding)
        break
    PassStart := A_TickCount
    SincePrevious := PassStart - PreviousPassStart
    PreviousPassStart := PassStart
    if (SincePrevious > CheckIntervalMs + 20000)
        WatchdogLog("slow pass: " SincePrevious " ms since the previous pass began")

    currentExplorerPid := ShellExplorerPid()
    if (LastExplorerPid && currentExplorerPid && currentExplorerPid != LastExplorerPid)
    {
        LastExplorerPid := currentExplorerPid
        ; Graceful recycle with a cooldown, never a forced kill while Outlook is starting up (see RecycleOutlookGracefully).
        RecycleOutlookGracefully()
        ; Apps that lose their tray icon or hook on an Explorer crash are re-armed through their own scheduled task.
        if (IsSet(EXPLORER_RESTART_TASKS) && IsObject(EXPLORER_RESTART_TASKS)) {
            for taskName in EXPLORER_RESTART_TASKS
                try Run('schtasks.exe /run /tn "' taskName '"', , "Hide")
        }
    }
    else if (currentExplorerPid)
    {
        LastExplorerPid := currentExplorerPid
    }

    for index, app in WATCHDOG_APPS
    {
        if (g_IsWatchdogSessionEnding)
            break
        if !(app.name && app.path) ; skip malformed entries instead of erroring on blank Run
            continue
        appName := app.name
        lookupStart := A_TickCount
        pid := FastProcessExist(appName)
        lookupMs := A_TickCount - lookupStart
        if (lookupMs > 5000)
            WatchdogLog("slow lookup: " appName " took " lookupMs " ms")
        if (pid)
            WasRunning[appName] := true
        else if WasRunning.Get(appName, false)
        {
            WasRunning[appName] := false
            WatchdogLog("restarting " appName ", lookup " lookupMs " ms, " SincePrevious " ms since the previous pass")
        }
        if !pid
        {
            cmd := app.path
            exeOnly := cmd
            if RegExMatch(cmd, '^"([^"]+)"', &match)
                exeOnly := match[1]
            else if RegExMatch(cmd, "^(.*?(\.exe|\.lnk))(?:\s|$)", &match)
                exeOnly := match[1]
            SplitPath(exeOnly, , &appDir)

            if (SubStr(cmd, 1, 1) != '"' && InStr(cmd, " "))
                cmd := '"' cmd '"'
            if (appName = "olk.exe") {
                try Run(cmd)
            } else {
                try Run(cmd, appDir, "Hide")
            }
        }
        else if (appName = "TrafficMonitor.exe")
        {
            ; Hang guard: if TrafficMonitor UI freezes, its taskbar window deadlocks explorer.exe
            ; If hung on 3 consecutive 10s ticks (~30s), terminate it so explorer unfreezes and watchdog relaunches it cleanly.
            isHung := false
            try {
                winList := WinGetList("ahk_pid " pid)
                for hwnd in winList {
                    if DllCall("IsHungAppWindow", "Ptr", hwnd, "Int") {
                        isHung := true
                        break
                    }
                }
            }
            if (isHung) {
                TrafficMonitorHungCount++
                if (TrafficMonitorHungCount >= 3) {
                    TrafficMonitorHungCount := 0
                    try ProcessClose(pid)
                }
            } else {
                TrafficMonitorHungCount := 0
            }
        }
    }
    Sleep(CheckIntervalMs)
}
