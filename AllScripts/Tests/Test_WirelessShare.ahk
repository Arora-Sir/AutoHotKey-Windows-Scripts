#Requires AutoHotkey v2.0
#NoTrayIcon
SendMode("Input")
SetWorkingDir(A_ScriptDir . "\..")
#Include %A_ScriptDir%\..\SharedHelpers.ahk

; =============================================================================
; AUTOMATED TEST SUITE: Wireless Share Shared Helpers (SharedHelpers.ahk)
; =============================================================================
; Headless unit tests (no ADB calls, no visible windows, isolated temp fixtures).
; Prints PASS and FAIL lines to stdout and exits with code 0 only when every check passes.

passedCount := 0
failedCount := 0
tempRoot := A_Temp . "\ahk_ws_test_" . A_TickCount . "_" . DllCall("GetCurrentProcessId", "UInt")

Check(testName, ok, detail := "") {
	global passedCount, failedCount
	if (ok)
		passedCount++
	else
		failedCount++
	FileAppend((ok ? "[PASS] " : "[FAIL] ") . testName . (detail != "" ? " (" . detail . ")" : "") . "`n", "*")
}

CleanupTempRoot(exitReason, exitCode) {
	global tempRoot
	if (tempRoot != "" && DirExist(tempRoot))
		try DirDelete(tempRoot, 1)
}
OnExit(CleanupTempRoot)

CreateShortcut(lnkPath, targetPath) {
	wsh := ComObject("WScript.Shell")
	sc := wsh.CreateShortcut(lnkPath)
	sc.TargetPath := targetPath
	sc.Save()
}

; Setup temp fixtures
DirCreate(tempRoot)
subDir := tempRoot . "\Folder With Spaces"
nestedDir := subDir . "\Nested"
emptyDir := tempRoot . "\EmptyDir"
DirCreate(nestedDir)
DirCreate(emptyDir)

realFile := tempRoot . "\Finance R&D's [Final].xlsx"
FileAppend("hello world", realFile, "UTF-8-RAW")
nestedFile := nestedDir . "\item.txt"
FileAppend("1234567890", nestedFile, "UTF-8-RAW")

lnkToFile := tempRoot . "\FinanceBook.xlsx.lnk"
CreateShortcut(lnkToFile, realFile)

lnkToFolder := tempRoot . "\FolderLink.lnk"
CreateShortcut(lnkToFolder, subDir)

lnkChain1 := tempRoot . "\Chain1.lnk"
lnkChain2 := tempRoot . "\Chain2.lnk"
CreateShortcut(lnkChain2, realFile)
CreateShortcut(lnkChain1, lnkChain2)

lnkCycleA := tempRoot . "\CycleA.lnk"
lnkCycleB := tempRoot . "\CycleB.lnk"
FileAppend("", lnkCycleB)
CreateShortcut(lnkCycleA, lnkCycleB)
CreateShortcut(lnkCycleB, lnkCycleA)

lnkMissing := tempRoot . "\Missing.lnk"
missingTarget := tempRoot . "\does_not_exist.xlsx"
CreateShortcut(lnkMissing, missingTarget)

; Deep chain exceeding maxDepth := 5
prev := realFile
Loop 7 {
	hop := tempRoot . "\Deep" . A_Index . ".lnk"
	CreateShortcut(hop, prev)
	prev := hop
}
lnkTooDeep := prev

; -----------------------------------------------------------------------------
; 1. ResolveShortcutTarget
; -----------------------------------------------------------------------------
r1 := ResolveShortcutTarget(realFile)
Check("Test 1: Non-.lnk file passes through", r1.ok && !r1.wasShortcut && r1.path = realFile, "ok=" r1.ok " path=" r1.path)

r2 := ResolveShortcutTarget(subDir)
Check("Test 2: Non-.lnk folder passes through", r2.ok && !r2.wasShortcut && r2.path = subDir, "ok=" r2.ok)

r3 := ResolveShortcutTarget(missingTarget)
Check("Test 3: Missing non-.lnk returns missing_target", !r3.ok && !r3.wasShortcut && r3.reason = "missing_target", r3.reason)

r4 := ResolveShortcutTarget(lnkToFile)
Check("Test 4: .lnk to file resolves target", r4.ok && r4.wasShortcut && r4.path = realFile, r4.path)

r5 := ResolveShortcutTarget(lnkToFolder)
Check("Test 5: .lnk to folder resolves target", r5.ok && r5.wasShortcut && r5.path = subDir, r5.path)

r6 := ResolveShortcutTarget(lnkChain1)
Check("Test 6: Chained .lnk resolves final target", r6.ok && r6.wasShortcut && r6.path = realFile, r6.path)

r7 := ResolveShortcutTarget(lnkCycleA)
; Windows ShellLink clears TargetPath for cyclic shortcuts on save, so it returns missing_target rather than looping.
Check("Test 7: Cyclic .lnk is rejected safely", !r7.ok && r7.wasShortcut && (r7.reason = "cycle" || r7.reason = "missing_target"), r7.reason)

r8 := ResolveShortcutTarget(lnkToFile, 0)
Check("Test 8: maxDepth=0 guard returns cycle", !r8.ok && r8.wasShortcut && r8.reason = "cycle", r8.reason)

r8b := ResolveShortcutTarget(lnkTooDeep)
; WScript.Shell flattens chained .lnk targets on save, so the chain resolves to realFile.
Check("Test 8b: Multi-hop saved .lnk chain resolves to final file", r8b.ok && r8b.wasShortcut && r8b.path = realFile, r8b.path)

