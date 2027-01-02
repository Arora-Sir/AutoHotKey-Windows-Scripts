# AutoHotKey Fleet: AI Handoff & Session Context

This document is the operational scratchpad for AI coding assistants working in this repository. It provides an immediate mental model of the fleet topology, verified runtime state, and development conventions without needing to parse the full 700-line ARCHITECTURE.md.

---

## 1. Project Purpose

Personal Windows 10 and 11 automation fleet providing global productivity hotkeys, screen-streaming optimizations (Sunshine and Moonlight), display topology auto-switching, Simple Sticky Notes auto-arrangement, DRM video streaming mode, Skills Vault protection, and wireless ADB file pushing to mobile devices. Orchestrated by a single master startup script compiled into `AllScripts/StartupScript.exe`.

---

## 2. Fleet Topology

The fleet runs under AutoHotkey v2.0. Every script starts with `#Requires AutoHotkey v2.0`; the master binary compiles against `AutoHotkey\v2\AutoHotkey64.exe` (see `build_startup_exe.ps1`). The v1->v2 migration is complete and merged: see `Official Documentation/AHK-v1-to-v2-Migration-Notes.md` for every language-level gotcha found along the way.

| Process / Script | Role | Lifecycle | Key Invariants |
| :--- | :--- | :--- | :--- |
| `AllScripts/StartupScript.exe` | Master Orchestrator | Windows Task Scheduler logon task (30s delay) | Compiles from `StartupScript.ahk`. Owns the single master tray icon, global suspend toggle (`Win+ScrollLock`), and child process supervisor. |
| `AllScripts/BasicTasks.ahk` | Productivity Hotkeys | Child process managed by master | App launchers, tab navigation, clipboard utilities, DRM mode (Tray toggle), Skills Vault mode. |
| `AllScripts/WirelessShare.ahk` | Wireless Share to Phone / Tablet | Child process compiled as `WirelessShare.exe` | Dedicated system tray icon, single-click picker (`ShowDualOptionPrompt`), `.lnk` resolution, active-tab Explorer matching, folder confirmation card, live transfer card with `Cancel Transfer` pill, double-tap/re-entry `Already Transferring` guard, `g_ActiveTransferId` race protection, partial remote cleanup, and recursive transfers to S24 Ultra and Tab S10 Ultra. |
| `AllScripts/BackgroundAutomations.ahk` | Window Focus Watcher | Child process managed by master | Focus watcher for Org Safe Mode (locks personal skills when Claude is focused, unlocks when Antigravity is focused). |
| `AllScripts/SunshineDisplayWatchdog.ahk` | Streaming & Display Manager | Child process managed by master (pinned tray icon) | Controls display topologies (PC Screen Only, Tablet Only, Extend, Duplicate), hotkeys (`Win+Alt+P`, `Win+Alt+Shift+P`), instant mouse speed sync, Sunshine log/Tailscale monitoring, decoupled audio recording endpoint switching (Microphone Array vs Steam Streaming Microphone), hardware event recovery, and Simple Sticky Notes geometry. |
| `AllScripts/HotkeyHelp.ahk` | Hotkey Cheatsheet GUI | Child process managed by master | Two-column cheatsheet popup (`Win+F1`), caret suppression on focus (`user32\HideCaret`), Consolas s10 typography, and `#ECECEC` contrast dark theme. |
| `AutoHotkey Companion Files/WindowSpy.ahk` | Window Inspection Tool | Standalone diagnostic tool | Active window inspector (`Win+Ctrl+Alt+W`), stripped `WS_EX_CLIENTEDGE` (`-E0x200`) border boxes in dark mode, and `#ECECEC` text contrast. |
| `AllScripts/SharedHelpers.ahk` | Shared Function Library | Included by children (`Persistent()` call for its own standalone tray item) | HUD badges (`ShowBottomRightBadge`), dual option popup (`ShowDualOptionPrompt`), keyed dark action cards (`ShowActionCard`), shortcut resolution (`ResolveShortcutTarget`), bounded folder summary (`GetSelectionSummary`), quoting/remote-path helpers (`PsQuote`, `ShSingleQuote`, `ValidateRemoteChildPath`), named mutex (`AcquireNamedMutex`), debounce timers (`DebounceArmTimer`), atomic audio endpoint routing (`SetAudioRecordingDevice`), and tray manifest publishing. |
| `AllScripts/PowerShell/SendToDevice_Adb.ps1` | Wireless ADB Pusher | Spawned asynchronously by `WirelessShare.ahk` | Fast .NET socket probe (500ms), dual-IP failover (Tailscale to local Wi-Fi), `.lnk` shortcut resolution, Explorer-before-Desktop fallback, UTF-8 `-FilesFrom` transport, per-transfer wrapper folders (preserving original file `mtime` and metadata), empty-folder recreation (`Sync-EmptySubdirectories` + `test -d`), transfer logging (`AllScripts/Logs/WirelessShare.log`), `-MetaFile` / `-StatusFile` / `-CleanupRemotePath` safe partial cleanup, POSIX single-quote escaping, non-destructive duplicate auto-numbering, MediaStore indexing, and direct DocumentsUI folder viewing. |
| `AllScripts/PowerShell/apply_ssn_layout.ps1` | Sticky Notes Engine | Spawned on display changes | Uses native Win32 `OpenDesktop` and thread enumeration to lock Simple Sticky Notes into deterministic pixel columns. |
| `AllScripts/Tests/Test_SunshineWatchdog.ahk` | Automated Test Suite | Standalone test runner | Validates 48 test cases covering stream event parsing, process dormancy guards, uptime freshness, and Tailscale client reachability parsing with zero external network or process dependencies. |
| `AllScripts/Tests/Test_FastProcessExist.ahk` | Automated Test Suite | Standalone test runner | Validates `FastProcessExist` against a spawned `ping.exe` (detect, exact PID kill, relaunch, absent name, parity with the built-in call). |
| `AllScripts/Tests/Test_WirelessShare.ahk` | Automated Test Suite | Standalone test runner | Headless unit tests for `ResolveShortcutTarget`, `FormatByteSize`, bounded `GetSelectionSummary`, `PsQuote`, `ShSingleQuote`, and `ValidateRemoteChildPath` (33 assertions, zero ADB calls). |
| `AllScripts/Tests/Test_ClosePrograms.ahk` | Automated Test Suite | Standalone test runner | Checks the `Alt+F4` close dispatch with stand-ins (7 assertions, no hotkey registered, no key sent, no app closed). |

