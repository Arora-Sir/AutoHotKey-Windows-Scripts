#Requires AutoHotkey v2.0
#NoTrayIcon
SendMode("Input")
SetWorkingDir(A_ScriptDir)
#Include *i %A_ScriptDir%\LocalPaths.ahk ; SUNSHINE_TABLET_TAILSCALE_IP lives here (gitignored)
#Include %A_ScriptDir%\SharedHelpers.ahk ; Supplies IsExternalDisplayActive(), ShowBottomRightBadge()
#SingleInstance force
DetectHiddenWindows(true)
; v2: #Persistent is not a directive: it hangs the process at load time. Persistent() the function is the
; proven-working replacement (see Migration-Notes.md and LocalPaths.ahk for the full empirical note).
Persistent()

; -----------------------------------------------------------------------------
; SUNSHINE DISPLAY WATCHDOG & DISPLAY MANAGER
; -----------------------------------------------------------------------------
; Consolidated control center for Windows display topologies and Sunshine streaming:
; 1. Display Topologies:
;: PC Screen Only: Internal 1080p @ 144Hz panel (Win+Alt+P, mouse speed 10)
;: Tablet Only: Second screen dummy plug 2560x1600 @ 120Hz (Win+Alt+P, mouse speed 20)
;: Extend Displays: Laptop Main + Tablet Extended (Win+Alt+Shift+P, mouse speed 10)
;: Duplicate Displays: Mirrored screens (Win+Alt+Shift+P, mouse speed 20)
; 2. Instant Mouse Speed Synchronization:
;: Manual hotkeys switch mouse speed in 0 milliseconds.
;: Active topology guard: When on PC Screen Only, watchdog NEVER forces speed 20.
;      Boosts mouse speed to 20 during active streaming across default mirror, duplicate, and tablet modes.
;: Session-Aware Manual Override Lock: manual toggles hold indefinitely until stream disconnect or a
;      genuinely fresh reconnection: not a fixed grace window.
; 3. Visual Feedback:
;: Modern rounded bottom-right toast badge via SharedHelpers.ahk (ShowBottomRightBadge).
;: Dedicated standalone taskbar tray icon with dynamic tooltip and full context menu.
; 4. Hardware Reliability:
;: Automatic lid-open recovery, power broadcast wake-recovery, and session unlock checks.
;: Simple Sticky Notes auto-repositioning for laptop vs tablet geometries.
; -----------------------------------------------------------------------------

SunshineScriptsDir      := PATH_SUNSHINE_SCRIPTS
MarkerFile              := SunshineScriptsDir "\.fast_since"
NormalScript            := SunshineScriptsDir "\set_normal.ps1"
FastScript              := SunshineScriptsDir "\set_fast.ps1"
SunshineLog             := PATH_SUNSHINE_LOG
LogsDir                 := A_ScriptDir "\Logs"
if !FileExist(LogsDir)
	DirCreate(LogsDir)
LogFile                 := LogsDir "\SunshineDisplayWatchdog.log"
ManualFlag              := A_Temp "\sunshine_manual_switch.flag"
QuitFlag                := SunshineScriptsDir "\.session_quit"

; Log a failed step and show a badge instead of a blocking error box, so the watchdog loop never stalls.
OnError(SunshineWatchdog_OnError)

CheckIntervalMs         := 1500
MaxFastHours            := 8
RequiredLogStreak       := 1  ; Reduced from 16 to 1: instant pause/exit restore (under 1.5s)
RequiredOfflineStreak   := 10 ; Tailscale secondary signal
RequiredConnectStreak   := 1  ; Instant boost on reconnect
; Milliseconds a "tailscale status" result stays valid before the next process spawn.
; The offline grace period stays RequiredOfflineStreak * CheckIntervalMs (15 s) because ticks keep counting at CheckIntervalMs.
SunshineReachabilityCacheMs := 10000

LogDisconnectedStreak   := 0
OfflineStreak           := 0
ConnectStreak           := 0
g_LastWakeLogSize       := 0
g_LastManualDisplaySwitch := 0
g_LastManualMouseSwitch   := 0
g_ManualMouseOverride     := false
g_ManualOverrideConnectId := ""
g_ManualOverrideDisconnectId := ""
PATH_HIBERNATE_ICO      := A_ScriptDir "\..\AutoHotkey Companion Files\tablet_hibernate.ico"
g_PowerActionType       := "" ; "Hibernate" or "Shutdown"
g_PowerCountdownSec     := 0
g_PowerCountdownActive  := false
g_PowerPromptActive     := false
g_PowerPromptRemainingSec := 0
g_PowerPromptGui        := unset
g_PowerPromptFooterCtl  := unset
g_BtnHibHwnd            := 0
g_BtnShutHwnd           := 0
g_HibernateCountdownActive := false ; Backward-compatible alias
g_CurrentDisplayModeLabel := "Unknown"
g_CurrentMouseSpeedLabel  := ""
g_CurrentRecordingDevice  := ""

; Closed-loop handshake state for Extend Displays mode
g_ExtendPendingConnect := false
g_ExtendTargetLogSize := 0
g_ExtendConnectTimeoutTicks := 0
g_ExtendNotesDelayMs := 1200

; Start the watchdog loop before any startup call that can fail, so a failed call never leaves the loop unstarted.
SetTimer(SunshineWatchdogTick, CheckIntervalMs)

; Publish manifest for StartupScript master tray integration
PublishSunshineTrayManifest()

; v2: RegisterTrayMenuHandler maps each manifest HandlerKey to a real function reference: see
; SharedHelpers.ahk's TRAY MENU MANIFEST section. This is the second real consumer of the mechanism
; (after BasicTasks.ahk): no other reference anywhere else in the fleet to copy from.
RegisterTrayMenuHandler("Menu_SwitchLaptopOnly", Menu_SwitchLaptopOnly)
RegisterTrayMenuHandler("Menu_SwitchTabletOnly", Menu_SwitchTabletOnly)
RegisterTrayMenuHandler("Menu_SwitchExtend", Menu_SwitchExtend)
RegisterTrayMenuHandler("Menu_SwitchDuplicate", Menu_SwitchDuplicate)
RegisterTrayMenuHandler("Action_ToggleMouseSpeed", Action_ToggleMouseSpeed)

; v2: OnMessage's name-string registration mode is gone: only a real function-object reference survives
; (bare name, no quotes).
; Win32 hardware event hooks
OnMessage(0x0218, SunshineDisplay_WM_POWERBROADCAST)
OnMessage(0x007E, SunshineDisplay_WM_DISPLAYCHANGE)
DllCall("wtsapi32.dll\WTSRegisterSessionNotification", "Ptr", A_ScriptHwnd, "UInt", 0)
OnMessage(0x02B1, SunshineDisplay_WM_WTSSESSION_CHANGE)
g_hPowerNotify := DllCall("RegisterSuspendResumeNotification", "Ptr", A_ScriptHwnd, "UInt", 0, "Ptr")
WM_TASKBARCREATED := DllCall("RegisterWindowMessage", "Str", "TaskbarCreated", "UInt")
OnMessage(WM_TASKBARCREATED, SunshineDisplay_WM_TASKBARCREATED)
OnMessage(0x0011, SunshineDisplay_WM_QUERYENDSESSION)
OnMessage(0x0016, SunshineDisplay_WM_ENDSESSION)
OnExit(SunshineDisplay_Cleanup)

; Initial status refresh
UpdateTrayStatusAndTooltip()

; Automatically align Simple Sticky Notes to current display mode on startup
AutoApplyStickyNotesLayout(1500)

; =============================================================================
; HOTKEY BINDINGS
; =============================================================================

; Win+Alt+P: Toggle between Laptop Only and Tablet Only
#!p::ToggleLaptopVsTablet() ;{ <- Toggle Display (Laptop 1080p <-> Tablet 1600p)

; Win+Alt+Shift+P: Toggle between Extend and Duplicate
#!+p::ToggleExtendVsDuplicate() ;{ <- Toggle Dual Display (Extend <-> Duplicate)

