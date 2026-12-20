#Requires AutoHotkey v2.0
; Suppress individual child tray icon so only StartupScript.ahk's master icon is visible.
#NoTrayIcon
; v2: #Persistent removed as a directive, replaced by the Persistent() function (see LocalPaths.ahk for the empirical note on why).
Persistent()
SendMode("Input")
SetWorkingDir(A_ScriptDir)
#Include *i %A_ScriptDir%\LocalPaths.ahk ; Include local custom paths if present (ignored by Git)
#Include %A_ScriptDir%\SharedHelpers.ahk ; Functions shared across scripts - see ARCHITECTURE.md
#SingleInstance force
DetectHiddenWindows(true)

; v2 fleet control protocol: the g_FleetControlMsg/OnMessage/HandleFleetControlMessage definition now
; lives only in SharedHelpers.ahk (included above): this file used to carry its own independent copy,
; which broke load with "function declaration conflicts with an existing Func" the moment both this
; file's SharedHelpers.ahk include and its own copy landed in the same merged script. See LocalPaths.ahk
; for the full explanation of why this consolidation was needed.

; Always-on background automation with no hotkey trigger: things that should just be running, not things a keypress does.
; BasicTasks.ahk stays hotkey-only; everything here starts at boot (via StartupScript.ahk) and keeps running unattended for the rest of the session.
;
; OVERVIEW (detail lives in each section below):
;   Tailscale: launches its tray app in the same startup burst as the other scripts, skips it if already running
;   Google Drive: launches it silently (--startup_mode), independent of Task Manager's Startup Apps toggle
;   GravityBridge: launches its Python server under a renamed pythonw.exe copy; ForceRestart=true so an edited .py picks up on boot/reload
;   Sefirah: reconnects after sleep/wake and keeps SEFIRAH_PRIORITY_TARGET as the active device whenever it's reachable
;   (WSL ext4 Backup SSD auto-mount/eject now lives entirely in AllScripts/Ext4SsdManager.ahk)

; The four boot launches (Tailscale tray, Google Drive, GravityBridge, CopyClip) live in Background_BootLaunchers() further down.
; They run from a one-shot timer registered at the very end of the auto-execute section, so the OnMessage hooks and the poll and reaper timers below are all registered before any launcher can spend time.
; NOTE: IssueWatcher starts from the non-elevated "Claude Issue Watcher" scheduled task, never from this elevated fleet.

; =============================================================================
; SEFIRAH: Phone Link Alternative (Sleep Auto-Reconnect + Phone Priority)
; [START: Sefirah WM_POWERBROADCAST hook + priority poll]
;
; On Windows wake-from-sleep, Sefirah's TCP socket on port 5150 is killed by the OS and the Android client does not auto-reconnect.
; This block registers a Win32 WM_POWERBROADCAST (0x0218) listener that fires a one-shot timer 4 seconds after wake, then sends a foreground-service CONNECT intent via ADB to every device listed in SEFIRAH_ADB_TARGETS (defined in LocalPaths.ahk, never hardcoded).
;
; Sefirah itself has no concept of a "preferred device" (checked upstream, in NetworkService.cs): ActiveDevice is set unconditionally on every successful (re)authentication, so whichever device most recently finished authenticating simply becomes active, silently overwriting whatever was selected before.
; That means the phone can only "win" by being the LAST one to (re)authenticate, not by any setting, so both the wake hook and the poll below always reconnect SEFIRAH_PRIORITY_TARGET last / on its own, deliberately.
; The poll also hands ActiveDevice to whatever else is reachable in SEFIRAH_ADB_TARGETS the moment the priority target drops, so it doesn't sit "Selected" but unreachable indefinitely.
;
; Pairs with CopyClip, which handles clipboard / notification sync.
; Together they replace Microsoft Phone Link on this machine.
;
; Dependencies (all from LocalPaths.ahk):
;   PATH_ADB_EXE: full path to adb.exe
;   SEFIRAH_ADB_TARGETS: space-separated "ip:port" list of every Android target
;   SEFIRAH_PRIORITY_TARGET: the one "ip:port" that should win ActiveDevice whenever reachable
; =============================================================================

global g_IsSessionEnding := false

OnMessage(0x0218, Sefirah_WM_POWERBROADCAST)
OnMessage(0x0011, Background_WM_QUERYENDSESSION)
OnMessage(0x0016, Background_WM_ENDSESSION)
OnExit(Background_OnExit)

Background_WM_QUERYENDSESSION(wParam, lParam, *) {
    Background_HaltTimers()
    try RunWait("taskkill.exe /F /T /IM adb.exe", , "Hide")
    ExitApp()
    return true
}

Background_WM_ENDSESSION(wParam, lParam, *) {
    if (wParam) {
        Background_HaltTimers()
        try RunWait("taskkill.exe /F /T /IM adb.exe", , "Hide")
        ExitApp()
    }
}

Background_OnExit(ExitReason, ExitCode) {
    Background_HaltTimers()
}

Background_HaltTimers() {
    global g_IsSessionEnding
    g_IsSessionEnding := true
    SetTimer(Sefirah_PollPriorityTarget, 0)
    SetTimer(WatchSkillsLock, 0)
    SetTimer(Sefirah_DoReconnect, 0)
    SetTimer(ChromeGhostReaperTick, 0)
    SetTimer(Background_BootLaunchers, 0)
}

; Independent of laptop sleep/wake: catches the priority device (phone) reconnecting for any other reason (e.g. it left/rejoined Wi-Fi on its own, with the laptop never sleeping at all).
; Edge-triggered on the unreachable -> reachable transition only, so steady state costs two quick local `adb` calls per tick (one RunWait, see Sefirah_IsReachable) and nothing more: no busy loop (SetTimer is the same native, ~0%-idle-CPU mechanism Watchdog.ahk already uses at a 10s interval), no repeated re-authentication churn while nothing has changed.
; Also handles the reverse edge: the moment the priority target drops, hand ActiveDevice to whatever else is still reachable in SEFIRAH_ADB_TARGETS, so it doesn't sit "Selected" but unreachable.
SefirahPriorityWasReachable := false
SetTimer(Sefirah_PollPriorityTarget, 30000)

; Skills Vault Auto-Focus Watcher
; claude.exe focus -> lock personal vaults (org safe); Antigravity.exe focus -> unlock. All other apps leave vault state unchanged. Silent: no popup, no console window.
; Debounce: app must appear on two consecutive 1500ms ticks (~3s) before PS1 fires.
; Dedup: skips if the same app was already the last to trigger (state-transition only).
; Seeded at load time by probing the physical NTFS state so reloads don't trigger spurious transitions.
global g_SkillsLastTriggered := IsSkillsVaultUnlocked() ? "antigravity" : "claude"
global g_SkillsCandidate     := ""   ; debounce accumulator
; Flip to false to go back to a fully silent watcher (no popup, no console window): the only thing WatchSkillsLock checks before showing/hiding its applying badge.
global g_SkillsAutoWatcherShowBadge := true
; ORG SAFE MODE EXIT (2026-11-18): the focus watcher is disabled, so focusing Claude no longer locks the vault and focusing Antigravity no longer unlocks it. Uncomment the next two lines to restore it.
; if (PATH_SKILLS_LOCK_SCRIPT && PATH_SKILLS_UNLOCK_SCRIPT)
;     SetTimer(WatchSkillsLock, 1500)

; Ghost Browser Reaper
; Polls every 60s. Detects headless Chrome instances held open by MCP DevTools.
; Uses a 2-tick debounce (~120s sustained headless state) to prevent premature reaping.
global g_GhostCandidateCount := 0
global g_GhostReaperShowBadge := true
SetTimer(ChromeGhostReaperTick, 60000)

; Issue Watcher Routing state (initialized before auto-execute return).
global g_IssueWatcherGui := ""
global g_IssueWatcherOrder := ["antigravity", "codex", "claude"]
global g_IssueWatcherEnabled := Map("antigravity", true, "codex", true, "claude", false)
global g_IssueWatcherFallback := true
global g_IssueWatcherCooldownHours := 24
global g_IssueWatcherModelsRaw := ""
global g_IssueWatcherStatusLines := Map("antigravity", "idle", "codex", "idle", "claude", "idle")
global g_IssueWatcherStatusColors := Map("antigravity", "8B949E", "codex", "8B949E", "claude", "8B949E")
global g_IssueWatcherRowCtrls := []
global g_IssueWatcherFallbackPill := ""
global g_IssueWatcherSubtitleCtl := ""
global g_IssueWatcherPointerHwnds := []

