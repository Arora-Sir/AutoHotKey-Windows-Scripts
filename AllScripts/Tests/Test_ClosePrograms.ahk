#Requires AutoHotkey v2.0
#NoTrayIcon
#SingleInstance Off
#Warn All, StdOut

; =============================================================================
; AUTOMATED TEST SUITE: ALT+F4 CLOSE DISPATCH
; =============================================================================
; Cuts the close functions out of ClosePrograms.ahk and runs them in a child script with stand-ins for every window, key and process call.
; NOTE: No hotkey is registered, no key is sent and no app is closed.

source := FileRead(A_ScriptDir "\..\ClosePrograms.ahk", "UTF-8")
sandbox := A_Temp "\ahk_close_test_" DllCall("GetCurrentProcessId")
DirCreate(sandbox)

from := InStr(source, "`nCLoseCurrentlyActiveScreen()")
to := InStr(source, "`nCLoseAllPrograms()")
functions := SubStr(source, from, to - from)
for real, fake in Map("Run(", "FakeRun(", "WinGetID(", "FakeGetID(", "WinGetProcessName(", "FakeProcessName("
	, "WinActive(", "FakeActive(", "GetKeyState(", "FakeKeyState(", "Send(", "FakeSend(", "PostMessage(", "FakePost("
	, "WinMinimize(", "FakeMinimize(", "FileAppend(", "FakeAppend(")
	functions := RegExReplace(functions, "(?<![\w.])\Q" real "\E", fake)

stubs := '
(
#Requires AutoHotkey v2.0
#NoTrayIcon
#Warn All, StdOut
global calls := "", exeName := "", f4Down := false
FakeRun(cmd, *) {
	global calls
	calls .= "run:" cmd "|"
}
FakeGetID(*) => 1234
FakeProcessName(*) => exeName
FakeActive(*) => 1234
FakeKeyState(*) => f4Down
FakeSend(keys) {
	global calls
	calls .= "send:" keys "|"
}
FakePost(msg, wParam, *) {
	global calls
	calls .= "post:" msg "," wParam "|"
}
FakeMinimize(*) {
	global calls
	calls .= "minimize|"
}
FakeAppend(*) {
}
Probe(name, exe, physical) {
	global calls, exeName, f4Down
	calls := "", exeName := exe, f4Down := physical
	CLoseCurrentlyActiveScreen()
	FileAppend(name "``t" calls "``n", A_ScriptDir "\results.txt", "UTF-8")
}
Probe("chatgpt-injected", "ChatGPT.exe", false)
Probe("chatgpt-physical", "ChatGPT.exe", true)
Probe("other-physical", "notepad.exe", true)
Probe("other-injected", "notepad.exe", false)
Probe("outlook-injected", "olk.exe", false)
ExitApp(0)

)'
FileAppend(stubs "`n" functions, sandbox "\child.ahk", "UTF-8")
exitCode := RunWait('"' A_AhkPath '" /ErrorStdOut "' sandbox '\child.ahk"', sandbox, "Hide")

results := Map()
if FileExist(sandbox "\results.txt")
	Loop Parse, FileRead(sandbox "\results.txt", "UTF-8"), "`n", "`r"
		if (A_LoopField != "")
			results[StrSplit(A_LoopField, "`t")[1]] := StrSplit(A_LoopField, "`t")[2]

passed := 0
failed := 0
Check(name, ok, detail := "") {
	global passed, failed
	ok ? passed++ : failed++
	FileAppend((ok ? "[PASS] " : "[FAIL] ") name (ok ? "" : " (got: " detail ")") "`n", "*")
}
Got(name) => results.Has(name) ? results[name] : "nothing"

killChatGpt := "run:cmd.exe /c taskkill /F /IM ChatGPT.exe|"
Check("Child script ran", exitCode = 0 && results.Count = 5, "exit " exitCode ", " results.Count " results")
Check("ChatGPT is force closed for an injected press", Got("chatgpt-injected") = killChatGpt, Got("chatgpt-injected"))
Check("ChatGPT is force closed for a physical press", Got("chatgpt-physical") = killChatGpt, Got("chatgpt-physical"))
Check("A physical press on another app sends Alt+F4", Got("other-physical") = "send:!{F4}|", Got("other-physical"))
Check("An injected press on another app posts the close request without sending keys", Got("other-injected") = "post:274,61536|", Got("other-injected"))
Check("Outlook is minimized, not closed", Got("outlook-injected") = "minimize|", Got("outlook-injected"))

; A #HotIf condition that answers late lets the plain Alt+F4 reach the app, so the hotkey must have none.
condition := ""
Loop Parse, source, "`n", "`r" {
	if RegExMatch(A_LoopField, "i)^\s*#HotIf\b(.*)$", &match)
		condition := Trim(match[1])
	if RegExMatch(A_LoopField, "^\s*\$!F4::")
		break
}
Check("The Alt+F4 hotkey has no #HotIf condition", condition = "", condition)

try DirDelete(sandbox, true)
FileAppend("`nTotal Tests Run: " (passed + failed) "`nPassed: " passed "`nFailed: " failed "`n", "*")
ExitApp(failed ? 1 : 0)
