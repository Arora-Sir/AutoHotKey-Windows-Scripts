#Requires AutoHotkey v2.0
#NoTrayIcon
#SingleInstance Off
#Warn All, StdOut
DetectHiddenWindows(true)

; =============================================================================
; AUTOMATED TEST SUITE: WATCHDOG STARTUP GRACE
; =============================================================================
; Runs a copy of Watchdog.ahk in a temp folder against stand-in apps, so no real app is started or closed.
; NOTE: Run it on the normal desktop, because the watchdog launches graced apps only when Explorer owns the desktop.

passedCount := 0
failedCount := 0
sandbox := A_Temp "\ahk_watchdog_test_" DllCall("GetCurrentProcessId")
suffix := DllCall("GetCurrentProcessId")

Assert(testName, actual, expected) {
	global passedCount, failedCount
	ok := (actual == expected)
	ok ? passedCount++ : failedCount++
	FileAppend((ok ? "[PASS] " : "[FAIL] ") testName " (Expected: '" expected "', Got: '" actual "')`n", "*")
}

AppName(letter) {
	return "Wd" letter suffix ".exe"
}

AppCommand(letter) {
	return '"' sandbox '\' AppName(letter) '" "' sandbox '\dummy.ahk"'
}

Entry(letter, graceMs := "", shellModule := "") {
	text := '{name: "' AppName(letter) '", path: ' "'" AppCommand(letter) "'"
	if (graceMs != "")
		text .= ", startupGraceMs: " graceMs ", retryIntervalMs: 1000"
	if (shellModule != "")
		text .= ', shellModule: "' shellModule '"'
	return text "}"
}

WaitForApp(letter, timeoutMs) {
	deadline := A_TickCount + timeoutMs
	while (A_TickCount < deadline) {
		if ProcessExist(AppName(letter))
			return true
		Sleep(200)
	}
	return false
}

BuildSandbox() {
	DirCreate(sandbox)
	for letter in ["A", "B", "C", "D", "E", "F"]
		FileCopy(A_AhkPath, sandbox "\" AppName(letter))
	FileAppend("#Requires AutoHotkey v2.0`n#NoTrayIcon`n#SingleInstance Off`nPersistent()`n", sandbox "\dummy.ahk")
	FileCopy(A_ScriptDir "\..\SharedHelpers.ahk", sandbox "\SharedHelpers.ahk")
	source := FileRead(A_ScriptDir "\..\Watchdog.ahk", "UTF-8")
	source := StrReplace(source, "CheckIntervalMs := 10000", "CheckIntervalMs := 1000")
	; Disable the hotkeys that come with the include, so the copy never doubles a fleet hotkey.
	source := StrReplace(source, "DetectHiddenWindows(true)", "Suspend(true)`nDetectHiddenWindows(true)", , , 1)
	FileAppend(source, sandbox "\Watchdog.ahk", "UTF-8")
	apps := Entry("A") ", " Entry("B", 999999999999) ", " Entry("C", 60000) ", " Entry("D", 999999999999)
	; Explorer always has shell32.dll loaded and never the made-up name.
	apps .= ", " Entry("E", 1000, "shell32.dll") ", " Entry("F", 1000, "no_such_module_" suffix ".dll")
	FileAppend("WATCHDOG_APPS := [" apps "]`n", sandbox "\LocalPaths.ahk", "UTF-8")
}

ReportError(err, *) {
	FileAppend("[FAIL] Test error: " Type(err) " " err.Message " at line " err.Line "`n", "*")
	ExitApp(2)
}

Cleanup(*) {
	global watchdogPid
	if IsSet(watchdogPid)
		try ProcessClose(watchdogPid)
	Sleep(300)
	for letter in ["A", "B", "C", "D", "E", "F"]
		while (pid := ProcessExist(AppName(letter)))
			try {
				ProcessClose(pid)
				ProcessWaitClose(pid, 2)
			}
	Sleep(500)
	try DirDelete(sandbox, true)
}

OnError(ReportError)
OnExit(Cleanup)
BuildSandbox()

; App D is already running when the watchdog starts, as an app started by Windows would be.
Run(AppCommand("D"), sandbox, "Hide")
Assert("Setup: the running stand-in is up", WaitForApp("D", 10000), true)
Run('"' A_AhkPath '" /ErrorStdOut "' sandbox '\Watchdog.ahk"', sandbox, "Hide", &watchdogPid)

Assert("No grace: a missing app is launched at once", WaitForApp("A", 20000), true)
Assert("Grace over since sign-in: a missing app is launched without a new wait", WaitForApp("C", 15000), true)
Sleep(4000)
Assert("Grace still running: an app never seen is left to Windows", ProcessExist(AppName("B")) ? 1 : 0, 0)

Assert("Shell module loaded: the app counts as running and is not started", ProcessExist(AppName("E")) ? 1 : 0, 0)
Assert("Shell module missing: the app is started", WaitForApp("F", 15000), true)

ProcessClose(AppName("D"))
ProcessWaitClose(AppName("D"), 5)
Assert("Seen once: a closed app is restarted despite a long grace", WaitForApp("D", 20000), true)

FileAppend("`nTotal Tests Run: " (passedCount + failedCount) "`nPassed: " passedCount "`nFailed: " failedCount "`n", "*")
ExitApp(failedCount ? 1 : 0)