; Run the boot launchers last, after every hook and timer above is registered.
; The negative period makes this a one-shot that fires as soon as the auto-execute section returns.
SetTimer(Background_BootLaunchers, -1)
IssueWatcher_InitTrayMenu()
return ; End of auto-execute section

; Boot-time launches, in the original order: Tailscale tray, Google Drive, GravityBridge, CopyClip.
Background_BootLaunchers() {
    global PATH_TAILSCALE_IPN_EXE, GoogleDrivePath, PATH_GRAVITY_BRIDGE, PATH_COPYCLIP

    ; Auto-start Tailscale's tray app in the same burst as the other scripts, deterministically, instead of racing 14+ other Startup-folder apps through Explorer with no ordering guarantee.
    ; tailscaled itself (the actual VPN backend CopyClip depends on) is a Windows service and starts independently of this either way: this only affects how soon the tray icon shows up.
    ; Guarded so a plain AHK reload doesn't relaunch an already-running copy.
    if (!FastProcessExist("tailscale-ipn.exe") && PATH_TAILSCALE_IPN_EXE && FileExist(PATH_TAILSCALE_IPN_EXE))
        Run(PATH_TAILSCALE_IPN_EXE)

    ; Auto-start Google Drive in the same burst, silently.
    ; Its own native Run-key entry keeps getting toggled off in Task Manager's Startup Apps behind our backs (found disabled twice now), so this no longer depends on that staying on.
    ; GoogleDrivePath (LocalPaths.ahk) is the exact same registry-resolved, --startup_mode-flagged command the Run key itself uses, self-healing against Drive version bumps: launching it here just stops relying on a Windows toggle that doesn't reliably stay where we leave it.
    ; Guarded the same way as Tailscale above, so a plain AHK reload doesn't relaunch an already-running copy.
    if (!FastProcessExist("GoogleDriveFS.exe") && GoogleDrivePath)
        Run(GoogleDrivePath, , "Hide")

    ; Auto-start / reload the GravityBridge proxy server.
    ; Named per project so Task Manager shows "GravityBridge_Python.exe" instead of an anonymous "pythonw.exe".
    ; CopyClip is not started here: the Watchdog launches CopyClip.exe and its single-instance lock stops a second copy.
    RestartNamedPythonServer("GravityBridge", PATH_GRAVITY_BRIDGE "\proxy.py",,, true)
    ; CopyClip (Rust 4.x) is launched and kept alive by its Watchdog entry in LocalPaths.ahk.
}

; WM_POWERBROADCAST handler: must stay lightweight; called on the AHK message pump.
;   wParam 18 (0x12) = PBT_APMRESUMEAUTOMATIC  (any system wake, incl. Modern Standby)
;   wParam  7 (0x07) = PBT_APMRESUMESUSPEND    (user-initiated resume after suspend)
; v2: OnMessage(msg, handler) hangs at the OnMessage() call itself (not at click/message time) if the
; handler has fewer than 4 declared parameters and no `*` catch-all: confirmed empirically this session,
; same class of bug as Menu.Add()'s zero-param hang (Migration-Notes.md 18.16). `*` is the fix.
Sefirah_WM_POWERBROADCAST(wParam, lParam, *) {
    global g_IsSessionEnding
    if (g_IsSessionEnding)
        return
    if (wParam = 18 || wParam = 7)
        SetTimer(Sefirah_DoReconnect, -4000)      ; one-shot, 4s after wake
}

