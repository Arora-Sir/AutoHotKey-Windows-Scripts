#Requires AutoHotkey v2.0
#NoTrayIcon
SendMode("Input")
SetWorkingDir(A_ScriptDir . "\..")
; The real helper block is included so the tests exercise the shipped FastProcessExist, FastPidMatches and FastScanForExe.
#Include %A_ScriptDir%\..\SharedHelpers.ahk

; =============================================================================
; AUTOMATED TEST SUITE: FastProcessExist (SharedHelpers.ahk)
; =============================================================================
; Spawns a hidden ping.exe, checks that the helper finds it by exact PID, kills only that PID, and checks that the helper then reports 0 quickly.
; Also covers a relaunch, an absent name, and parity with the built-in ProcessExist for names that are always running.
; Prints PASS and FAIL lines to stdout and exits with code 0 only when every check passes.

passedCount := 0
failedCount := 0
g_SpawnedPid := 0

; Reports one check. detail is appended to the line so a failure shows the observed values.
Check(testName, ok, detail := "") {
	global passedCount, failedCount
	if (ok)
		passedCount++
	else
		failedCount++
	FileAppend((ok ? "[PASS] " : "[FAIL] ") . testName . (detail != "" ? " (" . detail . ")" : "") . "`n", "*")
}

; Starts a hidden ping.exe that lives for about a minute and returns its PID, or 0 on failure.
SpawnPing() {
	global g_SpawnedPid
	try Run("ping.exe -n 60 127.0.0.1", , "Hide", &pid)
	catch
		return 0
	g_SpawnedPid := pid
	return pid
}

; Kills exactly the given PID (never a name), waits until the process object is gone, and returns true when it exited.
KillPidAndWait(pid) {
	global g_SpawnedPid
	if (!pid)
		return true
	; SYNCHRONIZE | PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION
	h := DllCall("OpenProcess", "UInt", 0x100000 | 0x1 | 0x1000, "Int", 0, "UInt", pid, "Ptr")
	if (!h) {
		g_SpawnedPid := 0
		return true ; Already gone
	}
	; Never terminate a recycled PID: confirm the handle still belongs to a ping.exe before killing.
	if (!FastPidMatches(pid, "ping.exe")) {
		DllCall("CloseHandle", "Ptr", h)
		g_SpawnedPid := 0
		return true
	}
	ProcessClose(pid)
	exited := (DllCall("WaitForSingleObject", "Ptr", h, "UInt", 5000, "UInt") = 0)
	DllCall("CloseHandle", "Ptr", h)
	if (exited)
		g_SpawnedPid := 0
	return exited
}

; Safety net for an aborted run: kills the spawned ping by exact PID only.
CleanupOnExit(exitReason, exitCode) {
	global g_SpawnedPid
	if (g_SpawnedPid)
		KillPidAndWait(g_SpawnedPid)
}
OnExit(CleanupOnExit)

; -----------------------------------------------------------------------------
; 1. Precondition and absent name
; -----------------------------------------------------------------------------
; The first call for an unknown name runs the built-in fallback once, so it can take a couple of seconds on this PC.
preexisting := FastProcessExist("ping.exe")
if (preexisting) {
	Check("Precondition: no other ping.exe is running", false, "found PID " . preexisting . ", close it and rerun")
	ExitApp(1)
}
Check("Test 1: Name that is not running returns 0", preexisting = 0, "Got: " . preexisting)

; -----------------------------------------------------------------------------
; 2. Spawn and find by exact PID
; -----------------------------------------------------------------------------
pid1 := SpawnPing()
Check("Test 2: Spawned ping.exe has a PID", pid1 > 0, "PID " . pid1)
; The helper has no cached PID at this point, so the psapi scan is what finds the new process.
t0 := A_TickCount
found1 := FastProcessExist("ping.exe")
Check("Test 3: FastProcessExist returns the spawned PID", found1 = pid1, "Expected " . pid1 . ", Got " . found1 . ", " . (A_TickCount - t0) . " ms")
t0 := A_TickCount
found1b := FastProcessExist("ping.exe")
Check("Test 4: Repeat call returns the same PID from the cache", found1b = pid1, "Got " . found1b . ", " . (A_TickCount - t0) . " ms")
Check("Test 5: Name match is case-insensitive", FastProcessExist("PING.EXE") = pid1, "PID " . pid1)

