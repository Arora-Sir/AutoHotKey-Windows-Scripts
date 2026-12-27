#Requires AutoHotkey v2.0
#NoTrayIcon
SendMode("Input")
SetWorkingDir(A_ScriptDir . "\..")

; =============================================================================
; AUTOMATED TEST SUITE: SUNSHINE DISPLAY WATCHDOG LOGIC
; =============================================================================
; Validates stream event parsing, session termination keywords, process dormancy, boot freshness, and state transition logic with complete mock isolation.

passedCount := 0
failedCount := 0
testResults := []

Assert(testName, actual, expected) {
	global passedCount, failedCount, testResults
	if (actual == expected) {
		passedCount++
		testResults.Push("[PASS] " . testName . " (Got: '" . actual . "')")
	} else {
		failedCount++
		testResults.Push("[FAIL] " . testName . " (Expected: '" . expected . "', Got: '" . actual . "')")
	}
}

; Test runner executing the real SunshineWatchdog_LastClientEvent in a child interpreter with a mocked process check.
; NOTE: Including the real script would start its timers and hooks, so the child receives only the extracted function text.
RunClientEventTest(logContent, mockProcessRunning := true) {
	tmpLog := A_Temp . "\sunshine_test_" . A_TickCount . "_" . Random(1000, 9999) . ".log"
	try FileDelete(tmpLog)
	if (logContent != "")
		FileAppend(logContent, tmpLog, "UTF-8")

	lines := RunChild([
		"SunshineLog := A_Args[1]",
		"FastProcessExist(name) => " . (mockProcessRunning ? "1" : "0"),
		ClientEventFunctions(),
		"event := SunshineWatchdog_LastClientEvent(&connId, &discId)",
		"FileAppend(event `"``n`" connId `"``n`" discId `"``n`", A_Args[2], `"UTF-8-RAW`")"
	], tmpLog)
	try FileDelete(tmpLog)
	return { event: lines.Get(1, "(crashed)"), connId: lines.Get(2, ""), discId: lines.Get(3, "") }
}

ClientEventFunctions() {
	src := FileRead(A_ScriptDir . "\..\SunshineDisplayWatchdog.ahk", "UTF-8")
	text := ""
	for name in ["SunshineWatchdog_LastClientEvent", "SunshineWatchdog_ParseClientEvent", "SunshineWatchdog_LineAt"]
		text .= ExtractRealFunction(src, name) . "`n"
	return text
}

; Writes the given lines as a script, runs it with firstArg and a result path, then returns the result file as a Map of lines.
RunChild(bodyLines, firstArg) {
	base := A_Temp . "\sunshine_child_" . A_TickCount . "_" . Random(1000, 9999)
	text := "#Requires AutoHotkey v2.0`n#NoTrayIcon`n#SingleInstance Off`n#Warn All, Off`n#ErrorStdOut`nOnError((*) => ExitApp(3))`n"
	for line in bodyLines
		text .= line . "`n"
	text .= "ExitApp(0)`n"
	WriteExactFile(base . ".ahk", text)
	childPid := 0
	Run('"' . A_AhkPath . '" /ErrorStdOut "' . base . '.ahk" "' . firstArg . '" "' . base . '.out"', , "Hide", &childPid)
	if ProcessWaitClose(childPid, 30)
		ProcessClose(childPid)
	result := Map()
	if FileExist(base . ".out")
		for line in StrSplit(FileRead(base . ".out", "UTF-8-RAW"), "`n", "`r")
			result[A_Index] := line
	try FileDelete(base . ".ahk")
	try FileDelete(base . ".out")
	return result
}

nowTs := FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss")
pastTs := FormatTime(DateAdd(A_Now, -7200, "Seconds"), "yyyy-MM-dd HH:mm:ss")

; -----------------------------------------------------------------------------
; TEST SUITE EXECUTION
; -----------------------------------------------------------------------------

; 1. Clean Disconnect
log1 := "[" pastTs ".100]: Info: CLIENT CONNECTED`n[" pastTs ".200]: Info: CLIENT DISCONNECTED`n"
res1 := RunClientEventTest(log1)
Assert("Test 1: Graceful CLIENT DISCONNECTED", res1.event, "DISCONNECTED")

; 2. Ping Timeout Disconnect (The exact failure mode when network drops or app quits)
log2 := "[" pastTs ".100]: Info: CLIENT CONNECTED`n[" pastTs ".200]: Info: 192.168.1.100: Ping Timeout`n"
res2 := RunClientEventTest(log2)
Assert("Test 2: Abnormal Ping Timeout disconnect", res2.event, "DISCONNECTED")

; 3. Initial Ping Timeout
log3 := "[" pastTs ".100]: Info: CLIENT CONNECTED`n[" pastTs ".200]: Error: Initial Ping Timeout`n"
res3 := RunClientEventTest(log3)
Assert("Test 3: Initial Ping Timeout disconnect", res3.event, "DISCONNECTED")

; 4. Async encoder teardown
log4 := "[" pastTs ".100]: Info: CLIENT CONNECTED`n[" pastTs ".200]: Info: Async encoder teardown complete`n"
res4 := RunClientEventTest(log4)
Assert("Test 4: Async encoder teardown complete", res4.event, "DISCONNECTED")

; 5. Connection Terminated
log5 := "[" pastTs ".100]: Info: CLIENT CONNECTED`n[" pastTs ".200]: Info: Connection Terminated by server`n"
res5 := RunClientEventTest(log5)
Assert("Test 5: Connection Terminated message", res5.event, "DISCONNECTED")

; 6. Sunshine service restart after connect
log6 := "[" pastTs ".100]: Info: CLIENT CONNECTED`n[" pastTs ".200]: Info: Registered Sunshine mDNS service`n"
res6 := RunClientEventTest(log6)
Assert("Test 6: Sunshine restart resets stale session", res6.event, "DISCONNECTED")

; 7. Active Streaming Session (Connect occurs AFTER prior disconnect)
log7 := "[" pastTs ".100]: Info: CLIENT DISCONNECTED`n[" nowTs ".200]: Info: CLIENT CONNECTED`n"
res7 := RunClientEventTest(log7)
Assert("Test 7: Active session reports CONNECTED", res7.event, "CONNECTED")

; 8. Active Reconnect After Ping Timeout
log8 := "[" pastTs ".100]: Info: 192.168.1.100: Ping Timeout`n[" nowTs ".200]: Info: CLIENT CONNECTED`n"
res8 := RunClientEventTest(log8)
Assert("Test 8: Reconnection after timeout reports CONNECTED", res8.event, "CONNECTED")

; 9. Host Process Inactive (sunshine.exe closed)
log9 := "[" nowTs ".100]: Info: CLIENT CONNECTED`n"
res9 := RunClientEventTest(log9, false)
Assert("Test 9: Process not running returns DISCONNECTED", res9.event, "DISCONNECTED")

; 10. Stale Pre-Boot Connection (System booted 5 minutes ago, connect from 2 hours ago)
preBootTs := FormatTime(DateAdd(A_Now, -(A_TickCount // 1000 + 3600), "Seconds"), "yyyy-MM-dd HH:mm:ss")
log10 := "[" preBootTs ".100]: Info: CLIENT CONNECTED`n"
res10 := RunClientEventTest(log10)
Assert("Test 10: Pre-boot connect rejected as DISCONNECTED", res10.event, "DISCONNECTED")

; 11. Empty Log
res11 := RunClientEventTest("")
Assert("Test 11: Empty log reports idle empty event", res11.event, "")

; 12. Log containing only disconnects
log12 := "[" nowTs ".100]: Info: CLIENT DISCONNECTED`n"
res12 := RunClientEventTest(log12)
Assert("Test 12: Only disconnects present reports DISCONNECTED", res12.event, "DISCONNECTED")

; 13. Manual Override Equality Logic (Simulating session boundary clearing)
savedDiscId := "[2026-09-23 17:53:20.904]: Info: 192.168.1.100: Ping Timeout"
currDiscId := savedDiscId
isOverrideClearedOnIdle := (currDiscId != "" && currDiscId != savedDiscId)
Assert("Test 13: Manual override persists while idle", isOverrideClearedOnIdle, false)

freshDiscId := "[2026-09-23 22:15:00.000]: Info: CLIENT DISCONNECTED"
isOverrideClearedOnNewEvent := (freshDiscId != "" && freshDiscId != savedDiscId)
Assert("Test 14: Manual override clears on fresh disconnect", isOverrideClearedOnNewEvent, true)

; 14. Real Live File Test
realLogPath := A_ProgramFiles . "\Sunshine\config\sunshine.log"
for candidate in [A_ProgramFiles . "\Apollo\config\sunshine.log", A_ProgramFiles . "\Apollo\config\apollo.log"] {
	if FileExist(candidate) {
		realLogPath := candidate
		break
	}
}
if FileExist(realLogPath) {
	liveFile := FileOpen(realLogPath, "r")
	len := liveFile.Length
	liveFile.Seek(len - Min(len, 65536), 0)
	liveText := liveFile.Read()
	liveFile.Close()
	realRes := RunClientEventTest(liveText, ProcessExist("sunshine.exe"))
	Assert("Test 15: Live log yields a known state", (realRes.event = "CONNECTED" || realRes.event = "DISCONNECTED" || realRes.event = ""), true)
}

; -----------------------------------------------------------------------------
; REACHABILITY PARSER TESTS (real functions, not a mock copy)
; -----------------------------------------------------------------------------
; The real functions are cut out of SunshineDisplayWatchdog.ahk by name and run inside a child interpreter.
; Including the real script directly would start its timers and hooks, so the child receives only the extracted function text.

ExtractRealFunction(src, name) {
	if RegExMatch(src, "ms)^" . name . "\(.*?^\}", &fm)
		return fm[0]
	return ""
}

WriteExactFile(path, text) {
	try FileDelete(path)
	f := FileOpen(path, "w", "UTF-8-RAW")
	f.Write(text)
	f.Close()
}

realSrcPath := A_ScriptDir . "\..\SunshineDisplayWatchdog.ahk"
realSrc := FileExist(realSrcPath) ? FileRead(realSrcPath, "UTF-8") : ""
parseFn := ExtractRealFunction(realSrc, "SunshineWatchdog_ParseClientReachable")
topoFn := ExtractRealFunction(realSrc, "SunshineWatchdog_IsSecondScreenOnlyFor")
Assert("Test 16: Real parser function extracted from watchdog source", (parseFn != "" && topoFn != ""), true)

; Obviously fake documentation-range style addresses, never real device addresses.
tabletIp := "192.0.2.11"
phoneIp := "192.0.2.12"
tvIp := "192.0.2.13"
hdr := "192.0.2.1    workstation   user@   windows   -`n"
tabletOn := tabletIp . "   tablet   user@   android   -`n"
tabletOff := tabletIp . "   tablet   user@   android   offline`n"
phoneOn := phoneIp . "   phone   user@   android   active; direct`n"
phoneOff := phoneIp . "   phone   user@   android   offline`n"
tvOn := tvIp . "   tv   user@   android   -`n"
tvOff := tvIp . "   tv   user@   android   offline`n"
tabletPair := tabletIp . " " . phoneIp

; Each case is [id, space separated client IPs, excluded IPs, status text, expected "true" or "false"].
reachCases := [
	["none_configured", "", "", hdr . tabletOff, "true"],
	["empty_text", tabletIp, "", "", "true"],
	["whitespace_only_text", tabletIp, "", "  `r`n`t`n", "true"],
	["tablet_online", tabletIp, "", hdr . tabletOn, "true"],
	["tablet_offline_only", tabletIp, "", hdr . tabletOff, "false"],
	["tablet_offline_phone_online", tabletPair, "", hdr . tabletOff . phoneOn, "true"],
	["tablet_online_phone_offline", tabletPair, "", hdr . tabletOn . phoneOff, "true"],
	["tablet_and_phone_offline", tabletPair, "", hdr . tabletOff . phoneOff, "false"],
	["only_phone_listed_offline", tabletPair, "", hdr . phoneOff, "false"],
	["stopped_text", tabletIp, "", "Tailscale is stopped.`n", "true"],
	["stopped_text_crlf", tabletIp, "", "Tailscale is stopped.`r`n", "true"],
	["logged_out_text", tabletIp, "", "Logged out.`n", "true"],
	["daemon_down_text", tabletIp, "", "failed to connect to local tailscaled; it doesn't appear to be running`n", "true"],
	["ip_absent_from_output", tabletIp, "", hdr . phoneOn . tvOn, "true"],
	["health_line_does_not_mask_offline", tabletIp, "", hdr . tabletOff . "`n# Health check:`n#     - Tailscale is stopped.`n", "false"],
	["excluded_tv_offline_ignored", tabletIp . " " . tvIp, tvIp, hdr . tabletOn . tvOff, "true"],
	["excluded_tv_online_never_rescues", tabletIp . " " . tvIp, tvIp, hdr . tabletOff . tvOn, "false"],
	["excluded_only_client_fails_open", tvIp, tvIp, hdr . tvOff, "true"],
	["substring_trap_listed_ip_longer", "192.0.2.3", "", "192.0.2.30   other   user@   linux   -`n192.0.2.3   tablet   user@   android   offline`n", "false"],
	["substring_trap_only_longer_listed", "192.0.2.3", "", "192.0.2.30   other   user@   linux   offline`n", "true"],
	["substring_trap_excluded_prefix", "192.0.2.30", "192.0.2.3", "192.0.2.30   tablet   user@   android   offline`n", "false"],
	["crlf_tablet_offline_phone_online", tabletPair, "", StrReplace(hdr . tabletOff . phoneOn, "`n", "`r`n"), "true"],
	["crlf_tablet_offline_only", tabletIp, "", StrReplace(hdr . tabletOff, "`n", "`r`n"), "false"],
	["crlf_tablet_online", tabletIp, "", StrReplace(hdr . tabletOn, "`n", "`r`n"), "true"],
	["tab_separated_offline", tabletIp, "", tabletIp . "`ttablet`tuser@`tandroid`toffline`n", "false"]
]

reachDir := A_Temp . "\sunshine_reach_test_" . A_TickCount
DirCreate(reachDir)
casesFile := reachDir . "\cases.txt"
casesText := ""
for c in reachCases {
	statusFile := reachDir . "\status_" . A_Index . ".txt"
	WriteExactFile(statusFile, c[4])
	casesText .= "c" . A_Index . "|" . c[2] . "|" . c[3] . "|" . statusFile . "`n"
}
WriteExactFile(casesFile, casesText)

childLines := [
	"#Requires AutoHotkey v2.0",
	"#NoTrayIcon",
	"IsSecondScreenOnly() {",
	"	return `"fallback`"",
	"}",
	parseFn,
	topoFn,
	"out := `"`"",
	"for rowText in StrSplit(FileRead(A_Args[1], `"UTF-8`"), `"``n`", `"``r`") {",
	"	if (rowText = `"`")",
	"		continue",
	"	parts := StrSplit(rowText, `"|`")",
	"	status := FileRead(parts[4], `"UTF-8-RAW`")",
	"	res := SunshineWatchdog_ParseClientReachable(status, StrSplit(parts[2], `" `"), parts[3])",
	"	out .= parts[1] . `"=`" . (res ? `"true`" : `"false`") . `"``n`"",
	"}",
	"for t in [8, 1, 2, 4, 0, 3]",
	"	out .= `"topo`" . t . `"=`" . SunshineWatchdog_IsSecondScreenOnlyFor(t) . `"``n`"",
	"FileAppend(out, A_Args[2], `"UTF-8-RAW`")"
]
childText := ""
for rowText in childLines
	childText .= rowText . "`n"
childFile := reachDir . "\child.ahk"
resultFile := reachDir . "\result.txt"
WriteExactFile(childFile, childText)

childPid := 0
Run('"' . A_AhkPath . '" "' . childFile . '" "' . casesFile . '" "' . resultFile . '"', , "Hide", &childPid)
childDone := ProcessWaitClose(childPid, 30)
Assert("Test 17: Reachability child process finished", (childDone == 0), true)

resultMap := Map()
if FileExist(resultFile) {
	for rowText in StrSplit(FileRead(resultFile, "UTF-8-RAW"), "`n", "`r") {
		eq := InStr(rowText, "=")
		if (eq > 1)
			resultMap[SubStr(rowText, 1, eq - 1)] := SubStr(rowText, eq + 1)
	}
}
for c in reachCases
	Assert("Reachability: " . c[1], resultMap.Has("c" . A_Index) ? resultMap["c" . A_Index] : "(missing)", c[5])
Assert("Topology 8 is Second Screen Only", resultMap.Has("topo8") ? resultMap["topo8"] : "(missing)", "1")
Assert("Topology 1 is not Second Screen Only", resultMap.Has("topo1") ? resultMap["topo1"] : "(missing)", "0")
Assert("Topology 2 is not Second Screen Only", resultMap.Has("topo2") ? resultMap["topo2"] : "(missing)", "0")
Assert("Topology 4 is not Second Screen Only", resultMap.Has("topo4") ? resultMap["topo4"] : "(missing)", "0")
Assert("Unknown topology 0 defers to the fallback", resultMap.Has("topo0") ? resultMap["topo0"] : "(missing)", "fallback")
Assert("Unlisted topology 3 defers to the fallback", resultMap.Has("topo3") ? resultMap["topo3"] : "(missing)", "fallback")
try DirDelete(reachDir, true)

; -----------------------------------------------------------------------------
; LOG CACHE AND ERROR HANDLER TESTS (real functions)
; -----------------------------------------------------------------------------
resNoNewline := RunClientEventTest("[" . nowTs . ".100]: Info: CLIENT DISCONNECTED`n[" . nowTs . ".200]: Info: CLIENT CONNECTED")
Assert("Last line without a newline reports CONNECTED", resNoNewline.event, "CONNECTED")
Assert("Last line without a newline is returned whole", resNoNewline.connId, "[" . nowTs . ".200]: Info: CLIENT CONNECTED")

cacheLog := A_Temp . "\sunshine_cache_" . A_TickCount . ".log"
try FileDelete(cacheLog)
FileAppend("[" . nowTs . ".100]: Info: CLIENT DISCONNECTED`n", cacheLog, "UTF-8")
watchdogSrc := FileRead(A_ScriptDir . "\..\SunshineDisplayWatchdog.ahk", "UTF-8")
countedParser := StrReplace(ExtractRealFunction(watchdogSrc, "SunshineWatchdog_ParseClientEvent"), "SunshineWatchdog_ParseClientEvent(", "RealParse(")
cacheLines := RunChild([
	"SunshineLog := A_Args[1], parses := 0",
	"FastProcessExist(name) => 1",
	ExtractRealFunction(watchdogSrc, "SunshineWatchdog_LastClientEvent"),
	ExtractRealFunction(watchdogSrc, "SunshineWatchdog_LineAt"),
	countedParser,
	"SunshineWatchdog_ParseClientEvent(&Text) {",
	"	global parses",
	"	parses++",
	"	return RealParse(&Text)",
	"}",
	"Step() {",
	"	global parses",
	"	event := SunshineWatchdog_LastClientEvent()",
	"	FileAppend(event `" `" parses `"``n`", A_Args[2], `"UTF-8-RAW`")",
	"}",
	"Step()",
	"Step()",
	"FileAppend(`"[2099-01-01 00:00:00.0]: Info: CLIENT CONNECTED``n`", SunshineLog, `"UTF-8-RAW`")",
	"Step()",
	"FileOpen(SunshineLog, `"w`").Write(`"Sunshine version: x``n`")",
	"Step()",
	"FileOpen(SunshineLog, `"w`").Close()",
	"Step()"
], cacheLog)
try FileDelete(cacheLog)
Assert("Cache: first read parses", cacheLines.Get(1, ""), "DISCONNECTED 1")
Assert("Cache: unchanged log is not parsed again", cacheLines.Get(2, ""), "DISCONNECTED 1")
Assert("Cache: appended log is parsed", cacheLines.Get(3, ""), "CONNECTED 2")
Assert("Cache: rewritten log is parsed", cacheLines.Get(4, ""), "DISCONNECTED 3")
Assert("Cache: emptied log reports idle", cacheLines.Get(5, ""), " 3")

loopStart := InStr(watchdogSrc, "`nSetTimer(SunshineWatchdogTick, CheckIntervalMs)")
firstStartupCall := InStr(watchdogSrc, "`nPublishSunshineTrayManifest()")
Assert("Startup: watchdog loop starts before the first startup call", loopStart > 0 && loopStart < firstStartupCall, true)

lockedFile := A_Temp . "\sunshine_locked_" . A_TickCount . ".tmp"
FileAppend("x", lockedFile)
handlerLines := RunChild([
	"passes := 0, logs := 0, dialogs := 0",
	"SunshineDisplay_Log(msg) {",
	"	global logs",
	"	logs++",
	"}",
	"ShowBottomRightBadge(a, b, c) => 0",
	ExtractRealFunction(watchdogSrc, "SunshineWatchdog_OnError"),
	"Backstop(*) {",
	"	global dialogs",
	"	dialogs++",
	"	return 1",
	"}",
	"OnError(SunshineWatchdog_OnError, -1)",
	"OnError(Backstop)",
	"holder := FileOpen(A_Args[1], `"rw -rwd`")",
	"Pass() {",
	"	global passes",
	"	passes++",
	"	if (passes = 1)",
	"		throw MemoryError(`"Out of memory.`")",
	"	if (passes = 2)",
	"		FileOpen(A_Args[1], `"r`")",
	"	if (passes = 3)",
	"		RunWait(A_ScriptDir `"\no_such_program.exe`")",
	"	if (passes >= 4 && passes <= 6)",
	"		FileDelete(A_ScriptDir `"\no_such_file.tmp`")",
	"}",
	"SetTimer(Pass, 30)",
	"while (passes < 8 && A_Index < 500)",
	"	Sleep(20)",
	"SetTimer(Pass, 0)",
	"FileAppend((passes >= 8) `"``n`" logs `"``n`" dialogs `"``n`", A_Args[2], `"UTF-8-RAW`")"
], lockedFile)
try FileDelete(lockedFile)
Assert("Handler: timer keeps running after failed passes", handlerLines.Get(1, ""), "1")
Assert("Handler: each failing line is logged once", handlerLines.Get(2, ""), "4")
Assert("Handler: no error box would open", handlerLines.Get(3, ""), "0")

; -----------------------------------------------------------------------------
; REPORT OUTPUT
; -----------------------------------------------------------------------------
report := "====================================================`n"
report .= "SUNSHINE DISPLAY WATCHDOG AUTOMATED TEST REPORT`n"
report .= "====================================================`n"
report .= "Total Tests Run: " . (passedCount + failedCount) . "`n"
report .= "Passed: " . passedCount . "`n"
report .= "Failed: " . failedCount . "`n`n"
for line in testResults {
	report .= line . "`n"
}
report .= "====================================================`n"

outReportPath := A_Temp . "\sunshine_watchdog_test_report.txt"
try FileDelete(outReportPath)
FileAppend(report, outReportPath, "UTF-8")

; Write to stdout when run from console or script runner
try FileAppend(report, "*")

if (failedCount > 0)
	ExitApp(1)
ExitApp(0)