; Fires once, ~4s after wake.
; Reconnects every non-priority target first (order doesn't matter, fire-and-forget), then the priority target last and BLOCKING so it is guaranteed to be the last one to finish authenticating: that's what wins it ActiveDevice.
; Do not "simplify" this back into one parallel loop; the ordering is the entire point (see the block comment above).
Sefirah_DoReconnect() {
    global PATH_ADB_EXE, SEFIRAH_ADB_TARGETS, SEFIRAH_PRIORITY_TARGET, g_IsSessionEnding

    ; Guard: bail silently when shutting down, LocalPaths.ahk is absent, or variables not set
    if (g_IsSessionEnding || !PATH_ADB_EXE || !SEFIRAH_ADB_TARGETS)
        return

    ; A_Space is the delimiter token for Loop Parse (bare reference in v2, no percent signs needed)
    Loop Parse, SEFIRAH_ADB_TARGETS, A_Space
    {
        if (g_IsSessionEnding)
            return
        target := Trim(A_LoopField)
        if (target = "" || target = SEFIRAH_PRIORITY_TARGET)
            continue
        if Sefirah_IsReachable(target)
            Sefirah_ClaimActive(target, false)
    }

    if (!g_IsSessionEnding && SEFIRAH_PRIORITY_TARGET != "" && Sefirah_IsReachable(SEFIRAH_PRIORITY_TARGET))
        Sefirah_ClaimActive(SEFIRAH_PRIORITY_TARGET, true)
}

; Cheap reachability probe for one target.
; Reuses the same "connect, then run a second adb command" skeleton as the CONNECT intent below, but chained with `get-state` instead.
; Its exit code (the RunWait return value, propagated through cmd's && chain) is 0 iff the target is actually connected, which is a more reliable signal across adb versions than matching on adb connect's own printed text.
; probeFirst=true adds a bounded TCP connect probe in front of the adb chain, used only by the 30 s poll: an unreachable phone then costs at most the probe timeout instead of adb's own much longer connect timeout, and adb still makes the final decision whenever the port answers.
; The wake reconnect path keeps probeFirst=false so its behaviour and ordering are unchanged.
Sefirah_IsReachable(target, probeFirst := false) {
    global PATH_ADB_EXE, g_IsSessionEnding
    if (g_IsSessionEnding || !PATH_ADB_EXE || !target)
        return false
    if (probeFirst && Sefirah_TcpProbe(target) = 0)
        return false
    ; v2: A_ComSpec replaces v1's bare ComSpec: the legacy env-var-as-global no longer exists in v2,
    ; and referencing the bare name hangs the interpreter at PARSE time (confirmed empirically this
    ; session; see Migration-Notes.md's new ComSpec subsection). Same fix already applied in
    ; SunshineDisplayWatchdog.ahk (Migration-Notes.md 18.13).
    ; This two-command `&&` chain also needs the whole string wrapped in one extra outer quote pair
    ; (open with "", close with a trailing " at the end): matching Sefirah_ClaimActive() below: or
    ; cmd.exe's legacy quote-stripping mangles the two inner quoted segments into an unresolvable path
    ; (Migration-Notes.md 18.x: found live, this call always failed regardless of actual reachability).
    return (RunWait(A_ComSpec ' /c ""' PATH_ADB_EXE '" connect ' target ' && "' PATH_ADB_EXE '" -s ' target ' get-state"', , "Hide") = 0)
}

; Bounded TCP connect probe for an "ip:port" target, with the port defaulting to 5555 exactly like adb does.
; Returns 1 when the port accepts the connection, 0 when it is refused or silent for timeoutMs, and -1 when no decision is possible (not a dotted IPv4 literal, or Winsock unavailable), in which case the caller simply runs adb as before.
; The connect is non-blocking and polled every 25 ms through Sleep, so hotkeys, OnMessage handlers and other timers keep running while it waits.
Sefirah_TcpProbe(target, timeoutMs := 5000) {
    global g_IsSessionEnding
    static wsaData := Buffer(408, 0), wsaState := 0
    if (!RegExMatch(target, "^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?::(\d{1,5}))?$", &m))
        return -1
    port := (m[5] != "") ? Integer(m[5]) : 5555
    if (m[1] > 255 || m[2] > 255 || m[3] > 255 || m[4] > 255 || port < 1 || port > 65535)
        return -1
    if (wsaState = 0)
        wsaState := (DllCall("ws2_32\WSAStartup", "UShort", 0x0202, "Ptr", wsaData, "Int") = 0) ? 1 : -1
    if (wsaState != 1)
        return -1

    s := DllCall("ws2_32\socket", "Int", 2, "Int", 1, "Int", 6, "Ptr") ; AF_INET, SOCK_STREAM, IPPROTO_TCP
    if (s = -1)
        return -1
    result := 0
    try {
        DllCall("ws2_32\ioctlsocket", "Ptr", s, "UInt", 0x8004667E, "UInt*", &nonBlocking := 1) ; FIONBIO: non-blocking
        sa := Buffer(16, 0)
        NumPut("UShort", 2, sa, 0)
        NumPut("UShort", ((port & 0xFF) << 8) | (port >> 8), sa, 2)
        NumPut("UChar", m[1], "UChar", m[2], "UChar", m[3], "UChar", m[4], sa, 4)
        rc := DllCall("ws2_32\connect", "Ptr", s, "Ptr", sa, "Int", 16, "Int")
        if (rc = 0)
            result := 1
        else if (DllCall("ws2_32\WSAGetLastError", "Int") = 10035) { ; WSAEWOULDBLOCK: connect is in progress
            pfd := Buffer(16, 0)
            NumPut("Ptr", s, pfd, 0)
            NumPut("Short", 0x0010, pfd, 8) ; POLLWRNORM: signals a completed connect
            deadline := A_TickCount + timeoutMs
            while (!g_IsSessionEnding && A_TickCount < deadline) {
                n := DllCall("ws2_32\WSAPoll", "Ptr", pfd, "UInt", 1, "Int", 0, "Int")
                if (n > 0) {
                    revents := NumGet(pfd, 10, "Short")
                    if (revents & 0x0010) {
                        DllCall("ws2_32\getsockopt", "Ptr", s, "Int", 0xFFFF, "Int", 0x1007, "Int*", &soErr := -1, "Int*", &optLen := 4) ; SOL_SOCKET, SO_ERROR
                        result := (soErr = 0) ? 1 : 0
                    }
                    break ; an error or hang-up bit means the connect failed, result stays 0
                }
                Sleep(25)
            }
        }
    }
    DllCall("ws2_32\closesocket", "Ptr", s)
    return result
}

; Fires the foreground-service CONNECT intent alone: this is what Sefirah's NetworkService treats as a fresh authentication, and therefore an ActiveDevice claim.
; wait=true blocks until it completes (used when this must finish last); wait=false is fire-and-forget (used for targets where order doesn't matter).
Sefirah_ClaimActive(target, wait) {
    global PATH_ADB_EXE, g_IsSessionEnding
    if (g_IsSessionEnding || !PATH_ADB_EXE || !target)
        return
    if (wait)
        RunWait(A_ComSpec ' /c ""' PATH_ADB_EXE '" -s ' target ' shell am start-foreground-service -a CONNECT -n com.castle.sefirah/sefirah.network.NetworkService"', , "Hide")
    else
        Run(A_ComSpec ' /c ""' PATH_ADB_EXE '" -s ' target ' shell am start-foreground-service -a CONNECT -n com.castle.sefirah/sefirah.network.NetworkService"', , "Hide")
}

; Independent of laptop sleep/wake: catches the priority device (phone) reconnecting for any other reason (e.g. it left/rejoined Wi-Fi on its own, with the laptop never sleeping at all).
; Edge-triggered on the unreachable -> reachable transition only, so steady state costs two quick local `adb` calls per tick (one RunWait, see Sefirah_IsReachable) and nothing more: no busy loop (SetTimer is the same native, ~0%-idle-CPU mechanism Watchdog.ahk already uses at a 10s interval), no repeated re-authentication churn while nothing has changed.
; Also handles the reverse edge: the moment the priority target drops, hand ActiveDevice to whatever else is still reachable in SEFIRAH_ADB_TARGETS, so it doesn't sit "Selected" but unreachable.
Sefirah_PollPriorityTarget() {
    global SEFIRAH_PRIORITY_TARGET, SefirahPriorityWasReachable, g_IsSessionEnding
    if (g_IsSessionEnding || !SEFIRAH_PRIORITY_TARGET)
        return
    isReachable := Sefirah_IsReachable(SEFIRAH_PRIORITY_TARGET, true)   ; TCP probe first so an unreachable phone cannot freeze this thread for adb's connect timeout
    if (g_IsSessionEnding)
        return
    if (isReachable && !SefirahPriorityWasReachable)
        Sefirah_ClaimActive(SEFIRAH_PRIORITY_TARGET, true)   ; phone back -> reclaim
    else if (!isReachable && SefirahPriorityWasReachable)
        Sefirah_ClaimFallback()                               ; phone gone -> hand to tablet
    SefirahPriorityWasReachable := isReachable
}

; Hands ActiveDevice to whichever other configured target is currently reachable, used when the priority target just dropped.
; Sequential/blocking like the priority claim above: for the common two-device case there's only one candidate, but this stays correct if a third device is ever added to SEFIRAH_ADB_TARGETS.
Sefirah_ClaimFallback() {
    global SEFIRAH_ADB_TARGETS, SEFIRAH_PRIORITY_TARGET, g_IsSessionEnding
    if (g_IsSessionEnding)
        return
    Loop Parse, SEFIRAH_ADB_TARGETS, A_Space
    {
        if (g_IsSessionEnding)
            return
        target := Trim(A_LoopField)
        if (target = "" || target = SEFIRAH_PRIORITY_TARGET)
            continue
        if Sefirah_IsReachable(target)
            Sefirah_ClaimActive(target, true)
    }
}

; [END: Sefirah WM_POWERBROADCAST hook + priority poll]

; The WSL ext4 backup SSD auto-mount/eject system (device-plug watcher, wake recheck, tray items, and the Windows "Problem Ejecting" dialog auto-resolver) now lives entirely in AllScripts/Ext4SsdManager.ahk.

; HandleRemoteTrayMenuTrigger now lives in SharedHelpers.ahk (registered automatically by PublishTrayMenuManifest near the top of this file).

; =============================================================================
; PYTHON SERVER LAUNCH HELPER
;
; Launches a Python script under a per-project renamed copy of pythonw.exe, so Task Manager's Name column shows e.g. "CopyClip_Python.exe" instead of an anonymous "pythonw.exe" indistinguishable from every other Python process on the machine.
;
; A bare copy of pythonw.exe, renamed and placed in an arbitrary directory (no DLLs alongside it), runs correctly.
; This Python install resolves its interpreter DLL and stdlib via PATH/registry, not relative to the exe's own location, so the renamed copy does not need to live next to python3XX.dll.
;
; The copy is cached under AllScripts\PythonExes\ and only made once; it is not auto-refreshed on a Python upgrade. Delete that folder (or a project's one *_Python.exe) to force a fresh copy on the next call.
;
; Self-guards against redundant restarts (see the process scan below), which is also what makes it safe to reuse from Watchdog.ahk's WATCHDOG_APPS for mid-session crash recovery, not just this file's one-shot boot-time calls above.
;
; ForceRestart (default false) skips that self-guard and always kills+relaunches, even if a single healthy instance is already running.
; The boot/reload calls above pass true, since that's exactly when you want an edited .py file picked up; leave it false anywhere else, a mid-session caller has no reason to disrupt an already-healthy server.
; =============================================================================
RestartNamedPythonServer(ProjectName, ScriptPath, WorkingDir:="", PythonExe:="", ForceRestart:=false) {
    global PATH_PYTHON_EXE

    ; v2: Chr(34) instead of v1's doubled-double-quote escape (""""): that pattern is ambiguous to v2's
    ; parser and fails to load ("Missing space or operator before this"), confirmed empirically.
    ScriptPath := Trim(ScriptPath, Chr(34))
    if (!ScriptPath || !FileExist(ScriptPath))
        return false

    SplitPath(ScriptPath, &FileName, &Directory)
    if (!WorkingDir)
        WorkingDir := Directory
    if (!PythonExe)
        PythonExe := PATH_PYTHON_EXE ? PATH_PYTHON_EXE : "pythonw.exe"
    PythonExe := Trim(PythonExe, Chr(34))

    NamedExeDir := A_ScriptDir "\PythonExes"
    if !FileExist(NamedExeDir)
        DirCreate(NamedExeDir)
    NamedExeName := ProjectName "_Python.exe"
    NamedExePath := NamedExeDir "\" NamedExeName
    if !FileExist(NamedExePath)
        FileCopy(PythonExe, NamedExePath)

    ; Skip the kill+relaunch entirely when a single, correctly-named instance is already running and no stray/duplicate process exists.
    ; Killing and relaunching an already-healthy daemon here serves no purpose except interrupting it: for CopyClip specifically, that resets its in-memory "have I seen this device before" state and makes it silently drop the next clip as an unsynced baseline instead of syncing it (see bugs/ in the CopyClip repo, restart-drops-baseline).
    ; Restart is still correct, and happens below exactly as before, whenever this ISN'T true: nothing running yet, a stray duplicate under a different name exists, or somehow more than one correctly-named instance is running.
    ; One scan answers both questions (how many named and stray instances exist, and which PIDs to kill), so the count and the kill list can never disagree and no second scan is needed.
    ; The scan is native (psapi plus the process command line), takes well under a second, and falls back to the old WMI query only when it cannot read a python command line. That WMI query measured about 55 s on this PC.
    Procs := BgScanServerProcesses(NamedExeName, FileName)
    if (!IsObject(Procs))
        Procs := BgWmiServerProcesses(NamedExeName, FileName)
    if (Procs.Named = 1 && Procs.Stray = 0 && !ForceRestart)
        return true

    ; Kill any existing instance of this script, however it was launched. Two match rules, either one is enough:
    ;   1. Name = the renamed exe: catches a previous run under this same named scheme.
    ;   2. A generic 'python%' process whose CommandLine names this exact script file: catches anything still running under the OLD generic pythonw.exe name (this migration's own leftover), and any other way this script might get launched (Desktop shortcut, a bare "python script.py", etc.: see bugs/BUG-003 in the CopyClip repo for why relying on only one launch path here is exactly how a duplicate daemon slips in).
    ;   Rule 1 alone would miss anything not already launched by this function, which is precisely the gap that let a stray old pythonw.exe survive a reload during testing and run alongside the new one.
    ; Both scan helpers apply exactly these two rules when they build Procs.Kill.
    for pid in Procs.Kill
        try ProcessClose(pid)
    Sleep(200)

    ; Launch silently: the renamed pythonw.exe copy never creates a console window either
    Run('"' NamedExePath '" "' ScriptPath '"', WorkingDir, "Hide")
    return true
}

; Native replacement for the WMI process query: returns {Named, Stray, Kill} or "" when the native path cannot give a complete answer, and the caller then uses BgWmiServerProcesses.
;   Named = count of processes whose image file name equals NamedExeName.
;   Stray = count of other processes whose image name starts with "python" and whose command line contains FileName.
;   Kill = PIDs of both groups.
; Enumerates PIDs with psapi, reads image names with QueryFullProcessImageNameW, and reads a command line only for python* PIDs. A process that cannot be opened is skipped, because it cannot be named or killed from here either.
BgScanServerProcesses(NamedExeName, FileName) {
    static pids := Buffer(4 * 16384), nameBuf := Buffer(2 * 1040)
    if (!DllCall("psapi\EnumProcesses", "Ptr", pids, "UInt", pids.Size, "UInt*", &bytes := 0) || bytes >= pids.Size)
        return ""
    Result := {Named: 0, Stray: 0, Kill: []}
    Loop bytes // 4 {
        pid := NumGet(pids, (A_Index - 1) * 4, "UInt")
        if (pid = 0)
            continue
        h := DllCall("OpenProcess", "UInt", 0x1000, "Int", 0, "UInt", pid, "Ptr") ; PROCESS_QUERY_LIMITED_INFORMATION
        if (!h)
            continue
        size := 1040
        ok := DllCall("QueryFullProcessImageNameW", "Ptr", h, "UInt", 0, "Ptr", nameBuf, "UInt*", &size)
        if (!ok) {
            DllCall("CloseHandle", "Ptr", h)
            continue
        }
        imagePath := StrGet(nameBuf, size, "UTF-16")
        baseName := SubStr(imagePath, InStr(imagePath, "\", , -1) + 1)
        if (baseName = NamedExeName) {
            DllCall("CloseHandle", "Ptr", h)
            Result.Named++
            Result.Kill.Push(pid)
            continue
        }
        if (SubStr(baseName, 1, 6) != "python") {
            DllCall("CloseHandle", "Ptr", h)
            continue
        }
        gotCmd := BgReadProcessCommandLine(h, &cmdLine)
        if (!gotCmd) {
            ; A python process that exited between the enumeration and this read is simply gone, anything else means the native answer is incomplete.
            DllCall("GetExitCodeProcess", "Ptr", h, "UInt*", &code := 0)
            DllCall("CloseHandle", "Ptr", h)
            if (code = 259)
                return ""
            continue
        }
        DllCall("CloseHandle", "Ptr", h)
        if (InStr(cmdLine, FileName)) {
            Result.Stray++
            Result.Kill.Push(pid)
        }
    }
    return Result
}

; Reads the full command line of an open process through NtQueryInformationProcess class 60 (ProcessCommandLineInformation, Windows 8.1 and later), which needs only PROCESS_QUERY_LIMITED_INFORMATION.
; The buffer holds a UNICODE_STRING header followed by the text it points to. Returns true and sets cmdLine on success.
BgReadProcessCommandLine(hProc, &cmdLine) {
    cmdLine := ""
    size := 4096
    Loop 2 {
        buf := Buffer(size, 0)
        status := DllCall("ntdll\NtQueryInformationProcess", "Ptr", hProc, "UInt", 60, "Ptr", buf, "UInt", size, "UInt*", &need := 0, "UInt")
        if (status = 0) {
            len := NumGet(buf, 0, "UShort")
            if (len)
                cmdLine := StrGet(NumGet(buf, A_PtrSize = 8 ? 8 : 4, "Ptr"), len // 2, "UTF-16")
            return true
        }
        ; 0xC0000004 is STATUS_INFO_LENGTH_MISMATCH and need then holds the required size.
        if (status != 0xC0000004 || need <= size)
            return false
        size := need
    }
    return false
}

; Original WMI based process query, kept as the fallback for BgScanServerProcesses. One query answers both the count and the kill list. Slow on this PC (about 55 s) but complete.
BgWmiServerProcesses(NamedExeName, FileName) {
    Result := {Named: 0, Stray: 0, Kill: []}
    Query := "SELECT ProcessId,Name,CommandLine FROM Win32_Process WHERE Name = '" NamedExeName "' OR Name LIKE 'python%'"
    try {
        for proc in ComObjGet("winmgmts:").ExecQuery(Query)
        {
            if (proc.Name = NamedExeName) {
                Result.Named++
                Result.Kill.Push(proc.ProcessId)
            } else if InStr(proc.CommandLine, FileName) {
                Result.Stray++
                Result.Kill.Push(proc.ProcessId)
            }
        }
    }
    return Result
}

; =============================================================================
; [START: Skills Vault Auto-Focus Watcher]
; Fires every 1500ms via SetTimer (registered in auto-execute above).
; WinGetProcessName is one Win32 call with no I/O: CPU cost is negligible, so on the vast majority of ticks (no transition) this returns in under a millisecond.
; On a confirmed app transition, the lock/unlock PS1 is launched BLOCKING (shell.Run flag 0=hidden, true=wait) so the cross-process mutex's held duration spans the real icacls work, not just the dispatch: this subroutine can therefore take as long as one icacls sweep (roughly hundreds of ms) on that rare tick.
; =============================================================================
WatchSkillsLock() {
    global PATH_SKILLS_LOCK_SCRIPT, PATH_SKILLS_UNLOCK_SCRIPT, PATH_PWSH_EXE, g_SkillsAutoWatcherShowBadge
    global g_SkillsCandidate, g_SkillsLastTriggered, g_IsSessionEnding
    if (g_IsSessionEnding || !PATH_SKILLS_LOCK_SCRIPT || !PATH_SKILLS_UNLOCK_SCRIPT)
        return

    ; Cross-process mutex: guards against TogglePersonalSkillsLock() (a separate OS process in BasicTasks.ahk) reading/acting on the same mode file and running the same lock/unlock scripts concurrently with this watcher: without it, both processes can launch overlapping icacls sweeps against the same folder.
    ; Fail-fast (3s) rather than the hotkey path's patient 10s: this subroutine runs inside the same single-threaded process as the other background watchers, so it should retry on the next 1500ms tick rather than stalling unrelated automations.
    hMutex := AcquireNamedMutex("SkillsVaultLock_AHK_v1", 3000)
    if (!hMutex)
        return

    ; Check if Skills Vault is in manual override mode (locked / unlocked).
    ; If forced, pause auto-watcher focus detection until user switches back to Auto.
    modeFile := A_Temp "\skills_vault_mode.flag"
    if FileExist(modeFile) {
        curSkillsMode := FileRead(modeFile)
        curSkillsMode := Trim(curSkillsMode)
        if (curSkillsMode = "locked" || curSkillsMode = "unlocked") {
            g_SkillsCandidate := ""
            g_SkillsLastTriggered := ""
            ReleaseNamedMutex(hMutex)
            return
        }
    }

    ; v2: WinGet's ProcessName sub-command is now its own function; it can throw if there's ever no active window at all (never observed, but the mutex must still be released if it ever does).
    try
        g_SkillsCurExe := WinGetProcessName("A")
    catch {
        ReleaseNamedMutex(hMutex)
        return
    }

    ; Map exe -> app token. Anything else = neutral, reset debounce and exit.
    if (g_SkillsCurExe = "claude.exe")
        newApp := "claude"
    else if (g_SkillsCurExe = "Antigravity.exe" || g_SkillsCurExe = "agy.exe" || g_SkillsCurExe = "Antigravity IDE.exe")
        newApp := "antigravity"
    else {
        g_SkillsCandidate := ""      ; reset debounce - neutral window broke the run
        ReleaseNamedMutex(hMutex)
        return
    }

    ; Debounce: must see the same app on two back-to-back ticks (~3s) before acting.
    if (g_SkillsCandidate != newApp) {
        g_SkillsCandidate := newApp  ; first sighting - just store and wait
        ReleaseNamedMutex(hMutex)
        return
    }

    ; Dedup: already triggered for this app, nothing changed: skip the PS1 entirely.
    if (g_SkillsLastTriggered = newApp) {
        ReleaseNamedMutex(hMutex)
        return
    }

    ; Physical state check: if the vault is ALREADY in the requested physical state,
    ; adopt the state silently without running the script or flashing badges.
    isUnlocked := IsSkillsVaultUnlocked()
    if (newApp = "antigravity" && isUnlocked) {
        g_SkillsLastTriggered := newApp
        g_SkillsCandidate     := ""
        ReleaseNamedMutex(hMutex)
        return
    }
    if (newApp = "claude" && !isUnlocked) {
        g_SkillsLastTriggered := newApp
        g_SkillsCandidate     := ""
        ReleaseNamedMutex(hMutex)
        return
    }

    ; Transition confirmed: update state and fire PS1 synchronously (blocking: required so the mutex hold spans the real icacls work, not just dispatch).
    g_SkillsLastTriggered := newApp
    g_SkillsCandidate     := ""

    targetScript := (newApp = "claude") ? PATH_SKILLS_LOCK_SCRIPT : PATH_SKILLS_UNLOCK_SCRIPT
    if (!FileExist(targetScript)) {
        ReleaseNamedMutex(hMutex)
        return
    }

    pwsh := (PATH_PWSH_EXE && FileExist(PATH_PWSH_EXE)) ? PATH_PWSH_EXE : "pwsh.exe"
    shell := ComObject("WScript.Shell")
    ; Applying badge before the blocking call, THEN a real [LOCKED]/[UNLOCKED] confirmation afterward (via the shared ShowSkillsStatusBadge, which auto-dismisses itself after 3000ms: no explicit hide needed).
    ; Unlike the manual Win+Alt+L path, this watcher never shows an upfront "requested state" badge (it's a silent focus-change timer, not a keypress): the applying flash is the ONLY signal the user gets before this point, so a done confirmation here is genuinely new information, not a redundant repeat the way it would be on the manual path.
    ; Gated by g_SkillsAutoWatcherShowBadge (declared above, near the other Skills Vault globals): flip that one line to go back to a fully silent watcher instead of touching this logic again.
    if (g_SkillsAutoWatcherShowBadge)
        ShowBottomRightBadge("[APPLYING...] " (newApp = "claude" ? "Locking" : "Unlocking") " Skills Vault (Auto)", "6E5A00", 15000)
    ; v2: single-quote string delimiters (literal double-quotes directly inside) instead of v1's doubled-
    ; double-quote escaping, which is ambiguous to v2's parser and fails to load.
    shell.Run('"' pwsh '" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' targetScript '" -Silent', 0, true)
    if (g_SkillsAutoWatcherShowBadge)
        ShowSkillsStatusBadge((newApp = "claude") ? "[LOCKED] Skills Vault (Auto)" : "[UNLOCKED] Skills Vault (Auto)")
    ReleaseNamedMutex(hMutex)
    return
}

; AcquireSkillsVaultLock/ReleaseSkillsVaultLock now live in SharedHelpers.ahk as the generalized AcquireNamedMutex/ReleaseNamedMutex.
; [END: Skills Vault Auto-Focus Watcher]

; =============================================================================
; [START: Chrome Ghost Browser Reaper]
; Detects headless Chrome processes kept alive by the chrome-devtools-mcp node bridge.
; Poll interval: 60s. Two-tick debounce ensures ~120s of sustained headless state.
; Checks:
;   1. ProcessExist("chrome.exe")
;   2. !WinExist("ahk_class Chrome_WidgetWin_1 ahk_exe chrome.exe") (no visible window)
;   3. ProcessExist("node.exe") (MCP backend)
;   4. chrome_debug_helper.py ghost returns 0 (TCP connection from node to DevToolsActivePort)
; =============================================================================
ChromeGhostReaperTick() {
    global g_IsSessionEnding, PATH_PYTHON_EXE, PATH_CHROME_DEBUG_HELPER
    global g_GhostCandidateCount, g_GhostReaperShowBadge
    if (g_IsSessionEnding)
        return

    if (!FastProcessExist("chrome.exe")) {
        g_GhostCandidateCount := 0
        return
    }

    ; In AHK v2, DetectHiddenWindows(false) ensures we only find visible top-level windows
    DetectHiddenWindows(false)
    hasVisibleChrome := WinExist("ahk_class Chrome_WidgetWin_1 ahk_exe chrome.exe")
    DetectHiddenWindows(true)

    if (hasVisibleChrome) {
        g_GhostCandidateCount := 0
        return
    }

    if (!FastProcessExist("node.exe")) {
        g_GhostCandidateCount := 0
        return
    }

    if (!IsSet(PATH_CHROME_DEBUG_HELPER) || !PATH_CHROME_DEBUG_HELPER || !FileExist(PATH_CHROME_DEBUG_HELPER))
        return
    helperPath := PATH_CHROME_DEBUG_HELPER

    pyExe := "python.exe"
    if (IsSet(PATH_PYTHON_EXE) && PATH_PYTHON_EXE) {
        pyExe := RegExReplace(PATH_PYTHON_EXE, "i)pythonw\.exe$", "python.exe")
        if (!FileExist(pyExe))
            pyExe := PATH_PYTHON_EXE
    }

    exitCode := 1
    try {
        exitCode := RunWait('"' pyExe '" "' helperPath '" ghost', , "Hide")
    } catch {
        return
    }

    if (exitCode != 0) {
        g_GhostCandidateCount := 0
        return
    }

    ; Two-tick debounce: must be confirmed across two 60s ticks (~120s total duration)
    g_GhostCandidateCount := (IsSet(g_GhostCandidateCount) ? g_GhostCandidateCount : 0) + 1
    if (g_GhostCandidateCount < 2)
        return

    g_GhostCandidateCount := 0
    if (g_GhostReaperShowBadge)
        ShowBottomRightBadge("[GHOST REAPER] Cleaning headless Chrome and MCP bridge...", "8B0000", 3000)

    try {
        RunWait('"' pyExe '" "' helperPath '" reap', , "Hide")
    }

    if (g_GhostReaperShowBadge)
        ShowBottomRightBadge("[GHOST REAPER] Chrome cleaned. Ready for new launch.", "1A6E3C", 3000)
}
; [END: Chrome Ghost Browser Reaper]

; =============================================================================
; ISSUE WATCHER ROUTING: Tray Submenu + Compact Bottom-Right Popup
; Controls the non-elevated issue_watcher.py daemon purely through JSON/flag
; files under ~/.gemini/skills/scripts/Python so AHK never launches it elevated.
; =============================================================================

IssueWatcher_BaseDir() {
    return EnvGet("USERPROFILE") "\.gemini\skills\scripts\Python"
}

IssueWatcher_ConfigPath() {
    return IssueWatcher_BaseDir() "\issue_watcher_config.json"
}

IssueWatcher_StatusPath() {
    return IssueWatcher_BaseDir() "\issue_watcher_status.json"
}

IssueWatcher_LogPath() {
    return IssueWatcher_BaseDir() "\issue_watcher.log"
}

IssueWatcher_DisplayName(key) {
    if (key = "antigravity")
        return "Antigravity (agy)"
    if (key = "codex")
        return "Codex (ChatGPT)"
    if (key = "claude")
        return "Claude Code"
    return key
}

IssueWatcher_InitTrayMenu() {
    RegisterTrayMenuHandler("IssueWatcherConfigure", IssueWatcher_ShowPanel)
    RegisterTrayMenuHandler("IssueWatcherPresetAgyCodex", IssueWatcher_PresetAgyCodex)
    RegisterTrayMenuHandler("IssueWatcherPresetCodexAgy", IssueWatcher_PresetCodexAgy)
    RegisterTrayMenuHandler("IssueWatcherPresetPauseAll", IssueWatcher_PresetPauseAll)
    RegisterTrayMenuHandler("IssueWatcherCheckNow", IssueWatcher_RequestCheckNow)
    RegisterTrayMenuHandler("IssueWatcherOpenLog", IssueWatcher_OpenLog)
    PublishTrayMenuManifest([ ["Issue Watcher: Configure Priority...", "IssueWatcherConfigure"]
                            , ["Issue Watcher: Antigravity > Codex", "IssueWatcherPresetAgyCodex"]
                            , ["Issue Watcher: Codex > Antigravity", "IssueWatcherPresetCodexAgy"]
                            , ["Issue Watcher: Pause All Agents", "IssueWatcherPresetPauseAll"]
                            , ["-"]
                            , ["Issue Watcher: Check Now", "IssueWatcherCheckNow"]
                            , ["Issue Watcher: Open Log", "IssueWatcherOpenLog"] ])
}

IssueWatcher_DefaultModelsJson() {
    return '{'
        . '`n    "antigravity": { "model": "gemini-helium-high", "effort": "high" },'
        . '`n    "codex": { "model": "gpt-6.2-sol", "effort": "medium" },'
        . '`n    "claude": { "model": "sonnet", "effort": "high" }'
        . '`n  }'
}

IssueWatcher_LoadConfig() {
    global g_IssueWatcherOrder, g_IssueWatcherEnabled, g_IssueWatcherFallback
    global g_IssueWatcherCooldownHours, g_IssueWatcherModelsRaw

    defaults := ["antigravity", "codex", "claude"]
    g_IssueWatcherOrder := defaults.Clone()
    g_IssueWatcherEnabled := Map("antigravity", true, "codex", true, "claude", false)
    g_IssueWatcherFallback := true
    g_IssueWatcherCooldownHours := 24
    g_IssueWatcherModelsRaw := IssueWatcher_DefaultModelsJson()

    cfgPath := IssueWatcher_ConfigPath()
    if !FileExist(cfgPath)
        return
    try {
        raw := FileRead(cfgPath, "UTF-8-RAW")
    } catch {
        return
    }

    if RegExMatch(raw, 's)"priority"\s*:\s*\[([^\]]*)\]', &mPrio) {
        parsed := []
        pos := 1
        while RegExMatch(mPrio[1], '"(antigravity|codex|claude)"', &mItem, pos) {
            key := mItem[1]
            already := false
            for existing in parsed {
                if (existing = key) {
                    already := true
                    break
                }
            }
            if !already
                parsed.Push(key)
            pos := mItem.Pos + mItem.Len
        }
        for key in defaults {
            already := false
            for existing in parsed {
                if (existing = key) {
                    already := true
                    break
                }
            }
            if !already
                parsed.Push(key)
        }
        g_IssueWatcherOrder := parsed
    }

    if RegExMatch(raw, 's)"enabled"\s*:\s*\{([^\}]*)\}', &mEn) {
        for key in defaults {
            if RegExMatch(mEn[1], '"' key '"\s*:\s*(true|false)', &mVal)
                g_IssueWatcherEnabled[key] := (mVal[1] = "true")
        }
    }

    if RegExMatch(raw, '"fallback_on_error"\s*:\s*(true|false)', &mFb)
        g_IssueWatcherFallback := (mFb[1] = "true")

    if RegExMatch(raw, '"cooldown_hours"\s*:\s*([0-9]+(?:\.[0-9]+)?)', &mCd)
        g_IssueWatcherCooldownHours := Number(mCd[1])

    modelsStart := InStr(raw, '"models"')
    if (modelsStart > 0) {
        braceOpen := InStr(raw, "{", false, modelsStart)
        if (braceOpen > 0) {
            depth := 0
            idx := braceOpen
            len := StrLen(raw)
            while (idx <= len) {
                ch := SubStr(raw, idx, 1)
                if (ch = "{")
                    depth += 1
                else if (ch = "}") {
                    depth -= 1
                    if (depth = 0) {
                        g_IssueWatcherModelsRaw := SubStr(raw, braceOpen, idx - braceOpen + 1)
                        break
                    }
                }
                idx += 1
            }
        }
    }
}

IssueWatcher_SaveConfig() {
    global g_IssueWatcherOrder, g_IssueWatcherEnabled, g_IssueWatcherFallback
    global g_IssueWatcherCooldownHours, g_IssueWatcherModelsRaw

    prioLines := ""
    for i, key in g_IssueWatcherOrder
        prioLines .= (i > 1 ? ",`n" : "") '    "' key '"'

    fbStr := g_IssueWatcherFallback ? "true" : "false"
    enAgy := g_IssueWatcherEnabled["antigravity"] ? "true" : "false"
    enCodex := g_IssueWatcherEnabled["codex"] ? "true" : "false"
    enClaude := g_IssueWatcherEnabled["claude"] ? "true" : "false"
    modelsJson := g_IssueWatcherModelsRaw != "" ? g_IssueWatcherModelsRaw : IssueWatcher_DefaultModelsJson()

    json := '{`n'
        . '  "priority": [`n' prioLines '`n  ],`n'
        . '  "enabled": {`n'
        . '    "antigravity": ' enAgy ',`n'
        . '    "codex": ' enCodex ',`n'
        . '    "claude": ' enClaude '`n'
        . '  },`n'
        . '  "fallback_on_error": ' fbStr ',`n'
        . '  "cooldown_hours": ' g_IssueWatcherCooldownHours ',`n'
        . '  "models": ' modelsJson '`n'
        . '}`n'

    cfgPath := IssueWatcher_ConfigPath()
    ; Overwrite in place so the non-elevated watcher keeps existing file ownership and ACL.
    try {
        f := FileOpen(cfgPath, "w", "UTF-8-RAW")
        if !f
            throw Error("Could not open config file for write")
        f.Write(json)
        f.Close()
        return true
    } catch as err {
        ShowBottomRightBadge("Issue Watcher save failed: " err.Message, "8B0000", 3500)
        return false
    }
}

IssueWatcher_LoadStatus() {
    global g_IssueWatcherStatusLines, g_IssueWatcherStatusColors
    defaults := ["antigravity", "codex", "claude"]
    g_IssueWatcherStatusLines := Map()
    g_IssueWatcherStatusColors := Map()
    for key in defaults {
        g_IssueWatcherStatusLines[key] := "idle"
        g_IssueWatcherStatusColors[key] := "8B949E"
    }

    statusPath := IssueWatcher_StatusPath()
    if !FileExist(statusPath)
        return
    try {
        raw := FileRead(statusPath, "UTF-8-RAW")
    } catch {
        return
    }

    for key in defaults {
        kPos := InStr(raw, '"' key '"')
        if (kPos <= 0)
            continue
        braceOpen := InStr(raw, "{", false, kPos)
        braceClose := InStr(raw, "}", false, braceOpen)
        if (braceOpen <= 0 || braceClose <= braceOpen)
            continue
        block := SubStr(raw, braceOpen, braceClose - braceOpen + 1)
        st := RegExMatch(block, '"status"\s*:\s*"([^"]*)"', &mSt) ? mSt[1] : "idle"
        ek := RegExMatch(block, '"error_kind"\s*:\s*"([^"]*)"', &mEk) ? mEk[1] : ""
        es := RegExMatch(block, '"error_summary"\s*:\s*"([^"]*)"', &mEs) ? mEs[1] : ""
        repo := RegExMatch(block, '"last_repo"\s*:\s*"([^"]*)"', &mRp) ? mRp[1] : ""
        cd := RegExMatch(block, '"cooldown_until"\s*:\s*([0-9]+)', &mCd) ? Integer(mCd[1]) : 0
        nowUnix := DateDiff(A_NowUTC, "19700101000000", "Seconds")
        if (cd > nowUnix) {
            mins := Ceil((cd - nowUnix) / 60)
            g_IssueWatcherStatusLines[key] := "cooldown (" mins "m left)" (ek != "" ? " - " ek : "")
            g_IssueWatcherStatusColors[key] := "D29922"
        } else if (st = "failed" && (ek != "" || es != "")) {
            line := "failed (" (ek != "" ? ek : "error") ")"
            if (es != "")
                line .= ": " SubStr(es, 1, 46)
            g_IssueWatcherStatusLines[key] := line
            g_IssueWatcherStatusColors[key] := "F85149"
        } else if (st = "finished" && repo != "") {
            g_IssueWatcherStatusLines[key] := "ok (" repo ")"
            g_IssueWatcherStatusColors[key] := "3FB950"
        } else {
            g_IssueWatcherStatusLines[key] := st
            g_IssueWatcherStatusColors[key] := "8B949E"
        }
    }
}

IssueWatcher_SummaryText() {
    global g_IssueWatcherOrder, g_IssueWatcherEnabled
    active := ""
    for key in g_IssueWatcherOrder {
        if g_IssueWatcherEnabled[key]
            active .= (active != "" ? " > " : "") key
    }
    return active != "" ? active : "paused (all off)"
}

IssueWatcher_ApplyPreset(orderArr, enabledMap, label) {
    global g_IssueWatcherOrder, g_IssueWatcherEnabled
    IssueWatcher_LoadConfig()
    g_IssueWatcherOrder := orderArr.Clone()
    g_IssueWatcherEnabled := enabledMap.Clone()
    if IssueWatcher_SaveConfig() {
        ShowBottomRightBadge("Issue Watcher: " label, "1A6E3C", 3000)
        IssueWatcher_RefreshPanelControls()
    }
}

IssueWatcher_PresetAgyCodex(*) {
    IssueWatcher_ApplyPreset(["antigravity", "codex", "claude"]
        , Map("antigravity", true, "codex", true, "claude", false)
        , "Antigravity > Codex")
}

IssueWatcher_PresetCodexAgy(*) {
    IssueWatcher_ApplyPreset(["codex", "antigravity", "claude"]
        , Map("antigravity", true, "codex", true, "claude", false)
        , "Codex > Antigravity")
}

IssueWatcher_PresetPauseAll(*) {
    global g_IssueWatcherOrder
    IssueWatcher_LoadConfig()
    IssueWatcher_ApplyPreset(g_IssueWatcherOrder
        , Map("antigravity", false, "codex", false, "claude", false)
        , "Paused (all disabled)")
}

IssueWatcher_WriteFlag(flagName, badgeMsg) {
    flagPath := IssueWatcher_BaseDir() "\" flagName
    try {
        f := FileOpen(flagPath, "w", "UTF-8-RAW")
        if !f
            throw Error("Cannot write flag")
        f.Write(A_NowUTC)
        f.Close()
        ShowBottomRightBadge(badgeMsg, "1A6E3C", 3000)
    } catch as err {
        ShowBottomRightBadge("Issue Watcher error: " err.Message, "8B0000", 3500)
    }
}

IssueWatcher_RequestCheckNow(*) {
    IssueWatcher_WriteFlag("issue_watcher_check_now.flag", "Issue Watcher: Check Now queued (<=30s)")
}

IssueWatcher_RequestClearCooldowns(*) {
    IssueWatcher_WriteFlag("issue_watcher_clear_cooldowns.flag", "Issue Watcher: Clear cooldowns queued")
}

IssueWatcher_OpenLog(*) {
    logPath := IssueWatcher_LogPath()
    if FileExist(logPath)
        Run(logPath)
    else
        ShowBottomRightBadge("Issue Watcher log not found yet", "8B0000", 2500)
}

IssueWatcher_ToggleAgent(idx, *) {
    global g_IssueWatcherOrder, g_IssueWatcherEnabled
    if (idx < 1 || idx > g_IssueWatcherOrder.Length)
        return
    key := g_IssueWatcherOrder[idx]
    g_IssueWatcherEnabled[key] := !g_IssueWatcherEnabled[key]
    IssueWatcher_RefreshPanelControls()
}

IssueWatcher_ToggleFallback(*) {
    global g_IssueWatcherFallback
    g_IssueWatcherFallback := !g_IssueWatcherFallback
    IssueWatcher_RefreshPanelControls()
}

IssueWatcher_MoveRow(idx, delta, *) {
    global g_IssueWatcherOrder
    newIdx := idx + delta
    if (newIdx < 1 || newIdx > g_IssueWatcherOrder.Length)
        return
    tmp := g_IssueWatcherOrder[idx]
    g_IssueWatcherOrder[idx] := g_IssueWatcherOrder[newIdx]
    g_IssueWatcherOrder[newIdx] := tmp
    IssueWatcher_RefreshPanelControls()
}

IssueWatcher_RefreshPanelControls() {
    global g_IssueWatcherGui, g_IssueWatcherOrder, g_IssueWatcherEnabled
    global g_IssueWatcherFallback, g_IssueWatcherStatusLines, g_IssueWatcherStatusColors
    global g_IssueWatcherRowCtrls, g_IssueWatcherFallbackPill, g_IssueWatcherSubtitleCtl
    if !IsObject(g_IssueWatcherGui) || (g_IssueWatcherRowCtrls.Length != g_IssueWatcherOrder.Length)
        return
    if IsObject(g_IssueWatcherSubtitleCtl)
        g_IssueWatcherSubtitleCtl.Text := "Active: " IssueWatcher_SummaryText() "  (Esc to close)"
    for i, key in g_IssueWatcherOrder {
        row := g_IssueWatcherRowCtrls[i]
        isEnabled := g_IssueWatcherEnabled[key]
        row.rank.Text := i
        row.name.Text := IssueWatcher_DisplayName(key)
        row.name.SetFont("s9 Bold c" (isEnabled ? "F0F6FC" : "8B949E"), "Segoe UI")
        stColor := g_IssueWatcherStatusColors.Has(key) ? g_IssueWatcherStatusColors[key] : "8B949E"
        row.status.Text := g_IssueWatcherStatusLines.Has(key) ? g_IssueWatcherStatusLines[key] : "idle"
        row.status.SetFont("s8 c" stColor, "Segoe UI")
        if isEnabled
            UpdateCardPillStyle(row.toggle, "ON", "163322", "3FB950", "s8 Bold")
        else
            UpdateCardPillStyle(row.toggle, "OFF", "30363D", "8B949E", "s8 Bold")
        canUp := (i > 1)
        canDn := (i < g_IssueWatcherOrder.Length)
        UpdateCardPillStyle(row.upBtn, Chr(0x25B2), canUp ? "2D333B" : "1C2128", canUp ? "E6EDF3" : "484F58", "s8")
        UpdateCardPillStyle(row.dnBtn, Chr(0x25BC), canDn ? "2D333B" : "1C2128", canDn ? "E6EDF3" : "484F58", "s8")
        WinRedraw(row.name)
        WinRedraw(row.status)
    }
    if IsObject(g_IssueWatcherFallbackPill) {
        if g_IssueWatcherFallback
            UpdateCardPillStyle(g_IssueWatcherFallbackPill, "ON", "163322", "3FB950", "s8 Bold")
        else
            UpdateCardPillStyle(g_IssueWatcherFallbackPill, "OFF", "30363D", "8B949E", "s8 Bold")
    }
}

IssueWatcher_SaveFromPanel(*) {
    if IssueWatcher_SaveConfig() {
        ShowBottomRightBadge("Issue Watcher saved: " IssueWatcher_SummaryText(), "1A6E3C", 3000)
        IssueWatcher_ClosePanel()
    }
}

IssueWatcher_ClosePanel(*) {
    global g_IssueWatcherGui, g_IssueWatcherRowCtrls, g_IssueWatcherFallbackPill
    global g_IssueWatcherSubtitleCtl, g_IssueWatcherPointerHwnds
    ClearCardPointers(g_IssueWatcherPointerHwnds)
    g_IssueWatcherPointerHwnds := []
    if IsObject(g_IssueWatcherGui) {
        try g_IssueWatcherGui.Destroy()
    }
    g_IssueWatcherGui := ""
    g_IssueWatcherRowCtrls := []
    g_IssueWatcherFallbackPill := ""
    g_IssueWatcherSubtitleCtl := ""
}

IssueWatcher_ShowPanel(*) {
    global g_IssueWatcherGui, g_IssueWatcherRowCtrls, g_IssueWatcherFallbackPill
    global g_IssueWatcherSubtitleCtl, g_IssueWatcherPointerHwnds

    IssueWatcher_ClosePanel()
    IssueWatcher_LoadConfig()
    IssueWatcher_LoadStatus()

    scale := Max(1.0, A_ScreenDPI / 96.0)
    s(v) => Floor(v * scale)

    cardW := s(460)
    cardH := s(378)
    cornerR := s(16)
    padX := s(20)
    innerW := cardW - (padX * 2)

    ; Outer #30363D layer provides a crisp 1px border around the #161B22 card body.
    g := CreateDarkCard("Issue Watcher Routing", "30363D", IssueWatcher_ClosePanel)
    inner := g.AddText("x1 y1 w" (cardW - 2) " h" (cardH - 2) " Background161B22", "")
    ApplyRoundedCorners(inner.Hwnd, cardW - 2, cardH - 2, cornerR)

    ; Header
    g.SetFont("s11 Bold cF0F6FC", "Segoe UI")
    g.AddText("x" padX " y" s(16) " w" s(376) " h" s(24) " BackgroundTrans", "Issue Watcher Routing")
    g.SetFont("s8 c8B949E", "Segoe UI")
    g_IssueWatcherSubtitleCtl := g.AddText("x" padX " y" s(40) " w" s(376) " h" s(18) " BackgroundTrans +0x4000", "")
    AddCardPill(g, cardW - padX - s(28), s(18), s(28), s(28), Chr(0x00D7), "21262D", "C9D1D9", IssueWatcher_ClosePanel, s(9), "s11 Bold", "Center", g_IssueWatcherPointerHwnds)

    ; Subtle divider below header
    g.AddText("x" padX " y" s(66) " w" innerW " h1 Background21262D", "")

    ; Elevated agent priority rows
    g_IssueWatcherRowCtrls := []
    rowH := s(58)
    rowGap := s(8)
    rowY := s(78)
    Loop 3 {
        idx := A_Index
        rowBg := g.AddText("x" padX " y" rowY " w" innerW " h" rowH " Background21262D", "")
        ApplyRoundedCorners(rowBg.Hwnd, innerW, rowH, s(12))

        g.SetFont("s9 Bold c90CAF9", "Segoe UI")
        rankPill := g.AddText("x" (padX + s(12)) " y" (rowY + s(15)) " w" s(28) " h" s(28) " Center 0x200 Background1F3A5A", idx)
        ApplyRoundedCorners(rankPill.Hwnd, s(28), s(28), s(8))

        g.SetFont("s9 Bold cF0F6FC", "Segoe UI")
        nameCtl := g.AddText("x" (padX + s(50)) " y" (rowY + s(10)) " w" s(218) " h" s(20) " BackgroundTrans +0x4000", "")

        g.SetFont("s8 c8B949E", "Segoe UI")
        statusCtl := g.AddText("x" (padX + s(50)) " y" (rowY + s(31)) " w" s(218) " h" s(18) " BackgroundTrans +0x4000", "")

        togglePill := AddCardPill(g, padX + s(276), rowY + s(15), s(54), s(28), "ON", "163322", "3FB950", IssueWatcher_ToggleAgent.Bind(idx), s(9), "s8 Bold", "Center", g_IssueWatcherPointerHwnds)
        upPill := AddCardPill(g, padX + s(338), rowY + s(15), s(32), s(28), Chr(0x25B2), "2D333B", "E6EDF3", IssueWatcher_MoveRow.Bind(idx, -1), s(8), "s8", "Center", g_IssueWatcherPointerHwnds)
        dnPill := AddCardPill(g, padX + s(376), rowY + s(15), s(32), s(28), Chr(0x25BC), "2D333B", "E6EDF3", IssueWatcher_MoveRow.Bind(idx, 1), s(8), "s8", "Center", g_IssueWatcherPointerHwnds)

        g_IssueWatcherRowCtrls.Push({rank: rankPill, name: nameCtl, status: statusCtl, toggle: togglePill, upBtn: upPill, dnBtn: dnPill})
        rowY += rowH + rowGap
    }

    ; Auto-fallback toggle bar
    fbY := s(278)
    fbH := s(36)
    fbBg := g.AddText("x" padX " y" fbY " w" innerW " h" fbH " Background1C2128", "")
    ApplyRoundedCorners(fbBg.Hwnd, innerW, fbH, s(10))
    g.SetFont("s8 cC9D1D9", "Segoe UI")
    g.AddText("x" (padX + s(12)) " y" (fbY + s(9)) " w" s(320) " h" s(18) " BackgroundTrans", "Auto-fallback on auth, billing, or quota error")
    g_IssueWatcherFallbackPill := AddCardPill(g, padX + innerW - s(66), fbY + s(5), s(54), s(26), "ON", "163322", "3FB950", IssueWatcher_ToggleFallback, s(9), "s8 Bold", "Center", g_IssueWatcherPointerHwnds)

    ; Action pills
    btnY := s(326)
    btnH := s(34)
    AddCardPill(g, padX, btnY, s(96), btnH, "Check Now", "1F2E45", "E6EDF3", IssueWatcher_RequestCheckNow, s(9), "s9 Bold", "Center", g_IssueWatcherPointerHwnds)
    AddCardPill(g, padX + s(104), btnY, s(120), btnH, "Clear Cooldown", "21262D", "C9D1D9", IssueWatcher_RequestClearCooldowns, s(9), "s8 Bold", "Center", g_IssueWatcherPointerHwnds)
    AddCardPill(g, padX + s(232), btnY, s(62), btnH, "Log", "21262D", "C9D1D9", IssueWatcher_OpenLog, s(9), "s9 Bold", "Center", g_IssueWatcherPointerHwnds)
    AddCardPill(g, padX + s(302), btnY, s(118), btnH, "Save", "238636", "FFFFFF", IssueWatcher_SaveFromPanel, s(9), "s9 Bold", "Center", g_IssueWatcherPointerHwnds)

    g_IssueWatcherGui := g
    IssueWatcher_RefreshPanelControls()
    PositionGuiBottomRight(g, cardW, cardH, cornerR)
}
; [END: Issue Watcher Routing]

