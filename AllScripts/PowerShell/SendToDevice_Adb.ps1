<#
.SYNOPSIS
    Resilient wireless file transfer engine to Android devices (S24 Ultra, Tab S10 Ultra) via ADB.

.DESCRIPTION
    Transfers files wirelessly to target Android devices with multi-layer resilience:
      1. Non-blocking 500ms TCP socket pre-check (eliminates native 21s adb freeze)
      2. Dual-IP failover: Tailscale WireGuard IP -> Local Wi-Fi LAN IP
      3. Dynamic IP lookup from Sefirah database if static LAN IP changed
      4. Non-destructive duplicate auto-numbering (file.ext -> file (1).ext)
      5. O(1) in-memory collision detection for multi-file batches
      6. URI-encoded Android MediaScanner broadcast (space and symbol safe)
      7. Sefirah GUI failover if wireless debugging is completely offline

.PARAMETER Target
    Target device identifier: "phone", "s24", "s24_ultra", "tablet", "tab", or "tab_s10".

.PARAMETER TailscaleIp
    Optional override for target device Tailscale IP:port.

.PARAMETER LanIp
    Optional override for target device Local Wi-Fi LAN IP:port.

.PARAMETER AdbPath
    Optional override path to adb.exe binary.

.PARAMETER Files
    One or more file paths to transfer. If omitted, files are resolved from active Explorer window or clipboard.
#>

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("phone", "s24", "s24_ultra", "tablet", "tab", "tab_s10")]
    [string]$Target,

    [Parameter(Mandatory = $false)]
    [string]$TailscaleIp = "",

    [Parameter(Mandatory = $false)]
    [string]$LanIp = "",

    [Parameter(Mandatory = $false)]
    [string]$AdbPath = "",

    [Parameter(Mandatory = $false)]
    [switch]$OpenOnly,

    [Parameter(Mandatory = $false)]
    [string]$FilesFrom = "",

    [Parameter(Mandatory = $false)]
    [string]$MetaFile = "",

    [Parameter(Mandatory = $false)]
    [string]$StatusFile = "",

    [Parameter(Mandatory = $false)]
    [string]$TransferId = "",

    [Parameter(Mandatory = $false)]
    [string]$CleanupRemotePath = "",

    [Parameter(Mandatory = $false)]
    [string]$CleanupIp = "",

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Files
)

# Resolve ADB executable
$adbExe = $AdbPath
if (-not $adbExe -or -not (Test-Path $adbExe)) {
    $localPathsFile = Join-Path $PSScriptRoot "..\LocalPaths.ahk"
    if (Test-Path $localPathsFile) {
        $adbMatch = Select-String -Path $localPathsFile -Pattern 'PATH_ADB_EXE\s*:=\s*["'']([^"'']+)["'']'
        if ($adbMatch -and (Test-Path $adbMatch.Matches[0].Groups[1].Value)) {
            $adbExe = $adbMatch.Matches[0].Groups[1].Value
        }
    }
}
if (-not $adbExe -or -not (Test-Path $adbExe)) {
    $adbExe = "adb.exe"
}

