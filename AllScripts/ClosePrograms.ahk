#Requires AutoHotkey v2.0
; Suppress individual child tray icon so only StartupScript.ahk's master icon is visible.
#NoTrayIcon

; ^ for Ctrl, ! for Alt, # for Win, + for Shift
; ~ prefix to prevent blocking native (original) functionality of that key

; Alt+F4 -> Close currently active program
; Alt+Shift+F4 -> Close specific active program
; Alt+Ctrl+F4 -> Close All Programs

; Anydesk ChatGPT ChatGPTClassic CiscoWebx Claude Cortana Discord Filmora HotspotSheild IDM Opera MicrosoftTeams ResilioSync Skype SpeakType Stremio Telegram UnityHub uTorrent wps YTDownloader Zoom

SendMode("Input") ; Recommended for new scripts due to its superior speed and reliability.
SetWorkingDir(A_ScriptDir) ; Ensures a consistent starting directory.
#SingleInstance force ; Ensures that only the last executed instance of script is running
DetectHiddenWindows(true)
#Include %A_ScriptDir%\SharedHelpers.ahk ; Fleet control protocol and shared utilities

; Ensures that programs also gets killed from the background processes
CLoseCurrentlyActiveScreen()
{
    ; Skip the press when no window is active or the active window closes during the lookup
    try {
        Active_ID := WinGetID("A")
        Active_Process := WinGetProcessName("ahk_id " Active_ID)
    } catch TargetError {
        return
    }

    ; Record each press, so a force close that does not happen can be traced to a cause.
    try FileAppend(FormatTime(, "yyyy-MM-dd HH:mm:ss") " Alt+F4 on " Active_Process ", F4 physically down: " GetKeyState("F4", "P") "`n", A_ScriptDir "\Logs\ClosePrograms.log", "UTF-8")

    switch Active_Process
    {
        Case "AnyDesk.exe": Run("cmd.exe /c taskkill /F /IM AnyDesk.exe", , "Hide")
        Case "ChatGPT.exe", "chatgpt.exe": Run("cmd.exe /c taskkill /F /IM ChatGPT.exe", , "Hide")
        Case "ChatGPT Classic.exe", "chatgpt classic.exe": Run('cmd.exe /c taskkill /F /IM "ChatGPT Classic.exe"', , "Hide")
        Case "CiscoCollabHost.exe": Run("cmd.exe /c taskkill /F /IM Ciscowebexstart.exe & taskkill /F /IM CiscoCollabHost.exe & taskkill /F /IM webexmta.exe & taskkill /F /IM washost.exe & taskkill /F /IM atmgr.exe & taskkill /F /IM webex.exe", , "Hide")
        Case "ApplicationFrameHost.exe": ;Cortana
        {
            Run("cmd.exe /c taskkill /F /IM Cortana.exe", , "Hide")
            SendCloseTo(Active_ID)
        }
        Case "Claude.exe", "claude.exe": Run("cmd.exe /c taskkill /F /IM claude.exe", , "Hide")
        Case "Discord.exe": Run("cmd.exe /c taskkill /F /IM Discord.exe", , "Hide")
        Case "IDMan.exe": Run("cmd.exe /c taskkill /F /IM IDMan.exe", , "Hide")
        Case "Opera.exe": Run("cmd.exe /c taskkill /F /IM Opera.exe & taskkill /F /IM browser_assistant.exe", , "Hide")
        Case "Teams.exe": Run("cmd.exe /c taskkill /F /IM Teams.exe", , "Hide")
        Case "msteams.exe": Run("cmd.exe /c taskkill /F /IM msteams.exe", , "Hide")
        Case "Resilio Sync.exe", "ResilioSync.exe": Run('cmd.exe /c taskkill /F /IM "Resilio Sync.exe"', , "Hide")
        Case "SpeakType.exe", "speaktype.exe": Run("cmd.exe /c taskkill /F /IM SpeakType.exe", , "Hide")
        Case "stremio.exe": Run("cmd.exe /c taskkill /F /IM stremio.exe", , "Hide")
        Case "Skype.exe": Run("cmd.exe /c taskkill /F /IM Skype.exe", , "Hide")
        Case "Telegram.exe": Run("cmd.exe /c taskkill /F /IM Telegram.exe", , "Hide")
        Case "Unity Hub.exe": Run('cmd.exe /c taskkill /F /IM "Unity Hub.exe"', , "Hide")
        Case "uTorrent.exe": Run("cmd.exe /c taskkill /F /IM uTorrent.exe", , "Hide")
        Case "Wondershare Filmora X.exe":
        {
            Run("cmd.exe /c taskkill /F /IM WSHelper.exe", , "Hide")
            SendCloseTo(Active_ID)
        }
        Case "WhatsApp.Root.exe": Run("cmd.exe /c taskkill /F /IM WhatsApp.Root.exe", , "Hide")
        Case "wps.exe":
        {
            Run("cmd.exe /c taskkill /F /IM wpscenter.exe & taskkill /F /IM wpscloudsvr.exe", , "Hide")
            SendCloseTo(Active_ID)
        }
        Case "YTDownloader.exe": Run("cmd.exe /c taskkill /F /T /IM YTDownloader.exe", , "Hide")
        Case "Zoom.exe": Run("cmd.exe /c taskkill /F /IM zoom.exe", , "Hide")
        Case "hsscp.exe": Run("cmd.exe /c taskkill /F /IM hsscp.exe", , "Hide") ;HotSpot Sheild
        Case "olk.exe":
        {
            WinMinimize("ahk_id " Active_ID)
            return
        }
        Default: SendCloseTo(Active_ID)
    }
}