; v2: #If (hotkey-context directive) is gone, replaced by #HotIf with an expression: same syntax otherwise.
#HotIf (g_PowerCountdownActive || IsDualOptionPromptActive())
Escape::CancelPowerAction() ;{ <- Cancel Power Action (Hibernate / Shutdown / Prompt)
Delete::CancelPowerAction() ;{ <- Cancel Power Action (Hibernate / Shutdown / Prompt)
; Cancel on click: dismisses the prompt if clicked outside, or aborts countdown if clicked inside badge
~LButton::HandlePowerLButtonClick() ;{ <- Click Dismiss for Power Prompt or Cancel Countdown
#HotIf


; =============================================================================
; DISPLAY SWITCHING FUNCTIONS & TOASTS
; =============================================================================

; Renders an elegant bottom-right toast badge using SharedHelpers.
; Display mode transitions hold for 5500ms so the user can read the new resolution,
; mouse speed, and topology feedback before the toast auto-dismisses.
ShowDisplayBadge(modeTag, titleText, detailText, bgColorHex := "1A3A5A", displayMs := 5500) {
	fullMsg := modeTag " " titleText "`n" detailText
	ShowBottomRightBadge(fullMsg, bgColorHex, displayMs)
}

; v2: extracted from 8 byte-identical duplicated VarSetCapacity/NumPut/DllCall sites (SPI_SETMOUSE's 3-int
; threshold/acceleration curve, differing only in speed and the precision on/off flag): one conversion to
; get right instead of eight copies, no behavior change. NumPut's v2 signature is Type-first
; (NumPut(Type, Value, Target, Offset)), the reverse of v1's Value-first order.
ApplyMouseSpeedAndAccel(speed, precisionOn) {
	DllCall("SystemParametersInfo", "UInt", 0x0071, "UInt", 0, "UInt", speed, "UInt", 3)
	accel := Buffer(12, 0)
	NumPut("Int", 6, accel, 0)
	NumPut("Int", 10, accel, 4)
	NumPut("Int", precisionOn ? 1 : 0, accel, 8)
	DllCall("SystemParametersInfo", "UInt", 0x0004, "UInt", 0, "Ptr", accel, "UInt", 3)
}

; Toggles cleanly between Laptop Only and Tablet Only
ToggleLaptopVsTablet() {
	if (IsSecondScreenActive())
		SwitchToLaptopOnlyMode(1200)
	else
		SwitchToTabletOnlyMode(1200)
}

; Toggles cleanly between Extend and Duplicate
ToggleExtendVsDuplicate() {
	if (!HasSecondDisplayConnected()) {
		ShowDisplayBadge("[ALERT]", "No Second Display Detected", "Please attach tablet dummy plug.", "7A3B00")
		return
	}

	topo := GetCurrentDisplayTopology()
	; If currently in Extend mode (topo 4), switch to Duplicate
	if (topo == 4)
		SwitchToDuplicateMode(1200)
	; Otherwise (whether Duplicate, PC Only, or Tablet Only), switch to Extend
	else
		SwitchToExtendMode(1200)
}

; Switches host to PC Screen Only mode (1080p @ 144Hz, mouse speed 10)
SwitchToLaptopOnlyMode(delayNotesMs := 1200, skipNotes := false, isBlocking := false) {
	global g_LastManualDisplaySwitch, MarkerFile, LogFile
	global g_ManualMouseOverride, g_ManualOverrideConnectId
	g_LastManualDisplaySwitch := A_TickCount
	g_ManualMouseOverride := false
	g_ManualOverrideConnectId := ""

	; 1. Win32 instant mouse speed set to 10 (normal) and acceleration ON (0 ms)
	ApplyMouseSpeedAndAccel(10, true)

	; 2. Enforce local PC microphone array across all audio roles
	EnsureAudioRecordingDevice("Microphone Array", true)

	; 3. Clear marker files
	if (MarkerFile)
		try FileDelete(MarkerFile)
	try FileDelete(A_Temp "\sunshine_manual_switch.flag")

	; 3. Execute display switch to internal laptop panel via silent Win32 SetDisplayConfig (0x81 = SDC_APPLY | SDC_TOPOLOGY_INTERNAL)
	ret := DllCall("SetDisplayConfig", "UInt", 0, "Ptr", 0, "UInt", 0, "Ptr", 0, "UInt", 0x00000081, "UInt")
	if (ret != 0) {
		if (isBlocking)
			RunWait(A_WinDir "\System32\DisplaySwitch.exe 1", , "Hide")
		else
			Run(A_WinDir "\System32\DisplaySwitch.exe 1", , "Hide")
	}

	; 4. Visual toast notification (skip if blocking or pre-suspend)
	if (!isBlocking)
		ShowDisplayBadge("[PC ONLY]", "Laptop Display (1080p @ 144Hz)", "Mouse: Normal (10) | Precision: ON", "1A3A5A")

	; 5. Restore Simple Sticky Notes layout once 1080p DWM settles
	if (!skipNotes && !isBlocking)
		ApplyLaptopStickyNotesLayout(delayNotesMs)

	; 6. Re-cycle keyboard hook to guarantee hotkeys stay responsive
	wasSuspended := A_IsSuspended
	Suspend(true)
	Sleep(50)
	if (!wasSuspended)
		Suspend(false)

	UpdateTrayStatusAndTooltip()
	SunshineDisplay_Log("Switched to PC Screen Only (1080p @ 144Hz, mouse speed 10, blocking=" (isBlocking ? "true" : "false") ")")
}

; Switches host to Tablet Only mode (2560x1600 @ 120Hz, mouse speed 20)
SwitchToTabletOnlyMode(delayNotesMs := 1200) {
	global g_LastManualDisplaySwitch, MarkerFile, LogFile
	global g_ManualMouseOverride, g_ManualOverrideConnectId
	if (!HasSecondDisplayConnected()) {
		ShowDisplayBadge("[ALERT]", "No Second Display Detected", "Please attach tablet dummy plug.", "7A3B00")
		return
	}

	g_LastManualDisplaySwitch := A_TickCount
	g_ManualMouseOverride := false
	g_ManualOverrideConnectId := ""

	; 1. Win32 instant boost of mouse speed to 20 and acceleration OFF (0 ms)
	ApplyMouseSpeedAndAccel(20, false)

	; 2. Enforce tablet streaming microphone across all audio roles
	EnsureAudioRecordingDevice("Microphone", true)

	; 3. Create marker files with "manual" content and grace window
	try FileDelete(MarkerFile)
	FileAppend("manual", MarkerFile)
	if (QuitFlag)
		try FileDelete(QuitFlag)
	manualFlag := A_Temp "\sunshine_manual_switch.flag"
	try FileDelete(manualFlag)
	FileAppend(A_TickCount, manualFlag)

	; 3. Native Win32 SetDisplayConfig call (0x88 = SDC_APPLY | SDC_TOPOLOGY_EXTERNAL)
	ret := DllCall("SetDisplayConfig", "UInt", 0, "Ptr", 0, "UInt", 0, "Ptr", 0, "UInt", 0x00000088, "UInt")
	if (ret != 0)
		Run(A_WinDir "\System32\DisplaySwitch.exe 4", , "Hide")

	; 4. Visual toast notification
	ShowDisplayBadge("[TABLET ONLY]", "Tablet Display (2560x1600 @ 120Hz)", "Mouse: Fast (20) | Precision: OFF", "4A1A6E")

	; 5. Apply tablet sticky notes layout once 2560x1600 DWM settles
	ApplyTabletStickyNotesLayout(delayNotesMs)

	UpdateTrayStatusAndTooltip()
	SunshineDisplay_Log("Manual switch to Tablet Only (2560x1600 @ 120Hz, mouse speed 20)")

	; 6. Schedule post-switch settling timers to re-assert mouse speed 20 after DWM re-enumeration
	SetTimer(SunshineDisplay_EnforceTabletMouseSpeed, -1200)
	SetTimer(SunshineDisplay_EnforceTabletMouseSpeed, -2500)
}

; Switches host to Extend Displays mode (Laptop Primary + Tablet Secondary)
SwitchToExtendMode(delayNotesMs := 1200) {
	global g_LastManualDisplaySwitch, MarkerFile, LogFile, SunshineLog
	global g_ExtendPendingConnect, g_ExtendTargetLogSize, g_ExtendConnectTimeoutTicks, g_ExtendNotesDelayMs
	global PATH_ADB_EXE, SUNSHINE_TABLET_TAILSCALE_IP
	global g_ManualMouseOverride, g_ManualOverrideConnectId

	if (!HasSecondDisplayConnected()) {
		ShowDisplayBadge("[ALERT]", "No Second Display Detected", "Please attach tablet dummy plug.", "7A3B00")
		return
	}

	g_LastManualDisplaySwitch := A_TickCount
	g_ManualMouseOverride := false
	g_ManualOverrideConnectId := ""
	g_ExtendNotesDelayMs := delayNotesMs

	topo := GetCurrentDisplayTopology()

	; Case A: If already in Second Screen Only (topo 8), or already in Extend (topo 4),
	; the secondary display surface is already active. Directly apply /extend.
	if (topo == 8 || topo == 4) {
		; 1. Normal mouse speed for precision on primary laptop display
		ApplyMouseSpeedAndAccel(10, true)

		; 2. Enforce local PC microphone array across all audio roles
		EnsureAudioRecordingDevice("Microphone Array", true)

		if (MarkerFile)
			try FileDelete(MarkerFile)

		manualFlag := A_Temp "\sunshine_manual_switch.flag"
		try FileDelete(manualFlag)
		FileAppend(A_TickCount, manualFlag)

		ret := DllCall("SetDisplayConfig", "UInt", 0, "Ptr", 0, "UInt", 0, "Ptr", 0, "UInt", 0x00000084, "UInt")
		if (ret != 0)
			Run(A_WinDir "\System32\DisplaySwitch.exe 3", , "Hide")

		ShowDisplayBadge("[EXTEND]", "Dual Extended Displays", "Laptop: Main (Tray) | Tablet: Extended", "1A6E3C")
		ApplyLaptopStickyNotesLayout(delayNotesMs)
		UpdateTrayStatusAndTooltip()
		SunshineDisplay_Log("Direct switch to Extend Displays (from topo=" topo ", mouse speed 10)")
		return
	}

	; Case B: Coming from PC Screen Only (topo 1) or Duplicate (topo 2).
	; Closed-loop handshake with session teardown:
	; 1. Convert host display to Second Screen Only (Tablet Only) so dummy plug becomes the active surface.
	;    Any prior tablet stream session disconnects from the laptop first, prompting Sunshine to release its
	;    previous DXGI capture adapter context.
	; 2. Record current sunshine.log position so historical connection markers are ignored.
	; 3. Dispatch background ADB command to wake the tablet and launch Moonlight fresh via ShortcutTrampoline.
	; 4. Poll until Sunshine confirms CLIENT CONNECTED and the stream window is open on the tablet.
	; 5. Pause 1000ms for video decoding stabilization, then switch Windows to Extend Displays (/extend).

	; Step 1: Switch host to Tablet Only mode
	SwitchToTabletOnlyMode(delayNotesMs)
	ShowDisplayBadge("[EXTEND]", "Connecting Tablet...", "Waking tablet and launching Moonlight", "1A3A5A")

	; Step 2: Record current sunshine.log size so we only trigger on a fresh connection
	g_ExtendTargetLogSize := 0
	if (SunshineLog && FileExist(SunshineLog)) {
		file := FileOpen(SunshineLog, "r")
		if IsObject(file) {
			g_ExtendTargetLogSize := file.Length
			file.Close()
		}
	}

	; Step 3: Dispatch ADB wake and connect intent in background
	if (IsSet(PATH_ADB_EXE) && PATH_ADB_EXE && FileExist(PATH_ADB_EXE) && IsSet(SUNSHINE_TABLET_TAILSCALE_IP) && SUNSHINE_TABLET_TAILSCALE_IP) {
		; v2: Chr(34) for the literal embedded quote instead of v1's doubled-double-quote escaping, which is
		; ambiguous to v2's parser and fails to load (Migration-Notes.md 18.13).
		; Launch Artemis-mic (com.limelight.noirdebug), Artemis (com.limelight.noir), or fall back to Moonlight (com.limelight)
		q := Chr(34)
		adbArgs := "-s " SUNSHINE_TABLET_TAILSCALE_IP ":5555 shell " q "input keyevent KEYCODE_WAKEUP && (am start -n com.limelight.noirdebug/com.limelight.ShortcutTrampoline -e Name " A_ComputerName " -e AppName Desktop || am start -n com.limelight.noir/.ShortcutTrampoline -e Name " A_ComputerName " -e AppName Desktop || am start -n com.limelight/.ShortcutTrampoline -e Name " A_ComputerName " -e AppName Desktop)" q
		RunSilentProcess(PATH_ADB_EXE, adbArgs)
		SunshineDisplay_Log("Extend handshake: Dispatched ADB wake and connect intent to tablet.")
	} else {
		SunshineDisplay_Log("Extend handshake: ADB not configured. Waiting for tablet connection.")
	}

	; Step 4: Arm 20-second connection watcher
	g_ExtendPendingConnect := true
	g_ExtendConnectTimeoutTicks := A_TickCount + 20000
	SetTimer(SunshineDisplay_WaitTabletConnectForExtend, 500)
}

; Polling timer for closed-loop Extend handshake
; v2: was a Gosub-only label, now a real function: every variable it touches needs an explicit global.
SunshineDisplay_WaitTabletConnectForExtend() {
	global g_ExtendPendingConnect, g_ExtendTargetLogSize, g_ExtendConnectTimeoutTicks, g_ExtendNotesDelayMs
	global SunshineLog, LogFile, MarkerFile

	if (!g_ExtendPendingConnect) {
		SetTimer(SunshineDisplay_WaitTabletConnectForExtend, 0)
		return
	}

	; Check timeout (20 seconds)
	if (A_TickCount > g_ExtendConnectTimeoutTicks) {
		SetTimer(SunshineDisplay_WaitTabletConnectForExtend, 0)
		g_ExtendPendingConnect := false
		ShowDisplayBadge("[EXTEND]", "Tablet Connection Timed Out", "Workstation remaining in Tablet Only mode", "7A3B00")
		SunshineDisplay_Log("Extend handshake timed out after 20s. Remaining in Tablet Only mode.")
		return
	}

	; Check if Sunshine has logged a fresh CLIENT CONNECTED event past g_ExtendTargetLogSize
	hasConnected := false
	if (SunshineLog && FileExist(SunshineLog)) {
		file := FileOpen(SunshineLog, "r")
		if IsObject(file) {
			currLen := file.Length
			if (currLen > g_ExtendTargetLogSize) {
				readBytes := currLen - g_ExtendTargetLogSize
				file.Seek(g_ExtendTargetLogSize, 0)
				newText := file.Read(readBytes)
				if InStr(newText, "CLIENT CONNECTED")
					hasConnected := true
			}
			file.Close()
		}
	}

	if (hasConnected) {
		SetTimer(SunshineDisplay_WaitTabletConnectForExtend, 0)
		g_ExtendPendingConnect := false

		SunshineDisplay_Log("Extend handshake: Tablet connection confirmed! Settling 1000ms before /extend...")
		ShowDisplayBadge("[EXTEND]", "Tablet Connected!", "Switching to Dual Extended Displays", "1A6E3C")

		; Arm a one-shot settlement timer to let the video frame presentation stabilize before /extend
		SetTimer(SunshineDisplay_ApplyExtendAfterConnect, -1000)
	}
}

; Applies /extend once the tablet stream has stabilized
SunshineDisplay_ApplyExtendAfterConnect() {
	global g_ExtendNotesDelayMs, MarkerFile, LogFile

	; Normal mouse speed for precision on primary laptop display
	ApplyMouseSpeedAndAccel(10, true)

	; Enforce local PC microphone array across all audio roles
	EnsureAudioRecordingDevice("Microphone Array", true)

	if (MarkerFile)
		try FileDelete(MarkerFile)

	manualFlag := A_Temp "\sunshine_manual_switch.flag"
	try FileDelete(manualFlag)
	FileAppend(A_TickCount, manualFlag)

	ret := DllCall("SetDisplayConfig", "UInt", 0, "Ptr", 0, "UInt", 0, "Ptr", 0, "UInt", 0x00000084, "UInt")
	if (ret != 0)
		Run(A_WinDir "\System32\DisplaySwitch.exe 3", , "Hide")

	ShowDisplayBadge("[EXTEND]", "Dual Extended Displays", "Laptop: Main (Tray) | Tablet: Extended", "1A6E3C")
	ApplyLaptopStickyNotesLayout(g_ExtendNotesDelayMs)
	UpdateTrayStatusAndTooltip()
	SunshineDisplay_Log("Extend handshake complete: Dual extended displays active, mouse speed 10.")
}

; Switches host to Duplicate Displays mode (Mirrors screens)
SwitchToDuplicateMode(delayNotesMs := 1200) {
	global g_LastManualDisplaySwitch, MarkerFile, LogFile
	global g_ManualMouseOverride, g_ManualOverrideConnectId
	if (!HasSecondDisplayConnected()) {
		ShowDisplayBadge("[ALERT]", "No Second Display Detected", "Please attach tablet dummy plug.", "7A3B00")
		return
	}

	g_LastManualDisplaySwitch := A_TickCount
	g_ManualMouseOverride := false
	g_ManualOverrideConnectId := ""

	; 1. Boost mouse speed to 20 for streaming canvas navigation
	ApplyMouseSpeedAndAccel(20, false)

	; 2. Enforce tablet streaming microphone across all audio roles
	EnsureAudioRecordingDevice("Microphone", true)

	try FileDelete(MarkerFile)
	FileAppend("manual", MarkerFile)
	manualFlag := A_Temp "\sunshine_manual_switch.flag"
	try FileDelete(manualFlag)
	FileAppend(A_TickCount, manualFlag)

	; 2. Native Win32 SetDisplayConfig call (0x82 = SDC_APPLY | SDC_TOPOLOGY_CLONE)
	ret := DllCall("SetDisplayConfig", "UInt", 0, "Ptr", 0, "UInt", 0, "Ptr", 0, "UInt", 0x00000082, "UInt")
	if (ret != 0)
		Run(A_WinDir "\System32\DisplaySwitch.exe 2", , "Hide")

	; 3. Visual toast notification
	ShowDisplayBadge("[DUPLICATE]", "Mirrored Displays", "Mouse: Fast (20) | Displays Cloned", "1A5A5A")

	; 4. Apply tablet layout once DWM settles
	ApplyTabletStickyNotesLayout(delayNotesMs)

	UpdateTrayStatusAndTooltip()
	SunshineDisplay_Log("Manual switch to Duplicate Displays (Mirrored, mouse speed 20)")
}

; Helper to detect whether Windows is currently in Clone/Duplicate topology
IsDisplayTopologyDuplicate() {
	return (GetCurrentDisplayTopology() == 2)
}

; Checks if system is on Second Screen Only (laptop panel missing/detached)
IsSecondScreenActive() {
	return IsSecondScreenOnly()
}


; =============================================================================
; TRAY MENU AND STATUS UPDATER
; =============================================================================

UpdateTrayStatusAndTooltip(forceRefresh := false) {
	global g_CurrentDisplayModeLabel
	topo := GetCurrentDisplayTopology()
	isTabletOnly := false

	if (topo == 8) {
		modeText := "Tablet Only (2560x1600 @ 120Hz)"
		isTabletOnly := true
	} else if (topo == 2) {
		modeText := "Duplicate Displays (Mirror)"
	} else if (topo == 4) {
		modeText := "Extend Displays (Dual Screens)"
	} else if (topo == 1) {
		modeText := "PC Screen Only (1080p @ 144Hz)"
	} else {
		if (IsSecondScreenOnly()) {
			modeText := "Tablet Only (2560x1600 @ 120Hz)"
			isTabletOnly := true
		} else {
			modeText := "PC Screen Only (1080p @ 144Hz)"
		}
	}

	g_CurrentDisplayModeLabel := modeText
	UpdateTabletHibernateTrayIcon(isTabletOnly, forceRefresh)
	PublishSunshineTrayManifest()
}

; v2: Menu,Tray,* command syntax rewritten to the A_TrayMenu object API, same pattern already used in
; StartupScript.ahk/SharedHelpers.ahk. Menu,Tray,Icon (bare, no filename) / Menu,Tray,NoIcon map to the
; writable A_IconHidden boolean in v2.
UpdateTabletHibernateTrayIcon(isTabletOnly, forceRefresh := false) {
	global PATH_HIBERNATE_ICO
	static s_iconVisible := false
	static s_lastMouseLabel := ""

	if (forceRefresh)
		s_iconVisible := false

	curSpeed := GetCurrentMouseSpeed()
	mouseLabel := (curSpeed >= 20) ? "Mouse Speed: Fast (20) [Click for Normal]" : "Mouse Speed: Normal (10) [Click for Fast]"

	if (isTabletOnly) {
		if (!s_iconVisible) {
			iconFile := PATH_HIBERNATE_ICO
			if (!FileExist(iconFile))
				iconFile := A_ScriptDir "\..\AutoHotkey Companion Files\tablet_hibernate.ico"

			A_TrayMenu.Delete()
			A_TrayMenu.Add("Power Options (Hibernate / Shutdown)", Menu_ShowPowerOptions)
			A_TrayMenu.Default := "Power Options (Hibernate / Shutdown)"
			A_TrayMenu.ClickCount := 1
			A_TrayMenu.Add()
			A_TrayMenu.Add("Hibernate Workstation (5s Countdown)", Menu_TriggerHibernateCountdown)
			A_TrayMenu.Add("Shutdown Workstation (5s Countdown)", Menu_TriggerShutdownCountdown)
			A_TrayMenu.Add("Hibernate Immediately", Menu_HibernateImmediately)
			A_TrayMenu.Add("Shutdown Immediately", Menu_ShutdownImmediately)
			A_TrayMenu.Add("Cancel Power Action", Menu_CancelPowerAction)
			A_TrayMenu.Add()
			A_TrayMenu.Add(mouseLabel, Action_ToggleMouseSpeed)
			A_TrayMenu.Add()
			A_TrayMenu.Add("Restore Laptop Display (Win+Alt+P)", Menu_SwitchLaptopOnly)

			if (FileExist(iconFile))
				TraySetIcon(iconFile)

			A_IconTip := "Workstation Power`nClick for Hibernate or Shutdown"
			A_IconHidden := false
			s_iconVisible := true
			s_lastMouseLabel := mouseLabel
		} else if (s_lastMouseLabel != mouseLabel) {
			try A_TrayMenu.Rename(s_lastMouseLabel, mouseLabel)
			s_lastMouseLabel := mouseLabel
		}
	} else {
		if (s_iconVisible) {
			DismissPowerPrompt()
			A_IconHidden := true
			s_iconVisible := false
			s_lastMouseLabel := ""
		}
	}
}

; v2: OnMessage(msg, handler) hangs at the OnMessage() call itself if the handler has fewer than 4
; declared parameters and no `*` catch-all: confirmed empirically this session (Migration-Notes.md
; 18.16/18.17). `*` is the fix.
SunshineDisplay_WM_TASKBARCREATED(wParam, lParam, *) {
	UpdateTrayStatusAndTooltip(true)
}

Menu_ShowPowerOptions(*) {
	ShowPowerOptionsPrompt()
}

Menu_TriggerHibernateCountdown(*) {
	DismissPowerPrompt()
	StartPowerCountdown("Hibernate")
}

Menu_TriggerShutdownCountdown(*) {
	DismissPowerPrompt()
	StartPowerCountdown("Shutdown")
}

Menu_CancelPowerAction(*) {
	CancelPowerAction()
}

Menu_CancelHibernateCountdown(*) {
	CancelPowerAction()
}

Menu_HibernateImmediately(*) {
	global g_PowerCountdownActive, g_HibernateCountdownActive
	DismissPowerPrompt()
	SetTimer(PowerCountdownTick, 0)
	g_PowerCountdownActive := false
	g_HibernateCountdownActive := false
	ExecuteSafeHibernate()
}

Menu_ShutdownImmediately(*) {
	global g_PowerCountdownActive, g_HibernateCountdownActive
	DismissPowerPrompt()
	SetTimer(PowerCountdownTick, 0)
	g_PowerCountdownActive := false
	g_HibernateCountdownActive := false
	ExecuteSafeShutdown()
}

HandlePowerLButtonClick() {
	global g_PowerCountdownActive
	if (IsDualOptionPromptActive()) {
		HandleDualOptionLButtonClick()
	} else if (g_PowerCountdownActive) {
		MouseGetPos(, , &clickedHwnd)
		clickedClass := WinGetClass("ahk_id " clickedHwnd)
		if (clickedClass = "AutoHotkeyGUI")
			CancelPowerAction()
	}
}

ShowPowerOptionsPrompt() {
	global g_PowerCountdownActive

	; If a countdown is actively running, invoking cancels it
	if (g_PowerCountdownActive) {
		CancelPowerAction()
		return
	}

	; If prompt is already visible, toggle it off
	if (IsDualOptionPromptActive()) {
		DismissDualOptionPrompt()
		return
	}

	; Ensure any leftover countdown timer is stopped
	SetTimer(PowerCountdownTick, 0)
	g_PowerCountdownActive := false

	ShowDualOptionPrompt(
		"Workstation Power Options",
		"Hibernate",
		(*) => OnPowerOptionChosen("Hibernate"),
		"Shutdown",
		(*) => OnPowerOptionChosen("Shutdown"),
		10,
		"Press Esc or Del to cancel  •  Auto-closes in {sec}s",
		0, 0,
		"1F2E45", "E6EDF3",
		"3D1D24", "FFEBE9"
	)
}

DismissPowerPrompt() {
	DismissDualOptionPrompt()
}

OnPowerOptionChosen(actionType) {
	DismissDualOptionPrompt()
	StartPowerCountdown(actionType)
}

StartPowerCountdown(actionType) {
	global g_PowerActionType, g_PowerCountdownSec, g_PowerCountdownActive, g_HibernateCountdownActive

	if (g_PowerCountdownActive) {
		CancelPowerAction()
		return
	}

	g_PowerActionType := actionType
	g_PowerCountdownSec := 5
	g_PowerCountdownActive := true
	g_HibernateCountdownActive := (actionType = "Hibernate")

	ShowPowerCountdownBadge(actionType, g_PowerCountdownSec)
	SetTimer(PowerCountdownTick, 1000)
}

TriggerHibernateCountdown() {
	StartPowerCountdown("Hibernate")
}

PowerCountdownTick() {
	global g_PowerActionType, g_PowerCountdownSec, g_PowerCountdownActive, g_HibernateCountdownActive

	if (!g_PowerCountdownActive) {
		SetTimer(PowerCountdownTick, 0)
		return
	}

	g_PowerCountdownSec--
	if (g_PowerCountdownSec > 0) {
		ShowPowerCountdownBadge(g_PowerActionType, g_PowerCountdownSec)
	} else {
		SetTimer(PowerCountdownTick, 0)
		g_PowerCountdownActive := false
		g_HibernateCountdownActive := false
		if (g_PowerActionType = "Hibernate")
			ExecuteSafeHibernate()
		else if (g_PowerActionType = "Shutdown")
			ExecuteSafeShutdown()
	}
}

HibernateCountdownTick() {
	PowerCountdownTick()
}

CancelPowerAction() {
	global g_PowerActionType, g_PowerCountdownActive, g_HibernateCountdownActive

	if (IsDualOptionPromptActive())
		DismissDualOptionPrompt()

	if (g_PowerCountdownActive) {
		SetTimer(PowerCountdownTick, 0)
		g_PowerCountdownActive := false
		g_HibernateCountdownActive := false
		HideBottomRightBadge()
		actionLabel := (g_PowerActionType = "Shutdown") ? "Shutdown" : "Hibernation"
		ShowBottomRightBadge("[CANCELED] " actionLabel " Aborted`nWorkstation remains active.", "3A3D40", 2500)
	}
}

CancelHibernateCountdown() {
	CancelPowerAction()
}

ShowPowerCountdownBadge(actionType, sec) {
	if (actionType = "Shutdown") {
		title := "[SHUTDOWN] Workstation Shutting Down in " sec "s..."
		detail := "Restoring laptop display panel. Press Esc, Del, or click to Cancel."
		ShowBottomRightBadge(title "`n" detail, "8B1A1A", 1500)
	} else {
		title := "[HIBERNATE] Workstation Hibernating in " sec "s..."
		detail := "Restoring laptop display panel. Press Esc, Del, or click to Cancel."
		ShowBottomRightBadge(title "`n" detail, "B33A00", 1500)
	}
}

ShowHibernateCountdownBadge(sec) {
	ShowPowerCountdownBadge("Hibernate", sec)
}

ExecuteSafeHibernate() {
	; Write sentinel file before switching displays so StartupScript skips icon cleanup loops
	try FileAppend("", A_Temp "\ahk_shutdown_imminent.flag")

	ShowBottomRightBadge("[HIBERNATING] Restoring Laptop Panel...`nCommitting session to disk.", "1A5A3A", 3000)
	SwitchToLaptopOnlyMode(0, true, true)
	Sleep(200)
	Run(A_WinDir "\System32\shutdown.exe /h", , "Hide")
}

ExecuteSafeShutdown() {
	; Write sentinel file before switching displays so StartupScript skips icon cleanup loops
	try FileAppend("", A_Temp "\ahk_shutdown_imminent.flag")

	ShowBottomRightBadge("[SHUTTING DOWN] Restoring Laptop Panel...`nSaving browser sessions and powering down.", "8B1A1A", 4000)
	SwitchToLaptopOnlyMode(0, true, true)
	Sleep(200)
	GracefulCloseChromiumBrowsers()
	CleanShutdownBackgroundProcesses()
	Run(A_WinDir "\System32\shutdown.exe /s /t 0", , "Hide")
}

; Safely closes open Chromium and Firefox browser windows via WM_CLOSE,
; giving browsers up to 4.5 seconds to serialize open tabs and session state to disk cleanly.
; This prevents 'Restore pages? Brave/Chrome didn't shut down correctly' crash prompts on next boot.
GracefulCloseChromiumBrowsers() {
	browserExes := ["brave.exe", "chrome.exe", "msedge.exe", "opera.exe", "vivaldi.exe", "firefox.exe"]
	closedAny := false

	; Ensure we only enumerate real visible top-level browser windows.
	; Chromium and Brave create numerous internal background helper windows (message, render, GPU, crashpad)
	; that ignore WM_CLOSE or cause desync if signaled directly.
	prevDetect := A_DetectHiddenWindows
	DetectHiddenWindows(false)

	for exe in browserExes {
		hwnds := WinGetList("ahk_exe " exe)
		for hwnd in hwnds {
			try {
				wClass := WinGetClass("ahk_id " hwnd)
				if (wClass = "Chrome_WidgetWin_1" || wClass = "MozillaWindowClass" || InStr(wClass, "Chrome")) {
					closedAny := true
					PostMessage(0x0010, 0, 0, , "ahk_id " hwnd) ; 0x0010 = WM_CLOSE
				}
			}
		}
	}

	if (!closedAny) {
		DetectHiddenWindows(prevDetect)
		return
	}

	; Adaptive polling: wait up to 4.5 seconds for visible browser UI windows to serialize and close
	startTime := A_TickCount
	while (A_TickCount - startTime < 4500) {
		anyWindowRunning := false
		for exe in browserExes {
			if WinExist("ahk_class Chrome_WidgetWin_1 ahk_exe " exe) || WinExist("ahk_class MozillaWindowClass ahk_exe " exe) {
				anyWindowRunning := true
				break
			}
		}
		if (!anyWindowRunning)
			break
		Sleep(100)
	}

	DetectHiddenWindows(prevDetect)

	; Brief 400ms buffer for background disk serialization to settle
	Sleep(400)
}

CleanShutdownBackgroundProcesses() {
	global g_FleetControlMsg, PATH_ADB_EXE
	; Stop watchdog tick timer
	SetTimer(SunshineWatchdogTick, 0)

	; Broadcast fleet ExitApp signal to all managed AHK scripts so background timers stop
	if IsSet(g_FleetControlMsg) && g_FleetControlMsg {
		try PostMessage(g_FleetControlMsg, 2, 0, , "ahk_class AutoHotkey")
	}

	; Stop ADB server cleanly if available, then force kill any lingering processes
	if (IsSet(PATH_ADB_EXE) && PATH_ADB_EXE && FileExist(PATH_ADB_EXE)) {
		try RunWait('"' PATH_ADB_EXE '" kill-server', , "Hide")
	}
	try RunWait("taskkill.exe /F /T /IM adb.exe", , "Hide")
	Sleep(150)
}

TrayShowStatusToast(*) {
	curSpeed := 0
	DllCall("SystemParametersInfo", "UInt", 0x0070, "UInt", 0, "UInt*", &curSpeed, "UInt", 0)
	ShowDisplayBadge("[STATUS]", g_CurrentDisplayModeLabel, "Mouse Speed: " curSpeed, "1A3A5A")
}

Menu_SwitchLaptopOnly(*) {
	SwitchToLaptopOnlyMode()
}

Menu_SwitchTabletOnly(*) {
	SwitchToTabletOnlyMode()
}

Menu_SwitchExtend(*) {
	SwitchToExtendMode()
}

Menu_SwitchDuplicate(*) {
	SwitchToDuplicateMode()
}

TrayReload(*) {
	Reload()
}


; =============================================================================
; WATCHDOG TICK (Instant Mouse Speed & Active Topology Guard)
; =============================================================================

; v2: was a Gosub-only label, now a real function: every variable it touches needs an explicit global.
SunshineWatchdogTick() {
	global QuitFlag, LogDisconnectedStreak, OfflineStreak, g_ManualMouseOverride, g_ManualOverrideConnectId
	global g_ManualOverrideDisconnectId
	global ManualFlag, MarkerFile, SunshineLog, ConnectStreak, g_LastWakeLogSize
	global RequiredConnectStreak, RequiredLogStreak, RequiredOfflineStreak, CheckIntervalMs, MaxFastHours

	; PRIORITY 0: Sunshine undo hook fired (stream session ended)
	if FileExist(QuitFlag) {
		try FileDelete(QuitFlag)
		LogDisconnectedStreak := 0
		OfflineStreak := 0
		if (g_ManualMouseOverride) {
			g_ManualMouseOverride := false
			g_ManualOverrideConnectId := ""
			SunshineDisplay_Log("Sunshine session ended (.session_quit): Cleared manual mouse override.")
		}
		SunshineDisplay_Log("Sunshine session ended (undo hook processed)")
		UpdateTrayStatusAndTooltip()
	}

	; Query current hardware display topology via native Windows engine
	; The idle branch below reuses this value instead of querying again.
	; The end-of-tick tray refresh keeps its own query because the Tailscale check can block long enough for a display switch to land.
	topo := GetCurrentDisplayTopology()

	; Query streaming status and connection event identifiers from sunshine.log
	lastConnectId := ""
	lastDisconnectId := ""
	LastEvent := SunshineWatchdog_LastClientEvent(&lastConnectId, &lastDisconnectId)
	isStreaming := (LastEvent = "CONNECTED")

	; Reset manual mouse override on session boundary:
	; 1. Fresh stream disconnection (new CLIENT DISCONNECTED log line since the override was engaged)
	; 2. Fresh stream reconnection (new CLIENT CONNECTED timestamp signature)
	; Both compare against the exact log-line signature captured at toggle time, not just the current
	; state: DISCONNECTED is the normal resting state whenever nothing is streaming, so a level-based
	; check (state == DISCONNECTED) would clear a toggle made while already idle on literally the next
	; tick. Only a genuinely new event line should clear it.
	if (g_ManualMouseOverride) {
		if (LastEvent = "DISCONNECTED" && lastDisconnectId != "" && lastDisconnectId != g_ManualOverrideDisconnectId) {
			g_ManualMouseOverride := false
			g_ManualOverrideConnectId := ""
			g_ManualOverrideDisconnectId := ""
			SunshineDisplay_Log("Disconnection event: Cleared manual mouse override. Automatic mode restored.")
		} else if (isStreaming && lastConnectId != "" && g_ManualOverrideConnectId != "" && lastConnectId != g_ManualOverrideConnectId) {
			g_ManualMouseOverride := false
			g_ManualOverrideConnectId := ""
			g_ManualOverrideDisconnectId := ""
			SunshineDisplay_Log("Reconnection detected (" lastConnectId "): Cleared manual mouse override. Automatic mode restored.")
		}
	}

	; Manual display switch grace check (20s)
	isManualGrace := false
	if FileExist(ManualFlag) {
		manualTime := FileGetTime(ManualFlag, "M")
		; v2: EnvSub is removed entirely, DateDiff(Time1, Time2, Units) = Time1 - Time2 is the replacement.
		manualAgeSec := DateDiff(A_Now, manualTime, "Seconds")
		if (manualAgeSec < 20)
			isManualGrace := true
		else
			try FileDelete(ManualFlag)
	}

	; -------------------------------------------------------------------------
	; 1. CLIENT CONNECTED: Active streaming session (Tablet Moonlight)
	; -------------------------------------------------------------------------
	if (isStreaming) {
		if FileExist(ManualFlag)
			try FileDelete(ManualFlag)

		LogDisconnectedStreak := 0
		OfflineStreak := 0

		; If user manually toggled mouse speed, hold that choice without reverting
		if (g_ManualMouseOverride) {
			ConnectStreak := 0
		}
		; In Extend Displays mode (topo 4), the laptop screen is the primary display
		; with physical controls, so mouse speed remains normal (10).
		else if (topo == 4) {
			if (GetCurrentMouseSpeed() > 10)
				SunshineWatchdog_RestoreMouseNormal("Topology Guard: Extend mode enforced speed 10")
			EnsureAudioRecordingDevice("Microphone Array")
		} else {
			; For PC Screen Only (topo 1, default laptop mirror), Duplicate (topo 2),
			; or Tablet Only (topo 8): user is actively controlling the desktop from tablet.
			; Ensure mouse speed is FAST (20) with precision acceleration disabled.
			if (!FileExist(MarkerFile) || GetCurrentMouseSpeed() < 20) {
				isStalePreWake := false
				if (g_LastWakeLogSize > 0) {
					currLogSize := 0
					file := FileOpen(SunshineLog, "r")
					if IsObject(file) {
						currLogSize := file.Length
						file.Close()
					}
					if (currLogSize <= g_LastWakeLogSize)
						isStalePreWake := true
					else
						g_LastWakeLogSize := 0
				}

				if (!isStalePreWake) {
					ConnectStreak++
					if (ConnectStreak >= RequiredConnectStreak) {
						SunshineWatchdog_ForceFast("Active Sunshine stream (topo=" topo "): boosted mouse speed to 20")
						ConnectStreak := 0
					}
				}
			} else
				ConnectStreak := 0
		}
	}
	; -------------------------------------------------------------------------
	; 2. Stream disconnected: stream paused, timed out, or closed on tablet
	; -------------------------------------------------------------------------
	else if (LastEvent = "DISCONNECTED") {
		ConnectStreak := 0
		; Stale or steady-state disconnect readings preserve active manual overrides until a fresh event occurs.
		if (!g_ManualMouseOverride && !isManualGrace) {
			LogDisconnectedStreak++
			; RequiredLogStreak of 1 restores normal mouse speed on the very first tick within 1.5 seconds.
			if (LogDisconnectedStreak >= RequiredLogStreak) {
				; Restore normal speed 10 on laptop and mirrored topologies when stream is disconnected.
				if (topo == 1 || topo == 2 || topo == 4) {
					if (FileExist(MarkerFile) || GetCurrentMouseSpeed() > 10) {
						SunshineWatchdog_RestoreMouseNormal("sunshine.log shows stream disconnection on topo " topo " (stream paused/ended)")
					}
					EnsureAudioRecordingDevice("Microphone Array")
				} else if (topo == 8 || (topo == 0 && IsSecondScreenOnly())) {
					; In Tablet Only mode the laptop screen is off, so clear MarkerFile without oscillating mouse speed.
					if FileExist(MarkerFile)
						try FileDelete(MarkerFile)
				}
				LogDisconnectedStreak := 0
				OfflineStreak := 0
			}
		} else
			LogDisconnectedStreak := 0
	}
	; -------------------------------------------------------------------------
	; 3. IDLE / FALLBACK: No active stream events in recent log window
	; -------------------------------------------------------------------------
	else {
		ConnectStreak := 0
		; When stream is idle and workstation is on PC Screen Only or Extend, enforce normal speed 10
		if (!g_ManualMouseOverride && (topo == 1 || topo == 4)) {
			if (GetCurrentMouseSpeed() > 10)
				SunshineWatchdog_RestoreMouseNormal("Topology Guard: Idle mode (topo=" topo ") enforced speed 10")
			EnsureAudioRecordingDevice("Microphone Array")
			if FileExist(MarkerFile)
				try FileDelete(MarkerFile)
		} else if (!isManualGrace && SunshineWatchdog_IsSecondScreenOnlyFor(topo)) {
			; In Tablet Only mode with no stream events, check Tailscale reachability
			if SunshineWatchdog_ClientReachable() {
				OfflineStreak := 0
				; Ensure speed 20 is active for tablet display if not in manual override
				if (!g_ManualMouseOverride && GetCurrentMouseSpeed() < 20)
					SetMouseSpeedFast("Topology Guard: Tablet Only mode asserted speed 20")
			} else {
				OfflineStreak++
				if (OfflineStreak >= RequiredOfflineStreak) {
					if (g_ManualMouseOverride) {
						g_ManualMouseOverride := false
						g_ManualOverrideConnectId := ""
						SunshineDisplay_Log("Workstation clients unreachable on Tailscale: Cleared manual mouse override.")
					}
					SunshineWatchdog_ForceNormal("workstation clients unreachable on Tailscale for " (OfflineStreak * CheckIntervalMs / 1000) "s+")
					LogDisconnectedStreak := 0
					OfflineStreak := 0
				}
			}
		} else
			OfflineStreak := 0
	}

	; 4. Safety net ceiling: stuck fast past MaxFastHours regardless
	if FileExist(MarkerFile) {
		FastSince := FileGetTime(MarkerFile, "M")
		; v2: EnvSub is removed entirely, DateDiff(Time1, Time2, Units) = Time1 - Time2 is the replacement.
		NowCopy := DateDiff(A_Now, FastSince, "Hours")
		if (NowCopy >= MaxFastHours) {
			g_ManualMouseOverride := false
			g_ManualOverrideConnectId := ""
			SunshineWatchdog_ForceNormal("stuck fast " NowCopy "h+, past the " MaxFastHours "h ceiling")
			LogDisconnectedStreak := 0
			OfflineStreak := 0
		}
	}

	UpdateTrayStatusAndTooltip()
}


; =============================================================================
; HELPER FUNCTIONS (Watchdog & Streaming)
; =============================================================================

; Replace the blocking error box with a log line and a short badge, then end the failed thread only.
; NOTE: Returning 1 ends the thread exactly as clicking OK does, so the next timer pass still runs.
; NOTE: Report each failing line at most once a minute to keep the log and the screen quiet.
SunshineWatchdog_OnError(err, mode) {
	static lastReport := Map()
	if (mode = "ExitApp")
		return 0
	Critical
	try {
		SplitPath(err.File, &fileName)
		place := fileName ":" err.Line
		if (lastReport.Has(place) && A_TickCount - lastReport[place] < 60000)
			return 1
		lastReport[place] := A_TickCount
		try SunshineDisplay_Log("Step skipped after " Type(err) " at " place " " RegExReplace(err.Message, "\R", " "))
		try ShowBottomRightBadge("[WATCHDOG] Step Skipped: " Type(err) "`nDetails are in SunshineDisplayWatchdog.log", "7A3B00", 5000)
	}
	return 1
}

; Returns "CONNECTED", "DISCONNECTED" or "" plus the log lines that decided it.
SunshineWatchdog_LastClientEvent(&outConnectId := "", &outDisconnectId := "") {
	global SunshineLog
	static cached := { key: "" }
	outConnectId := ""
	outDisconnectId := ""

	; Guard against host dormancy when Sunshine is not running.
	if (!FastProcessExist("sunshine.exe"))
		return "DISCONNECTED"

	if (!SunshineLog || !FileExist(SunshineLog))
		return ""

	file := FileOpen(SunshineLog, "r")
	logLength := file.Length
	; Reuse the last parse while the log keeps the same size and write time.
	logKey := logLength "|" FileGetTime(SunshineLog, "M")
	seen := cached
	if (seen.key != logKey) {
		if (logLength > 262144)
			file.Seek(logLength - 262144, 0)
		Text := file.Read()
		; Never cache an empty read, because a failed disk read also returns "".
		if (Text = "")
			return ""
		seen := SunshineWatchdog_ParseClientEvent(&Text)
		seen.key := logKey
		cached := seen
	}
	file.Close()

	outConnectId := seen.connectId
	outDisconnectId := seen.disconnectId

	; Reject stale connect events recorded prior to the current Windows boot session.
	if (seen.event = "CONNECTED" && RegExMatch(outConnectId, "\[(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})", &m)) {
		connectTs := m[1] . m[2] . m[3] . m[4] . m[5] . m[6]
		try {
			connectAgeSec := DateDiff(A_Now, connectTs, "Seconds")
			systemUptimeSec := A_TickCount / 1000
			if (connectAgeSec > systemUptimeSec + 30)
				return "DISCONNECTED"
		}
	}

	return seen.event
}

; Finds the newest connect and disconnect markers in a log tail.
; NOTE: Take the text by reference, because AutoHotkey copies a string passed by value and the tail is 512 KB in memory.
SunshineWatchdog_ParseClientEvent(&Text) {
	connectedPos := InStr(Text, "CLIENT CONNECTED", , -1)
	disconnectedPos := 0
	; Every keyword below marks the end of a streaming session.
	for kw in ["CLIENT DISCONNECTED", "Ping Timeout", "Async encoder teardown complete", "Connection Terminated", "Sunshine version:", "Registered Sunshine mDNS service"]
		disconnectedPos := Max(disconnectedPos, InStr(Text, kw, , -1))

	event := ""
	if (connectedPos || disconnectedPos)
		event := (disconnectedPos > connectedPos) ? "DISCONNECTED" : "CONNECTED"

	return { event: event
		, connectId: SunshineWatchdog_LineAt(&Text, connectedPos)
		, disconnectId: SunshineWatchdog_LineAt(&Text, disconnectedPos) }
}

; Returns the whole log line holding pos, or "" when pos is 0.
; NOTE: Search backwards in place, because copying the text up to pos costs up to 512 KB per call.
; NOTE: Occurrence -1 drives the backward search, because a StartingPos of 0 hangs v2 (Migration-Notes.md 18.9).
SunshineWatchdog_LineAt(&Text, pos) {
	if (!pos)
		return ""
	lineStart := InStr(Text, "`n", false, pos, -1) + 1
	lineEnd := InStr(Text, "`n", false, pos)
	lineLen := lineEnd ? lineEnd - lineStart : StrLen(Text) - lineStart + 1
	return Trim(SubStr(Text, lineStart, lineLen), "`r`n ")
}

; Pure parser for the text printed by "tailscale status". Returns true when the clients count as reachable.
; Fails open (returns true) for every case where the text cannot prove the clients are offline.
; Returns false only when at least one watched client IP is listed and every listed watched client line is marked offline.
; clientIps is an array of IP strings, excludedIps is a space separated string of IPs that never count as a client.
; IPs are matched as whole whitespace separated tokens, so 192.0.2.1 never matches 192.0.2.10.
SunshineWatchdog_ParseClientReachable(statusText, clientIps, excludedIps := "") {
	excluded := Map()
	for tok in StrSplit(excludedIps, [" ", "`t", "`r", "`n", ","]) {
		if (tok != "")
			excluded[tok] := true
	}

	watched := Map()
	for rawIp in clientIps {
		ip := Trim(rawIp)
		if (ip != "" && !excluded.Has(ip))
			watched[ip] := true
	}
	if (watched.Count == 0)
		return true

	if (Trim(statusText, " `t`r`n") == "")
		return true

	; Stopped, logged out, starting, and daemon-down states print a single message with no peer list.
	if (RegExMatch(statusText, "im)^\s*(?:Tailscale is (?:stopped|starting)|Logged out|NeedsLogin|Log in at:|failed to connect to local)"))
		return true

	found := 0
	Loop Parse, statusText, "`n", "`r" {
		line := A_LoopField
		hit := false
		for tok in StrSplit(line, [" ", "`t"]) {
			if (tok != "" && watched.Has(tok)) {
				hit := true
				break
			}
		}
		if (!hit)
			continue
		found++
		if (!InStr(line, "offline"))
			return true
	}

	return (found == 0)
}

; Answers the Second Screen Only question from a topology value the caller already queried.
; Mirrors IsSecondScreenOnly() in SharedHelpers.ahk, which only needs its own fallback when the topology is unknown.
SunshineWatchdog_IsSecondScreenOnlyFor(topo) {
	if (topo == 8)
		return true
	if (topo == 1 || topo == 2 || topo == 4)
		return false
	return IsSecondScreenOnly()
}

; Reports whether any configured streaming client (tablet or phone) is reachable on Tailscale.
; Runs one "tailscale status" process per SunshineReachabilityCacheMs and serves the cached answer in between.
; The caller adds one to OfflineStreak per tick and ticks run every CheckIntervalMs, cached ticks included.
; Forcing normal speed therefore still needs RequiredOfflineStreak ticks (10 x 1.5 s = 15 s) of consecutive unreachable answers, as before.
; The cache only delays the first detection of an online to offline change by at most SunshineReachabilityCacheMs (10 s).
; An offline to online change resets the streak at the next refresh, so a stale offline answer can hold the streak for at most 10 s.
; Before the cache every tick also waited for the process spawn, so ticks were longer than CheckIntervalMs and the real grace was above 15 s.
SunshineWatchdog_ClientReachable() {
	global SUNSHINE_TABLET_TAILSCALE_IP, SUNSHINE_PHONE_TAILSCALE_IP, SUNSHINE_EXCLUDED_TV_IPS, PATH_TAILSCALE_EXE
	global SunshineReachabilityCacheMs
	static s_lastCheckTick := 0
	static s_lastResult := true

	clientIps := []
	if (IsSet(SUNSHINE_TABLET_TAILSCALE_IP) && SUNSHINE_TABLET_TAILSCALE_IP)
		clientIps.Push(SUNSHINE_TABLET_TAILSCALE_IP)
	if (IsSet(SUNSHINE_PHONE_TAILSCALE_IP) && SUNSHINE_PHONE_TAILSCALE_IP)
		clientIps.Push(SUNSHINE_PHONE_TAILSCALE_IP)

	if (clientIps.Length == 0)
		return true

	TailscaleExe := IsSet(PATH_TAILSCALE_EXE) ? PATH_TAILSCALE_EXE : ""
	if (!TailscaleExe || !FileExist(TailscaleExe))
		return true

	; A negative elapsed value means A_TickCount wrapped, so the cache counts as expired.
	elapsed := A_TickCount - s_lastCheckTick
	if (s_lastCheckTick != 0 && elapsed >= 0 && elapsed < SunshineReachabilityCacheMs)
		return s_lastResult

	TmpFile := A_Temp "\sunshine_watchdog_ts_status.tmp"
	q := Chr(34)
	cmdLine := A_ComSpec . " /c " . q . q . TailscaleExe . q . " status > " . q . TmpFile . q . " 2>&1" . q
	RunWait(cmdLine, , "Hide")
	StatusOutput := ""
	try StatusOutput := FileRead(TmpFile)
	try FileDelete(TmpFile)

	excludedIps := IsSet(SUNSHINE_EXCLUDED_TV_IPS) ? SUNSHINE_EXCLUDED_TV_IPS : ""
	s_lastResult := SunshineWatchdog_ParseClientReachable(StatusOutput, clientIps, excludedIps)
	s_lastCheckTick := A_TickCount
	return s_lastResult
}

SunshineWatchdog_TabletReachable() {
	return SunshineWatchdog_ClientReachable()
}

SunshineDisplay_Log(msg) {
	global LogFile
	ts := FormatTime(, "yyyy-MM-dd HH:mm:ss")
	FileAppend("[" ts "] " msg "`n", LogFile)
}

SunshineWatchdog_ForceNormal(reason, skipScript := false) {
	global MarkerFile

	; 1. Instant Win32 restore of mouse speed to 10
	ApplyMouseSpeedAndAccel(10, true)

	; 2. Enforce local PC microphone array across all audio roles
	EnsureAudioRecordingDevice("Microphone Array")

	; 3. Clean up marker files
	if (MarkerFile)
		try FileDelete(MarkerFile)
	try FileDelete(A_Temp "\sunshine_manual_switch.flag")

	SunshineDisplay_Log("Forced normal mouse speed: " reason)
}

; Ensures the target audio recording device is active across all endpoints.
; Caches state to eliminate redundant process launches on recurring watchdog ticks.
EnsureAudioRecordingDevice(targetDevice, force := false) {
	global g_CurrentRecordingDevice
	if (!force && g_CurrentRecordingDevice = targetDevice)
		return
	if SetAudioRecordingDevice(targetDevice) {
		g_CurrentRecordingDevice := targetDevice
		SunshineDisplay_Log("Audio recording endpoint set to: " targetDevice)
	}
}

SunshineWatchdog_ForceFast(reason) {
	SetMouseSpeedFast("Watchdog force fast: " reason)
	EnsureAudioRecordingDevice("Microphone")
}

SunshineWatchdog_RestoreMouseNormal(reason) {
	SetMouseSpeedNormal("Watchdog restore normal: " reason)
	EnsureAudioRecordingDevice("Microphone Array")
}

; -----------------------------------------------------------------------------
; MOUSE SPEED ENGINE AND FAILSAFE TRAY ACTIONS
; -----------------------------------------------------------------------------

GetCurrentMouseSpeed() {
	curSpeed := 0
	; v2: dropped the *P-suffixed DllCall type shorthand: "UInt*", &var is the explicit pointer-output form.
	DllCall("SystemParametersInfo", "UInt", 0x0070, "UInt", 0, "UInt*", &curSpeed, "UInt", 0)
	return curSpeed
}

SetMouseSpeedFast(reason := "") {
	global MarkerFile
	ApplyMouseSpeedAndAccel(20, false)

	if (MarkerFile) {
		try FileDelete(MarkerFile)
		FileAppend("manual", MarkerFile)
	}

	if (reason)
		SunshineDisplay_Log("Set mouse speed FAST (20): " reason)
	UpdateTrayStatusAndTooltip()
}

SetMouseSpeedNormal(reason := "") {
	global MarkerFile
	ApplyMouseSpeedAndAccel(10, true)

	if (MarkerFile)
		try FileDelete(MarkerFile)
	try FileDelete(A_Temp "\sunshine_manual_switch.flag")

	if (reason)
		SunshineDisplay_Log("Set mouse speed NORMAL (10): " reason)
	UpdateTrayStatusAndTooltip()
}

Action_ToggleMouseSpeed(*) {
	ToggleMouseSpeed()
}

ToggleMouseSpeed() {
	global g_LastManualMouseSwitch, g_ManualMouseOverride, g_ManualOverrideConnectId, g_ManualOverrideDisconnectId
	g_LastManualMouseSwitch := A_TickCount
	g_ManualMouseOverride := true

	; Capture active connect/disconnect signatures so the watchdog can tell a genuinely fresh
	; session-boundary event apart from the same stale log line it already saw last tick.
	curConnectId := ""
	curDisconnectId := ""
	SunshineWatchdog_LastClientEvent(&curConnectId, &curDisconnectId)
	g_ManualOverrideConnectId := curConnectId
	g_ManualOverrideDisconnectId := curDisconnectId

	curSpeed := GetCurrentMouseSpeed()
	if (curSpeed >= 20) {
		SetMouseSpeedNormal("Manual tray toggle (override engaged)")
		ShowDisplayBadge("[MOUSE]", "Mouse Speed: Normal (10)", "Manual Override Active`nHeld until reconnect or disconnect", "1A3A5A", 3500)
	} else {
		SetMouseSpeedFast("Manual tray toggle (override engaged)")
		ShowDisplayBadge("[MOUSE]", "Mouse Speed: Fast (20)", "Manual Override Active`nHeld until reconnect or disconnect", "4A1A6E", 3500)
	}
}

PublishSunshineTrayManifest() {
	global g_CurrentMouseSpeedLabel
	static s_lastPublishedLabel := ""
	curSpeed := GetCurrentMouseSpeed()
	speedLabel := (curSpeed >= 20) ? "Mouse Speed: Fast (20)`tClick for Normal" : "Mouse Speed: Normal (10)`tClick for Fast"
	g_CurrentMouseSpeedLabel := speedLabel

	; The speed label is the only part of the manifest that changes, so an unchanged label means identical file content.
	; The existence check republishes the file if something deleted it, and the first call at startup always publishes.
	SplitPath(A_ScriptFullPath, , , , &scriptNameNoExt)
	if (speedLabel == s_lastPublishedLabel && FileExist(A_Temp "\ahk_traymenu_" scriptNameNoExt ".txt"))
		return
	s_lastPublishedLabel := speedLabel
	PublishTrayMenuManifest([ ["PC Screen Only (1080p @ 144Hz)`tWin+Alt+P", "Menu_SwitchLaptopOnly"]
	                        , ["Tablet Only (2560x1600 @ 120Hz)`tWin+Alt+P", "Menu_SwitchTabletOnly"]
	                        , ["Extend Displays (Dual Screens)`tWin+Alt+Shift+P", "Menu_SwitchExtend"]
	                        , ["Duplicate Displays (Mirror)`tWin+Alt+Shift+P", "Menu_SwitchDuplicate"]
	                        , ["-"]
	                        , [speedLabel, "Action_ToggleMouseSpeed"] ])
}

SunshineDisplay_EnforceTabletMouseSpeed() {
	global g_ManualMouseOverride
	if (!g_ManualMouseOverride && (IsSecondScreenOnly() || GetCurrentDisplayTopology() == 8)) {
		if (GetCurrentMouseSpeed() != 20)
			SetMouseSpeedFast("Post-switch settling enforcement")
	}
}


; =============================================================================
; HARDWARE EVENT HANDLERS (PowerBroadcast, DisplayChange, SessionChange)
; =============================================================================

; v2: OnMessage(msg, handler) hangs at the OnMessage() call itself if the handler has fewer than 4
; declared parameters and no `*` catch-all: confirmed empirically this session (Migration-Notes.md
; 18.16/18.17). `*` is the fix.
SunshineDisplay_WM_POWERBROADCAST(wParam, lParam, *) {
	global g_LastWakeLogSize, SunshineLog, g_ManualMouseOverride, g_ManualOverrideConnectId
	g_ManualMouseOverride := false
	g_ManualOverrideConnectId := ""

	; wParam 4: PBT_APMSUSPEND (system is preparing to suspend or hibernate)
	if (wParam = 4) {
		if (IsSecondScreenActive()) {
			SunshineDisplay_Log("Pre-suspend (wParam=4): Second screen active. Synchronously restoring laptop panel before sleep.")
			SwitchToLaptopOnlyMode(0, true, true)
		} else {
			SunshineDisplay_Log("Pre-suspend (wParam=4): Laptop panel already active. No switch required.")
		}
	}
	; wParam 18 (PBT_APMRESUMEAUTOMATIC) or 7 (PBT_APMRESUMESUSPEND)
	else if (wParam = 18 || wParam = 7) {
		SunshineDisplay_Log("Wake broadcast (wParam=" wParam "): Arming 3-wave recovery timers.")
		if (SunshineLog && FileExist(SunshineLog)) {
			file := FileOpen(SunshineLog, "r")
			if IsObject(file) {
				g_LastWakeLogSize := file.Length
				file.Close()
			}
		}

		; Staggered triple-wave recovery to overcome slow GPU re-enumeration after Modern Standby or Hibernate
		SetTimer(SunshineDisplay_ResumeWakeWave1, -500)
		SetTimer(SunshineDisplay_ResumeWakeWave2, -2000)
		SetTimer(SunshineDisplay_ResumeWakeWave3, -4000)
	}
}

SunshineDisplay_ResumeWakeWave1() {
	if (IsSecondScreenActive()) {
		SunshineDisplay_Log("Wake Wave 1 (500ms): Second screen active. Restoring laptop display mode.")
		SwitchToLaptopOnlyMode(1200)
	}
	; Re-cycle keyboard hook to guarantee hotkeys respond after wake
	wasSuspended := A_IsSuspended
	Suspend(true)
	Sleep(50)
	if (!wasSuspended)
		Suspend(false)
}

SunshineDisplay_ResumeWakeWave2() {
	if (IsSecondScreenActive()) {
		SunshineDisplay_Log("Wake Wave 2 (2000ms): Second screen still active. Re-applying restore.")
		SwitchToLaptopOnlyMode(1200)
	}
}

SunshineDisplay_ResumeWakeWave3() {
	if (IsSecondScreenActive()) {
		SunshineDisplay_Log("Wake Wave 3 (4000ms): Second screen still active. Final fail-safe restore.")
		SwitchToLaptopOnlyMode(1200)
	}
}

SunshineDisplay_WM_DISPLAYCHANGE(wParam, lParam, msg, hwnd) {
	AutoApplyStickyNotesLayout(1200)
	UpdateTrayStatusAndTooltip()
}

SunshineDisplay_WM_WTSSESSION_CHANGE(wParam, lParam, msg, hwnd) {
	; wParam 8 = WTS_SESSION_UNLOCK
	if (wParam = 8) {
		; Re-cycle keyboard hook to guarantee hotkeys respond after unlock
		wasSuspended := A_IsSuspended
		Suspend(true)
		Sleep(50)
		if (!wasSuspended)
			Suspend(false)
	}
}

SunshineDisplay_Cleanup(ExitReason, ExitCode) {
	global g_hPowerNotify
	SetTimer(SunshineWatchdogTick, 0)
	if (g_hPowerNotify) {
		DllCall("UnregisterSuspendResumeNotification", "Ptr", g_hPowerNotify)
		g_hPowerNotify := 0
	}
}

SunshineDisplay_WM_QUERYENDSESSION(wParam, lParam, *) {
	SetTimer(SunshineWatchdogTick, 0)
	if (GetCurrentDisplayTopology() == 8 || IsSecondScreenOnly()) {
		try SwitchToLaptopOnlyMode(0, true, true)
	}
	try RunWait("taskkill.exe /F /T /IM adb.exe", , "Hide")
	return true
}

SunshineDisplay_WM_ENDSESSION(wParam, lParam, *) {
	if (wParam) {
		SetTimer(SunshineWatchdogTick, 0)
		try RunWait("taskkill.exe /F /T /IM adb.exe", , "Hide")
	}
}