---

## 3. Current Runtime State

- **Fleet Health**: All 13 AHK and PowerShell background processes are verified live and stable with elevated integrity (`RunLevel Highest`) to hook elevated IDEs and consoles.
- **Master Tray Reflection**: Scripts publish custom menus via `PublishTrayMenuManifest`. `StartupScript.ahk` reflects them under separate submenus.
- **Git Hook Quality Gate**: `.githooks/pre-commit` enforces private path/identity/numeric Tailscale CGNAT IP checks, blocks local-only files (`LocalPaths.ahk`, `PersonalKeywords.ahk`, `ssd_config.json`, `AllScripts/StartupScript.txt`, `*.local.ahk`, `AllScripts/LocalScripts/`, `.githooks/private-patterns.local`), supports an optional local CRLF-stripped case-insensitive denylist (`.githooks/private-patterns.local`), and runs dash linting via `scripts/clean_dashes.py`. `.github/workflows/no-local-path-leak.yml` backs up the generic path, IP, and local-only file checks on GitHub.
- **Developer Tooling**: `scripts/clean_dashes.py` scans for prohibited punctuation. `scripts/verify_github_ready.ps1` verifies `core.hooksPath`, syntax, test suite, added-line diff and untracked non-ignored file leak audits (including optional local denylist), and compilation before pushing.

---

## 4. Critical Engineering Invariants

1. **Explicit Include Prefix**: Always use `#Include %A_ScriptDir%\SharedHelpers.ahk`. Never use a bare `#Include SharedHelpers.ahk` (relative paths break if the working directory differs).
2. **Callback Parameter Counts Matter**: `OnMessage()` and `Menu.Add()` callbacks hang at the registration call itself (not at call time) if the handler has fewer parameters than the callback contract expects and no `*` catch-all: confirmed empirically across this fleet, see `Official Documentation/AHK-v1-to-v2-Migration-Notes.md` §18.16-18.17. A plain label can no longer be passed as a `SetTimer`/`OnMessage` target at all in v2: it must be a real function reference.
3. **Named Mutex Over Lock Files**: Cross-process exclusion must use `AcquireNamedMutex(name, timeoutMs)` so crashed processes do not leave stuck lock files on disk.
4. **Debounce Slow Operations**: Any operation taking over 100ms (such as `icacls` sweeps or ADB queries) must use the two-phase debounce pattern (`DebounceArmTimer` and `DebounceTryBeginCommit`) to keep the UI non-blocking.
5. **Punctuation Standards**: Zero em-dashes (`\u2014`), zero en-dashes (`\u2013`), zero double-hyphens (`--`) in comments or documentation. Always run `python scripts/clean_dashes.py --check` before committing.
6. **Editor Language Server Working Directory**: In `.vscode/settings.json`, maintain `AHK++.v2.workingDirectories: ["AllScripts"]` so editor language servers evaluate `%A_ScriptDir%` accurately rather than defaulting to the workspace root.

---

## 5. Where to Start Reading

1. For hotkeys and user-facing shortcuts: read `AllScripts/BasicTasks.ahk`.
2. For shared utility functions and badge HUD: read `AllScripts/SharedHelpers.ahk`.
3. For master process supervisor and tray menu: read `AllScripts/StartupScript.ahk`.
4. For deep architecture rationale: read `ARCHITECTURE.md`.

---

## 6. Common Development Commands

```powershell
# Recompile master binary and restart the entire fleet seamlessly
.\build_startup_exe.ps1 -Relaunch

# Reload all child scripts without recompiling StartupScript.exe
Press Win+Ctrl+Alt+R (or Master Tray -> Reload All)

# Check staged files for punctuation and formatting violations
python scripts/clean_dashes.py --check

# Auto-repair dash violations across staged files
python scripts/clean_dashes.py --staged

# Run Sunshine Watchdog automated test suite
"C:\Program Files\AutoHotkey\v2\AutoHotkey64.exe" AllScripts\Tests\Test_SunshineWatchdog.ahk

# Run full GitHub workflow pre-flight verification
pwsh -ExecutionPolicy Bypass -File scripts\verify_github_ready.ps1
```
