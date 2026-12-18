param(
    [ValidateSet("launch", "upload", "download", "status", "shortcut", "merge", "bind-mgy", "quit")]
    [string]$Mode = "status",
    [switch]$NonInteractive,
    [int]$DelaySeconds = 0
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    [Console]::InputEncoding = [System.Text.Encoding]::UTF8
}
catch {
    # Ignore when launched without an attached console (e.g. headless remote launcher)
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$CloudRoot = $PSScriptRoot
$CloudDataDir = Join-Path $CloudRoot "data"
$CloudCliDataDir = Join-Path $CloudRoot "cli_data"
$CloudMetaPath = Join-Path $CloudRoot "sync_meta.json"
$LocalRoot = Join-Path $env:USERPROFILE ".gemini\antigravity"
$LocalCliRoot = Join-Path $env:USERPROFILE ".gemini\antigravity-cli"
$LocalMetaPath = Join-Path $LocalRoot "last_cloud_sync.json"
$BackupDriveD = [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.Name -eq "D:\" -and $_.IsReady -and $_.DriveType -eq [System.IO.DriveType]::Fixed } | Select-Object -First 1
if ($BackupDriveD) {
    $BackupRoot = "D:\AntigravitySyncBackups"
}
else {
    $BackupRoot = Join-Path $env:LOCALAPPDATA "AntigravitySyncBackups"
}
$MaxLocalBackups = 10
$ConflictRoot = Join-Path $BackupRoot "_conflicts"
$LocalConfigDir = Join-Path $env:USERPROFILE ".gemini\config"
$LocalRulesDir = Join-Path $LocalConfigDir "rules"
$CloudRulesDir = Join-Path $CloudRoot "rules"
$LocalProjectsDir = Join-Path $LocalConfigDir "projects"
$CloudProjectsDir = Join-Path $CloudRoot "projects"
$CloudSharedSkillsDir = Join-Path $CloudRoot "shared_skills"
$RemoteLauncherDir = Join-Path $env:LOCALAPPDATA "antigravity-sync"
$RemoteLaunchLogPath = Join-Path $RemoteLauncherDir "remote_launch.log"
$script:LastSyncConflicts = @()

$SyncDirs = @("conversations", "brain", "annotations", "chapter_titles")
$BrainExcludeDirs = @(".system_generated", "scratch", "browser_sandbox")
$SyncFiles = @(
    "conversation_summaries.db",
    "conversation_summaries.db-wal",
    "conversation_summaries.db-shm",
    "agyhub_summaries_proto.pb"
)

function Get-AntigravityExe {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA "Programs\antigravity\Antigravity.exe"),
        "C:\Program Files\Antigravity\Antigravity.exe"
    )
    foreach ($path in $candidates) {
        if (Test-Path $path) {
            return $path
        }
    }
    return $null
}

function Get-LocalizationScript {
    $candidates = @(
        (Join-Path $LocalRoot "scratch\antigravity2-cn\scripts\ensure_localized.js"),
        (Join-Path $CloudRoot "antigravity2-cn\scripts\ensure_localized.js")
    )
    foreach ($path in $candidates) {
        if (Test-Path $path) {
            return $path
        }
    }
    return $null
}

function Test-AntigravityLocalized {
    param([string]$ExePath)
    if ([string]::IsNullOrWhiteSpace($ExePath) -or (-not (Test-Path $ExePath))) {
        return $false
    }
    $asarPath = Join-Path (Split-Path -Path $ExePath -Parent) "resources\app.asar"
    if (-not (Test-Path $asarPath)) {
        return $false
    }
    try {
        $text = [System.IO.File]::ReadAllText($asarPath, [System.Text.Encoding]::UTF8)
        return $text.Contains("/* --- ANTIGRAVITY CHINESE LOCALIZATION START --- */")
    }
    catch {
        return $false
    }
}

function Invoke-EnsureLocalized {
    param([string]$ExeDir)

    $ensureScript = Get-LocalizationScript
    if (-not $ensureScript) {
        Write-Host "[汉化] 未检测到本地 antigravity2-cn 汉化包，跳过汉化自检。" -ForegroundColor DarkGray
        return
    }

    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if (-not $nodeCmd) {
        Write-Host "[汉化] 未检测到 Node.js 环境，跳过汉化自检。" -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "[汉化] 正在自检客户端中文汉化状态..." -ForegroundColor Cyan
    try {
        & $nodeCmd.Source $ensureScript --fix --install-dir $ExeDir
        if ($LASTEXITCODE -ne 0) {
            Write-Host "[汉化] 汉化自检返回状态码 $LASTEXITCODE，将继续正常启动客户端。" -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host "[汉化] 汉化自检执行异常 ($_) ，将继续正常启动客户端。" -ForegroundColor Yellow
    }
}

function Test-LocalTcpPort {
    param(
        [string]$HostName,
        [int]$Port,
        [int]$TimeoutMs = 250
    )
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $client.EndConnect($iar)
        return $true
    }
    catch {
        return $false
    }
    finally {
        if ($client) {
            $client.Close()
            $client.Dispose()
        }
    }
}

function ConvertFrom-ProxyAddress {
    param([string]$RawValue)
    if ([string]::IsNullOrWhiteSpace($RawValue)) {
        return $null
    }

    $candidates = @()
    $trimmed = $RawValue.Trim()
    if ($trimmed -match ";") {
        $parts = $trimmed -split ";"
        $httpsPart = $parts | Where-Object { $_ -imatch "^\s*https=" } | Select-Object -First 1
        $httpPart = $parts | Where-Object { $_ -imatch "^\s*http=" } | Select-Object -First 1
        if ($httpsPart) { $candidates += $httpsPart }
        if ($httpPart) { $candidates += $httpPart }
        $candidates += $parts
    }
    else {
        $candidates += $trimmed
    }

    foreach ($item in $candidates) {
        $entry = $item.Trim()
        if ([string]::IsNullOrWhiteSpace($entry)) {
            continue
        }
        $entry = $entry -replace "^(?i)(https?|socks5?|socks)://", ""
        $entry = $entry -replace "^(?i)(https?|socks5?|socks)=", ""
        $entry = $entry.TrimEnd("/")

        if ($entry -match "^\[([^\]]+)\]:(\d+)$") {
            $hostName = $Matches[1]
            $portText = $Matches[2]
        }
        elseif ($entry -match "^([^:]+):(\d+)$") {
            $hostName = $Matches[1]
            $portText = $Matches[2]
        }
        else {
            continue
        }

        $port = 0
        if ([int]::TryParse($portText, [ref]$port) -and $port -ge 1 -and $port -le 65535) {
            return @{
                Host = $hostName
                Port = $port
            }
        }
    }

    return $null
}

function Resolve-LocalProxy {
    # 1. Per-machine override via env var or %LOCALAPPDATA%\antigravity\proxy.txt
    $overrideRaw = $env:ANTIGRAVITY_PROXY
    if ([string]::IsNullOrWhiteSpace($overrideRaw)) {
        $overrideFile = Join-Path $env:LOCALAPPDATA "antigravity\proxy.txt"
        if (Test-Path $overrideFile) {
            $overrideRaw = Get-Content -Path $overrideFile -Encoding UTF8 -ErrorAction SilentlyContinue |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not $_.TrimStart().StartsWith("#") } |
                Select-Object -First 1
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($overrideRaw)) {
        $parsed = ConvertFrom-ProxyAddress -RawValue $overrideRaw
        if ($parsed -and (Test-LocalTcpPort -HostName $parsed.Host -Port $parsed.Port)) {
            return @{
                Host   = $parsed.Host
                Port   = $parsed.Port
                Source = "本机自定义配置"
            }
        }
    }

    # 2. Windows System Proxy (WinINET)
    try {
        $inet = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings" -ErrorAction SilentlyContinue
        if ($inet -and $inet.ProxyEnable -eq 1 -and -not [string]::IsNullOrWhiteSpace($inet.ProxyServer)) {
            $parsed = ConvertFrom-ProxyAddress -RawValue $inet.ProxyServer
            if ($parsed -and (Test-LocalTcpPort -HostName $parsed.Host -Port $parsed.Port)) {
                return @{
                    Host   = $parsed.Host
                    Port   = $parsed.Port
                    Source = "Windows 系统代理"
                }
            }
        }
    }
    catch {
        # Ignore registry read errors and fall through to default port check
    }

    # 3. Default local proxy port fallback (e.g. iKuuuVPN / Clash / Mihomo mixed port)
    if (Test-LocalTcpPort -HostName "127.0.0.1" -Port 7890) {
        return @{
            Host   = "127.0.0.1"
            Port   = 7890
            Source = "本地代理端口 (127.0.0.1:7890)"
        }
    }

    return $null
}

function Get-AntigravityProcessGroups {
    $mainProcs = @()
    $uiHelperProcs = @()
    $lsProcs = @()
    $sidecarProcs = @()
    $sidecarWrapperProcs = @()

    $hwndByPid = @{}
    try {
        foreach ($gp in @(Get-Process -Name "Antigravity" -ErrorAction SilentlyContinue)) {
            $hwndByPid[[int]$gp.Id] = $gp.MainWindowHandle
        }
    }
    catch {
        # Ignore process enumeration race
    }

    try {
        $cimProcs = @(Get-CimInstance Win32_Process -Filter "Name='Antigravity.exe' OR Name='language_server.exe' OR Name='cmd.exe'" -ErrorAction Stop)
        $wrapperPidSet = @{}
        foreach ($cp in $cimProcs) {
            if ($cp.Name -ieq "cmd.exe" -and $cp.CommandLine) {
                $cmd = [string]$cp.CommandLine
                if (($cmd -match 'agy-node\.cmd') -or ($cmd -match 'sidecar_sdk' -and $cmd -match 'antigravity')) {
                    $wrapperPidSet[[int]$cp.ProcessId] = $true
                    $sidecarWrapperProcs += [pscustomobject]@{
                        Id          = [int]$cp.ProcessId
                        ParentId    = [int]$cp.ParentProcessId
                        ProcessName = "cmd"
                        CommandLine = $cmd
                    }
                }
            }
        }

        foreach ($cp in $cimProcs) {
            if ($cp.Name -ieq "Antigravity.exe") {
                $pidInt = [int]$cp.ProcessId
                $ppidInt = [int]$cp.ParentProcessId
                $cmd = if ($cp.CommandLine) { [string]$cp.CommandLine } else { "" }
                $hwnd = if ($hwndByPid.ContainsKey($pidInt)) { $hwndByPid[$pidInt] } else { [IntPtr]::Zero }
                $item = [pscustomobject]@{
                    Id               = $pidInt
                    ParentId         = $ppidInt
                    ProcessName      = "Antigravity"
                    CommandLine      = $cmd
                    MainWindowHandle = $hwnd
                    HasVisibleWindow = ($hwnd -ne [IntPtr]::Zero)
                }

                if (($cmd -match 'sidecar_sdk') -or $wrapperPidSet.ContainsKey($ppidInt) -or ($cmd -match 'agy-node')) {
                    $sidecarProcs += $item
                }
                elseif ($cmd -match '--type=') {
                    $uiHelperProcs += $item
                }
                else {
                    $mainProcs += $item
                }
            }
            elseif ($cp.Name -ieq "language_server.exe") {
                $lsExe = if ($cp.ExecutablePath) { [string]$cp.ExecutablePath } else { "" }
                $lsCmd = if ($cp.CommandLine) { [string]$cp.CommandLine } else { "" }
                $exeOrCmd = "$lsExe $lsCmd"
                if ($exeOrCmd -match 'antigravity') {
                    $lsProcs += [pscustomobject]@{
                        Id               = [int]$cp.ProcessId
                        ParentId         = [int]$cp.ParentProcessId
                        ProcessName      = "language_server"
                        CommandLine      = $lsCmd
                        MainWindowHandle = [IntPtr]::Zero
                        HasVisibleWindow = $false
                    }
                }
            }
        }
    }
    catch {
        $mainProcs = @()
        $uiHelperProcs = @()
        $lsProcs = @()
        $sidecarProcs = @()
        $sidecarWrapperProcs = @()
        foreach ($p in @(Get-Process -ErrorAction SilentlyContinue)) {
            if ($p.ProcessName -eq "Antigravity") {
                $hwnd = $p.MainWindowHandle
                $mainProcs += [pscustomobject]@{
                    Id               = [int]$p.Id
                    ParentId         = 0
                    ProcessName      = "Antigravity"
                    CommandLine      = ""
                    MainWindowHandle = $hwnd
                    HasVisibleWindow = ($hwnd -ne [IntPtr]::Zero)
                }
            }
            elseif ($p.ProcessName -eq "language_server") {
                try {
                    if ($p.Path -and $p.Path -match "antigravity") {
                        $lsProcs += [pscustomobject]@{
                            Id               = [int]$p.Id
                            ParentId         = 0
                            ProcessName      = "language_server"
                            CommandLine      = ""
                            MainWindowHandle = [IntPtr]::Zero
                            HasVisibleWindow = $false
                        }
                    }
                }
                catch {
                    # Ignore access denied on protected process paths
                }
            }
        }
    }

    return @{
        MainProcs           = $mainProcs
        UiHelperProcs       = $uiHelperProcs
        LsProcs             = $lsProcs
        SidecarProcs        = $sidecarProcs
        SidecarWrapperProcs = $sidecarWrapperProcs
        AllTrackedCount     = ($mainProcs.Count + $uiHelperProcs.Count + $lsProcs.Count + $sidecarProcs.Count)
    }
}

function Read-TextTailShared {
    param(
        [string]$Path,
        [int]$MaxBytes = 32768
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or (-not (Test-Path -LiteralPath $Path))) {
        return $null
    }
    $fs = $null
    try {
        $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
        $len = $fs.Length
        $readLen = [int][Math]::Min($len, [long]$MaxBytes)
        if ($readLen -le 0) {
            return ""
        }
        $offset = $len - $readLen
        if ($offset -gt 0) {
            [void]$fs.Seek($offset, [System.IO.SeekOrigin]::Begin)
        }
        $buf = New-Object byte[] $readLen
        $totalRead = 0
        while ($totalRead -lt $readLen) {
            $n = $fs.Read($buf, $totalRead, ($readLen - $totalRead))
            if ($n -le 0) {
                break
            }
            $totalRead += $n
        }
        return [System.Text.Encoding]::UTF8.GetString($buf, 0, $totalRead)
    }
    catch {
        return $null
    }
    finally {
        if ($fs) {
            try { $fs.Dispose() } catch {}
        }
    }
}

function Test-AntigravityShutdownLogged {
    param(
        [string]$LaunchOutLog,
        [string]$ElectronMainLog,
        [datetime]$SinceLocal
    )

    if (-not [string]::IsNullOrWhiteSpace($LaunchOutLog) -and (Test-Path -LiteralPath $LaunchOutLog)) {
        try {
            $fi = Get-Item -LiteralPath $LaunchOutLog -ErrorAction SilentlyContinue
            if ($fi -and ($fi.LastWriteTime -ge $SinceLocal.AddSeconds(-5))) {
                $tail = Read-TextTailShared -Path $LaunchOutLog -MaxBytes 32768
                if ($tail) {
                    $lastEvent = $null
                    foreach ($line in ($tail -split "`r?`n")) {
                        if ($line -match 'Starting app \(|\[Auto-Restart\] Port changed') {
                            $lastEvent = "start"
                        }
                        elseif ($line -match 'Shutting down language server') {
                            $lastEvent = "shutdown"
                        }
                    }
                    if ($lastEvent -eq "shutdown") {
                        return $true
                    }
                }
            }
        }
        catch {
            # Fall through to main.log check
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($ElectronMainLog) -and (Test-Path -LiteralPath $ElectronMainLog)) {
        $mainTail = Read-TextTailShared -Path $ElectronMainLog -MaxBytes 65536
        if ($mainTail) {
            $lastMainEvent = $null
            $cutoff = $SinceLocal.AddSeconds(-2)
            $culture = [System.Globalization.CultureInfo]::InvariantCulture
            foreach ($line in ($mainTail -split "`r?`n")) {
                if ($line -match '^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
                    $dt = [datetime]::MinValue
                    if ([datetime]::TryParseExact($Matches[1], "yyyy-MM-dd HH:mm:ss", $culture, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
                        if ($dt -lt $cutoff) {
                            continue
                        }
                    }
                }
                if ($line -match 'Starting app \(|\[Auto-Restart\] Port changed') {
                    $lastMainEvent = "start"
                }
                elseif ($line -match 'Shutting down language server') {
                    $lastMainEvent = "shutdown"
                }
            }
            if ($lastMainEvent -eq "shutdown") {
                return $true
            }
        }
    }

    return $false
}

function Stop-ProcessTreeSafe {
    param([int]$ProcessId)
    if ($ProcessId -le 0) {
        return
    }
    try {
        & taskkill.exe /F /T /PID $ProcessId 2>$null | Out-Null
    }
    catch {
        # Fallback below
    }
    if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) {
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    }
}

function Stop-AntigravityBackgroundResidue {
    $groups = Get-AntigravityProcessGroups
    foreach ($lp in $groups.LsProcs) {
        Stop-ProcessTreeSafe -ProcessId $lp.Id
    }
    $afterLs = Get-AntigravityProcessGroups
    foreach ($wp in $afterLs.SidecarWrapperProcs) {
        Stop-ProcessTreeSafe -ProcessId $wp.Id
    }
    foreach ($sp in $afterLs.SidecarProcs) {
        Stop-Process -Id $sp.Id -Force -ErrorAction SilentlyContinue
    }
}

function Get-RunningAntigravityProcesses {
    $result = @()
    $procs = Get-Process -ErrorAction SilentlyContinue
    foreach ($p in $procs) {
        if ($p.ProcessName -eq "Antigravity") {
            $result += $p
        }
        elseif ($p.ProcessName -eq "language_server") {
            try {
                if ($p.Path -and $p.Path -match "antigravity") {
                    $result += $p
                }
            }
            catch {
                # Ignore access denied on protected process paths
            }
        }
    }
    return $result
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        return $null
    }
    try {
        $raw = Get-Content -Path $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $null
        }
        return ($raw | ConvertFrom-Json)
    }
    catch {
        Write-Warning "读取元数据失败 ($Path): $_"
        return $null
    }
}

