; Shows one bottom-right badge and exits, for callers outside the fleet such as build_startup_exe.ps1.
; Usage -> AutoHotkey64.exe show_badge.ahk "Headline" "Detail" [color] [milliseconds]
#Requires AutoHotkey v2.0
; Keep this short-lived helper out of the tray from its first moment.
#NoTrayIcon
#Include "..\AllScripts\SharedHelpers.ahk"

; Never let a newer badge wait on an older one, because a busy PC would turn that wait into a box.
#SingleInstance Off
; Disable the hotkeys that come with the include, because this process only shows a badge.
Suspend(true)

color := A_Args.Length > 2 ? A_Args[3] : "7A3B00"
displayMs := A_Args.Length > 3 ? Integer(A_Args[4]) : 8000
ShowBottomRightBadge(A_Args[1] "`n" A_Args[2], color, displayMs)
SetTimer(ExitApp, -(displayMs + 500))