; Close the target only while it is still active, so it never closes another window
; NOTE: Send Alt+F4 only while F4 is physically down, because Send releases Alt and strands an injected one.
; NOTE: Otherwise post the close request that Alt+F4 itself makes, which touches no modifier key.
SendCloseTo(hwnd) {
    if !WinActive("ahk_id " hwnd)
        return
    if GetKeyState("F4", "P")
        Send("!{F4}")
    else
        try PostMessage(0x112, 0xF060, 0, , "ahk_id " hwnd) ; WM_SYSCOMMAND, SC_CLOSE
}

CLoseAllPrograms()
{
    DetectHiddenWindows(true)
    CLoseSpecificPrograms()
    DetectHiddenWindows(false)
    mylist := WinGetList(, , , "Program Manager")
    str := ""
    Loop mylist.Length {
        hwnd := mylist[A_Index]
        title := WinGetTitle("ahk_id " hwnd)
        if (title == "")
        {
            continue
        }
        if (WinGetProcessName("ahk_id " hwnd) = "olk.exe")
        {
            WinMinimize("ahk_id " hwnd)
            continue
        }
        ; msgbox % str
        str .= "HWND: " hwnd ", Title: " title "`n"
        try WinClose("ahk_id " hwnd)
    }
    ; msgbox % str
    return

    ; if (AppName = "AutoHotKey.exe")
    ; AppName := WinGetProcessName("ahk_id " this_id)
    ; if (AppName = "AutoHotkey.exe")
    ; {
    ;     MsgBox, [ Options, Title, Text, Timeout]
    ;     Continue
    ; }
    ; else if (AppName = "Zoom.exe")
    ; {
    ;     Run("cmd.exe /c taskkill /F /IM zoom.exe", , "Hide")
    ;     Continue
    ; }
}

CLoseSpecificPrograms()
{
    ; WinClose, ahk_exe stremio.exe
    if WinExist("ahk_exe WhatsApp.exe")
    {
        Run("cmd.exe /c taskkill /F /IM WhatsApp.exe", , "Hide")
        ; Run cmd.exe /c start WhatsApp.exe ,,Hide
    }

    if WinExist("ahk_exe WhatsApp.Root.exe")
    {
        Run("cmd.exe /c taskkill /F /IM WhatsApp.Root.exe", , "Hide")
    }

    if WinExist("ahk_exe ChatGPT.exe")
    {
        Run("cmd.exe /c taskkill /F /IM ChatGPT.exe", , "Hide")
    }

    if WinExist("ahk_exe YTDownloader.exe")
    {
        Run("cmd.exe /c taskkill /F /T /IM YTDownloader.exe", , "Hide")
    }

    if WinExist("ahk_exe IDMan.exe")
    {
        Run("cmd.exe /c taskkill /F /IM IDMan.exe", , "Hide")
    }

    if WinExist("ahk_exe stremio.exe")
    {
        Run("cmd.exe /c taskkill /F /IM stremio.exe", , "Hide")
    }

    if WinExist("ahk_exe SpeakType.exe") or WinExist("ahk_exe speaktype.exe")
    {
        Run("cmd.exe /c taskkill /F /IM SpeakType.exe", , "Hide")
    }

    if WinExist("ahk_exe uTorrent.exe") or WinExist("ahk_exe utorrentie.exe") or WinExist("ahk_exe utorrent.exe")
    {
        Run("cmd.exe /c taskkill /F /IM uTorrent.exe & taskkill /F /IM utorrentie.exe & taskkill /F /IM utorrent.exe", , "Hide")
    }

    if WinExist("ahk_exe wps.exe") or WinExist("ahk_exe wpscloudsvr.exe")
    {
        Run("cmd.exe /c taskkill /F /IM wpscenter.exe", , "Hide")
        Run("cmd.exe /c taskkill /F /IM wpscloudsvr.exe", , "Hide")
    }

    if WinExist("ahk_exe Teams.exe")
    {
        Run("cmd.exe /c taskkill /F /IM Teams.exe", , "Hide")
    }

    if WinExist("ahk_exe Zoom.exe")
    {
        Run("cmd.exe /c taskkill /F /IM zoom.exe", , "Hide")
    }

    ; if WinExist("ahk_class ZPPTMainFrmWndClassEx.exe")
    ; {
    ;     Run cmd.exe /c taskkill /F /IM zoom.exe ,,Hide
    ; }
    return
}

; Suspend hotkeys during startup key-release to prevent Alt+F4 misfiring
Suspend(true)
KeyWait("F4")
KeyWait("Alt")
Suspend(false)

isReady := false
SetTimer(InitDone, -300)

InitDone() {
    global isReady
    isReady := true
}

; Alt+F4 -> Close currently active program
; $!F4:: CLoseCurrentlyActiveScreen() ;{ <- Close Currently Active Screen
; v2: a multi-line hotkey body needs explicit braces now: v1 let the body implicitly extend to the next
; `return`/hotkey with no braces at all, but v2 fails to load that shape ("Hotkey or hotstring is missing
; its opening brace"), confirmed empirically down to the minimal case.
; NOTE: Keep this hotkey free of #HotIf, because a busy PC can answer a condition too late and let the plain Alt+F4 reach the app.
; NOTE: Injected presses, such as from a streaming host or a key remapper, come here too, so force closing works for them.
$!F4:: { ;{ <- Close Currently Active Screen
	if (!isReady)
		return
	CLoseCurrentlyActiveScreen()
	KeyWait("F4") ; Ignore key repeat so a held F4 closes one window only
}

; Alt+Shift+F4 -> Close specific active program
$!+F4:: CLoseSpecificPrograms() ;{ <- Close Specific Programs

; Alt+Ctr+F4 -> Close All Programs
$!^F4:: CLoseAllPrograms() ;{ <- Close All Programs