function Write-JsonFile {
    param(
        [string]$Path,
        [hashtable]$Data
    )
    $parent = Split-Path -Path $Path -Parent
    if (-not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $json = $Data | ConvertTo-Json -Depth 4
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $utf8NoBom)
}

function Write-RemoteLaunchLog {
    param(
        [string]$Message,
        [string]$Level = "INFO"
    )
    if (-not $NonInteractive) {
        return
    }
    try {
        if (-not (Test-Path $RemoteLauncherDir)) {
            New-Item -ItemType Directory -Path $RemoteLauncherDir -Force | Out-Null
        }
        if (Test-Path $RemoteLaunchLogPath) {
            $fi = Get-Item -Path $RemoteLaunchLogPath -ErrorAction SilentlyContinue
            if ($fi -and $fi.Length -gt 2MB) {
                $oldLog = $RemoteLaunchLogPath + ".old"
                Move-Item -Path $RemoteLaunchLogPath -Destination $oldLog -Force -ErrorAction SilentlyContinue
            }
        }
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $line = "[$ts] [$Level] [PID:$PID] $Message`r`n"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::AppendAllText($RemoteLaunchLogPath, $line, $utf8NoBom)
    }
    catch {
        # Never interrupt sync flow due to log I/O failure
    }
}

function Invoke-MirrorDir {
    param(
        [string]$SourceDir,
        [string]$DestDir,
        [string[]]$ExcludeDirs = @()
    )
    if (-not (Test-Path $SourceDir)) {
        return
    }
    if (-not (Test-Path $DestDir)) {
        New-Item -ItemType Directory -Path $DestDir -Force | Out-Null
    }
    $rcArgs = @($SourceDir, $DestDir, "/MIR", "/COPY:DT", "/FFT", "/R:3", "/W:2", "/NFL", "/NDL", "/NJH", "/NJS", "/NP")
    if ($ExcludeDirs -and $ExcludeDirs.Count -gt 0) {
        $rcArgs += "/XD"
        $rcArgs += $ExcludeDirs
    }
    & robocopy @rcArgs | Out-Null
    $code = $LASTEXITCODE
    if ($code -ge 8) {
        throw "robocopy 同步目录失败 ($SourceDir -> $DestDir), 退出码: $code"
    }
}

function Get-FilteredFiles {
    param(
        [string]$RootDir,
        [string[]]$ExcludeDirNames = @()
    )
    if ([string]::IsNullOrWhiteSpace($RootDir) -or (-not (Test-Path -LiteralPath $RootDir))) {
        return @()
    }
    $excludeSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ex in $ExcludeDirNames) {
        if (-not [string]::IsNullOrWhiteSpace($ex)) {
            [void]$excludeSet.Add($ex)
        }
    }
    $results = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    $stack = [System.Collections.Generic.Stack[System.IO.DirectoryInfo]]::new()
    $stack.Push([System.IO.DirectoryInfo]::new($RootDir))

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            foreach ($sub in $dir.EnumerateDirectories()) {
                if (-not $excludeSet.Contains($sub.Name) -and -not ($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                    $stack.Push($sub)
                }
            }
        }
        catch {
            Write-Warning "遍历目录失败 ($($dir.FullName)): $_"
        }
        try {
            foreach ($f in $dir.EnumerateFiles()) {
                $results.Add($f)
            }
        }
        catch {
            Write-Warning "读取文件列表失败 ($($dir.FullName)): $_"
        }
    }
    return $results.ToArray()
}