# Helper to read a variable from LocalPaths.ahk if parameter is empty
function Get-LocalAhkVar {
    param([string]$VarName)
    $localPathsFile = Join-Path $PSScriptRoot "..\LocalPaths.ahk"
    if (Test-Path $localPathsFile) {
        $m = Select-String -Path $localPathsFile -Pattern "$VarName\s*:=\s*[`"']([^`"']+)[`"']"
        if ($m) { return $m.Matches[0].Groups[1].Value }
    }
    return ""
}

# Target Device Profile Setup
if ($Target -in @("phone", "s24", "s24_ultra")) {
    $targetName        = "S24 Ultra"
    $targetTailscaleIp = if ($TailscaleIp) { $TailscaleIp } else { Get-LocalAhkVar "ADB_PHONE_TAILSCALE_IP" }
    $targetLanIp       = if ($LanIp) { $LanIp } else { Get-LocalAhkVar "ADB_PHONE_LAN_IP" }
    $sefirahDeviceKey  = "S24_Ultra"
} else {
    $targetName        = "Tab S10 Ultra"
    $targetTailscaleIp = if ($TailscaleIp) { $TailscaleIp } else { Get-LocalAhkVar "ADB_TABLET_TAILSCALE_IP" }
    $targetLanIp       = if ($LanIp) { $LanIp } else { Get-LocalAhkVar "ADB_TABLET_LAN_IP" }
    $sefirahDeviceKey  = "Tab S10 Ultra"
}

# Fallback to generic Sefirah / Sunshine targets if specific variables are not set
if (-not $targetTailscaleIp -and $Target -notin @("phone", "s24", "s24_ultra")) {
    $targetTailscaleIp = Get-LocalAhkVar "SUNSHINE_TABLET_TAILSCALE_IP"
    if ($targetTailscaleIp -and $targetTailscaleIp -notmatch ":\d+$") {
        $targetTailscaleIp = "${targetTailscaleIp}:5555"
    }
}

$destFolder = "/sdcard/Download/_LaptopTransfers"

# Writes UTF-8 without BOM so Windows PowerShell 5.1 output parses cleanly in AHK v2.
function Write-Utf8NoBom {
    param([string]$Path, [string]$Content)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Invoke-MediaIndex {
    param(
        [string]$RemoteDir,
        [string[]]$FallbackFilePaths = @()
    )
    $safeDir = Format-PosixSingleQuote $RemoteDir
    # On Android 10+, scan_file on a directory recursively indexes contents (~1.3s vs ~17.8s for scan_volume).
    & $adbExe -s $activeIp shell "content call --method scan_file --uri content://media --arg '$safeDir'" 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        return
    }
    # Pre-Android 10 fallback when content call scan_file is unavailable.
    foreach ($fp in $FallbackFilePaths) {
        $escapedUri = [System.Uri]::EscapeUriString("file://$fp")
        $safeUri = Format-PosixSingleQuote $escapedUri
        & $adbExe -s $activeIp shell "am broadcast -a android.intent.action.MEDIA_SCANNER_SCAN_FILE -d '$safeUri'" 2>&1 | Out-Null
    }
    if ($FallbackFilePaths.Count -eq 0) {
        & $adbExe -s $activeIp shell "content call --method scan_volume --uri content://media --arg external_primary" 2>&1 | Out-Null
    }
}

function Write-ShareLog {
    param([string]$Message)
    try {
        $logDir = Join-Path (Split-Path -Parent $PSScriptRoot) "Logs"
        if (-not (Test-Path -LiteralPath $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
        $logPath = Join-Path $logDir "WirelessShare.log"
        $stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff")
        Add-Content -LiteralPath $logPath -Value "$stamp [$targetName] $Message" -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

function Sync-EmptySubdirectories {
    param(
        [string]$LocalDir,
        [string]$RemoteDir
    )
    $allDirs = @(Get-ChildItem -LiteralPath $LocalDir -Directory -Recurse -Force -ErrorAction SilentlyContinue)
    $leafEmptyDirs = @()
    foreach ($d in $allDirs) {
        $children = @(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue)
        if ($children.Count -eq 0) {
            $leafEmptyDirs += $d.FullName
        }
    }

    $targets = @()
    if ($leafEmptyDirs.Count -eq 0) {
        $targets += $RemoteDir
    } else {
        $rootTrim = $LocalDir.TrimEnd('\')
        foreach ($leaf in $leafEmptyDirs) {
            $rel = $leaf.Substring($rootTrim.Length).TrimStart('\').Replace('\', '/')
            if ($rel -ne "") {
                $targets += "$RemoteDir/$rel"
            }
        }
    }

    $batchSize = 50
    for ($i = 0; $i -lt $targets.Count; $i += $batchSize) {
        $end = [Math]::Min($i + $batchSize - 1, $targets.Count - 1)
        $quotedArgs = @()
        for ($j = $i; $j -le $end; $j++) {
            $quotedArgs += ("'" + (Format-PosixSingleQuote $targets[$j]) + "'")
        }
        $cmd = "mkdir -p " + ($quotedArgs -join " ")
        & $adbExe -s $activeIp shell $cmd 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            return $false
        }
    }
    return $true
}

function Test-RemoteDirectoryExists {
    param([string]$RemoteDir)
    $quoted = Format-PosixSingleQuote $RemoteDir
    & $adbExe -s $activeIp shell "test -d '$quoted'" 2>&1 | Out-Null
    return ($LASTEXITCODE -eq 0)
}

function Exit-WithStatus {
    param([int]$Code)
    if ($StatusFile) {
        try { Write-Utf8NoBom -Path $StatusFile -Content $Code.ToString() } catch {}
    }
    exit $Code
}

# Escapes a string for insertion inside POSIX sh single quotes ('...').
function Format-PosixSingleQuote {
    param([string]$Value)
    return $Value.Replace("'", "'\''")
}

# Ensures remotePath is exactly one safe direct child under parentDir.
function Test-ValidRemoteChildPath {
    param([string]$RemotePath, [string]$ParentDir)
    $cleanParent = $ParentDir.TrimEnd('/')
    if ([string]::IsNullOrEmpty($RemotePath) -or [string]::IsNullOrEmpty($cleanParent)) { return $false }
    if ($RemotePath -match '[\r\n\t\x00-\x1F]') { return $false }
    $prefix = "$cleanParent/"
    if (-not $RemotePath.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $false }
    $leaf = $RemotePath.Substring($prefix.Length)
    return ($leaf -ne "" -and $leaf -ne "." -and $leaf -ne ".." -and $leaf -notmatch '[/\\]')
}

# Resolves .lnk shortcuts up to MaxDepth hops to avoid cycles. Non-.lnk paths pass through.
function Resolve-ShellShortcut {
    param([string]$Path, [int]$MaxDepth = 5)
    $clean = $Path.Trim('"').Trim("'")
    if ([string]::IsNullOrWhiteSpace($clean)) {
        return [PSCustomObject]@{ Ok = $false; Path = ""; WasShortcut = $false; OriginalPath = $Path; Reason = "missing_target" }
    }

    $current = $clean
    $wasShortcut = $false
    $visited = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $wsh = $null
    $hops = 0

    while ($true) {
        $ext = [System.IO.Path]::GetExtension($current)
        if ($ext -notmatch '^\.lnk$') {
            if (Test-Path -LiteralPath $current) {
                return [PSCustomObject]@{ Ok = $true; Path = $current; WasShortcut = $wasShortcut; OriginalPath = $clean; Reason = "" }
            }
            return [PSCustomObject]@{ Ok = $false; Path = ""; WasShortcut = $wasShortcut; OriginalPath = $clean; Reason = "missing_target" }
        }

        $wasShortcut = $true
        if ($visited.Contains($current) -or $hops -ge $MaxDepth) {
            return [PSCustomObject]@{ Ok = $false; Path = ""; WasShortcut = $true; OriginalPath = $clean; Reason = "cycle" }
        }
        if (-not (Test-Path -LiteralPath $current)) {
            return [PSCustomObject]@{ Ok = $false; Path = ""; WasShortcut = $true; OriginalPath = $clean; Reason = "missing_target" }
        }

        [void]$visited.Add($current)
        try {
            if ($null -eq $wsh) { $wsh = New-Object -ComObject WScript.Shell }
            $shortcut = $wsh.CreateShortcut($current)
            $nextTarget = $shortcut.TargetPath.Trim().Trim('"')
        } catch {
            return [PSCustomObject]@{ Ok = $false; Path = ""; WasShortcut = $true; OriginalPath = $clean; Reason = "error" }
        }

        if ([string]::IsNullOrWhiteSpace($nextTarget)) {
            return [PSCustomObject]@{ Ok = $false; Path = ""; WasShortcut = $true; OriginalPath = $clean; Reason = "missing_target" }
        }
        $current = $nextTarget
        $hops++
    }
}

function Show-ToastNotification {
    param([string]$Title, [string]$Message)
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null

        $escapedTitle = [System.Security.SecurityElement]::Escape($Title)
        $escapedMsg   = [System.Security.SecurityElement]::Escape($Message)

        $template = @"
<toast>
    <visual>
        <binding template="ToastGeneric">
            <text>$escapedTitle</text>
            <text>$escapedMsg</text>
        </binding>
    </visual>
</toast>
"@
        $xml = [Windows.Data.Xml.Dom.XmlDocument]::new()
        $xml.LoadXml($template)
        $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier("Wireless Share ($targetName)").Show($toast)
    } catch {
        # Fallback to Tray Notification if WinRT Toast is unavailable
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $notify = New-Object System.Windows.Forms.NotifyIcon
            $notify.Icon = [System.Drawing.SystemIcons]::Information
            $notify.BalloonTipTitle = $Title
            $notify.BalloonTipText = $Message
            $notify.Visible = $True
            $notify.ShowBalloonTip(3000)
        } catch {}
    }
}

function Test-TcpPortFast {
    param(
        [string]$HostAndPort,
        [int]$TimeoutMs = 500
    )
    try {
        $parts = $HostAndPort.Split(':')
        $hostName = $parts[0]
        $port = if ($parts.Length -gt 1) { [int]$parts[1] } else { 5555 }

        $tcp = [System.Net.Sockets.TcpClient]::new()
        $iar = $tcp.BeginConnect($hostName, $port, $null, $null)
        $wait = $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)
        if ($wait -and $tcp.Connected) {
            $tcp.EndConnect($iar)
            $tcp.Close()
            return $true
        }
        $tcp.Close()
        return $false
    } catch {
        return $false
    }
}

function Get-DynamicIpsFromSefirahDb {
    param([string]$DeviceNameMatch)
    $ipList = @()
    $dbPath = [System.IO.Path]::Combine($env:LOCALAPPDATA, 'Packages\shrimqy.Seki-PhoneLink_9yhjgvpvzzxz2\LocalState\sefirah.db')
    if (-not (Test-Path $dbPath)) { return $ipList }

    try {
        # Quick regex sweep over DB text to avoid SQLite assembly dependencies
        $content = [System.IO.File]::ReadAllText($dbPath)
        if ($content -match "(?s)$DeviceNameMatch.*?(\[\{.*?\}\])") {
            $jsonStr = $matches[1]
            $entries = $jsonStr | ConvertFrom-Json -ErrorAction SilentlyContinue
            foreach ($entry in $entries) {
                if ($entry.IsEnabled -and $entry.Address -match '^\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}$') {
                    $ipList += ($entry.Address + ":5555")
                }
            }
        }
    } catch {}
    return $ipList
}

function Get-SafeBaseName {
    param(
        [string]$Path,
        [bool]$IsContainer
    )
    $trimmed = $Path.TrimEnd('\')
    if ($IsContainer) {
        $name = [System.IO.Path]::GetFileName($trimmed)
        if ([string]::IsNullOrEmpty($name)) {
            $name = ($trimmed.TrimEnd(':') + "_Drive")
        }
    } else {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($trimmed)
        if ([string]::IsNullOrEmpty($name)) {
            $name = [System.IO.Path]::GetFileName($trimmed)
        }
    }
    # Strip leading dots so wrapper folders stay visible on Android, and sanitize illegal chars.
    $name = $name -replace '[\x00-\x1F/\\:*?"<>|]', '_'
    $name = $name.Trim().TrimStart('.').TrimEnd('.', ' ')
    if ([string]::IsNullOrEmpty($name)) {
        $name = "Transfer"
    }
    if ($name.Length -gt 100) {
        $name = $name.Substring(0, 100).TrimEnd('.', ' ')
    }
    return $name
}

function Get-UniqueDestinationFileName {
    param(
        [string]$BaseFileName,
        [System.Collections.Generic.HashSet[string]]$ExistingNamesSet,
        [switch]$IsDirectory
    )
    if ($IsDirectory) {
        $nameWithoutExt = $BaseFileName
        $ext = ""
    } else {
        $nameWithoutExt = [System.IO.Path]::GetFileNameWithoutExtension($BaseFileName)
        $ext = [System.IO.Path]::GetExtension($BaseFileName)
    }

    $prefix = $nameWithoutExt
    $startCounter = 1
    if ($nameWithoutExt -match '^(.*) \((\d+)\)$') {
        $prefix = $matches[1]
        $startCounter = [int]$matches[2] + 1
    }

    $candidate = $BaseFileName
    $counter = $startCounter
    while ($ExistingNamesSet.Contains($candidate)) {
        $candidate = "$prefix ($counter)$ext"
        $counter++
    }

    # Reserve candidate name in memory for multi-file batch protection
    [void]$ExistingNamesSet.Add($candidate)
    return $candidate
}

# Safe remote partial-file cleanup mode (invoked on transfer cancel)
if ($CleanupRemotePath) {
    if (-not (Test-ValidRemoteChildPath -RemotePath $CleanupRemotePath -ParentDir $destFolder)) {
        Exit-WithStatus 1
    }
    if (-not $CleanupIp -or $CleanupIp -notmatch '^\d{1,3}(\.\d{1,3}){3}(:\d{1,5})?$') {
        Exit-WithStatus 1
    }
    if (-not (Test-TcpPortFast $CleanupIp 500)) {
        Exit-WithStatus 0
    }
    & $adbExe connect $CleanupIp 2>&1 | Out-Null
    $cleanState = (& $adbExe -s $CleanupIp get-state 2>&1) -join ""
    if ($cleanState -notmatch "device") {
        Exit-WithStatus 1
    }
    $quotedRemote = Format-PosixSingleQuote $CleanupRemotePath
    & $adbExe -s $CleanupIp shell "rm -rf '$quotedRemote'" 2>&1 | Out-Null
    Exit-WithStatus $LASTEXITCODE
}

# 1. Resolve Files to Transfer (with .lnk shortcut dereferencing and deduplication)
$transferFiles = @()
$seenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$skippedShortcuts = @()

function Add-ResolvedCandidate {
    param([string]$CandidatePath)
    $res = Resolve-ShellShortcut -Path $CandidatePath
    if ($res.Ok) {
        if ($seenPaths.Add($res.Path)) {
            $script:transferFiles += $res.Path
        }
    } elseif ($res.WasShortcut) {
        $script:skippedShortcuts += $res.OriginalPath
    }
}

if ($FilesFrom -and (Test-Path -LiteralPath $FilesFrom)) {
    $lines = [System.IO.File]::ReadAllLines($FilesFrom, [System.Text.Encoding]::UTF8)
    foreach ($line in $lines) {
        $trimmedLine = $line.Trim()
        if ($trimmedLine -ne "") {
            Add-ResolvedCandidate $trimmedLine
        }
    }
} elseif ($Files -and $Files.Count -gt 0) {
    foreach ($f in $Files) {
        Add-ResolvedCandidate $f
    }
}

# If no files passed as arguments, check Explorer windows first, then Desktop, then Clipboard
if (-not $OpenOnly -and $transferFiles.Count -eq 0 -and $skippedShortcuts.Count -eq 0) {
    try {
        $shell = New-Object -ComObject Shell.Application
        # 1. Check Explorer windows first so a stale Desktop selection never wins
        foreach ($window in $shell.Windows()) {
            try {
                if ($window.HWND -and $window.Document -and $window.Document.SelectedItems()) {
                    foreach ($item in $window.Document.SelectedItems()) {
                        Add-ResolvedCandidate $item.Path
                    }
                    if ($transferFiles.Count -gt 0 -or $skippedShortcuts.Count -gt 0) { break }
                }
            } catch {}
        }

        # 2. If Explorer has no selection, fall back to Desktop selection
        if ($transferFiles.Count -eq 0 -and $skippedShortcuts.Count -eq 0) {
            try {
                $desktopWin = $shell.Windows().FindWindowSW(0, 0, 8, 0, 1)
                if ($desktopWin -and $desktopWin.Document -and $desktopWin.Document.SelectedItems()) {
                    foreach ($item in $desktopWin.Document.SelectedItems()) {
                        Add-ResolvedCandidate $item.Path
                    }
                }
            } catch {}
        }
    } catch {}
}

# If still empty, check clipboard for file paths
if (-not $OpenOnly -and $transferFiles.Count -eq 0 -and $skippedShortcuts.Count -eq 0) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        if ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
            foreach ($drop in [System.Windows.Forms.Clipboard]::GetFileDropList()) {
                Add-ResolvedCandidate $drop
            }
        } elseif ([System.Windows.Forms.Clipboard]::ContainsText()) {
            $text = [System.Windows.Forms.Clipboard]::GetText().Trim()
            if ($text -ne "") {
                Add-ResolvedCandidate $text
            }
        }
    } catch {}
}

if (-not $OpenOnly -and $transferFiles.Count -eq 0) {
    if ($skippedShortcuts.Count -gt 0) {
        $firstBroken = [System.IO.Path]::GetFileName($skippedShortcuts[0])
        Show-ToastNotification "Shortcut Target Missing" "Skipped broken shortcut ($firstBroken). Nothing sent to $targetName."
    } else {
        Show-ToastNotification "No Files Selected" "Please select a file in Explorer or copy a file to send to $targetName."
    }
    Exit-WithStatus 1
}

if (-not $OpenOnly -and $skippedShortcuts.Count -gt 0) {
    Show-ToastNotification "Skipped Broken Shortcuts" "Skipped $($skippedShortcuts.Count) shortcut(s) with missing target."
}

# 2. Dual-IP Reachability Probe (Fast 500ms Socket Checks)
$activeIp = $null
$routeType = ""

# Step 2A: Probe Tailscale IP
if (Test-TcpPortFast $targetTailscaleIp 500) {
    $activeIp = $targetTailscaleIp
    $routeType = "Tailscale ADB"
}

# Step 2B: Fallback to Local Wi-Fi LAN IP
if (-not $activeIp -and (Test-TcpPortFast $targetLanIp 500)) {
    $activeIp = $targetLanIp
    $routeType = "Local Wi-Fi ADB"
}

# Step 2C: Fallback to Dynamic IP from Sefirah DB if static IP shifted
if (-not $activeIp) {
    $dbIps = Get-DynamicIpsFromSefirahDb $sefirahDeviceKey
    foreach ($candIp in $dbIps) {
        if ($candIp -ne $targetTailscaleIp -and $candIp -ne $targetLanIp) {
            if (Test-TcpPortFast $candIp 500) {
                $activeIp = $candIp
                $routeType = "Local Wi-Fi ADB (Dynamic)"
                break
            }
        }
    }
}

# Step 2D: Fallback if all ADB sockets are offline (Wireless Debugging disabled)
if (-not $activeIp) {
    # Launch Sefirah app so user can share via GUI
    try {
        Start-Process "explorer.exe" -ArgumentList "shell:AppsFolder\shrimqy.Seki-PhoneLink_9yhjgvpvzzxz2!App"
    } catch {}
    Show-ToastNotification "$targetName ADB Offline" "Wireless debugging offline. Opened Sefirah app to share manually."
    Exit-WithStatus 1
}

# 3. Connect ADB and Prepare Destination Directory
& $adbExe connect $activeIp 2>&1 | Out-Null
$state = (& $adbExe -s $activeIp get-state 2>&1) -join ""
if ($state -notmatch "device") {
    Show-ToastNotification "$targetName Connection Stalled" "Socket responded but ADB state is '$state'. Check device screen."
    Exit-WithStatus 1
}

$destQuoted = Format-PosixSingleQuote $destFolder
& $adbExe -s $activeIp shell "mkdir -p '$destQuoted'" 2>&1 | Out-Null

if ($OpenOnly) {
    # Wake up device screen if idle
    & $adbExe -s $activeIp shell input keyevent KEYCODE_WAKEUP 2>&1 | Out-Null
    # Open _LaptopTransfers folder directly on device screen via system file browser
    $intentCmd = "am start -n com.google.android.documentsui/com.android.documentsui.files.FilesActivity -d 'content://com.android.externalstorage.documents/document/primary%3ADownload%2F_LaptopTransfers'"
    $out = & $adbExe -s $activeIp shell $intentCmd 2>&1
    if ($LASTEXITCODE -ne 0 -or $out -match "Error") {
        # Fallback to directory VIEW intent
        & $adbExe -s $activeIp shell "am start -a android.intent.action.VIEW -d 'content://com.android.externalstorage.documents/document/primary%3ADownload%2F_LaptopTransfers' -t 'vnd.android.document/directory'" 2>&1 | Out-Null
    }
    Exit-WithStatus 0
}

# 4. Populate In-Memory HashSet for O(1) Non-Destructive Duplicate Detection
$existingSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$rawFileList = & $adbExe -s $activeIp shell "ls -1 '$destQuoted'" 2>$null
$lsSucceeded = ($LASTEXITCODE -eq 0)
if ($lsSucceeded -and $rawFileList) {
    foreach ($line in $rawFileList) {
        $trimmed = $line.Trim()
        if ($trimmed -ne "") {
            [void]$existingSet.Add($trimmed)
        }
    }
}

# 5. Transfer Items Inside a Fresh Per-Transfer Folder (Preserves Original File Metadata & mtime)
# Single file -> _LaptopTransfers/<BaseName>/<file.ext>
# Single folder -> _LaptopTransfers/<FolderName>/ (pushed directly, no double-nesting)
# Multi-item batch -> _LaptopTransfers/<FirstBaseName> (+N more)/...
$successCount = 0
$transferredNames = @()
$isSingleFolder = ($transferFiles.Count -eq 1 -and (Test-Path -LiteralPath $transferFiles[0] -PathType Container))

$firstIsContainer = Test-Path -LiteralPath $transferFiles[0] -PathType Container
$firstBase = Get-SafeBaseName -Path $transferFiles[0] -IsContainer $firstIsContainer
if ($transferFiles.Count -eq 1) {
    $desiredWrapper = $firstBase
} else {
    $extraCount = $transferFiles.Count - 1
    $desiredWrapper = "$firstBase (+$extraCount more)"
}

$wrapperName = Get-UniqueDestinationFileName -BaseFileName $desiredWrapper -ExistingNamesSet $existingSet -IsDirectory
$wrapperPath = "$destFolder/$wrapperName"
$safeWrapper = Format-PosixSingleQuote $wrapperPath

# Record the wrapper folder in MetaFile so cancel removes both partial content and wrapper folder.
if ($MetaFile -and $lsSucceeded -and (Test-ValidRemoteChildPath -RemotePath $wrapperPath -ParentDir $destFolder)) {
    try { Write-Utf8NoBom -Path $MetaFile -Content "$TransferId|$activeIp|$wrapperPath" } catch {}
}

if ($isSingleFolder) {
    # Do not pre-mkdir for a single folder, or adb push would nest it one level deeper.
    $pushOut = (& $adbExe -s $activeIp push "$($transferFiles[0])" "$wrapperPath" 2>&1) -join " | "
    $pushExit = $LASTEXITCODE
    if ($pushExit -eq 0) {
        # adb push skips empty folders and exits 0, so recreate empty leaf folders and verify existence.
        $dirsOk = Sync-EmptySubdirectories -LocalDir $transferFiles[0] -RemoteDir $wrapperPath
        if ($dirsOk -and (Test-RemoteDirectoryExists -RemoteDir $wrapperPath)) {
            $successCount = 1
            $transferredNames += $wrapperName
            Invoke-MediaIndex -RemoteDir $wrapperPath
            Write-ShareLog "OK single-folder '$wrapperName' via $routeType ($pushOut)"
        } else {
            Write-ShareLog "FAIL single-folder '$wrapperName' dirsOk=$dirsOk push='$pushOut'"
        }
    } else {
        Write-ShareLog "FAIL single-folder '$wrapperName' exit=$pushExit push='$pushOut'"
    }
} else {
    & $adbExe -s $activeIp shell "mkdir -p '$safeWrapper'" 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) {
        if ($MetaFile -and (Test-Path -LiteralPath $MetaFile)) {
            try { Remove-Item -LiteralPath $MetaFile -Force -ErrorAction SilentlyContinue } catch {}
        }
        Write-ShareLog "FAIL mkdir wrapper '$wrapperName' via $routeType"
        Show-ToastNotification "Transfer Failed" "Failed creating transfer folder on $targetName."
        Exit-WithStatus 1
    }

    $innerExistingSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $pushedFileRemotePaths = @()
    $pushedAnyFolder = $false

    foreach ($file in $transferFiles) {
        $isDir = Test-Path -LiteralPath $file -PathType Container
        $trimmedFile = $file.TrimEnd('\')
        $innerBase = [System.IO.Path]::GetFileName($trimmedFile)
        if ([string]::IsNullOrEmpty($innerBase)) {
            $innerBase = ($trimmedFile.TrimEnd(':') + "_Drive")
        }
        $uniqueInnerName = Get-UniqueDestinationFileName -BaseFileName $innerBase -ExistingNamesSet $innerExistingSet -IsDirectory:$isDir
        $destItemPath = "$wrapperPath/$uniqueInnerName"

        $pushOut = (& $adbExe -s $activeIp push "$file" "$destItemPath" 2>&1) -join " | "
        if ($LASTEXITCODE -eq 0) {
            if ($isDir) {
                $dirsOk = Sync-EmptySubdirectories -LocalDir $file -RemoteDir $destItemPath
                if ($dirsOk -and (Test-RemoteDirectoryExists -RemoteDir $destItemPath)) {
                    $successCount++
                    $transferredNames += $uniqueInnerName
                    $pushedAnyFolder = $true
                    Write-ShareLog "OK batch-folder '$wrapperName/$uniqueInnerName' via $routeType ($pushOut)"
                } else {
                    Write-ShareLog "FAIL batch-folder '$wrapperName/$uniqueInnerName' dirsOk=$dirsOk push='$pushOut'"
                }
            } else {
                $successCount++
                $transferredNames += $uniqueInnerName
                $pushedFileRemotePaths += $destItemPath
                Write-ShareLog "OK file '$wrapperName/$uniqueInnerName' via $routeType"
            }
        } else {
            Write-ShareLog "FAIL item '$wrapperName/$uniqueInnerName' exit=$LASTEXITCODE push='$pushOut'"
        }
    }

    if ($successCount -gt 0) {
        $fallbackList = if ($pushedAnyFolder) { @() } else { $pushedFileRemotePaths }
        Invoke-MediaIndex -RemoteDir $wrapperPath -FallbackFilePaths $fallbackList
    }

    # Remove empty wrapper folder if every push inside it failed.
    if ($successCount -eq 0 -and $lsSucceeded -and (Test-ValidRemoteChildPath -RemotePath $wrapperPath -ParentDir $destFolder)) {
        & $adbExe -s $activeIp shell "rm -rf '$safeWrapper'" 2>&1 | Out-Null
    }
}

# Clear meta after transfer finishes so nothing stale remains.
if ($MetaFile -and (Test-Path -LiteralPath $MetaFile)) {
    try { Remove-Item -LiteralPath $MetaFile -Force -ErrorAction SilentlyContinue } catch {}
}

# 6. User Feedback via Native Windows Toast
if ($successCount -eq 1 -and $isSingleFolder) {
    Show-ToastNotification "Sent to $targetName ($routeType)" "$wrapperName/ -> Download/_LaptopTransfers"
    Exit-WithStatus 0
} elseif ($successCount -eq 1 -and $transferFiles.Count -eq 1) {
    Show-ToastNotification "Sent to $targetName ($routeType)" "$($transferredNames[0]) -> Download/_LaptopTransfers/$wrapperName/"
    Exit-WithStatus 0
} elseif ($successCount -gt 0) {
    $label = if ($successCount -eq $transferFiles.Count) { "$successCount items" } else { "$successCount/$($transferFiles.Count) items" }
    Show-ToastNotification "Sent to $targetName ($routeType)" "$label -> Download/_LaptopTransfers/$wrapperName/"
    Exit-WithStatus 0
} else {
    Show-ToastNotification "Transfer Failed" "Failed pushing payload to $targetName."
    Exit-WithStatus 1
}
