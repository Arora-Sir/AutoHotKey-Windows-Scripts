#Requires AutoHotkey v2.0
; Persistent tray icon for direct wireless file and folder transfers to S24 Ultra and Tab S10 Ultra.
Persistent()
#SingleInstance force

; Include SharedHelpers for action cards, dual prompts, badges, shortcut resolution, and quoting helpers.
#Include %A_ScriptDir%\SharedHelpers.ahk
#Include *i %A_ScriptDir%\LocalPaths.ahk

; Global active transfer state (g_ActiveTransferId guards against stale timer races).
global g_ActiveTransferId := 0
global g_ActiveTransferPid := 0
global g_ActiveTransferStartTick := 0
global g_ActiveTransferTargetKey := ""
global g_ActiveTransferTargetName := ""
global g_ActiveTransferDesc := ""
global g_ActiveTransferMetaFile := ""
global g_ActiveTransferStatusFile := ""
global g_ActiveTransferListFile := ""
global g_TransferCancelled := false
global g_TransferConfirmActive := false
global g_AlreadyTransferringRequestedTarget := ""
global g_HotkeySuppressUntil := 0
global g_RemoteDestFolder := "/sdcard/Download/_LaptopTransfers"
global g_DefaultTrayTip := "Wireless Share (S24 & Tab S10 Ultra)`nClick: Choose target for selected files`nWin+Alt+T: S24 | Win+Alt+T+T: Tab S10"

; =============================================================================
; [SYSTEM TRAY CONFIGURATION]
; Dedicated, always-visible tray icon with single-click interactive popup
; =============================================================================
SetupWirelessShareTrayIcon()
OnExit(HandleWirelessShareExit)

SetupWirelessShareTrayIcon() {
	global g_DefaultTrayTip
	iconFile := A_ScriptDir "\..\AutoHotkey Companion Files\wireless_share.ico"
	if (FileExist(iconFile)) {
		TraySetIcon(iconFile)
	} else {
		; Use standard Windows mobile device or share icon
		try {
			TraySetIcon("imageres.dll", 194)
		} catch {
			try TraySetIcon("shell32.dll", 275)
		}
	}

	A_IconTip := ClampTrayTip(g_DefaultTrayTip)

	A_TrayMenu.Delete()
	A_TrayMenu.Add("Send Selected Items... (Choose Device)", (*) => PromptSendSelectedItems())
	A_TrayMenu.Default := "Send Selected Items... (Choose Device)"
	A_TrayMenu.ClickCount := 1
	A_TrayMenu.Add()
	A_TrayMenu.Add("Send to S24 Ultra (Phone)`tWin+Alt+T", (*) => DispatchSelectedItems("phone"))
	A_TrayMenu.Add("Send to Tab S10 Ultra (Tablet)`tWin+Alt+T+T", (*) => DispatchSelectedItems("tab"))
	A_TrayMenu.Add()
	A_TrayMenu.Add("Open Phone Transfers (/sdcard/Download/...)", (*) => OpenDeviceTransfers("phone"))
	A_TrayMenu.Add("Open Tablet Transfers (/sdcard/Download/...)", (*) => OpenDeviceTransfers("tab"))

	A_IconHidden := false
}

HandleWirelessShareExit(exitReason, exitCode) {
	global g_ActiveTransferPid, g_ActiveTransferMetaFile, g_ActiveTransferStatusFile, g_ActiveTransferListFile
	SetTimer(UpdateTransferElapsedTick, 0)
	CloseActionCard("ws_folder_confirm", false)
	CloseActionCard("ws_transfer", false)
	; Leave any in-flight detached PowerShell transfer and its temp files intact during reload/exit.
	if (!g_ActiveTransferPid)
		CleanupTempFiles(g_ActiveTransferMetaFile, g_ActiveTransferStatusFile, g_ActiveTransferListFile)
}

; =============================================================================
; [SMALL LOCAL HELPERS]
; =============================================================================
IsTransferActive() {
	global g_ActiveTransferPid
	return g_ActiveTransferPid && ProcessExist(g_ActiveTransferPid)
}

NormalizeTargetKey(target) {
	return (target = "tab" || target = "tablet" || target = "tab_s10") ? "tab" : "phone"
}

