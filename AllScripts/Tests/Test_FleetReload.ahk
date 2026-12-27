#Requires AutoHotkey v2.0
#NoTrayIcon
#SingleInstance Off
#Warn All, StdOut
DetectHiddenWindows(true)
SetTitleMatchMode(2)

; =============================================================================
; AUTOMATED TEST SUITE: FLEET TAKEOVER, RELOAD REQUEST AND EXIT
; =============================================================================
; Runs a copy of StartupScript.ahk with stand-in child scripts in a temp folder, so the running fleet is never touched.
; NOTE: Judge state by which process owns each script window, because reading the master log blocks its own writes.

passedCount := 0
failedCount := 0
prompted := false
; NOTE: The low integrity copy cannot open scripts under AppData here, so the sandbox lives in the Public folder.
sandbox := EnvGet("PUBLIC") "\ahk_fleet_reload_test_" DllCall("GetCurrentProcessId")
appDir := sandbox "\AllScripts"
masterPath := appDir "\StartupScript.ahk"
childNames := []

Assert(testName, actual, expected) {
	global passedCount, failedCount
	ok := (actual == expected)
	ok ? passedCount++ : failedCount++
	FileAppend((ok ? "[PASS] " : "[FAIL] ") testName " (Expected: '" expected "', Got: '" actual "')`n", "*")
}