function Save-FileToDiffBackup {
    param(
        [string]$SourceFile,
        [string]$BackupRootDir,
        [string]$RelativePath,
        [hashtable]$Stats
    )
    if ([string]::IsNullOrWhiteSpace($BackupRootDir) -or (-not (Test-Path -LiteralPath $SourceFile))) {
        return
    }
    $dst = Join-Path $BackupRootDir $RelativePath
    $parent = Split-Path -Path $dst -Parent
    if (-not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    Copy-Item -LiteralPath $SourceFile -Destination $dst -Force
    if ($Stats) {
        $Stats.Count++
        $Stats.Bytes += (Get-Item -LiteralPath $SourceFile).Length
    }
}

function Remove-OldLocalBackups {
    if (-not (Test-Path $BackupRoot)) {
        return
    }
    $allBackups = @(Get-ChildItem -Path $BackupRoot -Directory | Where-Object { $_.Name -ne "_conflicts" } | Sort-Object CreationTime -Descending)
    if ($allBackups.Count -gt $MaxLocalBackups) {
        $allBackups | Select-Object -Skip $MaxLocalBackups | ForEach-Object {
            Remove-Item -Path $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

$script:LastProgressLen = 0

function Set-SyncWindowTitle {
    param([string]$Title)
    try {
        $Host.UI.RawUI.WindowTitle = $Title
    }
    catch {
        # Ignore when host does not support window title updates
    }
}

function Format-ProgressBar {
    param(
        [double]$Percent,
        [int]$Width = 20
    )
    $clamped = [math]::Max(0.0, [math]::Min(100.0, $Percent))
    $filled = [int][math]::Floor(($clamped / 100.0) * $Width)
    $empty = $Width - $filled
    $fillChar = [string][char]0x2588
    $emptyChar = [string][char]0x2591
    return "[" + ($fillChar * $filled) + ($emptyChar * $empty) + "]"
}

function Get-ConsoleDisplayWidth {
    param([string]$Text)
    $w = 0
    foreach ($ch in $Text.ToCharArray()) {
        if ([int]$ch -gt 127) { $w += 2 } else { $w += 1 }
    }
    return $w
}

function Limit-ConsoleDisplayText {
    param(
        [string]$Text,
        [int]$MaxCols
    )
    $w = 0
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $cw = if ([int]$ch -gt 127) { 2 } else { 1 }
        if (($w + $cw) -gt $MaxCols) {
            break
        }
        [void]$sb.Append($ch)
        $w += $cw
    }
    return $sb.ToString()
}

function Write-ProgressLine {
    param(
        [string]$Text,
        [switch]$Final,
        [string]$Color = "Cyan"
    )
    $winWidth = 120
    try {
        if ([Console]::WindowWidth -ge 40) {
            $winWidth = [Console]::WindowWidth
        }
    }
    catch {
        $winWidth = 120
    }
    $safeText = Limit-ConsoleDisplayText -Text $Text -MaxCols ($winWidth - 2)
    $curCols = Get-ConsoleDisplayWidth -Text $safeText
    $padCols = [math]::Max(0, $script:LastProgressLen - $curCols)
    $lineOut = "`r" + $safeText + (" " * $padCols)
    if ($Final) {
        Write-Host $lineOut -ForegroundColor $Color
        $script:LastProgressLen = 0
    }
    else {
        Write-Host -NoNewline $lineOut -ForegroundColor $Color
        $script:LastProgressLen = $curCols
    }
}

function Copy-FileWithProgress {
    param(
        [string]$SourcePath,
        [string]$DestPath,
        [scriptblock]$OnChunk
    )
    $bufSize = 1048576
    $buffer = New-Object byte[] $bufSize
    $inStream = $null
    $outStream = $null
    try {
        $inStream = [System.IO.File]::OpenRead($SourcePath)
        $outStream = [System.IO.File]::Create($DestPath)
        while (($read = $inStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $outStream.Write($buffer, 0, $read)
            if ($OnChunk) {
                & $OnChunk $read
            }
        }
    }
    finally {
        if ($outStream) { $outStream.Dispose() }
        if ($inStream) { $inStream.Dispose() }
    }
    $srcUtc = [System.IO.File]::GetLastWriteTimeUtc($SourcePath)
    [System.IO.File]::SetLastWriteTimeUtc($DestPath, $srcUtc)
}

function Get-SqliteEffectiveMtimeUtc {
    param(
        [string]$Dir,
        [string]$DbFileName
    )
    $dbPath = Join-Path $Dir $DbFileName
    if (-not (Test-Path $dbPath)) {
        return $null
    }
    $latest = (Get-Item -Path $dbPath).LastWriteTimeUtc
    $walPath = Join-Path $Dir ($DbFileName + "-wal")
    if (Test-Path $walPath) {
        $walItem = Get-Item -Path $walPath
        if ($walItem.Length -gt 0 -and $walItem.LastWriteTimeUtc -gt $latest) {
            $latest = $walItem.LastWriteTimeUtc
        }
    }
    return $latest
}

function Copy-SqliteClean {
    param(
        [string]$SrcDir,
        [string]$DstDir,
        [string]$DbFileName,
        [string]$PythonExe,
        [scriptblock]$OnBytesCopied = $null,
        [scriptblock]$OnStageNote = $null
    )
    if (-not (Test-Path $DstDir)) {
        New-Item -ItemType Directory -Path $DstDir -Force | Out-Null
    }
    $srcDb = Join-Path $SrcDir $DbFileName
    if (-not (Test-Path $srcDb)) {
        return
    }
    $dstDb = Join-Path $DstDir $DbFileName
    $srcWal = Join-Path $SrcDir ($DbFileName + "-wal")
    $srcShm = Join-Path $SrcDir ($DbFileName + "-shm")
    $effMtimeUtc = Get-SqliteEffectiveMtimeUtc -Dir $SrcDir -DbFileName $DbFileName

    foreach ($suffix in @("-wal", "-shm")) {
        $stale = Join-Path $DstDir ($DbFileName + $suffix)
        if (Test-Path $stale) {
            Remove-Item -Path $stale -Force -ErrorAction SilentlyContinue
        }
    }

    $hasWalData = (Test-Path $srcWal) -and ((Get-Item -Path $srcWal).Length -gt 0)
    if ($hasWalData -and $PythonExe) {
        $tmpDir = Join-Path $env:TEMP ("agy_sqlite_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        try {
            if ($OnStageNote) {
                & $OnStageNote "WAL落盘校验中"
            }
            $tmpDb = Join-Path $tmpDir $DbFileName
            Copy-Item -Path $srcDb -Destination $tmpDb -Force
            Copy-Item -Path $srcWal -Destination ($tmpDb + "-wal") -Force
            if (Test-Path $srcShm) {
                Copy-Item -Path $srcShm -Destination ($tmpDb + "-shm") -Force
            }
            $pyCheck = "import sqlite3, sys; con = sqlite3.connect(sys.argv[1]); con.execute('PRAGMA wal_checkpoint(TRUNCATE);'); integ = con.execute('PRAGMA integrity_check;').fetchone()[0]; con.close(); sys.exit(0 if integ == 'ok' else 1)"
            $errOut = & $PythonExe -c $pyCheck $tmpDb 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "SQLite WAL checkpoint 失败 ($srcDb): $errOut"
            }
            $tmpLen = (Get-Item -Path $tmpDb).Length
            if ($OnBytesCopied -and ($tmpLen -ge 2MB)) {
                Copy-FileWithProgress -SourcePath $tmpDb -DestPath $dstDb -OnChunk $OnBytesCopied
            }
            else {
                Copy-Item -Path $tmpDb -Destination $dstDb -Force
                if ($OnBytesCopied) {
                    & $OnBytesCopied $tmpLen
                }
            }
            if ($effMtimeUtc) {
                [System.IO.File]::SetLastWriteTimeUtc($dstDb, $effMtimeUtc)
            }
        }
        finally {
            Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        $srcLen = (Get-Item -Path $srcDb).Length
        if ($OnBytesCopied -and ($srcLen -ge 2MB)) {
            Copy-FileWithProgress -SourcePath $srcDb -DestPath $dstDb -OnChunk $OnBytesCopied
        }
        else {
            Copy-Item -Path $srcDb -Destination $dstDb -Force
            if ($OnBytesCopied) {
                & $OnBytesCopied $srcLen
            }
        }
        if ($hasWalData) {
            Copy-Item -Path $srcWal -Destination ($dstDb + "-wal") -Force
            if (Test-Path $srcShm) {
                Copy-Item -Path $srcShm -Destination ($dstDb + "-shm") -Force
            }
        }
    }
}

function Merge-SummaryDatabase {
    param(
        [string]$SrcRoot,
        [string]$DstRoot
    )
    $srcSumDb = Join-Path $SrcRoot "conversation_summaries.db"
    if (-not (Test-Path $srcSumDb)) {
        return "无源索引库"
    }
    if (-not (Test-Path $DstRoot)) {
        New-Item -ItemType Directory -Path $DstRoot -Force | Out-Null
    }
    $dstSumDb = Join-Path $DstRoot "conversation_summaries.db"
    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    $pythonExe = if ($pythonCmd) { $pythonCmd.Source } else { $null }
    $mergePy = Join-Path $CloudRoot "merge_summaries.py"

    if ((Test-Path $dstSumDb) -and $pythonExe -and (Test-Path $mergePy)) {
        $tmpDir = Join-Path $env:TEMP ("agy_sum_merge_" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
        try {
            $tmpSrc = Join-Path $tmpDir "src.db"
            $tmpDst = Join-Path $tmpDir "dst.db"

            Copy-Item -Path $srcSumDb -Destination $tmpSrc -Force
            foreach ($suffix in @("-wal", "-shm")) {
                $sFile = $srcSumDb + $suffix
                if (Test-Path $sFile) { Copy-Item -Path $sFile -Destination ($tmpSrc + $suffix) -Force }
            }

            Copy-Item -Path $dstSumDb -Destination $tmpDst -Force
            foreach ($suffix in @("-wal", "-shm")) {
                $dFile = $dstSumDb + $suffix
                if (Test-Path $dFile) { Copy-Item -Path $dFile -Destination ($tmpDst + $suffix) -Force }
            }

            $mergeOut = & $pythonExe $mergePy $tmpSrc $tmpDst 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "merge_summaries.py 失败: $mergeOut"
            }

            $pyVerify = "import sqlite3, sys; con = sqlite3.connect(sys.argv[1]); con.execute('PRAGMA wal_checkpoint(TRUNCATE);'); integ = con.execute('PRAGMA integrity_check;').fetchone()[0]; con.close(); sys.exit(0 if integ == 'ok' else 1)"
            $verifyOut = & $pythonExe -c $pyVerify $tmpDst 2>&1
            if ($LASTEXITCODE -ne 0) {
                throw "索引库完整性校验失败: $verifyOut"
            }

            foreach ($suffix in @("-wal", "-shm")) {
                $stale = $dstSumDb + $suffix
                if (Test-Path $stale) { Remove-Item -Path $stale -Force -ErrorAction SilentlyContinue }
            }
            Copy-Item -Path $tmpDst -Destination $dstSumDb -Force
            return ($mergeOut -join " ").Trim()
        }
        finally {
            Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    elseif (-not (Test-Path $dstSumDb)) {
        Copy-SqliteClean -SrcDir $SrcRoot -DstDir $DstRoot -DbFileName "conversation_summaries.db" -PythonExe $pythonExe
        return "初始化索引库"
    }
    else {
        $srcMtime = Get-SqliteEffectiveMtimeUtc -Dir $SrcRoot -DbFileName "conversation_summaries.db"
        $dstMtime = Get-SqliteEffectiveMtimeUtc -Dir $DstRoot -DbFileName "conversation_summaries.db"
        if ($srcMtime -and ((-not $dstMtime) -or ($srcMtime -gt $dstMtime.AddSeconds(2)))) {
            Copy-SqliteClean -SrcDir $SrcRoot -DstDir $DstRoot -DbFileName "conversation_summaries.db" -PythonExe $pythonExe
            return "无 Python 环境，按最新时间覆盖"
        }
        return "索引库无需更新"
    }
}

function Get-SyncBaselineUtc {
    $localMeta = Read-JsonFile -Path $LocalMetaPath
    if (-not $localMeta -or [string]::IsNullOrWhiteSpace($localMeta.syncTimeUtc)) {
        return $null
    }
    try {
        $dto = [DateTimeOffset]::Parse($localMeta.syncTimeUtc, [System.Globalization.CultureInfo]::InvariantCulture)
        return $dto.UtcDateTime
    }
    catch {
        return $null
    }
}

function Save-ConflictConversationCopy {
    param(
        [string]$ConflictSessionDir,
        [string]$PreservedSourceDir,
        [string]$DbFileName,
        [string]$PythonExe,
        [string]$ScopeTag = "desktop",
        [string]$PreservedRole = "overwritten_dest",
        [DateTime]$SrcMtimeUtc,
        [DateTime]$DstMtimeUtc,
        [DateTime]$BaselineUtc,
        [string]$DirectionLabel = ""
    )
    if ([string]::IsNullOrWhiteSpace($ConflictSessionDir)) {
        return
    }
    $targetSubDir = Join-Path (Join-Path $ConflictSessionDir $ScopeTag) $PreservedRole
    if (-not (Test-Path $targetSubDir)) {
        New-Item -ItemType Directory -Path $targetSubDir -Force | Out-Null
    }
    Copy-SqliteClean -SrcDir $PreservedSourceDir -DstDir $targetSubDir -DbFileName $DbFileName -PythonExe $PythonExe

    $savedPath = Join-Path $targetSubDir $DbFileName
    $reportPath = Join-Path $ConflictSessionDir "conflict_report.txt"
    $entryLines = @(
        "------------------------------------------------------------"
        "时间(本地)   : $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))"
        "同步方向     : $DirectionLabel"
        "范围/角色    : $ScopeTag / $PreservedRole"
        "对话文件     : $DbFileName"
        "上次同步基准 : $($BaselineUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'))"
        "源端修改时间 : $($SrcMtimeUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'))"
        "目标修改时间 : $($DstMtimeUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'))"
        "冲突副本位置 : $savedPath"
    )
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText($reportPath, ($entryLines -join [Environment]::NewLine) + [Environment]::NewLine, $utf8NoBom)

    $script:LastSyncConflicts += [pscustomobject]@{
        Scope        = $ScopeTag
        Role         = $PreservedRole
        FileName     = $DbFileName
        SrcMtimeLoc  = $SrcMtimeUtc.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")
        DstMtimeLoc  = $DstMtimeUtc.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")
        SavedPath    = $savedPath
        SessionDir   = $ConflictSessionDir
    }
}

function Show-ConflictSummary {
    if ($script:LastSyncConflicts.Count -eq 0) {
        return
    }
    Write-Host ""
    Write-Host "================================================================" -ForegroundColor Yellow
    Write-Host ("[冲突保护] 检测到 {0} 个对话自上次同步后在双端均有修改！" -f $script:LastSyncConflicts.Count) -ForegroundColor Yellow
    Write-Host "为防止静默丢失任意一端的消息，脚本已将较旧一端的完整副本额外保存：" -ForegroundColor Yellow
    foreach ($c in $script:LastSyncConflicts) {
        $roleText = if ($c.Role -eq "overwritten_dest") { "被覆盖前的目标端" } else { "未应用的源端" }
        $shortId = if ($c.FileName.Length -gt 16) { $c.FileName.Substring(0, 12) + "...db" } else { $c.FileName }
        Write-Host ("  - [{0}] {1} (保留: {2} | 源: {3} vs 目标: {4})" -f $c.Scope, $shortId, $roleText, $c.SrcMtimeLoc, $c.DstMtimeLoc) -ForegroundColor DarkYellow
    }
    Write-Host ("冲突备份目录: {0}" -f $script:LastSyncConflicts[0].SessionDir) -ForegroundColor Cyan
    Write-Host "（该目录位于 _conflicts 下，不会被自动清理；详见目录内 conflict_report.txt）" -ForegroundColor Gray
    Write-Host "================================================================" -ForegroundColor Yellow
}

function Sync-DataMerge {
    param(
        [string]$SourceRoot,
        [string]$DestRoot,
        [int]$StageOffset = 0,
        [int]$TotalStages = 4,
        [string]$SrcRulesDir = $null,
        [string]$DstRulesDir = $null,
        [string]$SrcProjectsDir = $null,
        [string]$DstProjectsDir = $null,
        [Nullable[DateTime]]$BaselineUtc = $null,
        [string]$ConflictSessionDir = $null,
        [string]$BackupBeforeOverwriteDir = $null,
        [string]$TitlePrefix = "Antigravity 同步中"
    )
    if (-not (Test-Path $DestRoot)) {
        New-Item -ItemType Directory -Path $DestRoot -Force | Out-Null
    }
    $overallSw = [System.Diagnostics.Stopwatch]::StartNew()
    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    $pythonExe = if ($pythonCmd) { $pythonCmd.Source } else { $null }
    $backupStats = @{ Count = 0; Bytes = [int64]0 }

    try {
        # Stage: conversations/*.db (additive newest-wins, with concurrent-edit conflict preservation)
        $sConv = $StageOffset + 1
        $srcConvDir = Join-Path $SourceRoot "conversations"
        $dstConvDir = Join-Path $DestRoot "conversations"
        $convAdded = 0
        $convUpdated = 0
        $convConflicts = 0
        $pendingConvs = @()
        [int64]$totalConvBytes = 0

        if (Test-Path $srcConvDir) {
            if (-not (Test-Path $dstConvDir)) {
                New-Item -ItemType Directory -Path $dstConvDir -Force | Out-Null
            }
            $srcDbs = @(Get-ChildItem -Path $srcConvDir -Filter "*.db" -File -ErrorAction SilentlyContinue)
            foreach ($srcDb in $srcDbs) {
                $srcMtime = Get-SqliteEffectiveMtimeUtc -Dir $srcConvDir -DbFileName $srcDb.Name
                $dstMtime = Get-SqliteEffectiveMtimeUtc -Dir $dstConvDir -DbFileName $srcDb.Name
                $action = $null
                $bothModified = $false
                if ($srcMtime -and $dstMtime -and ($null -ne $BaselineUtc) -and ([math]::Abs(($srcMtime - $dstMtime).TotalSeconds) -gt 2)) {
                    $baseThreshold = ([DateTime]$BaselineUtc).AddSeconds(5)
                    if (($srcMtime -gt $baseThreshold) -and ($dstMtime -gt $baseThreshold)) {
                        $bothModified = $true
                    }
                }
                if (-not $dstMtime) {
                    $action = "add"
                }
                elseif ($srcMtime -gt $dstMtime.AddSeconds(2)) {
                    $action = "update"
                }
                elseif ($bothModified -and $ConflictSessionDir) {
                    # Destination is newer, but source also changed after baseline: preserve source copy before it could be overwritten later
                    Save-ConflictConversationCopy `
                        -ConflictSessionDir $ConflictSessionDir `
                        -PreservedSourceDir $srcConvDir `
                        -DbFileName $srcDb.Name `
                        -PythonExe $pythonExe `
                        -ScopeTag "desktop" `
                        -PreservedRole "unapplied_source" `
                        -SrcMtimeUtc $srcMtime `
                        -DstMtimeUtc $dstMtime `
                        -BaselineUtc ([DateTime]$BaselineUtc) `
                        -DirectionLabel $TitlePrefix
                    $convConflicts++
                }
                if ($action) {
                    [int64]$sz = $srcDb.Length
                    $walFile = Join-Path $srcConvDir ($srcDb.Name + "-wal")
                    if (Test-Path $walFile) {
                        $sz += (Get-Item -Path $walFile).Length
                    }
                    $totalConvBytes += $sz
                    $pendingConvs += [pscustomobject]@{
                        Name         = $srcDb.Name
                        Action       = $action
                        Bytes        = $sz
                        IsConflict   = $bothModified
                        SrcMtimeUtc  = $srcMtime
                        DstMtimeUtc  = $dstMtime
                    }
                }
            }
        }

        if ($pendingConvs.Count -eq 0) {
            $bar = Format-ProgressBar -Percent 100
            $conflictSuffix = if ($convConflicts -gt 0) { " (已保留 $convConflicts 个冲突副本)" } else { "" }
            Write-ProgressLine -Text ("[{0}/{1}] 同步对话库    {2} 100.0%  无需更新{3}" -f $sConv, $TotalStages, $bar, $conflictSuffix) -Final -Color $(if ($convConflicts -gt 0) { "Yellow" } else { "Green" })
        }
        else {
            $convSw = [System.Diagnostics.Stopwatch]::StartNew()
            $prog = @{
                DoneBytes   = [int64]0
                LastDraw    = [DateTime]::MinValue
                CurrentIdx  = 0
                ShortName   = ""
                Note        = ""
                TotalBytes  = [math]::Max([int64]1, $totalConvBytes)
                TotalCount  = $pendingConvs.Count
            }

            $drawConvProgress = {
                param([bool]$Force = $false)
                $now = [DateTime]::UtcNow
                if (-not $Force -and (($now - $prog.LastDraw).TotalMilliseconds -lt 150)) {
                    return
                }
                $prog.LastDraw = $now
                $shownBytes = [math]::Min($prog.DoneBytes, $prog.TotalBytes)
                $pct = ($shownBytes / $prog.TotalBytes) * 100.0
                $bar = Format-ProgressBar -Percent $pct
                $doneMB = [math]::Round($shownBytes / 1MB, 1)
                $totalMB = [math]::Round($prog.TotalBytes / 1MB, 1)
                $elapsed = [math]::Max(0.1, $convSw.Elapsed.TotalSeconds)
                $speed = [math]::Round(($shownBytes / 1MB) / $elapsed, 1)
                $extra = if ($prog.Note) { $prog.Note } else { "$speed MB/s" }
                $msg = "[{0}/{1}] 同步对话库    {2} {3,5:F1}% {4:F1}/{5:F1} MB | {6} | {7}/{8} ({9})" -f `
                    $sConv, $TotalStages, $bar, $pct, $doneMB, $totalMB, $extra, $prog.CurrentIdx, $prog.TotalCount, $prog.ShortName
                Write-ProgressLine -Text $msg -Color "Cyan"
                Set-SyncWindowTitle ("{0} [{1}%] 同步对话库 ({2}/{3})" -f $TitlePrefix, [int][math]::Round($pct), $prog.CurrentIdx, $prog.TotalCount)
            }

            for ($i = 0; $i -lt $pendingConvs.Count; $i++) {
                $item = $pendingConvs[$i]
                $prog.CurrentIdx = $i + 1
                $prog.ShortName = if ($item.Name.Length -gt 12) { $item.Name.Substring(0, 8) + "...db" } else { $item.Name }
                $prog.Note = ""
                & $drawConvProgress $true

                if ($item.IsConflict -and $ConflictSessionDir -and ($null -ne $BaselineUtc)) {
                    $prog.Note = "检测到双端冲突，保留副本"
                    & $drawConvProgress $true
                    Save-ConflictConversationCopy `
                        -ConflictSessionDir $ConflictSessionDir `
                        -PreservedSourceDir $dstConvDir `
                        -DbFileName $item.Name `
                        -PythonExe $pythonExe `
                        -ScopeTag "desktop" `
                        -PreservedRole "overwritten_dest" `
                        -SrcMtimeUtc $item.SrcMtimeUtc `
                        -DstMtimeUtc $item.DstMtimeUtc `
                        -BaselineUtc ([DateTime]$BaselineUtc) `
                        -DirectionLabel $TitlePrefix
                    $convConflicts++
                    $prog.Note = ""
                }

                if ($BackupBeforeOverwriteDir -and ($item.Action -eq "update")) {
                    Save-FileToDiffBackup -SourceFile (Join-Path $dstConvDir $item.Name) -BackupRootDir $BackupBeforeOverwriteDir -RelativePath ("conversations\" + $item.Name) -Stats $backupStats
                    foreach ($suffix in @("-wal", "-shm")) {
                        Save-FileToDiffBackup -SourceFile (Join-Path $dstConvDir ($item.Name + $suffix)) -BackupRootDir $BackupBeforeOverwriteDir -RelativePath ("conversations\" + $item.Name + $suffix) -Stats $backupStats
                    }
                }

                $fileStartDone = $prog.DoneBytes
                Copy-SqliteClean -SrcDir $srcConvDir -DstDir $dstConvDir -DbFileName $item.Name -PythonExe $pythonExe `
                    -OnStageNote {
                        param($noteText)
                        $prog.Note = $noteText
                        & $drawConvProgress $true
                        $prog.Note = ""
                    } `
                    -OnBytesCopied {
                        param([int64]$chunkBytes)
                        $prog.DoneBytes += $chunkBytes
                        & $drawConvProgress $false
                    }
                # Snap accumulated bytes to item's planned size so total reaches exact 100%
                $prog.DoneBytes = $fileStartDone + $item.Bytes
                if ($item.Action -eq "add") { $convAdded++ } else { $convUpdated++ }
            }

            $convSw.Stop()
            $totalMB = [math]::Round($prog.TotalBytes / 1MB, 1)
            $bar = Format-ProgressBar -Percent 100
            $conflictNote = if ($convConflicts -gt 0) { ", 冲突保留 $convConflicts" } else { "" }
            $doneMsg = "[{0}/{1}] 同步对话库    {2} 100.0% {3:F1}/{3:F1} MB | 新增 {4}, 更新 {5}{6} ({7:F1}s)" -f `
                $sConv, $TotalStages, $bar, $totalMB, $convAdded, $convUpdated, $conflictNote, $convSw.Elapsed.TotalSeconds
            Write-ProgressLine -Text $doneMsg -Final -Color $(if ($convConflicts -gt 0) { "Yellow" } else { "Green" })
        }

        # Stage: annotations/ + chapter_titles/ (additive newest-wins)
        $sMeta = $StageOffset + 2
        $pendingMeta = @()
        foreach ($metaName in @("annotations", "chapter_titles")) {
            $srcMetaDir = Join-Path $SourceRoot $metaName
            $dstMetaDir = Join-Path $DestRoot $metaName
            if (Test-Path $srcMetaDir) {
                if (-not (Test-Path $dstMetaDir)) {
                    New-Item -ItemType Directory -Path $dstMetaDir -Force | Out-Null
                }
                $mFiles = @(Get-ChildItem -Path $srcMetaDir -File -ErrorAction SilentlyContinue)
                foreach ($mf in $mFiles) {
                    $dstFile = Join-Path $dstMetaDir $mf.Name
                    if ((-not (Test-Path -LiteralPath $dstFile)) -or ($mf.LastWriteTimeUtc -gt (Get-Item -LiteralPath $dstFile).LastWriteTimeUtc.AddSeconds(2))) {
                        $pendingMeta += [pscustomobject]@{ Src = $mf.FullName; Dst = $dstFile; Rel = ($metaName + "\" + $mf.Name) }
                    }
                }
            }
        }

        if ($pendingMeta.Count -eq 0) {
            $bar = Format-ProgressBar -Percent 100
            Write-ProgressLine -Text ("[{0}/{1}] 同步元信息    {2} 100%  无需更新" -f $sMeta, $TotalStages, $bar) -Final -Color "Green"
        }
        else {
            $lastMetaDraw = [DateTime]::MinValue
            for ($i = 0; $i -lt $pendingMeta.Count; $i++) {
                $mItem = $pendingMeta[$i]
                if ($BackupBeforeOverwriteDir -and (Test-Path -LiteralPath $mItem.Dst)) {
                    Save-FileToDiffBackup -SourceFile $mItem.Dst -BackupRootDir $BackupBeforeOverwriteDir -RelativePath $mItem.Rel -Stats $backupStats
                }
                Copy-Item -LiteralPath $mItem.Src -Destination $mItem.Dst -Force
                $doneCnt = $i + 1
                $now = [DateTime]::UtcNow
                if (($doneCnt -lt $pendingMeta.Count) -and (($now - $lastMetaDraw).TotalMilliseconds -ge 120)) {
                    $lastMetaDraw = $now
                    $pct = ($doneCnt / $pendingMeta.Count) * 100.0
                    $bar = Format-ProgressBar -Percent $pct
                    Write-ProgressLine -Text ("[{0}/{1}] 同步元信息    {2} {3,3:F0}% ({4}/{5} 文件)" -f $sMeta, $TotalStages, $bar, $pct, $doneCnt, $pendingMeta.Count) -Color "Cyan"
                    Set-SyncWindowTitle ("{0} [{1}%] 同步元信息" -f $TitlePrefix, [int][math]::Round($pct))
                }
            }
            $bar = Format-ProgressBar -Percent 100
            Write-ProgressLine -Text ("[{0}/{1}] 同步元信息    {2} 100% ({3}/{3} 文件)" -f $sMeta, $TotalStages, $bar, $pendingMeta.Count) -Final -Color "Green"
        }

        # Stage: brain/ (additive newest-wins, excluding scratch/.system_generated/browser_sandbox)
        $sBrain = $StageOffset + 3
        $srcBrainDir = Join-Path $SourceRoot "brain"
        $dstBrainDir = Join-Path $DestRoot "brain"
        if (Test-Path $srcBrainDir) {
            if (-not (Test-Path $dstBrainDir)) {
                New-Item -ItemType Directory -Path $dstBrainDir -Force | Out-Null
            }
            $brainSw = [System.Diagnostics.Stopwatch]::StartNew()
            Write-ProgressLine -Text ("[{0}/{1}] 同步附件      正在扫描对比 brain/ 变更..." -f $sBrain, $TotalStages) -Color "Cyan"
            Set-SyncWindowTitle ("{0} 扫描附件 brain/" -f $TitlePrefix)

            $srcBrainFull = $srcBrainDir.TrimEnd('\') + '\'
            $allBrainFiles = @(Get-FilteredFiles -RootDir $srcBrainDir -ExcludeDirNames $BrainExcludeDirs)
            $pendingBrain = @()
            foreach ($bf in $allBrainFiles) {
                $rel = $bf.FullName.Substring($srcBrainFull.Length)
                $dstPath = Join-Path $dstBrainDir $rel
                $needCopy = $false
                if (-not (Test-Path -LiteralPath $dstPath)) {
                    $needCopy = $true
                }
                else {
                    $dstUtc = [System.IO.File]::GetLastWriteTimeUtc($dstPath)
                    if ($bf.LastWriteTimeUtc -gt $dstUtc.AddSeconds(2)) {
                        $needCopy = $true
                    }
                }
                if ($needCopy) {
                    $pendingBrain += [pscustomobject]@{
                        Src    = $bf.FullName
                        Dst    = $dstPath
                        Rel    = $rel
                        Length = $bf.Length
                    }
                }
            }

            if ($pendingBrain.Count -eq 0) {
                $brainSw.Stop()
                $bar = Format-ProgressBar -Percent 100
                Write-ProgressLine -Text ("[{0}/{1}] 同步附件      {2} 100%  无需更新 ({3:F1}s)" -f $sBrain, $TotalStages, $bar, $brainSw.Elapsed.TotalSeconds) -Final -Color "Green"
            }
            else {
                $lastBrainDraw = [DateTime]::MinValue
                for ($i = 0; $i -lt $pendingBrain.Count; $i++) {
                    $bItem = $pendingBrain[$i]
                    $dstParent = Split-Path -Path $bItem.Dst -Parent
                    if (-not (Test-Path -LiteralPath $dstParent)) {
                        New-Item -ItemType Directory -Path $dstParent -Force | Out-Null
                    }
                    if ($BackupBeforeOverwriteDir -and (Test-Path -LiteralPath $bItem.Dst)) {
                        Save-FileToDiffBackup -SourceFile $bItem.Dst -BackupRootDir $BackupBeforeOverwriteDir -RelativePath ("brain\" + $bItem.Rel) -Stats $backupStats
                    }
                    if ($bItem.Length -ge 2MB) {
                        Copy-FileWithProgress -SourcePath $bItem.Src -DestPath $bItem.Dst -OnChunk $null
                    }
                    else {
                        Copy-Item -LiteralPath $bItem.Src -Destination $bItem.Dst -Force
                    }
                    $doneCnt = $i + 1
                    $now = [DateTime]::UtcNow
                    if (($doneCnt -lt $pendingBrain.Count) -and (($now - $lastBrainDraw).TotalMilliseconds -ge 120)) {
                        $lastBrainDraw = $now
                        $pct = ($doneCnt / $pendingBrain.Count) * 100.0
                        $bar = Format-ProgressBar -Percent $pct
                        $leaf = Split-Path -Path $bItem.Dst -Leaf
                        $shortFile = if ($leaf.Length -gt 20) { $leaf.Substring(0, 17) + "..." } else { $leaf }
                        Write-ProgressLine -Text ("[{0}/{1}] 同步附件      {2} {3,3:F0}% ({4}/{5} | {6})" -f $sBrain, $TotalStages, $bar, $pct, $doneCnt, $pendingBrain.Count, $shortFile) -Color "Cyan"
                        Set-SyncWindowTitle ("{0} [{1}%] 同步附件 ({2}/{3})" -f $TitlePrefix, [int][math]::Round($pct), $doneCnt, $pendingBrain.Count)
                    }
                }
                $brainSw.Stop()
                $bar = Format-ProgressBar -Percent 100
                Write-ProgressLine -Text ("[{0}/{1}] 同步附件      {2} 100% (新增/更新 {3} 个文件, {4:F1}s)" -f $sBrain, $TotalStages, $bar, $pendingBrain.Count, $brainSw.Elapsed.TotalSeconds) -Final -Color "Green"
            }
        }
        else {
            $bar = Format-ProgressBar -Percent 100
            Write-ProgressLine -Text ("[{0}/{1}] 同步附件      {2} 100%  无源目录" -f $sBrain, $TotalStages, $bar) -Final -Color "Green"
        }

        # Stage: conversation_summaries.db + proto + rules
        $sSum = $StageOffset + 4
        Write-ProgressLine -Text ("[{0}/{1}] 合并索引规则  正在合并 conversation_summaries.db..." -f $sSum, $TotalStages) -Color "Cyan"
        Set-SyncWindowTitle ("{0} 合并索引与规则" -f $TitlePrefix)
        if ($BackupBeforeOverwriteDir) {
            Save-FileToDiffBackup -SourceFile (Join-Path $DestRoot "conversation_summaries.db") -BackupRootDir $BackupBeforeOverwriteDir -RelativePath "conversation_summaries.db" -Stats $backupStats
            foreach ($suffix in @("-wal", "-shm")) {
                Save-FileToDiffBackup -SourceFile (Join-Path $DestRoot ("conversation_summaries.db" + $suffix)) -BackupRootDir $BackupBeforeOverwriteDir -RelativePath ("conversation_summaries.db" + $suffix) -Stats $backupStats
            }
        }
        $sumSummary = Merge-SummaryDatabase -SrcRoot $SourceRoot -DstRoot $DestRoot

        $srcProto = Join-Path $SourceRoot "agyhub_summaries_proto.pb"
        $dstProto = Join-Path $DestRoot "agyhub_summaries_proto.pb"
        if (Test-Path $srcProto) {
            if ((-not (Test-Path -LiteralPath $dstProto)) -or ((Get-Item -LiteralPath $srcProto).LastWriteTimeUtc -gt (Get-Item -LiteralPath $dstProto).LastWriteTimeUtc.AddSeconds(2))) {
                if ($BackupBeforeOverwriteDir -and (Test-Path -LiteralPath $dstProto)) {
                    Save-FileToDiffBackup -SourceFile $dstProto -BackupRootDir $BackupBeforeOverwriteDir -RelativePath "agyhub_summaries_proto.pb" -Stats $backupStats
                }
                Copy-Item -LiteralPath $srcProto -Destination $dstProto -Force
            }
        }

        $rulesText = ""
        if ($SrcRulesDir -and $DstRulesDir) {
            $rulesChanged = Sync-RulesMerge -SrcDir $SrcRulesDir -DstDir $DstRulesDir
            $rulesText = " | 规则: +$rulesChanged"
        }

        $projectsText = ""
        if ($SrcProjectsDir -and $DstProjectsDir) {
            $projectsChanged = Sync-SharedProjectsMerge -SrcDir $SrcProjectsDir -DstDir $DstProjectsDir
            $projectsText = " | 共享项目: +$projectsChanged"
        }

        $overallSw.Stop()
        Write-ProgressLine -Text ("[{0}/{1}] 合并索引规则  完成 | 索引: {2}{3}{4} (总计 {5:F1}s)" -f $sSum, $TotalStages, $sumSummary, $rulesText, $projectsText, $overallSw.Elapsed.TotalSeconds) -Final -Color "Green"
        if ($BackupBeforeOverwriteDir -and ($backupStats.Count -gt 0)) {
            Write-Host ("差异备份已保存至: {0} ({1} 个文件, {2:N1} MB)" -f $BackupBeforeOverwriteDir, $backupStats.Count, ($backupStats.Bytes / 1MB)) -ForegroundColor Gray
        }
    }
    finally {
        Set-SyncWindowTitle "Antigravity (自动同步)"
        if ($BackupBeforeOverwriteDir -and ($backupStats.Count -gt 0) -and (Test-Path -LiteralPath $BackupBeforeOverwriteDir)) {
            Remove-OldLocalBackups
        }
    }
}

function Merge-CliSettingsFile {
    param(
        [string]$SrcPath,
        [string]$DstPath
    )
    if (-not (Test-Path $SrcPath)) {
        return $false
    }
    try {
        $srcRaw = Get-Content -Path $SrcPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($srcRaw)) {
            return $false
        }
        $srcObj = $srcRaw | ConvertFrom-Json
    }
    catch {
        Write-Warning "读取 CLI settings.json 失败 ($SrcPath): $_"
        return $false
    }

    $dstObj = $null
    $dstExists = Test-Path $DstPath
    if ($dstExists) {
        try {
            $dstRaw = Get-Content -Path $DstPath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($dstRaw)) {
                $dstObj = $dstRaw | ConvertFrom-Json
            }
        }
        catch {
            $dstObj = $null
        }
    }

    $srcMtime = (Get-Item -Path $SrcPath).LastWriteTimeUtc
    if ($dstExists -and $dstObj) {
        $dstMtime = (Get-Item -Path $DstPath).LastWriteTimeUtc
        if ($srcMtime -le $dstMtime.AddSeconds(2)) {
            return $false
        }
    }

    $merged = [ordered]@{}
    if ($dstObj) {
        foreach ($prop in $dstObj.PSObject.Properties) {
            $merged[$prop.Name] = $prop.Value
        }
    }
    foreach ($prop in $srcObj.PSObject.Properties) {
        if ($prop.Name -eq "trustedWorkspaces") {
            continue
        }
        $merged[$prop.Name] = $prop.Value
    }

    $newJson = ($merged | ConvertTo-Json -Depth 10)
    if ($dstExists) {
        $oldJson = try { Get-Content -Path $DstPath -Raw -Encoding UTF8 } catch { "" }
        if ($oldJson -eq $newJson) {
            return $false
        }
    }

    $dstParent = Split-Path -Path $DstPath -Parent
    if (-not (Test-Path $dstParent)) {
        New-Item -ItemType Directory -Path $dstParent -Force | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($DstPath, $newJson, $utf8NoBom)
    [System.IO.File]::SetLastWriteTimeUtc($DstPath, $srcMtime)
    return $true
}

function Sync-CliDataMerge {
    param(
        [string]$SourceRoot,
        [string]$DestRoot,
        [string]$Label = "AGY CLI 同步",
        [Nullable[DateTime]]$BaselineUtc = $null,
        [string]$ConflictSessionDir = $null
    )
    if (-not (Test-Path $SourceRoot)) {
        return
    }
    $normSrc = [System.IO.Path]::GetFullPath($SourceRoot).TrimEnd('\')
    $normDst = [System.IO.Path]::GetFullPath($DestRoot).TrimEnd('\')
    $normLocalCli = [System.IO.Path]::GetFullPath($LocalCliRoot).TrimEnd('\')
    $touchesLocalCli = $normSrc.Equals($normLocalCli, [System.StringComparison]::OrdinalIgnoreCase) -or $normDst.Equals($normLocalCli, [System.StringComparison]::OrdinalIgnoreCase)
    if ($touchesLocalCli) {
        $runningCli = @(Get-Process -Name "agy" -ErrorAction SilentlyContinue)
        if ($runningCli.Count -gt 0) {
            Write-Host "[AGY CLI] 检测到正在运行的 agy 进程 ($($runningCli.Count) 个)，为防止数据库锁冲突已跳过本次 $Label。" -ForegroundColor Yellow
            return
        }
    }
    if (-not (Test-Path $DestRoot)) {
        New-Item -ItemType Directory -Path $DestRoot -Force | Out-Null
    }

    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    $pythonExe = if ($pythonCmd) { $pythonCmd.Source } else { $null }

    # 1. conversations/*.db (只增不减 + WAL 落盘 + 双端冲突保留)
    $srcConvDir = Join-Path $SourceRoot "conversations"
    $dstConvDir = Join-Path $DestRoot "conversations"
    $convAdded = 0
    $convUpdated = 0
    $cliConflicts = 0
    if (Test-Path $srcConvDir) {
        if (-not (Test-Path $dstConvDir)) {
            New-Item -ItemType Directory -Path $dstConvDir -Force | Out-Null
        }
        $srcConvs = @(Get-ChildItem -Path $srcConvDir -Filter "*.db" -File -ErrorAction SilentlyContinue)
        foreach ($cDb in $srcConvs) {
            $srcMtime = Get-SqliteEffectiveMtimeUtc -Dir $srcConvDir -DbFileName $cDb.Name
            $dstMtime = Get-SqliteEffectiveMtimeUtc -Dir $dstConvDir -DbFileName $cDb.Name
            $bothModified = $false
            if ($srcMtime -and $dstMtime -and ($null -ne $BaselineUtc) -and ([math]::Abs(($srcMtime - $dstMtime).TotalSeconds) -gt 2)) {
                $baseThreshold = ([DateTime]$BaselineUtc).AddSeconds(5)
                if (($srcMtime -gt $baseThreshold) -and ($dstMtime -gt $baseThreshold)) {
                    $bothModified = $true
                }
            }
            if (-not $dstMtime) {
                Copy-SqliteClean -SrcDir $srcConvDir -DstDir $dstConvDir -DbFileName $cDb.Name -PythonExe $pythonExe
                $convAdded++
            }
            elseif ($srcMtime -and ($srcMtime -gt $dstMtime.AddSeconds(2))) {
                if ($bothModified -and $ConflictSessionDir) {
                    Save-ConflictConversationCopy `
                        -ConflictSessionDir $ConflictSessionDir `
                        -PreservedSourceDir $dstConvDir `
                        -DbFileName $cDb.Name `
                        -PythonExe $pythonExe `
                        -ScopeTag "cli" `
                        -PreservedRole "overwritten_dest" `
                        -SrcMtimeUtc $srcMtime `
                        -DstMtimeUtc $dstMtime `
                        -BaselineUtc ([DateTime]$BaselineUtc) `
                        -DirectionLabel $Label
                    $cliConflicts++
                }
                Copy-SqliteClean -SrcDir $srcConvDir -DstDir $dstConvDir -DbFileName $cDb.Name -PythonExe $pythonExe
                $convUpdated++
            }
            elseif ($bothModified -and $ConflictSessionDir) {
                Save-ConflictConversationCopy `
                    -ConflictSessionDir $ConflictSessionDir `
                    -PreservedSourceDir $srcConvDir `
                    -DbFileName $cDb.Name `
                    -PythonExe $pythonExe `
                    -ScopeTag "cli" `
                    -PreservedRole "unapplied_source" `
                    -SrcMtimeUtc $srcMtime `
                    -DstMtimeUtc $dstMtime `
                    -BaselineUtc ([DateTime]$BaselineUtc) `
                    -DirectionLabel $Label
                $cliConflicts++
            }
        }
    }

    # 2. brain/ (只增不减，排除 .lock 文件)
    $srcBrainDir = Join-Path $SourceRoot "brain"
    $dstBrainDir = Join-Path $DestRoot "brain"
    $brainFilesUpdated = 0
    if (Test-Path $srcBrainDir) {
        if (-not (Test-Path $dstBrainDir)) {
            New-Item -ItemType Directory -Path $dstBrainDir -Force | Out-Null
        }
        $srcBrainFull = $srcBrainDir.TrimEnd('\') + "\"
        $bFiles = @(Get-ChildItem -Path $srcBrainDir -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -ne ".lock" })
        foreach ($bf in $bFiles) {
            $rel = $bf.FullName.Substring($srcBrainFull.Length)
            $dstPath = Join-Path $dstBrainDir $rel
            $shouldCopy = $false
            if (-not (Test-Path $dstPath)) {
                $shouldCopy = $true
            }
            else {
                $dstItem = Get-Item -Path $dstPath -Force
                if ($bf.LastWriteTimeUtc -gt $dstItem.LastWriteTimeUtc.AddSeconds(2)) {
                    $shouldCopy = $true
                }
            }
            if ($shouldCopy) {
                $dstParent = Split-Path -Path $dstPath -Parent
                if (-not (Test-Path $dstParent)) {
                    New-Item -ItemType Directory -Path $dstParent -Force | Out-Null
                }
                Copy-Item -Path $bf.FullName -Destination $dstPath -Force
                $brainFilesUpdated++
            }
        }
    }

    # 3. conversation_summaries.db
    $sumResult = Merge-SummaryDatabase -SrcRoot $SourceRoot -DstRoot $DestRoot

    # 4. jetbox_summaries_proto.pb
    $srcProto = Join-Path $SourceRoot "jetbox_summaries_proto.pb"
    $dstProto = Join-Path $DestRoot "jetbox_summaries_proto.pb"
    if (Test-Path $srcProto) {
        $srcProtoMtime = (Get-Item -Path $srcProto).LastWriteTimeUtc
        $copyProto = (-not (Test-Path $dstProto)) -or ($srcProtoMtime -gt (Get-Item -Path $dstProto).LastWriteTimeUtc.AddSeconds(2))
        if ($copyProto) {
            Copy-Item -Path $srcProto -Destination $dstProto -Force
        }
    }

    # 5. settings.json (保留目标机器本地 trustedWorkspaces)
    $settingsUpdated = Merge-CliSettingsFile -SrcPath (Join-Path $SourceRoot "settings.json") -DstPath (Join-Path $DestRoot "settings.json")

    $settingsNote = if ($settingsUpdated) { ", 已同步 settings.json" } else { "" }
    $cliConflictNote = if ($cliConflicts -gt 0) { ", 冲突保留 $cliConflicts" } else { "" }
    Write-Host ("[{0}] 完成: 对话 +{1}/更新 {2}, brain 文件 {3}, 索引({4}){5}{6}" -f $Label, $convAdded, $convUpdated, $brainFilesUpdated, $sumResult, $settingsNote, $cliConflictNote) -ForegroundColor $(if ($cliConflicts -gt 0) { "Yellow" } else { "DarkCyan" })
}

function Get-SharedCloudDriveLetter {
    try {
        $root = [System.IO.Path]::GetPathRoot($CloudRoot)
        if (-not [string]::IsNullOrWhiteSpace($root) -and $root.Length -ge 1) {
            return $root.Substring(0, 1).ToLowerInvariant()
        }
    }
    catch {
        # Fallback below
    }
    return "g"
}

function Test-IsSharedProjectFile {
    param([string]$FilePath)
    if (-not (Test-Path $FilePath)) {
        return $false
    }
    $leafName = Split-Path -Path $FilePath -Leaf
    if ($leafName.Equals("default-cli-project.json", [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    try {
        $raw = Get-Content -Path $FilePath -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $false
        }
        $obj = $raw | ConvertFrom-Json
    }
    catch {
        return $false
    }
    if (-not $obj -or [string]::IsNullOrWhiteSpace($obj.id)) {
        return $false
    }
    # Skip internal sidecar / plugin projects
    if ($obj.PSObject.Properties.Name -contains "sidecar" -and $null -ne $obj.sidecar) {
        return $false
    }
    $resources = @()
    if ($obj.projectResources -and $obj.projectResources.resources) {
        $resources = @($obj.projectResources.resources)
    }
    if ($resources.Count -eq 0) {
        return $false
    }

    $driveLetter = Get-SharedCloudDriveLetter
    $escapedDrive = [regex]::Escape($driveLetter)
    foreach ($res in $resources) {
        $rawUri = if ($res -and ($res.PSObject.Properties.Name -contains "folderUri")) { [string]$res.folderUri } else { "" }
        if ([string]::IsNullOrWhiteSpace($rawUri)) {
            return $false
        }
        $decoded = [System.Uri]::UnescapeDataString($rawUri).Trim()
        # Never sync any project referencing a user profile path
        if ($decoded -imatch "[/\\]users[/\\]") {
            return $false
        }
        $matchesSharedDrive = ($decoded -imatch "^file:///$escapedDrive`:/") -or ($decoded -imatch "^$escapedDrive`:[\\/]")
        if (-not $matchesSharedDrive) {
            return $false
        }
    }
    return $true
}

function Get-SharedProjectCount {
    param([string]$Dir)
    if (-not (Test-Path $Dir)) {
        return 0
    }
    $count = 0
    $files = @(Get-ChildItem -Path $Dir -Filter "*.json" -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        if (Test-IsSharedProjectFile -FilePath $f.FullName) {
            $count++
        }
    }
    return $count
}

function Sync-SharedProjectsMerge {
    param(
        [string]$SrcDir,
        [string]$DstDir
    )
    if (-not (Test-Path $SrcDir)) {
        return 0
    }
    $copied = 0
    $files = @(Get-ChildItem -Path $SrcDir -Filter "*.json" -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        if (-not (Test-IsSharedProjectFile -FilePath $f.FullName)) {
            continue
        }
        if (-not (Test-Path $DstDir)) {
            New-Item -ItemType Directory -Path $DstDir -Force | Out-Null
        }
        $dstFile = Join-Path $DstDir $f.Name
        if (-not (Test-Path $dstFile)) {
            Copy-Item -Path $f.FullName -Destination $dstFile -Force
            $copied++
        }
        else {
            # Guard: do not overwrite an existing non-shared local project file with the same name
            if (-not (Test-IsSharedProjectFile -FilePath $dstFile)) {
                continue
            }
            $dstItem = Get-Item -Path $dstFile
            if ($f.LastWriteTimeUtc -gt $dstItem.LastWriteTimeUtc.AddSeconds(2)) {
                Copy-Item -Path $f.FullName -Destination $dstFile -Force
                $copied++
            }
        }
    }
    return $copied
}

function Sync-RulesMerge {
    param(
        [string]$SrcDir,
        [string]$DstDir
    )
    if (-not (Test-Path $SrcDir)) {
        return 0
    }
    if (-not (Test-Path $DstDir)) {
        New-Item -ItemType Directory -Path $DstDir -Force | Out-Null
    }
    $copied = 0
    $files = @(Get-ChildItem -Path $SrcDir -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        $dstFile = Join-Path $DstDir $f.Name
        if (-not (Test-Path $dstFile)) {
            Copy-Item -Path $f.FullName -Destination $dstFile -Force
            $copied++
        }
        else {
            $dstItem = Get-Item -Path $dstFile
            if ($f.LastWriteTimeUtc -gt $dstItem.LastWriteTimeUtc.AddSeconds(2)) {
                Copy-Item -Path $f.FullName -Destination $dstFile -Force
                $copied++
            }
        }
    }
    return $copied
}

function Ensure-SharedSkillsConfig {
    param(
        [string]$ConfigDir = $LocalConfigDir,
        [string]$SharedDir = $CloudSharedSkillsDir
    )
    if (-not (Test-Path $SharedDir)) {
        New-Item -ItemType Directory -Path $SharedDir -Force | Out-Null
    }
    if (-not (Test-Path $ConfigDir)) {
        New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    }

    $normalizedSharedPath = ($SharedDir -replace '\\', '/').TrimEnd('/')
    $skillsJsonPath = Join-Path $ConfigDir "skills.json"

    $existingObj = $null
    if (Test-Path $skillsJsonPath) {
        try {
            $raw = Get-Content -Path $skillsJsonPath -Raw -Encoding UTF8
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $existingObj = $raw | ConvertFrom-Json
            }
        }
        catch {
            Write-Warning "读取 skills.json 失败，将保留备份并重建: $_"
            Copy-Item -Path $skillsJsonPath -Destination ($skillsJsonPath + ".bak") -Force -ErrorAction SilentlyContinue
            $existingObj = $null
        }
    }

    $entries = @()
    if ($existingObj -and $existingObj.entries) {
        foreach ($item in $existingObj.entries) {
            if ($item) {
                $entries += $item
            }
        }
    }

    $alreadyRegistered = $false
    foreach ($entry in $entries) {
        if ($entry.path) {
            $norm = ($entry.path -replace '\\', '/').TrimEnd('/')
            if ($norm.Equals($normalizedSharedPath, [System.StringComparison]::OrdinalIgnoreCase)) {
                $alreadyRegistered = $true
                break
            }
        }
    }

    if ($alreadyRegistered) {
        return $false
    }

    $entries += [pscustomobject]@{ path = $normalizedSharedPath }
    $outObj = [ordered]@{}
    if ($existingObj -and $existingObj.inherits) {
        $outObj["inherits"] = $existingObj.inherits
    }
    $outObj["entries"] = $entries

    $json = $outObj | ConvertTo-Json -Depth 6
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($skillsJsonPath, $json, $utf8NoBom)
    return $true
}

function Backup-LocalData {
    param(
        [string]$Reason = "manual",
        [switch]$ShowProgress,
        [int]$TotalStages = 5
    )

    if (-not (Test-Path $LocalRoot)) {
        return $null
    }
    $bakSw = [System.Diagnostics.Stopwatch]::StartNew()
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $backupDir = Join-Path $BackupRoot "${Reason}_${timestamp}"
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null

    $totalSteps = $SyncDirs.Count + 1
    $step = 0
    foreach ($dirName in $SyncDirs) {
        $step++
        if ($ShowProgress) {
            $pct = (($step - 1) / $totalSteps) * 100.0
            $bar = Format-ProgressBar -Percent $pct
            Write-ProgressLine -Text ("[1/{0}] 备份本地数据  {1} {2,3:F0}% ({3})" -f $TotalStages, $bar, $pct, $dirName) -Color "Cyan"
            Set-SyncWindowTitle ("Antigravity 备份中 [{0}%] {1}" -f [int][math]::Round($pct), $dirName)
        }
        $src = Join-Path $LocalRoot $dirName
        if (Test-Path $src) {
            $dst = Join-Path $backupDir $dirName
            if ($dirName -eq "brain") {
                Invoke-MirrorDir -SourceDir $src -DestDir $dst -ExcludeDirs $BrainExcludeDirs
            }
            else {
                Invoke-MirrorDir -SourceDir $src -DestDir $dst
            }
        }
    }
    $step++
    if ($ShowProgress) {
        $pct = (($step - 1) / $totalSteps) * 100.0
        $bar = Format-ProgressBar -Percent $pct
        Write-ProgressLine -Text ("[1/{0}] 备份本地数据  {1} {2,3:F0}% (索引文件)" -f $TotalStages, $bar, $pct) -Color "Cyan"
    }
    foreach ($fileName in $SyncFiles) {
        $srcFile = Join-Path $LocalRoot $fileName
        if (Test-Path $srcFile) {
            Copy-Item -Path $srcFile -Destination (Join-Path $backupDir $fileName) -Force
        }
    }

    # Prune older backups, keep latest $MaxLocalBackups (never prune _conflicts)
    Remove-OldLocalBackups
    $bakSw.Stop()
    if ($ShowProgress) {
        $bar = Format-ProgressBar -Percent 100
        Write-ProgressLine -Text ("[1/{0}] 备份本地数据  {1} 100% ({2}/{2} 项完成, {3:F1}s)" -f $TotalStages, $bar, $totalSteps, $bakSw.Elapsed.TotalSeconds) -Final -Color "Green"
    }
    return $backupDir
}

function Wait-ForAntigravityExitInteractive {
    while ($true) {
        $running = @(Get-RunningAntigravityProcesses)
        if ($running.Count -eq 0) {
            return $true
        }
        Write-Host ""
        Write-Host "[提示] 检测到 Antigravity 仍在运行（共 $($running.Count) 个进程）。" -ForegroundColor Yellow
        Write-Host "请先彻底退出 Antigravity（注意检查右下角系统托盘是否有图标，若有请右键退出）。" -ForegroundColor Yellow
        if ($NonInteractive) {
            Write-RemoteLaunchLog "非交互模式下检测到 Antigravity 仍在运行（共 $($running.Count) 个进程），已取消操作。" "WARN"
            return $false
        }
        $ans = Read-Host "退出完成后按 [Enter] 重新检查，或输入 Q 取消操作"
        if ($ans -match "^[qQ]$") {
            Write-Host "已取消操作。" -ForegroundColor Red
            return $false
        }
    }
}

function New-SyncMetadata {
    $nowUtc = (Get-Date).ToUniversalTime()
    return @{
        syncId        = [guid]::NewGuid().ToString()
        machineName   = $env:COMPUTERNAME
        userName      = $env:USERNAME
        syncTimeUtc   = $nowUtc.ToString("o")
        syncTimeLocal = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    }
}

function Show-Status {
    $exe = Get-AntigravityExe
    $procGroups = Get-AntigravityProcessGroups
    $cloudMeta = Read-JsonFile -Path $CloudMetaPath
    $localMeta = Read-JsonFile -Path $LocalMetaPath
    $localConvCount = @(Get-ChildItem -Path (Join-Path $LocalRoot "conversations") -Filter "*.db" -File -ErrorAction SilentlyContinue).Count
    $cloudConvCount = @(Get-ChildItem -Path (Join-Path $CloudDataDir "conversations") -Filter "*.db" -File -ErrorAction SilentlyContinue).Count
    $localCliConvCount = @(Get-ChildItem -Path (Join-Path $LocalCliRoot "conversations") -Filter "*.db" -File -ErrorAction SilentlyContinue).Count
    $cloudCliConvCount = @(Get-ChildItem -Path (Join-Path $CloudCliDataDir "conversations") -Filter "*.db" -File -ErrorAction SilentlyContinue).Count

    $localRuleCount = @(Get-ChildItem -Path $LocalRulesDir -File -ErrorAction SilentlyContinue).Count
    $cloudRuleCount = @(Get-ChildItem -Path $CloudRulesDir -File -ErrorAction SilentlyContinue).Count
    $localSharedProjCount = Get-SharedProjectCount -Dir $LocalProjectsDir
    $cloudSharedProjCount = Get-SharedProjectCount -Dir $CloudProjectsDir
    $sharedDriveUpper = (Get-SharedCloudDriveLetter).ToUpperInvariant()
    $conflictArchiveCount = if (Test-Path $ConflictRoot) { @(Get-ChildItem -Path $ConflictRoot -Directory -ErrorAction SilentlyContinue).Count } else { 0 }
    $skillsJsonPath = Join-Path $LocalConfigDir "skills.json"
    $sharedMounted = $false
    if (Test-Path $skillsJsonPath) {
        try {
            $skObj = Get-Content -Path $skillsJsonPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $normTarget = ($CloudSharedSkillsDir -replace '\\', '/').TrimEnd('/')
            foreach ($e in @($skObj.entries)) {
                if ($e.path -and (($e.path -replace '\\', '/').TrimEnd('/')).Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $sharedMounted = $true
                    break
                }
            }
        }
        catch {
            $sharedMounted = $false
        }
    }

    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "Antigravity Google Drive 同步状态" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "同步模式     : 安全合并模式 (只增不减 + SQLite 索引合并)"
    Write-Host "本地数据目录 : $LocalRoot ($localConvCount 个对话)"
    Write-Host "云端同步目录 : $CloudDataDir ($cloudConvCount 个对话)"
    Write-Host "AGY CLI 本地 : $LocalCliRoot ($localCliConvCount 个对话)"
    Write-Host "AGY CLI 云端 : $CloudCliDataDir ($cloudCliConvCount 个对话)"
    Write-Host "全局规则目录 : $LocalRulesDir ($localRuleCount 条) / 云端 ($cloudRuleCount 条)"
    Write-Host "共享项目配置 : 本地 $localSharedProjCount 个 / 云端 $cloudSharedProjCount 个 (仅 ${sharedDriveUpper}:\ 共享路径)"
    Write-Host "共享 Skills  : $CloudSharedSkillsDir ($(if ($sharedMounted) { '已挂载' } else { '未挂载' }))"
    if ($conflictArchiveCount -gt 0) {
        Write-Host "冲突保留记录 : $conflictArchiveCount 次 (目录: $ConflictRoot)" -ForegroundColor Yellow
    }
    Write-Host "主程序路径   : $(if ($exe) { $exe } else { '未找到' })"
    $statusProcText = if ($procGroups.AllTrackedCount -gt 0) {
        "运行中 (主程序 $($procGroups.MainProcs.Count) / 界面子进程 $($procGroups.UiHelperProcs.Count) / language_server $($procGroups.LsProcs.Count) / 插件后台 $($procGroups.SidecarProcs.Count))"
    }
    else {
        "未运行"
    }
    Write-Host "当前运行状态 : $statusProcText"
    $locScript = Get-LocalizationScript
    $isLoc = Test-AntigravityLocalized -ExePath $exe
    $locText = if ($isLoc) { "已汉化" } elseif ($locScript) { "未汉化 (下次通过同步器启动时将自动注入)" } else { "未汉化 (未找到本地汉化仓库)" }
    Write-Host "客户端汉化   : $locText"
    $proxyInfo = Resolve-LocalProxy
    $proxyText = if ($proxyInfo) { "http://$($proxyInfo.Host):$($proxyInfo.Port) ($($proxyInfo.Source))" } else { "未检测到可用本地代理 (直连)" }
    Write-Host "本地代理检测 : $proxyText"
    Write-Host ""
    if ($cloudMeta) {
        Write-Host "云端最新记录 : $($cloudMeta.syncTimeLocal) | 设备: $($cloudMeta.machineName) ($($cloudMeta.userName))"
        Write-Host "云端 Sync ID : $($cloudMeta.syncId)"
    }
    else {
        Write-Host "云端最新记录 : 尚无同步记录"
    }
    if ($localMeta) {
        Write-Host "本地同步基准 : $($localMeta.syncTimeLocal) | 设备: $($localMeta.machineName)"
        Write-Host "本地 Sync ID : $($localMeta.syncId)"
    }
    else {
        Write-Host "本地同步基准 : 尚无记录"
    }
    Write-Host "========================================" -ForegroundColor Cyan
}

function Invoke-Upload {
    if (-not (Wait-ForAntigravityExitInteractive)) {
        return
    }
    if (-not (Test-Path $LocalRoot)) {
        Write-Host "[错误] 未找到本地 Antigravity 数据目录: $LocalRoot" -ForegroundColor Red
        return
    }

    Write-Host "等待 SQLite 写入落盘..." -ForegroundColor Gray
    Start-Sleep -Seconds 2

    $cloudMeta = Read-JsonFile -Path $CloudMetaPath
    $localMeta = Read-JsonFile -Path $LocalMetaPath

    if ($cloudMeta -and ((-not $localMeta) -or ($cloudMeta.syncId -ne $localMeta.syncId))) {
        Write-Host ""
        Write-Host "[提示] 云端最新记录来自 $($cloudMeta.machineName) @ $($cloudMeta.syncTimeLocal)。" -ForegroundColor Yellow
        Write-Host "将以「安全合并模式」上传，不会删除云端已有的对话记录。" -ForegroundColor Cyan
        if (-not $NonInteractive) {
            $confirm = Read-Host "是否继续安全合并上传？[Y/n]"
            if (-not [string]::IsNullOrWhiteSpace($confirm) -and ($confirm -notmatch "^[yY]$")) {
                Write-Host "已取消上传。" -ForegroundColor Red
                return
            }
        }
        else {
            Write-RemoteLaunchLog "非交互上传：云端最新记录来自 $($cloudMeta.machineName) @ $($cloudMeta.syncTimeLocal)，直接执行安全合并上传。"
        }
    }

    Write-Host "正在以安全合并模式同步本地对话到云端..." -ForegroundColor Cyan
    $script:LastSyncConflicts = @()
    $baselineUtc = Get-SyncBaselineUtc
    $conflictSessionDir = Join-Path $ConflictRoot ("upload_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
    Sync-DataMerge -SourceRoot $LocalRoot -DestRoot $CloudDataDir -StageOffset 0 -TotalStages 4 -SrcRulesDir $LocalRulesDir -DstRulesDir $CloudRulesDir -SrcProjectsDir $LocalProjectsDir -DstProjectsDir $CloudProjectsDir -BaselineUtc $baselineUtc -ConflictSessionDir $conflictSessionDir -TitlePrefix "Antigravity 手动上传"
    Sync-CliDataMerge -SourceRoot $LocalCliRoot -DestRoot $CloudCliDataDir -Label "AGY CLI 上传" -BaselineUtc $baselineUtc -ConflictSessionDir $conflictSessionDir
    if (Ensure-SharedSkillsConfig) {
        Write-Host "共享 Skills: 已自动挂载 $CloudSharedSkillsDir" -ForegroundColor Gray
    }

    $meta = New-SyncMetadata
    Write-JsonFile -Path $CloudMetaPath -Data $meta
    Write-JsonFile -Path $LocalMetaPath -Data $meta
    Show-ConflictSummary

    Write-Host ""
    Write-Host "[成功] 对话记录已安全合并上传至云端目录！" -ForegroundColor Green
    Write-Host "同步时间: $($meta.syncTimeLocal) | Sync ID: $($meta.syncId)" -ForegroundColor Green
    Write-Host "提醒: 切换电脑前请确认右下角 Google Drive 托盘图标已显示同步完成。" -ForegroundColor Yellow
}

function Invoke-Download {
    if (-not (Wait-ForAntigravityExitInteractive)) {
        return
    }
    if (-not (Test-Path $CloudDataDir)) {
        Write-Host "[错误] 云端尚无对话数据目录: $CloudDataDir" -ForegroundColor Red
        return
    }

    Write-Host "正在以安全合并模式从云端拉取对话到本地（写入前自动差异备份）..." -ForegroundColor Cyan
    $diffBackupDir = Join-Path $BackupRoot ("before_download_diff_" + (Get-Date -Format "yyyyMMdd_HHmmss"))

    $script:LastSyncConflicts = @()
    $baselineUtc = Get-SyncBaselineUtc
    $conflictSessionDir = Join-Path $ConflictRoot ("download_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
    Sync-DataMerge -SourceRoot $CloudDataDir -DestRoot $LocalRoot -StageOffset 0 -TotalStages 4 -SrcRulesDir $CloudRulesDir -DstRulesDir $LocalRulesDir -SrcProjectsDir $CloudProjectsDir -DstProjectsDir $LocalProjectsDir -BaselineUtc $baselineUtc -ConflictSessionDir $conflictSessionDir -BackupBeforeOverwriteDir $diffBackupDir -TitlePrefix "Antigravity 手动下载"
    Sync-CliDataMerge -SourceRoot $CloudCliDataDir -DestRoot $LocalCliRoot -Label "AGY CLI 下载" -BaselineUtc $baselineUtc -ConflictSessionDir $conflictSessionDir
    if (Ensure-SharedSkillsConfig) {
        Write-Host "共享 Skills: 已自动挂载 $CloudSharedSkillsDir" -ForegroundColor Gray
    }

    if (Test-Path $CloudMetaPath) {
        Copy-Item -Path $CloudMetaPath -Destination $LocalMetaPath -Force
    }
    Show-ConflictSummary

    $cloudMeta = Read-JsonFile -Path $CloudMetaPath
    Write-Host ""
    Write-Host "[成功] 已从云端安全合并最新对话到本地！" -ForegroundColor Green
    if ($cloudMeta) {
        Write-Host "同步来源: $($cloudMeta.machineName) | 上传时间: $($cloudMeta.syncTimeLocal)" -ForegroundColor Green
    }
}

function Test-CloudHasUpdates {
    $cloudConvDir = Join-Path $CloudDataDir "conversations"
    $localConvDir = Join-Path $LocalRoot "conversations"
    if (-not (Test-Path $cloudConvDir)) {
        return $false
    }
    $cloudDbs = @(Get-ChildItem -Path $cloudConvDir -Filter "*.db" -File -ErrorAction SilentlyContinue)
    foreach ($cDb in $cloudDbs) {
        $cMtime = Get-SqliteEffectiveMtimeUtc -Dir $cloudConvDir -DbFileName $cDb.Name
        $lMtime = Get-SqliteEffectiveMtimeUtc -Dir $localConvDir -DbFileName $cDb.Name
        if (-not $lMtime) {
            return $true
        }
        if ($cMtime -gt $lMtime.AddSeconds(2)) {
            return $true
        }
    }
    return $false
}

function Invoke-Launch {
    $launchMutex = $null
    $mutexAcquired = $false
    try {
        $createdNew = $false
        $launchMutex = New-Object System.Threading.Mutex($false, "Local\AntigravityGDriveSyncLaunch", [ref]$createdNew)
        try {
            $mutexAcquired = $launchMutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $mutexAcquired = $true
        }
        if (-not $mutexAcquired) {
            Write-Host "[提示] 已有另一个自动同步启动实例正在运行，已跳过重复启动。" -ForegroundColor Yellow
            Write-RemoteLaunchLog "已有另一个 sync_antigravity.ps1 -Mode launch 实例正在运行，跳过重复启动。" "WARN"
            return
        }

        Write-RemoteLaunchLog "开始执行自动同步启动流程 (NonInteractive=$NonInteractive)。"

        $startGroups = Get-AntigravityProcessGroups
        if ($startGroups.MainProcs.Count -eq 0 -and $startGroups.UiHelperProcs.Count -eq 0 -and $startGroups.LsProcs.Count -eq 0 -and ($startGroups.SidecarProcs.Count -gt 0 -or $startGroups.SidecarWrapperProcs.Count -gt 0)) {
            Write-Host "[提示] 检测到上次残留的 $($startGroups.SidecarProcs.Count) 个插件后台进程（主程序未运行），正在自动清理后启动..." -ForegroundColor Yellow
            Write-RemoteLaunchLog "检测到上次残留的 $($startGroups.SidecarProcs.Count) 个插件后台进程（主程序未运行），正在自动清理后启动。" "WARN"
            Stop-AntigravityBackgroundResidue
            Start-Sleep -Seconds 1
        }
        elseif ($startGroups.MainProcs.Count -gt 0 -or $startGroups.UiHelperProcs.Count -gt 0 -or $startGroups.LsProcs.Count -gt 0) {
            Write-Host "[警告] 检测到 Antigravity 已经在运行中！为防止损坏对话数据库，请先退出当前 Antigravity 再使用自动同步启动器。" -ForegroundColor Red
            Write-RemoteLaunchLog "检测到 Antigravity 已在运行中（主程序: $($startGroups.MainProcs.Count), 界面子进程: $($startGroups.UiHelperProcs.Count), language_server: $($startGroups.LsProcs.Count)），已安全跳过重复启动。" "WARN"
            if (-not $NonInteractive) {
                Read-Host "按回车键关闭窗口"
            }
            return
        }

        $exe = Get-AntigravityExe
        if (-not $exe) {
            Write-Host "[错误] 未找到 Antigravity.exe，请确认已安装 Antigravity。" -ForegroundColor Red
            Write-RemoteLaunchLog "未找到 Antigravity.exe，终止启动。" "ERROR"
            if (-not $NonInteractive) {
                Read-Host "按回车键关闭窗口"
            }
            return
        }

        $cloudMeta = Read-JsonFile -Path $CloudMetaPath
        $localMeta = Read-JsonFile -Path $LocalMetaPath

        $script:LastSyncConflicts = @()
        $pullBaselineUtc = Get-SyncBaselineUtc
        $pullConflictDir = Join-Path $ConflictRoot ("launch_pull_" + (Get-Date -Format "yyyyMMdd_HHmmss"))

        if ((Test-Path $CloudDataDir) -and $cloudMeta) {
            Write-Host "----------------------------------------------------------------" -ForegroundColor DarkCyan
            Write-Host "云端最新记录: $($cloudMeta.machineName) ($($cloudMeta.userName)) @ $($cloudMeta.syncTimeLocal)" -ForegroundColor Cyan
            if ($cloudMeta.machineName -eq $env:COMPUTERNAME) {
                Write-Host "提示: 云端最新记录来自本机；若刚在另一台电脑用过却没看到对方记录，请先重启 Google Drive 刷新。" -ForegroundColor Yellow
            }
            Write-Host "----------------------------------------------------------------" -ForegroundColor DarkCyan

            $needPull = (-not $localMeta) -or ($cloudMeta.syncId -ne $localMeta.syncId) -or (Test-CloudHasUpdates)
            if (-not $needPull) {
                Write-Host "本地已是最新同步版本，直接启动 Antigravity..." -ForegroundColor Green
                Write-RemoteLaunchLog "本地已是最新同步版本 (syncId=$($cloudMeta.syncId))，跳过全量合并拉取。"
                $rulesPulled = Sync-RulesMerge -SrcDir $CloudRulesDir -DstDir $LocalRulesDir
                if ($rulesPulled -gt 0) {
                    Write-Host "全局规则同步: 已从云端拉取更新 $rulesPulled 条全局规则。" -ForegroundColor Cyan
                }
                $projectsPulled = Sync-SharedProjectsMerge -SrcDir $CloudProjectsDir -DstDir $LocalProjectsDir
                if ($projectsPulled -gt 0) {
                    Write-Host "共享项目同步: 已从云端拉取更新 $projectsPulled 个共享项目配置。" -ForegroundColor Cyan
                }
            }
            else {
                Write-Host "正在安全合并云端对话（写入前自动差异备份，只增不减，不会丢失本机已有对话）..." -ForegroundColor Cyan
                Write-RemoteLaunchLog "检测到云端更新（来自 $($cloudMeta.machineName) @ $($cloudMeta.syncTimeLocal)），开始安全合并拉取（写前差异备份）..."
                Write-Host ""
                $diffBackupDir = Join-Path $BackupRoot ("before_launch_diff_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
                Sync-DataMerge -SourceRoot $CloudDataDir -DestRoot $LocalRoot -StageOffset 0 -TotalStages 4 -SrcRulesDir $CloudRulesDir -DstRulesDir $LocalRulesDir -SrcProjectsDir $CloudProjectsDir -DstProjectsDir $LocalProjectsDir -BaselineUtc $pullBaselineUtc -ConflictSessionDir $pullConflictDir -BackupBeforeOverwriteDir $diffBackupDir -TitlePrefix "Antigravity 拉取同步"
                Copy-Item -Path $CloudMetaPath -Destination $LocalMetaPath -Force
                Write-Host "云端对话安全合并完成！" -ForegroundColor Green
                Write-RemoteLaunchLog "云端对话安全合并完成（冲突数: $($script:LastSyncConflicts.Count)）。"
            }
        }
        else {
            Write-Host "云端尚无历史数据，将直接启动 Antigravity，退出后会自动完成首次上传。" -ForegroundColor Cyan
            Write-RemoteLaunchLog "云端尚无历史数据，直接启动 Antigravity。"
            $rulesPulled = Sync-RulesMerge -SrcDir $CloudRulesDir -DstDir $LocalRulesDir
            if ($rulesPulled -gt 0) {
                Write-Host "全局规则同步: 已从云端拉取更新 $rulesPulled 条全局规则。" -ForegroundColor Cyan
            }
            $projectsPulled = Sync-SharedProjectsMerge -SrcDir $CloudProjectsDir -DstDir $LocalProjectsDir
            if ($projectsPulled -gt 0) {
                Write-Host "共享项目同步: 已从云端拉取更新 $projectsPulled 个共享项目配置。" -ForegroundColor Cyan
            }
        }

        if (Ensure-SharedSkillsConfig) {
            Write-Host "共享 Skills: 已在本机自动挂载 $CloudSharedSkillsDir" -ForegroundColor Cyan
        }

        if (Test-Path $CloudCliDataDir) {
            Sync-CliDataMerge -SourceRoot $CloudCliDataDir -DestRoot $LocalCliRoot -Label "AGY CLI 启动拉取" -BaselineUtc $pullBaselineUtc -ConflictSessionDir $pullConflictDir
        }
        Show-ConflictSummary

        $exeDir = Split-Path -Path $exe -Parent
        Invoke-EnsureLocalized -ExeDir $exeDir

        Write-Host ""
        Write-Host "正在启动 Antigravity..." -ForegroundColor Cyan
        $proxyKeys = @("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY")
        $savedEnv = @{}
        foreach ($k in $proxyKeys) {
            $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k, "Process")
        }
        try {
            $proxyInfo = Resolve-LocalProxy
            if ($proxyInfo) {
                $httpProxyUrl = "http://$($proxyInfo.Host):$($proxyInfo.Port)"
                $socksProxyUrl = "socks5://$($proxyInfo.Host):$($proxyInfo.Port)"
                [Environment]::SetEnvironmentVariable("HTTP_PROXY", $httpProxyUrl, "Process")
                [Environment]::SetEnvironmentVariable("HTTPS_PROXY", $httpProxyUrl, "Process")
                [Environment]::SetEnvironmentVariable("ALL_PROXY", $socksProxyUrl, "Process")
                [Environment]::SetEnvironmentVariable("NO_PROXY", "127.0.0.1,localhost,::1", "Process")
                Write-Host "[代理] 已为 Antigravity 注入进程级代理: $httpProxyUrl (来源: $($proxyInfo.Source))" -ForegroundColor Green
                Write-RemoteLaunchLog "正在启动 Antigravity.exe（已注入代理 $httpProxyUrl，来源: $($proxyInfo.Source)）。"
            }
            else {
                Write-Host "[代理] 未检测到可用本地代理端口，将以直连模式启动 Antigravity。" -ForegroundColor Yellow
                Write-RemoteLaunchLog "正在启动 Antigravity.exe（未检测到本地代理，直连模式）。" "WARN"
            }
            $launchArgs = @("--remote-debugging-port=0")
            Write-Host "[启动] 已附带启动参数: $($launchArgs -join ' ')（支持插件悬浮胶囊挂载）" -ForegroundColor DarkCyan
            $launchStartLocal = Get-Date
            $electronMainLog = Join-Path $env:APPDATA "Antigravity\logs\main.log"
            $outLog = Join-Path $env:TEMP "antigravity_launch_out.log"
            $errLog = Join-Path $env:TEMP "antigravity_launch_err.log"
            try {
                Start-Process -FilePath $exe -ArgumentList $launchArgs -WorkingDirectory $exeDir -RedirectStandardOutput $outLog -RedirectStandardError $errLog | Out-Null
            }
            catch {
                Start-Process -FilePath $exe -ArgumentList $launchArgs -WorkingDirectory $exeDir | Out-Null
            }
        }
        finally {
            foreach ($k in $proxyKeys) {
                [Environment]::SetEnvironmentVariable($k, $savedEnv[$k], "Process")
            }
        }

        Write-Host ""
        Write-Host "================================================================" -ForegroundColor Green
        Write-Host "Antigravity 已启动！请保持此窗口打开（可最小化）。" -ForegroundColor Green
        Write-Host "使用完毕请彻底退出 Antigravity（若右下角托盘有图标请右键退出），" -ForegroundColor Yellow
        Write-Host "退出后本窗口会自动将新对话上传同步到 Google Drive。" -ForegroundColor Yellow
        Write-Host "================================================================" -ForegroundColor Green

        # Wait up to 30 seconds for Antigravity process to appear
        $appeared = $false
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Seconds 1
            if ((@(Get-RunningAntigravityProcesses)).Count -gt 0) {
                $appeared = $true
                break
            }
        }

        if (-not $appeared) {
            Write-Host "[警告] 等待 Antigravity 启动超时，未检测到运行进程，已跳过自动上传。" -ForegroundColor Yellow
            Write-RemoteLaunchLog "等待 Antigravity 启动超时（30s 内未检测到进程），跳过自动上传。" "WARN"
            if (-not $NonInteractive) {
                Read-Host "按回车键关闭窗口"
            }
            return
        }

        Write-RemoteLaunchLog "Antigravity 进程已启动，后台退出上传守护已就位。"

        # Monitor until all Antigravity processes exit (with orphan language_server/sidecar & headless shutdown timeout guard)
        $shutdownWaitStart = $null
        $lsTimeoutSec = 20
        $bgCleanedCleanly = $false
        while ($true) {
            $groups = Get-AntigravityProcessGroups
            $guiCount = $groups.MainProcs.Count + $groups.UiHelperProcs.Count
            $bgCount = $groups.LsProcs.Count + $groups.SidecarProcs.Count + $groups.SidecarWrapperProcs.Count

            if ($guiCount -eq 0 -and $bgCount -eq 0) {
                if ($shutdownWaitStart) {
                    $bgCleanedCleanly = $true
                }
                break
            }

            $hasMainWindow = (@($groups.MainProcs | Where-Object { $_.HasVisibleWindow }).Count -gt 0)
            $inShutdownWait = $false
            $waitReason = ""
            if ($guiCount -eq 0 -and $bgCount -gt 0) {
                $inShutdownWait = $true
                $waitReason = "residue"
            }
            elseif ($guiCount -gt 0 -and (-not $hasMainWindow) -and (Test-AntigravityShutdownLogged -LaunchOutLog $outLog -ElectronMainLog $electronMainLog -SinceLocal $launchStartLocal)) {
                $inShutdownWait = $true
                $waitReason = "headless_shutdown"
            }

            if (-not $inShutdownWait) {
                if ($shutdownWaitStart) {
                    $shutdownWaitStart = $null
                    Write-ProgressLine -Text "检测到主程序仍在运行，继续等待使用完成..." -Final -Color "Cyan"
                    Set-SyncWindowTitle "Antigravity (自动同步)"
                }
                Start-Sleep -Seconds 3
                continue
            }

            if (-not $shutdownWaitStart) {
                $shutdownWaitStart = [DateTime]::UtcNow
            }
            $waitedSec = [int][math]::Floor(([DateTime]::UtcNow - $shutdownWaitStart).TotalSeconds)

            if ($waitReason -eq "residue") {
                Write-ProgressLine -Text ("主程序已退出，正在等待后台进程正常关闭 (已等待 {0}/{1} 秒, language_server: {2}, 插件后台: {3})..." -f $waitedSec, $lsTimeoutSec, $groups.LsProcs.Count, $groups.SidecarProcs.Count) -Color "Yellow"
            }
            else {
                Write-ProgressLine -Text ("检测到 Antigravity 已触发退出，正在等待后台关停 (已等待 {0}/{1} 秒, 主进程: {2}, language_server: {3}, 插件后台: {4})..." -f $waitedSec, $lsTimeoutSec, $groups.MainProcs.Count, $groups.LsProcs.Count, $groups.SidecarProcs.Count) -Color "Yellow"
            }
            Set-SyncWindowTitle ("Antigravity 正在退出 ({0}/{1}s)" -f $waitedSec, $lsTimeoutSec)

            if ($waitedSec -ge $lsTimeoutSec) {
                Write-ProgressLine -Text ("[提示] 后台进程超过 {0} 秒未自行退出，正在结束残留进程以继续同步..." -f $lsTimeoutSec) -Final -Color "Yellow"
                Write-RemoteLaunchLog "退出等待超时 (${lsTimeoutSec}s, reason=$waitReason)，正在清理 language_server 与残留插件进程 (LS=$($groups.LsProcs.Count), Sidecar=$($groups.SidecarProcs.Count), Main=$($groups.MainProcs.Count))。" "WARN"
                Stop-AntigravityBackgroundResidue

                for ($k = 0; $k -lt 5; $k++) {
                    Start-Sleep -Seconds 1
                    $remainGroups = Get-AntigravityProcessGroups
                    if (($remainGroups.MainProcs.Count + $remainGroups.UiHelperProcs.Count) -eq 0) {
                        break
                    }
                }

                $finalGroups = Get-AntigravityProcessGroups
                $finalHasWindow = (@($finalGroups.MainProcs | Where-Object { $_.HasVisibleWindow }).Count -gt 0)
                if (-not $finalHasWindow) {
                    foreach ($gp in @($finalGroups.MainProcs + $finalGroups.UiHelperProcs)) {
                        Stop-Process -Id $gp.Id -Force -ErrorAction SilentlyContinue
                    }
                    Stop-AntigravityBackgroundResidue
                    Start-Sleep -Seconds 2
                }
                break
            }
            Start-Sleep -Seconds 2
        }

        if ($bgCleanedCleanly) {
            Write-ProgressLine -Text "后台进程已正常关闭。" -Final -Color "Green"
        }
        Set-SyncWindowTitle "Antigravity (自动同步)"

        Write-Host ""
        Write-Host "检测到 Antigravity 已完全退出，等待 SQLite 落盘后安全合并上传..." -ForegroundColor Cyan
        Write-RemoteLaunchLog "检测到 Antigravity 已完全退出，开始安全合并上传..."
        Start-Sleep -Seconds 2

        try {
            $script:LastSyncConflicts = @()
            $uploadBaselineUtc = Get-SyncBaselineUtc
            $uploadConflictDir = Join-Path $ConflictRoot ("launch_upload_" + (Get-Date -Format "yyyyMMdd_HHmmss"))
            Sync-DataMerge -SourceRoot $LocalRoot -DestRoot $CloudDataDir -StageOffset 0 -TotalStages 4 -SrcRulesDir $LocalRulesDir -DstRulesDir $CloudRulesDir -SrcProjectsDir $LocalProjectsDir -DstProjectsDir $CloudProjectsDir -BaselineUtc $uploadBaselineUtc -ConflictSessionDir $uploadConflictDir -TitlePrefix "Antigravity 上传同步"
            Sync-CliDataMerge -SourceRoot $LocalCliRoot -DestRoot $CloudCliDataDir -Label "AGY CLI 退出上传" -BaselineUtc $uploadBaselineUtc -ConflictSessionDir $uploadConflictDir
            $meta = New-SyncMetadata
            Write-JsonFile -Path $CloudMetaPath -Data $meta
            Write-JsonFile -Path $LocalMetaPath -Data $meta
            Show-ConflictSummary

            Write-Host ""
            Write-Host "[成功] 本次对话记录已自动同步到 Google Drive！" -ForegroundColor Green
            Write-Host "同步时间: $($meta.syncTimeLocal) | Sync ID: $($meta.syncId)" -ForegroundColor Green
            Write-Host "请等待右下角 Google Drive 托盘图标完成上传后再关机或切换电脑。" -ForegroundColor Yellow
            Write-Host ""
            Write-RemoteLaunchLog "退出自动上传成功 (Sync ID: $($meta.syncId), 冲突数: $($script:LastSyncConflicts.Count))。"
            if ($script:LastSyncConflicts.Count -gt 0) {
                if (-not $NonInteractive) {
                    Read-Host "检测到双端并发修改冲突（已保留冲突副本），确认后按回车键关闭窗口"
                }
            }
            else {
                if (-not $NonInteractive) {
                    Write-Host "窗口将在 3 秒后自动关闭..." -ForegroundColor Gray
                    Start-Sleep -Seconds 3
                }
            }
        }
        catch {
            Write-Host ""
            Write-Host "[错误] 自动上传失败: $_" -ForegroundColor Red
            Write-Host "请稍后双击 运行 手动上传到云端.bat 进行补传。" -ForegroundColor Yellow
            Write-RemoteLaunchLog "退出自动上传失败: $_" "ERROR"
            if (-not $NonInteractive) {
                Read-Host "按回车键关闭窗口"
            }
        }
    }
    finally {
        if ($launchMutex) {
            if ($mutexAcquired) {
                try { $launchMutex.ReleaseMutex() } catch {}
            }
            try { $launchMutex.Dispose() } catch {}
        }
    }
}

function New-DesktopShortcut {
    $desktopDir = [Environment]::GetFolderPath("Desktop")
    $shortcutPath = Join-Path $desktopDir "Antigravity (自动同步).lnk"
    $scriptPath = Join-Path $CloudRoot "sync_antigravity.ps1"
    $exe = Get-AntigravityExe

    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $shortcut.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptPath`" -Mode launch"
    $shortcut.WorkingDirectory = $CloudRoot
    if ($exe) {
        $shortcut.IconLocation = "$exe,0"
    }
    $shortcut.Description = "启动 Antigravity 并通过 Google Drive 自动同步对话"
    $shortcut.Save()

    Write-Host "[成功] 已在桌面创建快捷方式: $shortcutPath" -ForegroundColor Green
    Write-Host "指向目标: $($shortcut.TargetPath) $($shortcut.Arguments)" -ForegroundColor Gray
}

function Invoke-Merge {
    if (-not (Wait-ForAntigravityExitInteractive)) {
        return
    }

    Write-Host "等待 SQLite 写入落盘..." -ForegroundColor Gray
    Start-Sleep -Seconds 2

    if (-not (Test-Path $BackupRoot)) {
        Write-Host "[错误] 未找到本地备份目录: $BackupRoot" -ForegroundColor Red
        return
    }

    $backups = @(Get-ChildItem -Path $BackupRoot -Directory | Where-Object { $_.Name -ne "_conflicts" } | Sort-Object CreationTime -Descending)
    if ($backups.Count -eq 0) {
        Write-Host "[错误] 备份目录中没有可用的备份。" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "可用的本地备份列表（按时间从新到旧）" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan
    for ($i = 0; $i -lt $backups.Count; $i++) {
        $bDir = $backups[$i]
        $bConvDir = Join-Path $bDir.FullName "conversations"
        $dbCount = if (Test-Path $bConvDir) { @(Get-ChildItem -Path $bConvDir -Filter "*.db" -File -ErrorAction SilentlyContinue).Count } else { 0 }
        Write-Host ("  [{0}] {1}  ({2} 个对话)" -f ($i + 1), $bDir.Name, $dbCount)
    }
    Write-Host ""
    $sel = Read-Host "请输入要合并的备份编号（直接按 [Enter] 默认选 1，输入 Q 取消）"
    if ($sel -match "^[qQ]$") {
        Write-Host "已取消合并。" -ForegroundColor Red
        return
    }
    $idx = 0
    if (-not [string]::IsNullOrWhiteSpace($sel)) {
        if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $backups.Count) {
            Write-Host "[错误] 无效的编号: $sel" -ForegroundColor Red
            return
        }
        $idx = $idx - 1
    }
    $selectedBackup = $backups[$idx]
    Write-Host "已选择备份: $($selectedBackup.Name)" -ForegroundColor Cyan

    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    if (-not $pythonCmd) {
        Write-Host "[错误] 未找到 python 命令，无法合并 conversation_summaries.db。" -ForegroundColor Red
        return
    }
    $mergePy = Join-Path $CloudRoot "merge_summaries.py"
    if (-not (Test-Path $mergePy)) {
        Write-Host "[错误] 未找到合并脚本: $mergePy" -ForegroundColor Red
        return
    }

    Write-Host "正在创建合并前安全快照..." -ForegroundColor Cyan
    $preMergeBackup = Backup-LocalData -Reason "before_merge"
    if ($preMergeBackup) {
        Write-Host "快照已保存至: $preMergeBackup" -ForegroundColor Gray
    }

    if (-not (Test-Path $LocalRoot)) {
        New-Item -ItemType Directory -Path $LocalRoot -Force | Out-Null
    }

    # 1. Merge conversations/*.db (+ -wal/-shm) additively
    $srcConvDir = Join-Path $selectedBackup.FullName "conversations"
    $dstConvDir = Join-Path $LocalRoot "conversations"
    if (-not (Test-Path $dstConvDir)) {
        New-Item -ItemType Directory -Path $dstConvDir -Force | Out-Null
    }
    if (Test-Path $srcConvDir) {
        $srcDbs = @(Get-ChildItem -Path $srcConvDir -Filter "*.db" -File)
        foreach ($srcDb in $srcDbs) {
            $cid = [System.IO.Path]::GetFileNameWithoutExtension($srcDb.Name)
            $dstDb = Join-Path $dstConvDir $srcDb.Name
            $shouldCopy = $false
            if (-not (Test-Path $dstDb)) {
                $shouldCopy = $true
            }
            elseif ($srcDb.LastWriteTimeUtc -gt (Get-Item $dstDb).LastWriteTimeUtc) {
                $shouldCopy = $true
            }
            if ($shouldCopy) {
                foreach ($suffix in @("-wal", "-shm")) {
                    $stale = Join-Path $dstConvDir ($cid + ".db" + $suffix)
                    if (Test-Path $stale) {
                        Remove-Item -Path $stale -Force -ErrorAction SilentlyContinue
                    }
                }
                Copy-Item -Path $srcDb.FullName -Destination $dstDb -Force
                foreach ($suffix in @("-wal", "-shm")) {
                    $srcSidecar = Join-Path $srcConvDir ($cid + ".db" + $suffix)
                    if (Test-Path $srcSidecar) {
                        Copy-Item -Path $srcSidecar -Destination (Join-Path $dstConvDir ($cid + ".db" + $suffix)) -Force
                    }
                }
            }
        }
    }

    # 2. Merge annotations/ additively
    $srcAnnDir = Join-Path $selectedBackup.FullName "annotations"
    $dstAnnDir = Join-Path $LocalRoot "annotations"
    if (Test-Path $srcAnnDir) {
        if (-not (Test-Path $dstAnnDir)) {
            New-Item -ItemType Directory -Path $dstAnnDir -Force | Out-Null
        }
        $annFiles = @(Get-ChildItem -Path $srcAnnDir -File)
        foreach ($af in $annFiles) {
            $dstAnn = Join-Path $dstAnnDir $af.Name
            if ((-not (Test-Path $dstAnn)) -or ($af.LastWriteTimeUtc -gt (Get-Item $dstAnn).LastWriteTimeUtc)) {
                Copy-Item -Path $af.FullName -Destination $dstAnn -Force
            }
        }
    }

    # 2b. Merge chapter_titles/ additively
    $srcChapDir = Join-Path $selectedBackup.FullName "chapter_titles"
    $dstChapDir = Join-Path $LocalRoot "chapter_titles"
    if (Test-Path $srcChapDir) {
        if (-not (Test-Path $dstChapDir)) {
            New-Item -ItemType Directory -Path $dstChapDir -Force | Out-Null
        }
        $chapFiles = @(Get-ChildItem -Path $srcChapDir -File)
        foreach ($cf in $chapFiles) {
            $dstChap = Join-Path $dstChapDir $cf.Name
            if ((-not (Test-Path $dstChap)) -or ($cf.LastWriteTimeUtc -gt (Get-Item $dstChap).LastWriteTimeUtc)) {
                Copy-Item -Path $cf.FullName -Destination $dstChap -Force
            }
        }
    }

    # 3. Merge brain/<id> subdirectories additively
    $srcBrainDir = Join-Path $selectedBackup.FullName "brain"
    $dstBrainDir = Join-Path $LocalRoot "brain"
    if (Test-Path $srcBrainDir) {
        if (-not (Test-Path $dstBrainDir)) {
            New-Item -ItemType Directory -Path $dstBrainDir -Force | Out-Null
        }
        $brainSubs = @(Get-ChildItem -Path $srcBrainDir -Directory)
        foreach ($sub in $brainSubs) {
            $dstSub = Join-Path $dstBrainDir $sub.Name
            if (-not (Test-Path $dstSub)) {
                $rcMergeArgs = @($sub.FullName, $dstSub, "/E", "/COPY:DT", "/FFT", "/R:3", "/W:2", "/NFL", "/NDL", "/NJH", "/NJS", "/NP", "/XD") + $BrainExcludeDirs
                & robocopy @rcMergeArgs | Out-Null
                if ($LASTEXITCODE -ge 8) {
                    throw "robocopy 复制 brain 子目录失败 ($($sub.FullName) -> $dstSub), 退出码: $LASTEXITCODE"
                }
            }
        }
    }

    # 4. Merge conversation_summaries.db
    $backupSumDb = Join-Path $selectedBackup.FullName "conversation_summaries.db"
    $localSumDb = Join-Path $LocalRoot "conversation_summaries.db"
    if (Test-Path $backupSumDb) {
        Write-Host "正在合并对话索引库 (conversation_summaries.db)..." -ForegroundColor Cyan
        $mergeOutput = & python $mergePy $backupSumDb $localSumDb 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host $mergeOutput -ForegroundColor Red
            throw "合并 conversation_summaries.db 失败，退出码: $LASTEXITCODE"
        }
        Write-Host "索引合并结果: $mergeOutput" -ForegroundColor Gray
    }

    $totalLocalDbs = @(Get-ChildItem -Path $dstConvDir -Filter "*.db" -File -ErrorAction SilentlyContinue).Count
    Write-Host ""
    Write-Host "[成功] 合并完成！当前本地共有 $totalLocalDbs 个对话。" -ForegroundColor Green
    $upAns = Read-Host "是否立即将合并后的全部对话上传同步到 Google Drive？[Y/n]"
    if ([string]::IsNullOrWhiteSpace($upAns) -or $upAns -match "^[yY]$") {
        Write-Host "正在以安全合并模式上传全部对话到 Google Drive..." -ForegroundColor Cyan
        Sync-DataMerge -SourceRoot $LocalRoot -DestRoot $CloudDataDir -StageOffset 0 -TotalStages 4 -SrcRulesDir $LocalRulesDir -DstRulesDir $CloudRulesDir -SrcProjectsDir $LocalProjectsDir -DstProjectsDir $CloudProjectsDir -TitlePrefix "Antigravity 合并上传"
        $meta = New-SyncMetadata
        Write-JsonFile -Path $CloudMetaPath -Data $meta
        Write-JsonFile -Path $LocalMetaPath -Data $meta
        Write-Host ""
        Write-Host "[成功] 合并后的全部对话已上传至云端！" -ForegroundColor Green
        Write-Host "同步时间: $($meta.syncTimeLocal) | Sync ID: $($meta.syncId)" -ForegroundColor Green
        Write-Host "提醒: 切换电脑前请确认右下角 Google Drive 托盘图标已完成上传。" -ForegroundColor Yellow
    }
    else {
        Write-Host "已跳过上传。稍后可随时运行 手动上传到云端.bat 上传到云端。" -ForegroundColor Yellow
    }
}

function Invoke-BindMgy {
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "绑定 Multigravity (mgy) 远程同步启动器" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan

    if (-not (Test-Path $RemoteLauncherDir)) {
        New-Item -ItemType Directory -Path $RemoteLauncherDir -Force | Out-Null
    }

    $scriptFullPath = [System.IO.Path]::GetFullPath($PSCommandPath)
    $pathRecordFile = Join-Path $RemoteLauncherDir "sync_script_path.txt"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($pathRecordFile, $scriptFullPath, $utf8NoBom)

    $cscCandidates = @(
        "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe",
        "C:\Windows\Microsoft.NET\Framework\v4.0.30319\csc.exe"
    )
    $cscExe = $null
    foreach ($cand in $cscCandidates) {
        if (Test-Path $cand) {
            $cscExe = $cand
            break
        }
    }
    if (-not $cscExe) {
        throw "未找到 Windows 内置 .NET 编译器 (csc.exe)，无法编译无黑框启动器。"
    }

    $csPath = Join-Path $RemoteLauncherDir "mgy_sync_launcher.cs"
    $exePath = Join-Path $RemoteLauncherDir "mgy_sync_launcher.exe"

    $csSource = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Text;
using System.Threading;

internal static class Program
{
    private static void WriteLog(string logPath, string level, string message)
    {
        try
        {
            string dir = Path.GetDirectoryName(logPath);
            if (!string.IsNullOrEmpty(dir) && !Directory.Exists(dir))
            {
                Directory.CreateDirectory(dir);
            }
            string line = string.Format("[{0}] [{1}] [Launcher] {2}\r\n",
                DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss"), level, message);
            File.AppendAllText(logPath, line, new UTF8Encoding(false));
        }
        catch
        {
        }
    }

    private static void LaunchDirectFallback(string logPath)
    {
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string[] candidates = new string[]
        {
            Path.Combine(localAppData, "Programs", "antigravity", "Antigravity.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Antigravity", "Antigravity.exe")
        };
        foreach (string exe in candidates)
        {
            if (File.Exists(exe))
            {
                WriteLog(logPath, "WARN", "同步脚本不可用，已回退直接启动: " + exe);
                ProcessStartInfo fb = new ProcessStartInfo();
                fb.FileName = exe;
                fb.WorkingDirectory = Path.GetDirectoryName(exe);
                fb.UseShellExecute = false;
                Process.Start(fb);
                return;
            }
        }
        WriteLog(logPath, "ERROR", "回退失败：未找到本机 Antigravity.exe。");
    }

    [STAThread]
    private static int Main()
    {
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string baseDir = Path.Combine(localAppData, "antigravity-sync");
        string logPath = Path.Combine(baseDir, "remote_launch.log");
        string scriptRecord = Path.Combine(baseDir, "sync_script_path.txt");

        bool createdNew;
        using (Mutex mtx = new Mutex(false, "Local\\AntigravitySyncMgyLauncher", out createdNew))
        {
            bool acquired = false;
            try
            {
                try
                {
                    acquired = mtx.WaitOne(0);
                }
                catch (AbandonedMutexException)
                {
                    acquired = true;
                }

                if (!acquired)
                {
                    WriteLog(logPath, "WARN", "忽略重复并发启动请求。");
                    return 0;
                }

                WriteLog(logPath, "INFO", "收到远程启动请求，正在检查同步脚本路径...");

                string scriptPath = null;
                if (File.Exists(scriptRecord))
                {
                    scriptPath = File.ReadAllText(scriptRecord, Encoding.UTF8).Trim();
                }

                if (string.IsNullOrEmpty(scriptPath) || !File.Exists(scriptPath))
                {
                    WriteLog(logPath, "WARN", "未找到同步脚本或网盘尚未就绪: " + (scriptPath ?? "(empty)"));
                    LaunchDirectFallback(logPath);
                    return 0;
                }

                string psExe = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.System),
                    "WindowsPowerShell", "v1.0", "powershell.exe");
                if (!File.Exists(psExe))
                {
                    psExe = "powershell.exe";
                }

                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = psExe;
                psi.Arguments = string.Format(
                    "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{0}\" -Mode launch -NonInteractive",
                    scriptPath);
                psi.WorkingDirectory = Path.GetDirectoryName(scriptPath);
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.WindowStyle = ProcessWindowStyle.Hidden;

                Process proc = Process.Start(psi);
                WriteLog(logPath, "INFO", "已拉起后台自动同步启动流程 (PowerShell PID: " + (proc != null ? proc.Id.ToString() : "unknown") + ")。");
                return 0;
            }
            catch (Exception ex)
            {
                WriteLog(logPath, "ERROR", "启动器异常: " + ex.Message);
                try { LaunchDirectFallback(logPath); } catch { }
                return 1;
            }
            finally
            {
                if (acquired)
                {
                    try { mtx.ReleaseMutex(); } catch { }
                }
            }
        }
    }
}
'@

    [System.IO.File]::WriteAllText($csPath, $csSource, $utf8NoBom)
    $cscOut = & $cscExe /nologo /target:winexe /optimize+ "/out:$exePath" $csPath 2>&1
    if ($LASTEXITCODE -ne 0 -or (-not (Test-Path $exePath))) {
        throw "编译无黑框启动器失败: $cscOut"
    }
    Write-Host "[成功] 已编译无黑框启动器: $exePath" -ForegroundColor Green
    Write-Host "[成功] 已记录同步脚本路径: $scriptFullPath" -ForegroundColor Green

    $mgyDir = Join-Path $env:USERPROFILE ".multigravity"
    $mgyEnv = Join-Path $mgyDir ".env"
    if (Test-Path $mgyDir) {
        $envLine = "MGY_DESKTOP_APP_PATH=$exePath"
        if (Test-Path $mgyEnv) {
            $rawEnv = [System.IO.File]::ReadAllText($mgyEnv, [System.Text.Encoding]::UTF8)
            if ($rawEnv -match '(?m)^[ \t]*MGY_DESKTOP_APP_PATH[ \t]*=') {
                $newEnv = [System.Text.RegularExpressions.Regex]::Replace(
                    $rawEnv,
                    '(?m)^[ \t]*MGY_DESKTOP_APP_PATH[ \t]*=.*$',
                    ($envLine -replace '\$', '$$')
                )
            }
            else {
                $trimmed = $rawEnv.TrimEnd("`r", "`n")
                $newEnv = $trimmed + "`r`n`r`n# 绑定 Antigravity 自动同步启动器（手机远程启动时先拉取云端，退出时自动上传）`r`n" + $envLine + "`r`n"
            }
            [System.IO.File]::WriteAllText($mgyEnv, $newEnv, $utf8NoBom)
        }
        else {
            $newEnv = "# 绑定 Antigravity 自动同步启动器`r`n" + $envLine + "`r`n"
            [System.IO.File]::WriteAllText($mgyEnv, $newEnv, $utf8NoBom)
        }
        Write-Host "[成功] 已更新 Multigravity 配置: $mgyEnv" -ForegroundColor Green
        Write-Host "       $envLine" -ForegroundColor Gray
        Write-Host ""
        Write-Host "提示: 请执行 `mgy service restart`（或重启 mgy）使新配置生效。" -ForegroundColor Yellow
    }
    else {
        Write-Host "[提示] 本机未检测到 $mgyDir 目录，暂未修改 .env；安装 Multigravity 后将以下配置加入 ~/.multigravity/.env 即可：" -ForegroundColor Yellow
        Write-Host "       MGY_DESKTOP_APP_PATH=$exePath" -ForegroundColor Cyan
    }
    Write-Host "远程启动日志路径: $RemoteLaunchLogPath" -ForegroundColor Gray
}

function Invoke-GracefulQuit {
    if ($DelaySeconds -gt 0) {
        Write-Host "将在 $DelaySeconds 秒后开始温和关闭 Antigravity..." -ForegroundColor Cyan
        Start-Sleep -Seconds $DelaySeconds
    }

    # Check if an external sync_antigravity.ps1 -Mode launch watcher is already active
    $watcherPids = @()
    try {
        $psProcs = Get-CimInstance Win32_Process -Filter "Name='powershell.exe' OR Name='pwsh.exe'" -ErrorAction SilentlyContinue
        foreach ($p in $psProcs) {
            if ($p.ProcessId -eq $PID) {
                continue
            }
            if ($p.CommandLine -and ($p.CommandLine -match 'sync_antigravity\.ps1') -and ($p.CommandLine -match '-Mode\s+launch')) {
                $watcherPids += [int]$p.ProcessId
            }
        }
    }
    catch {
        # Fallback if CIM query is unavailable
    }

    $groups = Get-AntigravityProcessGroups
    if ($groups.AllTrackedCount -eq 0 -and $groups.SidecarWrapperProcs.Count -eq 0) {
        Write-Host "[提示] Antigravity 当前未运行，无需关闭。" -ForegroundColor Yellow
        return
    }

    $windowedMains = @($groups.MainProcs | Where-Object { $_.HasVisibleWindow })
    $guiTotal = $groups.MainProcs.Count + $groups.UiHelperProcs.Count
    Write-Host "正在温和关闭 Antigravity（主程序: $($groups.MainProcs.Count), 界面子进程: $($groups.UiHelperProcs.Count), language_server: $($groups.LsProcs.Count), 插件后台: $($groups.SidecarProcs.Count)）..." -ForegroundColor Cyan
    foreach ($mp in $windowedMains) {
        try {
            $procObj = Get-Process -Id $mp.Id -ErrorAction SilentlyContinue
            if ($procObj -and $procObj.MainWindowHandle -ne [IntPtr]::Zero) {
                [void]$procObj.CloseMainWindow()
            }
        }
        catch {
            # Ignore process exited race
        }
    }

    $graceSec = 12
    if ($guiTotal -gt 0) {
        for ($i = 0; $i -lt $graceSec; $i++) {
            Start-Sleep -Seconds 1
            $remGroups = Get-AntigravityProcessGroups
            if (($remGroups.MainProcs.Count + $remGroups.UiHelperProcs.Count) -eq 0) {
                break
            }
        }

        $stubbornGroups = Get-AntigravityProcessGroups
        $stubbornGui = @($stubbornGroups.MainProcs + $stubbornGroups.UiHelperProcs)
        if ($stubbornGui.Count -gt 0) {
            Write-Host "主程序在 ${graceSec} 秒内未完全退出（可能常驻系统托盘或卡在关停），正在结束剩余界面进程..." -ForegroundColor Yellow
            foreach ($sg in $stubbornGui) {
                Stop-Process -Id $sg.Id -Force -ErrorAction SilentlyContinue
            }
            Start-Sleep -Seconds 2
        }
    }

    if ($watcherPids.Count -gt 0) {
        $bgWaitSec = 8
        for ($b = 0; $b -lt $bgWaitSec; $b++) {
            $bgRem = Get-AntigravityProcessGroups
            if (($bgRem.LsProcs.Count + $bgRem.SidecarProcs.Count + $bgRem.SidecarWrapperProcs.Count) -eq 0) {
                break
            }
            Start-Sleep -Seconds 1
        }
        $bgLeft = Get-AntigravityProcessGroups
        if (($bgLeft.LsProcs.Count + $bgLeft.SidecarProcs.Count + $bgLeft.SidecarWrapperProcs.Count) -gt 0) {
            Write-Host "检测到残留后台或插件进程，正在清理以解锁自动上传..." -ForegroundColor Yellow
            Stop-AntigravityBackgroundResidue
            Start-Sleep -Seconds 2
        }

        Write-Host "[成功] 已关闭 Antigravity，后台自动同步守护进程 (PID: $($watcherPids -join ', ')) 正在完成云端上传。" -ForegroundColor Green
        if (-not $NonInteractive) {
            $waitMax = 90
            for ($w = 0; $w -lt $waitMax; $w++) {
                $aliveWatchers = @($watcherPids | Where-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue })
                if ($aliveWatchers.Count -eq 0) {
                    Write-Host "[完成] 后台自动同步上传已结束！" -ForegroundColor Green
                    return
                }
                Start-Sleep -Seconds 1
            }
            Write-Host "[提示] 后台自动同步进程仍在上传中，请稍候片刻待 Google Drive 同步完成。" -ForegroundColor Yellow
        }
        return
    }

    # No launch watcher was running: wait for language_server and sidecar exit and upload directly
    Write-Host "未检测到自动同步启动器后台进程，等待 language_server 与插件后台退出后直接安全合并上传..." -ForegroundColor Cyan
    for ($k = 0; $k -lt 8; $k++) {
        $allLeft = Get-AntigravityProcessGroups
        if ($allLeft.AllTrackedCount -eq 0 -and $allLeft.SidecarWrapperProcs.Count -eq 0) {
            break
        }
        Start-Sleep -Seconds 1
    }
    $orphanGroups = Get-AntigravityProcessGroups
    if ($orphanGroups.AllTrackedCount -gt 0 -or $orphanGroups.SidecarWrapperProcs.Count -gt 0) {
        foreach ($og in @($orphanGroups.MainProcs + $orphanGroups.UiHelperProcs)) {
            Stop-Process -Id $og.Id -Force -ErrorAction SilentlyContinue
        }
        Stop-AntigravityBackgroundResidue
        Start-Sleep -Seconds 2
    }
    Invoke-Upload
}

switch ($Mode) {
    "status" { Show-Status }
    "upload" { Invoke-Upload }
    "download" { Invoke-Download }
    "launch" { Invoke-Launch }
    "shortcut" { New-DesktopShortcut }
    "merge" { Invoke-Merge }
    "bind-mgy" { Invoke-BindMgy }
    "quit" { Invoke-GracefulQuit }
}