FormatTargetName(target) {
	return (NormalizeTargetKey(target) = "tab") ? "Tab S10 Ultra" : "S24 Ultra"
}

EscapeMenuText(text) {
	return StrReplace(text, "&", "&&")
}

; Win32 NOTIFYICONDATAW.szTip holds at most 127 characters plus null terminator.
ClampTrayTip(text) {
	return (StrLen(text) > 127) ? (SubStr(text, 1, 124) . "...") : text
}

GetDisplayItemName(path, maxLen := 28) {
	trimmed := RTrim(Trim(path, '"'), "\")
	SplitPath(trimmed, &baseName)
	if (baseName = "")
		baseName := path
	if (StrLen(baseName) > maxLen)
		baseName := SubStr(baseName, 1, maxLen - 3) . "..."
	return baseName
}

FormatElapsedText(startTick) {
	return Max(0, Floor((A_TickCount - startTick) / 1000)) . "s"
}

WriteUtf8NoBom(filePath, content) {
	f := FileOpen(filePath, "w", "UTF-8-RAW")
	if (!f)
		return false
	f.Write(content)
	f.Close()
	return true
}

CleanupTempFiles(metaFile, statusFile, listFile) {
	for tmpPath in [metaFile, statusFile, listFile] {
		if (tmpPath != "" && FileExist(tmpPath))
			try FileDelete(tmpPath)
	}
}

DismissSendPrompts() {
	DismissDualOptionPrompt(false)
	CloseActionCard("ws_folder_confirm", false)
}

ResetActiveTransferUi() {
	global g_DefaultTrayTip
	A_IconTip := ClampTrayTip(g_DefaultTrayTip)
	try A_TrayMenu.Rename("1&", "Send Selected Items... (Choose Device)")
}

BuildTransferDetailText() {
	global g_TransferConfirmActive, g_AlreadyTransferringRequestedTarget
	global g_ActiveTransferStartTick, g_ActiveTransferTargetKey, g_ActiveTransferTargetName

	elapsed := FormatElapsedText(g_ActiveTransferStartTick)
	if (!g_TransferConfirmActive)
		return "Elapsed: " . elapsed

	if (g_AlreadyTransferringRequestedTarget != "" && NormalizeTargetKey(g_AlreadyTransferringRequestedTarget) != g_ActiveTransferTargetKey) {
		reqName := FormatTargetName(g_AlreadyTransferringRequestedTarget)
		return "Already transferring to " . g_ActiveTransferTargetName . ". Cancel first to send to " . reqName . ".`nElapsed: " . elapsed
	}
	return "Elapsed: " . elapsed . ". Cancel first to start another transfer."
}

; =============================================================================
; [LIVE TRANSFER CARD & ALREADY-TRANSFERRING CARD]
; =============================================================================
ShowLiveTransferCard() {
	global g_ActiveTransferDesc, g_ActiveTransferTargetName, g_TransferConfirmActive, g_AlreadyTransferringRequestedTarget
	if (!IsTransferActive()) {
		CloseActionCard("ws_transfer", false)
		return
	}

	g_TransferConfirmActive := false
	g_AlreadyTransferringRequestedTarget := ""

	ShowActionCard("ws_transfer", {
		heading: "Sending " . g_ActiveTransferDesc . " to " . g_ActiveTransferTargetName,
		detail: BuildTransferDetailText(),
		width: 440,
		accentColor: "2D5A88",
		activate: false,
		dismissOnEsc: false,
		dismissOnOutside: false,
		showCloseBtn: true,
		onCloseBtn: () => 0,
		pills: [
			{text: "Cancel Transfer", bg: "7F1D1D", fg: "FEE2E2", onClick: () => CancelActiveTransfer(), keepOpen: true}
		]
	})
}

ShowAlreadyTransferringCard(requestedTarget := "") {
	global g_ActiveTransferDesc, g_TransferConfirmActive, g_AlreadyTransferringRequestedTarget
	if (!IsTransferActive()) {
		CloseActionCard("ws_transfer", false)
		return
	}

	DismissSendPrompts()
	g_TransferConfirmActive := true
	g_AlreadyTransferringRequestedTarget := requestedTarget

	ShowActionCard("ws_transfer", {
		heading: "Already transferring " . g_ActiveTransferDesc,
		detail: BuildTransferDetailText(),
		width: 460,
		accentColor: "D97706",
		headingColor: "FEF3C7",
		activate: false,
		dismissOnEsc: false,
		dismissOnOutside: false,
		showCloseBtn: false,
		timeoutSec: 10,
		onTimeout: RevertToLiveTransferCard,
		pills: [
			{text: "Cancel Transfer", bg: "991B1B", fg: "FEE2E2", onClick: () => CancelActiveTransfer(), keepOpen: true},
			{text: "Keep Sending", bg: "30363D", fg: "E6EDF3", onClick: RevertToLiveTransferCard, keepOpen: true}
		]
	})
}

RevertToLiveTransferCard() {
	if (!IsTransferActive()) {
		CloseActionCard("ws_transfer", false)
		return
	}
	ShowLiveTransferCard()
}

UpdateTransferElapsedTick() {
	if (!IsTransferActive()) {
		SetTimer(UpdateTransferElapsedTick, 0)
		return
	}
	; Respect user hiding the visual card with the close button.
	if (!IsActionCardActive("ws_transfer"))
		return
	UpdateActionCardDetail("ws_transfer", BuildTransferDetailText())
}

; =============================================================================
; [IN-FLIGHT TRANSFER CANCELLATION]
; Terminates PowerShell/adb tree and removes only the in-flight remote partial item
; =============================================================================
CancelActiveTransfer() {
	global g_ActiveTransferId, g_ActiveTransferPid, g_ActiveTransferStartTick
	global g_ActiveTransferTargetKey, g_ActiveTransferTargetName, g_ActiveTransferDesc
	global g_ActiveTransferMetaFile, g_ActiveTransferStatusFile, g_ActiveTransferListFile
	global g_TransferCancelled, g_TransferConfirmActive, g_AlreadyTransferringRequestedTarget
	global g_RemoteDestFolder, PATH_ADB_EXE

	if (!IsTransferActive()) {
		g_ActiveTransferPid := 0
		SetTimer(UpdateTransferElapsedTick, 0)
		CloseActionCard("ws_transfer", false)
		ResetActiveTransferUi()
		return false
	}

	pidToKill := g_ActiveTransferPid
	cancelledId := g_ActiveTransferId
	itemDesc := g_ActiveTransferDesc
	targetKey := g_ActiveTransferTargetKey
	targetName := g_ActiveTransferTargetName
	metaFile := g_ActiveTransferMetaFile
	statusFile := g_ActiveTransferStatusFile
	listFile := g_ActiveTransferListFile

	g_TransferCancelled := true
	g_ActiveTransferId++
	g_ActiveTransferPid := 0
	g_ActiveTransferStartTick := 0
	g_ActiveTransferTargetKey := ""
	g_ActiveTransferTargetName := ""
	g_ActiveTransferDesc := ""
	g_ActiveTransferMetaFile := ""
	g_ActiveTransferStatusFile := ""
	g_ActiveTransferListFile := ""
	g_TransferConfirmActive := false
	g_AlreadyTransferringRequestedTarget := ""

	SetTimer(UpdateTransferElapsedTick, 0)
	CloseActionCard("ws_transfer", false)
	ResetActiveTransferUi()

	; Wait briefly for taskkill so adb.exe stops writing before partial remote cleanup runs.
	try RunWait('taskkill /PID ' . pidToKill . ' /T /F', , "Hide")

	; Read remote path metadata written right before adb push, then clear all temp files.
	cleanupIp := ""
	cleanupRemotePath := ""
	if (metaFile != "" && FileExist(metaFile)) {
		try {
			metaText := Trim(FileRead(metaFile, "UTF-8"), " `t`r`n")
			parts := StrSplit(metaText, "|")
			if (parts.Length = 3 && parts[1] = String(cancelledId)) {
				if (ValidateRemoteChildPath(parts[3], g_RemoteDestFolder)) {
					cleanupIp := parts[2]
					cleanupRemotePath := parts[3]
				}
			}
		}
	}
	CleanupTempFiles(metaFile, statusFile, listFile)

	if (cleanupIp != "" && cleanupRemotePath != "") {
		psScript := A_ScriptDir "\PowerShell\SendToDevice_Adb.ps1"
		adbArg := (IsSet(PATH_ADB_EXE) && PATH_ADB_EXE) ? ' -AdbPath "' . PATH_ADB_EXE . '"' : ""
		cleanupCmd := 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' . psScript . '" -Target ' . targetKey . ' -CleanupRemotePath "' . cleanupRemotePath . '" -CleanupIp "' . cleanupIp . '"' . adbArg
		try Run(cleanupCmd, , "Hide")
	}

	ShowBottomRightBadge("Transfer of " . itemDesc . " to " . targetName . " cancelled!", "D97706", 3000)
	return true
}

; =============================================================================
; [INTERACTIVE SELECTION PICKERS & FOLDER CONFIRMATION]
; =============================================================================
PromptSendSelectedItems() {
	if (IsTransferActive()) {
		ShowAlreadyTransferringCard()
		return
	}

	selection := GetSelectedFilesOrFolders()
	ConfirmOrDispatch("", selection, true)
}

ShowFolderConfirmCard(items, summary, preferredTarget := "") {
	DismissSendPrompts()

	if (items.Length = 1) {
		folderLabel := summary.primaryName
		if (StrLen(folderLabel) > 28)
			folderLabel := SubStr(folderLabel, 1, 25) . "..."
		heading := 'Send folder "' . folderLabel . '" to:'
	} else {
		folderWord := (summary.folderCount = 1) ? "folder" : "folders"
		heading := "Send " . items.Length . " items (" . summary.folderCount . " " . folderWord . ") to:"
	}

	if (summary.fileCount = 0 && summary.subfolderCount > 0) {
		subWord := (summary.subfolderCount = 1) ? "subfolder" : "subfolders"
		detail := "Contains 0 files, " . summary.subfolderCount . " " . subWord . ", " . summary.displaySize
	} else if (summary.fileCount = 0) {
		detail := "Empty folder (0 files, 0 B)"
	} else {
		fileWord := (summary.fileCount = 1) ? "file" : "files"
		detail := "Contains " . summary.fileCount . " " . fileWord . (summary.truncated ? "+" : "") . ", " . summary.displaySize . (summary.truncated ? " (scan capped)" : "")
	}

	phoneBg := (preferredTarget = "phone") ? "24527F" : "1F3A5A"
	tabBg := (preferredTarget = "tab") ? "492E6D" : "2D1F45"

	ShowActionCard("ws_folder_confirm", {
		heading: heading,
		detail: detail,
		width: 480,
		accentColor: "D97706",
		activate: false,
		dismissOnEsc: true,
		dismissOnOutside: true,
		timeoutSec: 12,
		pills: [
			{text: "S24 Ultra (Phone)", bg: phoneBg, fg: "E6EDF3", onClick: () => DispatchFilesToTarget("phone", items)},
			{text: "Tab S10 Ultra (Tablet)", bg: tabBg, fg: "F0E6FF", onClick: () => DispatchFilesToTarget("tab", items)},
			{text: "Cancel", bg: "2B313A", fg: "C9D1D9", onClick: () => 0}
		]
	})
}

ConfirmOrDispatch(target, selection, promptPickerIfNoTarget := false) {
	items := selection.items
	skipped := selection.skippedShortcuts.Length

	if (items.Length = 0) {
		if (skipped > 0) {
			ShowBottomRightBadge("Skipped " . skipped . " broken shortcut(s) with missing target.", "B86200", 3000)
		} else if (promptPickerIfNoTarget) {
			ShowBottomRightBadge("No file or folder selected to send!", "B86200", 2500)
		} else {
			ShowBottomRightBadge("No file or folder selected in Explorer to send to " . FormatTargetName(target) . "!", "B86200", 2500)
		}
		return
	}

	if (skipped > 0)
		ShowBottomRightBadge("Skipped " . skipped . " broken shortcut(s) with missing target.", "B86200", 2500)

	summary := GetSelectionSummary(items)
	if (summary.hasFolder) {
		preferred := promptPickerIfNoTarget ? "" : NormalizeTargetKey(target)
		ShowFolderConfirmCard(items, summary, preferred)
		return
	}

	if (promptPickerIfNoTarget) {
		DismissSendPrompts()
		if (items.Length = 1)
			heading := 'Send "' . GetDisplayItemName(items[1]) . '" to:'
		else
			heading := "Send " . items.Length . " selected items to:"

		ShowDualOptionPrompt(
			heading,
			"S24 Ultra (Phone)",
			(*) => (DismissDualOptionPrompt(), DispatchFilesToTarget("phone", items)),
			"Tab S10 Ultra (Tablet)",
			(*) => (DismissDualOptionPrompt(), DispatchFilesToTarget("tab", items)),
			10,
			"Press Esc to cancel  •  Auto-closes in {sec}s",
			0, 0,
			"1F3A5A", "E6EDF3",
			"2D1F45", "F0E6FF"
		)
		return
	}

	DispatchFilesToTarget(target, items)
}

; =============================================================================
; [FOCUS-INDEPENDENT SELECTION RESOLUTION]
; Multi-tier resolution: Active Desktop/Explorer -> Hovered window -> Z-order Explorer -> Desktop fallback -> Clipboard
; Resolves .lnk shortcuts to real targets, matches active Windows 11 Explorer tabs, and deduplicates.
; =============================================================================
GetDesktopSelectedItems(shellApp) {
	desktopItems := []
	try {
		; SWC_DESKTOP = 8, SWFO_NEEDDISPATCH = 1
		desktopWin := shellApp.Windows.FindWindowSW(0, 0, 8, 0, 1)
		if (desktopWin && desktopWin.Document && desktopWin.Document.SelectedItems) {
			for item in desktopWin.Document.SelectedItems {
				path := Trim(item.Path, '"')
				if (path != "")
					desktopItems.Push(path)
			}
		}
	}
	return desktopItems
}

GetExplorerWindowSelection(shellApp, targetHwnd) {
	if (!targetHwnd || !DllCall("IsWindow", "ptr", targetHwnd))
		return []

	activeTabHwnd := 0
	try activeTabHwnd := ControlGetHwnd("ShellTabWindowClass1", "ahk_id " targetHwnd)

	; Pass 1: Match the active tab in Windows 11 tabbed Explorer via IShellBrowser.GetWindow().
	if (activeTabHwnd) {
		for window in shellApp.Windows {
			try {
				if (window.hwnd != targetHwnd || !DllCall("IsWindow", "ptr", window.hwnd))
					continue
				sb := ComObjQuery(window, "{4C96BE40-915C-11CF-99D3-00AA004AE837}", "{000214E2-0000-0000-C000-000000000046}")
				if (!sb)
					continue
				ComCall(3, sb, "ptr*", &tabHwnd := 0)
				if (tabHwnd != activeTabHwnd)
					continue
				if (window.Document && window.Document.SelectedItems && window.Document.SelectedItems.Count > 0) {
					tabItems := []
					for item in window.Document.SelectedItems
						tabItems.Push(item.Path)
					return tabItems
				}
				; Active tab is matched and empty; do not steal selection from an inactive tab.
				return []
			}
		}
	}

	; Pass 2: Fallback for single-tab or older Explorer if IShellBrowser query is unavailable.
	for window in shellApp.Windows {
		try {
			if (window.hwnd = targetHwnd && DllCall("IsWindow", "ptr", window.hwnd) && window.Document && window.Document.SelectedItems) {
				if (window.Document.SelectedItems.Count > 0) {
					winItems := []
					for item in window.Document.SelectedItems
						winItems.Push(item.Path)
					return winItems
				}
			}
		}
	}
	return []
}

GetSelectedFilesOrFolders() {
	selected := []
	skippedShortcuts := []
	seen := Map()
	seen.CaseSense := false
	shellApp := ComObject("Shell.Application")

	AddCandidate(path) {
		res := ResolveShortcutTarget(path)
		if (res.ok) {
			if (!seen.Has(res.path)) {
				seen[res.path] := true
				selected.Push(res.path)
			}
		} else if (res.wasShortcut) {
			skippedShortcuts.Push(res.originalPath)
		}
	}

	HasFoundAny() {
		return selected.Length > 0 || skippedShortcuts.Length > 0
	}

	BuildResult() {
		return {items: selected, skippedShortcuts: skippedShortcuts}
	}

	; 1. Active Window Check: Desktop (Progman or WorkerW)
	if (WinActive("ahk_class Progman") || WinActive("ahk_class WorkerW")) {
		for path in GetDesktopSelectedItems(shellApp)
			AddCandidate(path)
		if (HasFoundAny())
			return BuildResult()
	}

	; 2. Active Window Check: Explorer (CabinetWClass)
	if (activeHwnd := WinActive("ahk_class CabinetWClass")) {
		for path in GetExplorerWindowSelection(shellApp, activeHwnd)
			AddCandidate(path)
		if (HasFoundAny())
			return BuildResult()
	}

	; 3. Mouse Hovered Window (handles transient focus shifts to taskbar or badges)
	try {
		MouseGetPos(, , &mouseHwnd)
		if (mouseHwnd && DllCall("IsWindow", "ptr", mouseHwnd)) {
			mouseClass := WinGetClass("ahk_id " . mouseHwnd)
			isDesktopList := false
			if (mouseClass = "SysListView32") {
				try {
					rootHwnd := DllCall("GetAncestor", "Ptr", mouseHwnd, "UInt", 2, "Ptr") ; GA_ROOT
					rootClass := rootHwnd ? WinGetClass("ahk_id " . rootHwnd) : ""
					isDesktopList := (rootClass = "Progman" || rootClass = "WorkerW")
				}
			}
			if (mouseClass = "Progman" || mouseClass = "WorkerW" || isDesktopList) {
				for path in GetDesktopSelectedItems(shellApp)
					AddCandidate(path)
				if (HasFoundAny())
					return BuildResult()
			} else if (mouseClass = "CabinetWClass") {
				for path in GetExplorerWindowSelection(shellApp, mouseHwnd)
					AddCandidate(path)
				if (HasFoundAny())
					return BuildResult()
			}
		}
	}

	; 4. Explorer Windows in Z-Order (most recently focused active Explorer)
	for expHwnd in WinGetList("ahk_class CabinetWClass") {
		for path in GetExplorerWindowSelection(shellApp, expHwnd)
			AddCandidate(path)
		if (HasFoundAny())
			return BuildResult()
	}

	; 5. Desktop Selection Fallback (when triggered from background app)
	for path in GetDesktopSelectedItems(shellApp)
		AddCandidate(path)
	if (HasFoundAny())
		return BuildResult()

	; 6. Outside Explorer: check if clipboard contains valid file or folder paths
	Loop Parse, A_Clipboard, "`n", "`r"
		AddCandidate(A_LoopField)

	return BuildResult()
}

; =============================================================================
; [DISPATCH TO TARGET DEVICE]
; Executes SendToDevice_Adb.ps1 asynchronously via UTF-8 -FilesFrom list file
; =============================================================================
DispatchSelectedItems(target) {
	if (IsTransferActive()) {
		ShowAlreadyTransferringCard(target)
		return
	}

	selection := GetSelectedFilesOrFolders()
	ConfirmOrDispatch(target, selection, false)
}

DispatchFilesToTarget(target, files) {
	global g_ActiveTransferId, g_ActiveTransferPid, g_ActiveTransferStartTick
	global g_ActiveTransferTargetKey, g_ActiveTransferTargetName, g_ActiveTransferDesc
	global g_ActiveTransferMetaFile, g_ActiveTransferStatusFile, g_ActiveTransferListFile
	global g_TransferCancelled, g_HotkeySuppressUntil
	global PATH_ADB_EXE, ADB_PHONE_TAILSCALE_IP, ADB_PHONE_LAN_IP, ADB_TABLET_TAILSCALE_IP, ADB_TABLET_LAN_IP

	if (IsTransferActive()) {
		ShowAlreadyTransferringCard(target)
		return false
	}

	DismissSendPrompts()

	; Re-resolve defensively in case a caller passed unresolved .lnk entries.
	resolvedFiles := []
	seen := Map()
	seen.CaseSense := false
	for rawFile in files {
		res := ResolveShortcutTarget(rawFile)
		if (res.ok && !seen.Has(res.path)) {
			seen[res.path] := true
			resolvedFiles.Push(res.path)
		}
	}
	if (resolvedFiles.Length = 0) {
		ShowBottomRightBadge("No valid file or folder found to send!", "B86200", 2500)
		return false
	}

	targetKey := NormalizeTargetKey(target)
	targetName := FormatTargetName(targetKey)
	if (targetKey = "tab") {
		tsIp  := IsSet(ADB_TABLET_TAILSCALE_IP) ? ADB_TABLET_TAILSCALE_IP : ""
		lanIp := IsSet(ADB_TABLET_LAN_IP) ? ADB_TABLET_LAN_IP : ""
	} else {
		tsIp  := IsSet(ADB_PHONE_TAILSCALE_IP) ? ADB_PHONE_TAILSCALE_IP : ""
		lanIp := IsSet(ADB_PHONE_LAN_IP) ? ADB_PHONE_LAN_IP : ""
	}

	itemDesc := (resolvedFiles.Length = 1) ? ('"' . GetDisplayItemName(resolvedFiles[1]) . '"') : (resolvedFiles.Length . " items")

	g_ActiveTransferId++
	myTransferId := g_ActiveTransferId
	myPid := DllCall("GetCurrentProcessId", "UInt")
	stamp := A_TickCount . "_" . myPid . "_" . myTransferId

	listFile := A_Temp "\ahk_share_files_" . stamp . ".tmp"
	metaFile := A_Temp "\ahk_share_meta_" . stamp . ".tmp"
	statusFile := A_Temp "\ahk_share_status_" . stamp . ".tmp"

	listContent := ""
	for idx, path in resolvedFiles
		listContent .= (idx > 1 ? "`n" : "") . path
	if (!WriteUtf8NoBom(listFile, listContent)) {
		ShowBottomRightBadge("Failed preparing transfer file list!", "8B1A1A", 3000)
		return false
	}

	psScript := A_ScriptDir "\PowerShell\SendToDevice_Adb.ps1"
	adbArg := (IsSet(PATH_ADB_EXE) && PATH_ADB_EXE) ? ' -AdbPath "' . PATH_ADB_EXE . '"' : ""
	tsArg  := tsIp ? ' -TailscaleIp "' . tsIp . '"' : ""
	lanArg := lanIp ? ' -LanIp "' . lanIp . '"' : ""

	fullCmd := 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' . psScript . '" -Target ' . targetKey . tsArg . lanArg . adbArg . ' -FilesFrom "' . listFile . '" -MetaFile "' . metaFile . '" -StatusFile "' . statusFile . '" -TransferId "' . myTransferId . '"'

	try {
		Run(fullCmd, , "Hide", &psPid)
	} catch {
		CleanupTempFiles(metaFile, statusFile, listFile)
		ShowBottomRightBadge("Failed launching transfer worker!", "8B1A1A", 3000)
		return false
	}

	g_ActiveTransferPid := psPid
	g_ActiveTransferStartTick := A_TickCount
	g_ActiveTransferTargetKey := targetKey
	g_ActiveTransferTargetName := targetName
	g_ActiveTransferDesc := itemDesc
	g_ActiveTransferMetaFile := metaFile
	g_ActiveTransferStatusFile := statusFile
	g_ActiveTransferListFile := listFile
	g_TransferCancelled := false
	g_HotkeySuppressUntil := A_TickCount + 600

	; Update tray tooltip (clamped to 127 chars) and menu item 1 (escape & as &&).
	A_IconTip := ClampTrayTip("Sending " . itemDesc . " to " . targetName . "...`nClick or Win+Alt+T for options")
	try A_TrayMenu.Rename("1&", "Cancel Active Transfer (" . EscapeMenuText(itemDesc) . ")")

	ShowLiveTransferCard()
	SetTimer(UpdateTransferElapsedTick, 1000)

	CheckTransferDone() {
		global g_ActiveTransferId, g_ActiveTransferPid, g_ActiveTransferStartTick
		global g_ActiveTransferTargetKey, g_ActiveTransferTargetName, g_ActiveTransferDesc
		global g_ActiveTransferMetaFile, g_ActiveTransferStatusFile, g_ActiveTransferListFile
		global g_TransferCancelled, g_TransferConfirmActive, g_AlreadyTransferringRequestedTarget

		if (!ProcessExist(psPid)) {
			SetTimer(CheckTransferDone, 0)
			if (myTransferId != g_ActiveTransferId || g_TransferCancelled) {
				CleanupTempFiles(metaFile, statusFile, listFile)
				return
			}

			SetTimer(UpdateTransferElapsedTick, 0)
			g_ActiveTransferPid := 0
			g_ActiveTransferStartTick := 0
			g_ActiveTransferTargetKey := ""
			g_ActiveTransferTargetName := ""
			g_ActiveTransferDesc := ""
			g_ActiveTransferMetaFile := ""
			g_ActiveTransferStatusFile := ""
			g_ActiveTransferListFile := ""
			g_TransferConfirmActive := false
			g_AlreadyTransferringRequestedTarget := ""

			; Close live/confirm card before showing completion toast.
			CloseActionCard("ws_transfer", false)
			ResetActiveTransferUi()

			exitCode := 1
			if (FileExist(statusFile)) {
				try exitCode := Integer(Trim(FileRead(statusFile, "UTF-8")))
			}
			CleanupTempFiles(metaFile, statusFile, listFile)

			if (exitCode = 0)
				ShowBottomRightBadge("Transferred " . itemDesc . " to " . targetName . " successfully!", "1A6E3C", 3500)
			else
				ShowBottomRightBadge("Transfer of " . itemDesc . " to " . targetName . " failed!", "8B1A1A", 3500)
		}
	}
	SetTimer(CheckTransferDone, 400)
	return true
}

OpenDeviceTransfers(target) {
	global PATH_ADB_EXE, ADB_PHONE_TAILSCALE_IP, ADB_PHONE_LAN_IP, ADB_TABLET_TAILSCALE_IP, ADB_TABLET_LAN_IP
	targetKey := NormalizeTargetKey(target)
	targetName := FormatTargetName(targetKey)
	tsIp := (targetKey = "tab") ? (IsSet(ADB_TABLET_TAILSCALE_IP) ? ADB_TABLET_TAILSCALE_IP : "") : (IsSet(ADB_PHONE_TAILSCALE_IP) ? ADB_PHONE_TAILSCALE_IP : "")
	lanIp := (targetKey = "tab") ? (IsSet(ADB_TABLET_LAN_IP) ? ADB_TABLET_LAN_IP : "") : (IsSet(ADB_PHONE_LAN_IP) ? ADB_PHONE_LAN_IP : "")
	ShowBottomRightBadge("Opening transfers on " . targetName . "...", "2D5A88", 2000)

	psScript := A_ScriptDir "\PowerShell\SendToDevice_Adb.ps1"
	adbArg := (IsSet(PATH_ADB_EXE) && PATH_ADB_EXE) ? ' -AdbPath "' . PATH_ADB_EXE . '"' : ""
	tsArg  := tsIp ? ' -TailscaleIp "' . tsIp . '"' : ""
	lanArg := lanIp ? ' -LanIp "' . lanIp . '"' : ""
	Run('powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' . psScript . '" -Target ' . targetKey . ' -OpenOnly' . tsArg . lanArg . adbArg, , "Hide")
}

; =============================================================================
; [KEYBOARD SHORTCUT]
; Single tap Win+Alt+T: Direct push to S24 Ultra (Phone)
; Double tap Win+Alt+T+T: Direct push to Tab S10 Ultra (Tablet)
; If transfer is active: Opens Already Transferring card (never silently cancels or duplicates)
; =============================================================================
#!t::SendToPhoneOrTablet() ;{ <- Wireless Share to S24 (Tap) / Tab S10 (Double-tap)

SendToPhoneOrTablet() {
	global g_HotkeySuppressUntil
	wasActive := IsTransferActive()
	now := A_TickCount

	KeyWait("t")
	if (now < g_HotkeySuppressUntil)
		return

	isDoubleTap := KeyWait("t", "D T0.50")
	if (isDoubleTap) {
		KeyWait("t")
		g_HotkeySuppressUntil := A_TickCount + 400
	}

	requestedTarget := isDoubleTap ? "tab" : "phone"
	if (IsTransferActive()) {
		ShowAlreadyTransferringCard(requestedTarget)
		return
	}
	; If the transfer ended during the 500ms double-tap wait, avoid launching an unintended new transfer.
	if (wasActive)
		return

	DispatchSelectedItems(requestedTarget)
}