; Copies the real master without its hotkeys, then writes one stand-in script for every child it launches.
BuildSandbox() {
	global childNames
	DirCreate(appDir)
	source := FileRead(A_ScriptDir "\..\StartupScript.ahk", "UTF-8")
	source := RegExReplace(source, "m)^[#^!+$~*<>]*\w+::.*$", "")
	; SetWinDelay slows each window call so the exit cleanup outlasts AutoHotkey's two second takeover wait, as it does on a busy desktop.
	; Make every exit take 5 s, which is far past the 2 s that AutoHotkey's own takeover allows.
	source := StrReplace(source, "ExitSub(ExitReason, ExitCode) {", "ExitSub(ExitReason, ExitCode) {`n`tSleep(5000)")
	FileAppend("#NoTrayIcon`nSetWinDelay(250)`n" source, masterPath, "UTF-8")
	stub := "#Requires AutoHotkey v2.0`n#NoTrayIcon`n#SingleInstance Force`nPersistent()`n"
	position := 1
	while (position := RegExMatch(source, "A_ScriptDir `"\\(\w+)\.ahk /v2`"", &found, position)) {
		childNames.Push(found[1])
		FileAppend(stub, appDir "\" found[1] ".ahk", "UTF-8")
		position += found.Len
	}
}

StartMaster() {
	Run('"' A_AhkPath '" /ErrorStdOut "' masterPath '"', appDir, "Hide", &pid)
	return pid
}

Alive(pid) {
	handle := DllCall("OpenProcess", "UInt", 0x101000, "Int", 0, "UInt", pid, "Ptr")
	if !handle
		return false
	state := DllCall("WaitForSingleObject", "Ptr", handle, "UInt", 0)
	DllCall("CloseHandle", "Ptr", handle)
	return state = 258
}

CountAlive(pids) {
	total := 0
	for pid in pids
		total += Alive(pid) ? 1 : 0
	return total
}

WindowPids(path) {
	pids := []
	for hwnd in WinGetList(path " ahk_class AutoHotkey")
		try pids.Push(WinGetPID(hwnd))
	return pids
}

InList(list, value) {
	for item in list
		if (item = value)
			return true
	return false
}

; Returns the PID of every child when each one has exactly one window owned by a process that is not in oldPids.
FreshChildren(oldPids) {
	fresh := []
	for name in childNames {
		pids := WindowPids(appDir "\" name ".ahk")
		if (pids.Length != 1 || InList(oldPids, pids[1]))
			return []
		fresh.Push(pids[1])
	}
	return fresh
}

; Returns the PID of the one running master when it differs from oldPid, else 0.
FreshMaster(oldPid) {
	pids := WindowPids(masterPath)
	return (pids.Length = 1 && pids[1] != oldPid) ? pids[1] : 0
}

WaitUntil(condition, timeoutMs) {
	deadline := A_TickCount + timeoutMs
	while (A_TickCount < deadline) {
		if condition()
			return true
		Sleep(100)
	}
	return condition() ? true : false
}

; Sends the request that build_startup_exe.ps1 sends, and answers 0 when the launcher gives none.
AskMaster(request) {
	static message := DllCall("RegisterWindowMessage", "Str", "AHK_FleetRequest_v1", "UInt")
	try return SendMessage(message, request, 0, , masterPath " ahk_class AutoHotkey", , , , 5000)
	return 0
}

; Answers No to AutoHotkey's takeover prompt, which is the answer that once left nothing running.
TakeoverSettled(newPid, oldPid, oldChildren) {
	global prompted
	if (prompt := WinExist("ahk_pid " newPid " ahk_class #32770")) {
		prompted := true
		PostMessage(0x111, 7, 0, , "ahk_id " prompt)
		return true
	}
	return !Alive(oldPid) && FreshChildren(oldChildren).Length = childNames.Length
}

; Report a failing test run on stdout, because an error box would leave the run hanging.
ReportError(err, *) {
	FileAppend("[FAIL] Test error: " Type(err) " " err.Message " at line " err.Line "`n", "*")
	ExitApp(2)
}

Cleanup(*) {
	for pid in WindowPids(sandbox)
		if (pid != ProcessExist())
			try ProcessClose(pid)
	Sleep(500)
	try DirDelete(sandbox, true)
}

OnError(ReportError)
OnExit(Cleanup)
BuildSandbox()
Assert("Sandbox: a stand-in exists for every child", childNames.Length, 12)

; -----------------------------------------------------------------------------
; 1. A second launch takes over from a running fleet
; -----------------------------------------------------------------------------
StartMaster()
Assert("Start: every child has its window", WaitUntil(() => FreshChildren([]).Length = 12, 60000), true)
firstPid := FreshMaster(0)
firstChildren := FreshChildren([])
Sleep(1000)

secondPid := StartMaster()
WaitUntil(() => TakeoverSettled(secondPid, firstPid, firstChildren), 60000)
Sleep(1500)
Assert("Takeover: no prompt appears", prompted, false)
Assert("Takeover: the first launcher exits", Alive(firstPid), false)
Assert("Takeover: the second launcher keeps running", Alive(secondPid), true)
Assert("Takeover: every child is replaced", FreshChildren(firstChildren).Length, 12)
Assert("Takeover: no child from the first launcher survives", CountAlive(firstChildren), 0)

; -----------------------------------------------------------------------------
; 1b. A copy with fewer rights leaves the running fleet alone
; -----------------------------------------------------------------------------
; A low integrity copy against a normal fleet meets the same Windows block as a normal copy against an admin fleet.
lowExe := sandbox "\AutoHotkeyLow.exe"
FileCopy(A_AhkPath, lowExe)
RunWait('icacls.exe "' lowExe '" /setintegritylevel low', , "Hide")
keptPid := FreshMaster(0)
keptChildren := FreshChildren([])
Sleep(1000)
Run('"' lowExe '" /ErrorStdOut "' masterPath '"', appDir, "Hide", &lowPid)
lowHandle := DllCall("OpenProcess", "UInt", 0x1000, "Int", 0, "UInt", lowPid, "Ptr")
lowQuit := WaitUntil(() => !Alive(lowPid), 20000)
Assert("Fewer rights: the new copy quits by itself", lowQuit, true)
; Exit code 0 proves the copy ran the script and chose to quit, and did not merely fail to load it.
lowCode := -1
DllCall("GetExitCodeProcess", "Ptr", lowHandle, "UInt*", &lowCode)
DllCall("CloseHandle", "Ptr", lowHandle)
Assert("Fewer rights: it quits cleanly", lowCode, 0)
if !lowQuit
	try ProcessClose(lowPid)
Assert("Fewer rights: the running launcher is kept", Alive(keptPid), true)
Assert("Fewer rights: its twelve scripts keep running", CountAlive(keptChildren), 12)

; -----------------------------------------------------------------------------
; 2. A reload request from another process
; -----------------------------------------------------------------------------
if !WindowPids(masterPath).Length
	StartMaster()
WaitUntil(() => FreshMaster(0) && FreshChildren([]).Length = 12, 20000)
runningPid := FreshMaster(0)
runningChildren := FreshChildren([])
Sleep(1000)
reply := AskMaster(0)
Assert("Reload request: the launcher accepts it", reply, 1)
replaced := WaitUntil(() => FreshMaster(runningPid) && FreshChildren(runningChildren).Length = 12, reply = 1 ? 60000 : 1000)
Assert("Reload request: a new launcher and twelve new children take over", replaced, true)

; Two requests in a row must still end with exactly one launcher and twelve scripts.
WaitUntil(() => AskMaster(1) = 1, 60000)
quickPid := FreshMaster(0)
quickChildren := FreshChildren([])
AskMaster(0)
Sleep(1500)
AskMaster(0)
Sleep(20000)
Assert("Two quick reloads: one new launcher is left", WaitUntil(() => FreshMaster(quickPid), 60000), true)
Assert("Two quick reloads: twelve new scripts run", WaitUntil(() => FreshChildren(quickChildren).Length = 12, 60000), true)
for boxId in WinGetList("ahk_class #32770")
	try prompted := prompted || InStr(WinGetText(boxId), "Keep waiting")
Assert("Two quick reloads: no prompt appears", prompted ? true : false, false)

; -----------------------------------------------------------------------------
; 3. The status request counts the scripts that are down
; -----------------------------------------------------------------------------
Assert("Status request: every script is up", WaitUntil(() => AskMaster(1) = 1, 60000), true)
stopped := FreshChildren([])
if (stopped.Length = 12) {
	ProcessClose(stopped[1])
	ProcessClose(stopped[2])
	Sleep(500)
}
Assert("Status request: two stopped scripts are counted", AskMaster(1), 3)

; -----------------------------------------------------------------------------
; 4. A normal exit still takes every child with it
; -----------------------------------------------------------------------------
lastPid := FreshMaster(0)
lastChildren := []
for childName in childNames
	for childPid in WindowPids(appDir "\" childName ".ahk")
		lastChildren.Push(childPid)
Sleep(1000)
try WinClose(masterPath " ahk_class AutoHotkey")
Assert("Exit: the launcher stops", WaitUntil(() => !Alive(lastPid), 60000), true)
Assert("Exit: no child is left running", WaitUntil(() => CountAlive(lastChildren) = 0, 5000), true)

FileAppend("`nTotal Tests Run: " (passedCount + failedCount) "`nPassed: " passedCount "`nFailed: " failedCount "`n", "*")
ExitApp(failedCount ? 1 : 0)