; -----------------------------------------------------------------------------
; 3. Kill by exact PID and detect the exit quickly
; -----------------------------------------------------------------------------
killed := KillPidAndWait(pid1)
Check("Test 6: Spawned ping.exe was terminated by exact PID", killed)
t0 := A_TickCount
afterKill := FastProcessExist("ping.exe")
elapsed := A_TickCount - t0
Check("Test 7: FastProcessExist returns 0 after the kill", afterKill = 0, "Got " . afterKill)
Check("Test 8: Exit is reported in under 500 ms", elapsed < 500, elapsed . " ms")

; -----------------------------------------------------------------------------
; 4. Relaunch gives the new PID
; -----------------------------------------------------------------------------
pid2 := SpawnPing()
Check("Test 9: Relaunched ping.exe has a PID", pid2 > 0, "PID " . pid2)
found2 := FastProcessExist("ping.exe")
Check("Test 10: FastProcessExist returns the relaunched PID", found2 = pid2, "Expected " . pid2 . ", Got " . found2)
Check("Test 11: Relaunched PID differs from the killed PID", pid2 != pid1, "Old " . pid1 . ", New " . pid2)

; -----------------------------------------------------------------------------
; 5. Absent name
; -----------------------------------------------------------------------------
absent := FastProcessExist("fpe_no_such_process_9f3a.exe")
Check("Test 12: Absent name returns 0", absent = 0, "Got " . absent)
t0 := A_TickCount
absent2 := FastProcessExist("fpe_no_such_process_9f3a.exe")
elapsed := A_TickCount - t0
Check("Test 13: Repeat lookup of an absent name skips the slow built-in call (under 500 ms)", absent2 = 0 && elapsed < 500, "Got " . absent2 . ", " . elapsed . " ms")

; -----------------------------------------------------------------------------
; 6. Parity with the built-in ProcessExist for names that are always running
; -----------------------------------------------------------------------------
; Names with several instances (explorer.exe, svchost.exe) may legitimately return different PIDs, so both results only need to be nonzero.
; services.exe has exactly one instance, so the two calls must return the same PID.
for name in ["explorer.exe", "svchost.exe"] {
	fastPid := FastProcessExist(name)
	builtinPid := ProcessExist(name)
	Check("Test 14: Parity for " . name . " (both nonzero)", fastPid > 0 && builtinPid > 0, "Fast " . fastPid . ", Built-in " . builtinPid)
}
fastPid := FastProcessExist("services.exe")
builtinPid := ProcessExist("services.exe")
Check("Test 15: Parity for services.exe (same PID)", fastPid > 0 && fastPid = builtinPid, "Fast " . fastPid . ", Built-in " . builtinPid)

; -----------------------------------------------------------------------------
; 7. Cleanup by exact PID and final absence check
; -----------------------------------------------------------------------------
cleaned := KillPidAndWait(pid2)
Check("Test 16: Relaunched ping.exe was cleaned up by exact PID", cleaned)
Check("Test 17: FastProcessExist returns 0 after cleanup", FastProcessExist("ping.exe") = 0)

; -----------------------------------------------------------------------------
; REPORT OUTPUT
; -----------------------------------------------------------------------------
FileAppend("====================================================`n"
	. "FASTPROCESSEXIST AUTOMATED TEST REPORT`n"
	. "Total Tests Run: " . (passedCount + failedCount) . "`n"
	. "Passed: " . passedCount . "`n"
	. "Failed: " . failedCount . "`n"
	. "====================================================`n", "*")
ExitApp(failedCount = 0 ? 0 : 1)