r9 := ResolveShortcutTarget(lnkMissing)
Check("Test 9: Broken .lnk reports missing_target", !r9.ok && r9.wasShortcut && r9.reason = "missing_target", r9.reason)

; -----------------------------------------------------------------------------
; 2. FormatByteSize
; -----------------------------------------------------------------------------
Check("Test 10: FormatByteSize 0 B", FormatByteSize(0) = "0 B", FormatByteSize(0))
Check("Test 11: FormatByteSize 512 B", FormatByteSize(512) = "512 B", FormatByteSize(512))
Check("Test 12: FormatByteSize 1024 B -> 1.0 KB", FormatByteSize(1024) = "1.0 KB", FormatByteSize(1024))
Check("Test 13: FormatByteSize 9458863 -> 9.02 MB", FormatByteSize(9458863) = "9.02 MB", FormatByteSize(9458863))
Check("Test 14: FormatByteSize 4.50 GB", FormatByteSize(4831838208) = "4.50 GB", FormatByteSize(4831838208))

; -----------------------------------------------------------------------------
; 3. GetSelectionSummary
; -----------------------------------------------------------------------------
s1 := GetSelectionSummary([realFile])
Check("Test 15: File-only summary hasFolder=false", !s1.hasFolder && s1.fileCount = 1 && s1.folderCount = 0, "files=" s1.fileCount " bytes=" s1.totalBytes)

s2 := GetSelectionSummary([emptyDir])
Check("Test 16: Empty folder summary hasFolder=true", s2.hasFolder && s2.fileCount = 0 && s2.folderCount = 1 && s2.primaryName = "EmptyDir", "name=" s2.primaryName)

s3 := GetSelectionSummary([subDir])
Check("Test 17: Nested folder counts file and subfolder", s3.hasFolder && s3.fileCount = 1 && s3.subfolderCount = 1 && s3.totalBytes = 10, "files=" s3.fileCount " sub=" s3.subfolderCount " bytes=" s3.totalBytes)

s4 := GetSelectionSummary([realFile, subDir])
Check("Test 18: Mixed selection aggregates files and folders", s4.hasFolder && s4.fileCount = 2 && s4.folderCount = 1 && s4.totalBytes = 21, "files=" s4.fileCount " bytes=" s4.totalBytes)

; Truncation cap test
capDir := tempRoot . "\CapDir"
DirCreate(capDir)
Loop 6
	FileAppend("x", capDir . "\f" . A_Index . ".txt")
s5 := GetSelectionSummary([capDir], 3, 2000)
Check("Test 19: Folder summary respects maxItems cap", s5.truncated && s5.fileCount = 3, "truncated=" s5.truncated " files=" s5.fileCount)

; -----------------------------------------------------------------------------
; 4. Quoting & Remote Path Safety
; -----------------------------------------------------------------------------
Check("Test 20: PsQuote escapes single quotes", PsQuote("C:\My $Dir\O'Brien.xlsx") = "'C:\My $Dir\O''Brien.xlsx'", PsQuote("C:\My $Dir\O'Brien.xlsx"))
Check("Test 21: ShSingleQuote escapes single quotes", ShSingleQuote("a'b $c ``d;e&f") = "'a'\''b $c ``d;e&f'", ShSingleQuote("a'b $c ``d;e&f"))

parent := "/sdcard/Download/_LaptopTransfers"
Check("Test 22: ValidateRemoteChildPath accepts direct file", ValidateRemoteChildPath(parent . "/FinanceBook.xlsx", parent))
Check("Test 23: ValidateRemoteChildPath accepts quotes and ampersand", ValidateRemoteChildPath(parent . "/R&D's File.xlsx", parent))
Check("Test 24: ValidateRemoteChildPath rejects root path", !ValidateRemoteChildPath(parent, parent))
Check("Test 25: ValidateRemoteChildPath rejects trailing slash root", !ValidateRemoteChildPath(parent . "/", parent))
Check("Test 26: ValidateRemoteChildPath rejects nested path", !ValidateRemoteChildPath(parent . "/sub/file.xlsx", parent))
Check("Test 27: ValidateRemoteChildPath rejects dot", !ValidateRemoteChildPath(parent . "/.", parent))
Check("Test 28: ValidateRemoteChildPath rejects dot-dot", !ValidateRemoteChildPath(parent . "/..", parent))
Check("Test 29: ValidateRemoteChildPath rejects backslash", !ValidateRemoteChildPath(parent . "/a\\b", parent))
Check("Test 30: ValidateRemoteChildPath rejects newline", !ValidateRemoteChildPath(parent . "/a`nb", parent))
Check("Test 31: ValidateRemoteChildPath rejects other directory", !ValidateRemoteChildPath("/sdcard/DCIM/photo.jpg", parent))
Check("Test 32: ValidateRemoteChildPath rejects empty", !ValidateRemoteChildPath("", parent))

; -----------------------------------------------------------------------------
; REPORT OUTPUT
; -----------------------------------------------------------------------------
FileAppend("====================================================`n"
	. "WIRELESS SHARE HELPERS TEST REPORT`n"
	. "Total Tests Run: " . (passedCount + failedCount) . "`n"
	. "Passed: " . passedCount . "`n"
	. "Failed: " . failedCount . "`n"
	. "====================================================`n", "*")
ExitApp(failedCount = 0 ? 0 : 1)
