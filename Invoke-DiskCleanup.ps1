#Requires -Version 5.1
<#
.SYNOPSIS
    Safe periodic disk cleanup for Windows.

.DESCRIPTION
    Removes only regenerable data:
      - temp files (system + every user profile), older than N days
      - old Windows logs and crash dumps
      - Windows Update download cache and Delivery Optimization cache
      - browser / developer caches (only while the owning process is NOT running)
      - Recycle Bin items deleted more than N days ago
      - WinSxS superseded components via DISM /StartComponentCleanup (no /ResetBase)
    Additionally writes a REPORT (never deletes) of folders in AppData / ProgramData /
    Program Files that look like leftovers of uninstalled programs.

    Safety rules:
      - symbolic links / junctions are never followed (only the link itself may be removed
        inside a Recycle Bin item)
      - locked files are skipped, never forced
      - -DryRun shows what would be deleted without touching anything

    All values are configurable via a JSON file (see cleanup.config.json); missing keys
    fall back to the defaults below. Windows-only by nature (Windows-specific locations).

.PARAMETER ConfigPath
    Path to JSON config. Default: cleanup.config.json next to this script.
.PARAMETER LogDir
    Overrides LogDir from the config.
.PARAMETER DryRun
    Report only, delete nothing.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-DiskCleanup.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$LogDir,
    [switch]$DryRun,
    # Ignore the "last done" state and run every enabled step now.
    [switch]$Force
)

$ErrorActionPreference = 'Continue'
# $PSScriptRoot is empty inside param() defaults under 'powershell -File' (PS 5.1), so resolve here.
if (-not $ConfigPath) {
    $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $ConfigPath = Join-Path $here 'cleanup.config.json'
}

# ----------------------------------------------------------------------------- defaults
$script:Config = [ordered]@{
    LogDir                = (Join-Path $env:ProgramData 'DiskCleanup\Logs')
    LogRetentionDays      = 90
    # Each step / app cache runs at most once per IntervalDays (the task may start more often,
    # e.g. at boot, to catch caches of apps that are normally running). Use -Force to override.
    IntervalDays          = 7
    StateFile             = (Join-Path $env:ProgramData 'DiskCleanup\state.json')
    SystemDrive           = $env:SystemDrive
    TempMinAgeDays        = 7
    LogsMinAgeDays        = 30
    CrashDumpsMinAgeDays  = 14
    UpdateCacheMinAgeDays = 10
    RecycleBinMinAgeDays  = 30
    CacheMinAgeDays       = 0
    OrphanMinSizeMB       = 50
    OrphanMinIdleDays     = 30
    Tasks                 = [ordered]@{
        Temp                 = $true
        WindowsLogs          = $true
        CrashDumps           = $true
        UpdateCache          = $true
        DeliveryOptimization = $true
        AppCaches            = $true
        RecycleBin           = $true
        ComponentStore       = $true
        OrphanReport         = $true
        ExtraPaths           = $true
    }
    # Paths: '{Profile}' = every user profile; %VAR% = environment variable; wildcards allowed.
    AppCaches             = @(
        @{ Name = 'Chrome'; Processes = @('chrome'); Paths = @(
            '{Profile}\AppData\Local\Google\Chrome\User Data\*\Cache',
            '{Profile}\AppData\Local\Google\Chrome\User Data\*\Code Cache',
            '{Profile}\AppData\Local\Google\Chrome\User Data\*\GPUCache',
            '{Profile}\AppData\Local\Google\Chrome\User Data\ShaderCache',
            '{Profile}\AppData\Local\Google\Chrome\User Data\GrShaderCache') },
        @{ Name = 'Edge'; Processes = @('msedge'); Paths = @(
            '{Profile}\AppData\Local\Microsoft\Edge\User Data\*\Cache',
            '{Profile}\AppData\Local\Microsoft\Edge\User Data\*\Code Cache',
            '{Profile}\AppData\Local\Microsoft\Edge\User Data\*\GPUCache',
            '{Profile}\AppData\Local\Microsoft\Edge\User Data\ShaderCache',
            '{Profile}\AppData\Local\Microsoft\Edge\User Data\GrShaderCache') },
        @{ Name = 'Brave'; Processes = @('brave'); Paths = @(
            '{Profile}\AppData\Local\BraveSoftware\Brave-Browser\User Data\*\Cache',
            '{Profile}\AppData\Local\BraveSoftware\Brave-Browser\User Data\*\Code Cache',
            '{Profile}\AppData\Local\BraveSoftware\Brave-Browser\User Data\*\GPUCache') },
        @{ Name = 'Opera'; Processes = @('opera'); Paths = @(
            '{Profile}\AppData\Local\Opera Software\*\Cache') },
        @{ Name = 'Firefox'; Processes = @('firefox'); Paths = @(
            '{Profile}\AppData\Local\Mozilla\Firefox\Profiles\*\cache2',
            '{Profile}\AppData\Local\Mozilla\Firefox\Profiles\*\startupCache') },
        @{ Name = 'Discord'; Processes = @('Discord'); Paths = @(
            '{Profile}\AppData\Roaming\discord\Cache',
            '{Profile}\AppData\Roaming\discord\Code Cache',
            '{Profile}\AppData\Roaming\discord\GPUCache') },
        @{ Name = 'Steam'; Processes = @('steam', 'steamwebhelper'); Paths = @(
            '{Profile}\AppData\Local\Steam\htmlcache\*\Cache',
            '{Profile}\AppData\Local\Steam\htmlcache\*\Code Cache',
            '{Profile}\AppData\Local\Steam\htmlcache\*\GPUCache') },
        @{ Name = 'NVIDIA App'; Processes = @('NVIDIA app', 'NVIDIA Overlay', 'NVIDIA Share'); Paths = @(
            '{Profile}\AppData\Local\NVIDIA Corporation\*\CefCache\*\Cache',
            '{Profile}\AppData\Local\NVIDIA Corporation\*\CefCache\*\Code Cache',
            '{Profile}\AppData\Local\NVIDIA Corporation\*\CefCache\*\GPUCache') },
        # Unreal Engine shared Derived Data Cache: rebuilt on demand, can grow to tens of GB.
        # Only entries unused for 30+ days, so active projects keep their warm cache.
        @{ Name = 'UnrealDDC'; Processes = @('UnrealEditor', 'UE4Editor'); MinAgeDays = 30; Paths = @(
            '{Profile}\AppData\Local\UnrealEngine\Common\DerivedDataCache',
            '{Profile}\AppData\Local\UnrealEngine\*\DerivedDataCache') },
        @{ Name = 'npm'; Processes = @('node', 'npm'); Paths = @(
            '{Profile}\AppData\Local\npm-cache\_cacache') },
        @{ Name = 'Yarn'; Processes = @('node', 'yarn'); Paths = @(
            '{Profile}\AppData\Local\Yarn\Cache') },
        @{ Name = 'pip'; Processes = @('pip', 'pip3'); Paths = @(
            '{Profile}\AppData\Local\pip\Cache') }
    )
    # Additional custom targets: @{ Path = '...'; MinAgeDays = 30 }
    ExtraPaths            = @()
    OrphanScanRoots       = @(
        '{Profile}\AppData\Local',
        '{Profile}\AppData\Roaming',
        '{Profile}\AppData\LocalLow',
        '%ProgramData%',
        '%ProgramFiles%',
        '%ProgramFiles(x86)%'
    )
    OrphanIgnore          = @(
        'Microsoft*', 'Windows*', 'Packages', 'Temp', 'Programs', 'Comms', 'ConnectedDevicesPlatform',
        'CrashDumps', 'D3DSCache', 'Publishers', 'VirtualStore', 'PeerDistRepub', 'PlaceholderTileLogoFolder',
        'Package Cache', 'Common Files', 'Internet Explorer', 'ModifiableWindowsApps', 'WindowsApps',
        'Reference Assemblies', 'MSBuild', 'dotnet', 'PackageManagement', 'PowerShell', 'WindowsPowerShell',
        'Uninstall Information', 'Application Data', 'History', 'Temporary Internet Files', 'regid.*',
        'USOPrivate', 'USOShared', 'ssh', 'SoftwareDistribution', 'Desktop', 'Documents', 'Start Menu',
        'Templates', 'Favorites', 'Sun', 'Oracle', 'IsolatedStorage', 'npm-cache', 'pip', 'Yarn',
        'node-gyp', 'fontconfig', 'DiskCleanup', 'Claude*', 'claude*', 'AnthropicClaude', 'SquirrelTemp',
        'NVIDIA*', 'Intel*', 'AMD', 'Realtek', 'Mozilla', 'Google', 'Apple*', 'Adobe', 'Epic*', 'Unreal*'
    )
}

# ----------------------------------------------------------------------------- helpers
$script:Stats   = [ordered]@{}
$script:LogFile = $null
$script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    Write-Host $line
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f ($Bytes / 1KB)
}

function Add-Stat([string]$Category, [int64]$Bytes = 0, [int]$Files = 0, [int]$Errors = 0) {
    if (-not $script:Stats.Contains($Category)) {
        $script:Stats[$Category] = [pscustomobject]@{ Bytes = [int64]0; Files = 0; Errors = 0 }
    }
    $s = $script:Stats[$Category]
    $s.Bytes += $Bytes; $s.Files += $Files; $s.Errors += $Errors
}

function Get-FreeSpace {
    try { return ([IO.DriveInfo]::new($script:Config.SystemDrive)).AvailableFreeSpace } catch { return [int64]0 }
}

function Merge-Config([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return }
    try {
        $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Log "Cannot parse config '$Path': $($_.Exception.Message). Using defaults." 'WARN'
        return
    }
    foreach ($p in $json.PSObject.Properties) {
        if ($p.Name -eq 'Tasks' -and $p.Value) {
            foreach ($t in $p.Value.PSObject.Properties) { $script:Config.Tasks[$t.Name] = [bool]$t.Value }
        } elseif ($p.Name -notlike '_*') {
            $script:Config[$p.Name] = $p.Value
        }
    }
}

function Get-UserProfilePaths {
    if (-not $script:IsAdmin) { return @($env:USERPROFILE) }
    $paths = @()
    try {
        $paths = Get-CimInstance Win32_UserProfile -ErrorAction Stop |
            Where-Object { -not $_.Special -and $_.LocalPath -and (Test-Path -LiteralPath $_.LocalPath) } |
            ForEach-Object { $_.LocalPath }
    } catch { }
    if (-not $paths) { $paths = @($env:USERPROFILE) }
    return @($paths | Sort-Object -Unique)
}

# Expands '{Profile}', %ENV% and wildcards into a list of existing paths.
function Resolve-TargetPath([string]$Pattern) {
    if ([string]::IsNullOrWhiteSpace($Pattern)) { return @() }
    $candidates = if ($Pattern -like '*{Profile}*') {
        $script:Profiles | ForEach-Object { $Pattern.Replace('{Profile}', $_) }
    } else { @($Pattern) }
    $result = foreach ($c in $candidates) {
        $c = [Environment]::ExpandEnvironmentVariables($c)
        if ($c -match '%[^%]+%') { continue }   # undefined variable (e.g. no x86 folder)
        if ([Management.Automation.WildcardPattern]::ContainsWildcardCharacters($c)) {
            Get-Item -Path $c -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }
        } elseif (Test-Path -LiteralPath $c) { $c }
    }
    return @($result | Sort-Object -Unique)
}

function Test-IsLink($Item) { return [bool]($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) }

function Remove-FileSafe([IO.FileInfo]$File, [string]$Category) {
    $len = $File.Length
    if ($DryRun) { Add-Stat $Category $len 1 0; return }
    try {
        if ($File.IsReadOnly) { $File.IsReadOnly = $false }
        $File.Delete()
        Add-Stat $Category $len 1 0
    } catch {
        Add-Stat $Category 0 0 1   # locked / in use -> skipped
    }
}

<#
  Deletes files older than MinAgeDays below Path, then removes empty sub-directories that
  were not modified within the same period. Never follows links/junctions.
  -RemoveRoot  : also remove Path itself when empty (used for Recycle Bin folders)
  -DeleteLinks : remove link entries themselves (target untouched)
#>
function Clear-Directory {
    param(
        [string]$Path, [string]$Category, [int]$MinAgeDays = 0,
        [switch]$RemoveRoot, [switch]$DeleteLinks
    )
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $root = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $root) { return }
    $cutoff = (Get-Date).AddDays(-$MinAgeDays)

    if ($root -isnot [IO.DirectoryInfo]) {
        if ($root.LastWriteTime -le $cutoff) { Remove-FileSafe $root $Category }
        return
    }
    if (Test-IsLink $root) { Write-Log "Skipping link/junction: $Path" 'WARN'; return }

    $dirs  = New-Object 'System.Collections.Generic.List[IO.DirectoryInfo]'
    $stack = New-Object 'System.Collections.Generic.Stack[IO.DirectoryInfo]'
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $d = $stack.Pop()
        try { $entries = $d.GetFileSystemInfos() } catch { Add-Stat $Category 0 0 1; continue }
        foreach ($e in $entries) {
            if ($e -is [IO.DirectoryInfo]) {
                if (Test-IsLink $e) {
                    if ($DeleteLinks -and -not $DryRun) {
                        try { [IO.Directory]::Delete($e.FullName, $false) } catch { Add-Stat $Category 0 0 1 }
                    }
                    continue
                }
                $stack.Push($e); $dirs.Add($e)
                continue
            }
            if (Test-IsLink $e) {
                if ($DeleteLinks) { Remove-FileSafe $e $Category }
                continue
            }
            if ($e.LastWriteTime -le $cutoff) { Remove-FileSafe $e $Category }
        }
    }
    if ($DryRun) { return }

    # Children are always added after their parent -> reverse order removes deepest first.
    # LastWriteTime is the value cached before deletion, i.e. the real last activity.
    $dirs.Reverse()
    foreach ($d in $dirs) {
        if ($d.LastWriteTime -gt $cutoff) { continue }
        try {
            if (@([IO.Directory]::GetFileSystemEntries($d.FullName)).Count -eq 0) {
                [IO.Directory]::Delete($d.FullName, $false)
            }
        } catch { }
    }
    if ($RemoveRoot) {
        try { [IO.Directory]::Delete($root.FullName, $false) } catch { Add-Stat $Category 0 0 1 }
    }
}

function Get-DirectoryStats([string]$Path) {
    $size = [int64]0; $files = 0; $newest = [datetime]::MinValue
    $root = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($root -and $root -is [IO.DirectoryInfo] -and -not (Test-IsLink $root)) {
        $stack = New-Object 'System.Collections.Generic.Stack[IO.DirectoryInfo]'
        $stack.Push($root)
        while ($stack.Count -gt 0) {
            $d = $stack.Pop()
            if ($d.LastWriteTime -gt $newest) { $newest = $d.LastWriteTime }
            try { $entries = $d.GetFileSystemInfos() } catch { continue }
            foreach ($e in $entries) {
                if (Test-IsLink $e) { continue }
                if ($e -is [IO.DirectoryInfo]) { $stack.Push($e); continue }
                $size += $e.Length; $files++
                if ($e.LastWriteTime -gt $newest) { $newest = $e.LastWriteTime }
            }
        }
    }
    return [pscustomobject]@{ Size = $size; Files = $files; Newest = $newest }
}

# ----------------------------------------------------------------------------- run state
$script:State = @{}

function Read-CleanupState {
    $path = [Environment]::ExpandEnvironmentVariables([string]$script:Config.StateFile)
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $json = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $json.PSObject.Properties) { $script:State[$p.Name] = [string]$p.Value }
    } catch { Write-Log "State file unreadable, starting fresh: $path" 'WARN' }
}

function Save-CleanupState {
    if ($DryRun) { return }
    $path = [Environment]::ExpandEnvironmentVariables([string]$script:Config.StateFile)
    try {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
        ([pscustomobject]$script:State) | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding UTF8
    } catch { Write-Log "Cannot save state: $($_.Exception.Message)" 'WARN' }
}

function Test-Due([string]$Key) {
    if ($Force -or $DryRun) { return $true }
    $last = $script:State[$Key]
    if (-not $last) { return $true }
    try { $lastTime = [datetime]::Parse($last, [Globalization.CultureInfo]::InvariantCulture) } catch { return $true }
    # 85% of the interval: a weekly trigger is never skipped because of a few minutes' drift.
    return ((Get-Date) - $lastTime).TotalDays -ge ([double]$script:Config.IntervalDays * 0.85)
}

function Set-Done([string]$Key) {
    if (-not $DryRun) { $script:State[$Key] = (Get-Date).ToString('o') }
}

function Invoke-Step {
    # -PerItemState: the step tracks its own sub-items (e.g. one stamp per app cache).
    param([string]$Name, [scriptblock]$Action, [switch]$RequiresAdmin, [switch]$PerItemState)
    if (-not $script:Config.Tasks[$Name]) { Write-Log "[$Name] disabled in config"; return }
    if ($RequiresAdmin -and -not $script:IsAdmin) { Write-Log "[$Name] skipped: administrator rights required" 'WARN'; return }
    if (-not $PerItemState -and -not (Test-Due "Step:$Name")) { Write-Log "[$Name] not due yet (last: $($script:State["Step:$Name"]))"; return }
    Write-Log "[$Name] start"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        & $Action
        if (-not $PerItemState) { Set-Done "Step:$Name" }
    } catch { Write-Log "[$Name] failed: $($_.Exception.Message)" 'ERROR' }
    Write-Log ("[$Name] done in {0:N0}s" -f $sw.Elapsed.TotalSeconds)
}

# ----------------------------------------------------------------------------- steps
function Step-Temp {
    $min = [int]$script:Config.TempMinAgeDays
    Clear-Directory (Join-Path $env:SystemRoot 'Temp') 'Temp' $min
    foreach ($p in (Resolve-TargetPath '{Profile}\AppData\Local\Temp')) { Clear-Directory $p 'Temp' $min }
}

function Step-WindowsLogs {
    Clear-Directory (Join-Path $env:SystemRoot 'Logs') 'WindowsLogs' ([int]$script:Config.LogsMinAgeDays)
}

function Step-CrashDumps {
    $min = [int]$script:Config.CrashDumpsMinAgeDays
    $targets = @(
        (Join-Path $env:SystemRoot 'Minidump'),
        (Join-Path $env:SystemRoot 'MEMORY.DMP'),
        (Join-Path $env:SystemRoot 'LiveKernelReports'),
        '%ProgramData%\Microsoft\Windows\WER\ReportArchive',
        '%ProgramData%\Microsoft\Windows\WER\ReportQueue',
        '%ProgramData%\Microsoft\Windows\WER\Temp',
        '{Profile}\AppData\Local\CrashDumps',
        '{Profile}\AppData\Local\Microsoft\Windows\WER\ReportArchive',
        '{Profile}\AppData\Local\Microsoft\Windows\WER\ReportQueue'
    )
    foreach ($t in $targets) { foreach ($p in (Resolve-TargetPath $t)) { Clear-Directory $p 'CrashDumps' $min } }
}

function Step-UpdateCache {
    Clear-Directory (Join-Path $env:SystemRoot 'SoftwareDistribution\Download') 'UpdateCache' ([int]$script:Config.UpdateCacheMinAgeDays)
}

function Step-DeliveryOptimization {
    $cache = Join-Path $env:SystemRoot 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache'
    $before = (Get-DirectoryStats $cache).Size
    if ($DryRun) { Add-Stat 'DeliveryOptimization' $before 0 0; return }
    if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) {
        Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue | Out-Null
    } else {
        Write-Log '[DeliveryOptimization] cmdlet unavailable, skipped' 'WARN'; return
    }
    $after = (Get-DirectoryStats $cache).Size
    Add-Stat 'DeliveryOptimization' ([math]::Max(0, $before - $after)) 0 0
}

function Step-AppCaches {
    foreach ($app in $script:Config.AppCaches) {
        # Per-app MinAgeDays overrides the global CacheMinAgeDays.
        $min = if ($null -ne $app.MinAgeDays) { [int]$app.MinAgeDays } else { [int]$script:Config.CacheMinAgeDays }
        $key = "Cache:$($app.Name)"
        $paths = @($app.Paths | ForEach-Object { Resolve-TargetPath $_ })
        if ($paths.Count -eq 0) { continue }
        if (-not (Test-Due $key)) { continue }
        $running = @(Get-Process -Name @($app.Processes) -ErrorAction SilentlyContinue)
        if ($running.Count -gt 0) {
            Write-Log "[AppCaches] $($app.Name): process is running, skipped (will retry on next start)"
            continue
        }
        foreach ($p in $paths) { Clear-Directory $p $key $min }
        Set-Done $key
    }
}

function Get-RecycleDeletionTime([IO.FileInfo]$InfoFile) {
    # $I file layout (v1 and v2): int64 version, int64 size, int64 FILETIME of deletion.
    try {
        $b = [IO.File]::ReadAllBytes($InfoFile.FullName)
        if ($b.Length -ge 24) { return [datetime]::FromFileTime([BitConverter]::ToInt64($b, 16)) }
    } catch { }
    return $InfoFile.LastWriteTime
}

function Step-RecycleBin {
    $cutoff = (Get-Date).AddDays(-[int]$script:Config.RecycleBinMinAgeDays)
    $drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | ForEach-Object { $_.DeviceID })
    foreach ($drive in $drives) {
        $bin = Join-Path "$drive\" '$Recycle.Bin'
        if (-not (Test-Path -LiteralPath $bin)) { continue }
        foreach ($sidDir in (Get-ChildItem -LiteralPath $bin -Directory -Force -ErrorAction SilentlyContinue)) {
            foreach ($info in (Get-ChildItem -LiteralPath $sidDir.FullName -Filter '$I*' -File -Force -ErrorAction SilentlyContinue)) {
                if ((Get-RecycleDeletionTime $info) -gt $cutoff) { continue }
                $dataPath = Join-Path $sidDir.FullName ('$R' + $info.Name.Substring(2))
                $data = Get-Item -LiteralPath $dataPath -Force -ErrorAction SilentlyContinue
                if ($data -is [IO.DirectoryInfo]) {
                    if (Test-IsLink $data) {
                        if (-not $DryRun) { try { [IO.Directory]::Delete($data.FullName, $false) } catch { } }
                    } else {
                        Clear-Directory $data.FullName 'RecycleBin' 0 -RemoveRoot -DeleteLinks
                    }
                } elseif ($data) {
                    Remove-FileSafe $data 'RecycleBin'
                }
                if ($DryRun -or -not (Test-Path -LiteralPath $dataPath)) { Remove-FileSafe $info 'RecycleBin' }
            }
        }
    }
}

function Step-ComponentStore {
    $dism = Join-Path $env:SystemRoot 'System32\Dism.exe'
    if (-not (Test-Path -LiteralPath $dism)) { Write-Log '[ComponentStore] Dism.exe not found' 'WARN'; return }
    if ($DryRun) { Write-Log '[ComponentStore] dry run: would run DISM /StartComponentCleanup'; return }
    $before = Get-FreeSpace
    $out = & $dism /Online /Cleanup-Image /StartComponentCleanup /English 2>&1
    $code = $LASTEXITCODE
    $tail = ($out | Where-Object { "$_".Trim() } | Select-Object -Last 2) -join ' | '
    Write-Log "[ComponentStore] DISM exit code $code. $tail" $(if ($code -eq 0) { 'INFO' } else { 'WARN' })
    Add-Stat 'ComponentStore' ([math]::Max(0, (Get-FreeSpace) - $before)) 0 0
}

function Step-ExtraPaths {
    foreach ($x in @($script:Config.ExtraPaths)) {
        if (-not $x -or -not $x.Path) { continue }
        $min = if ($null -ne $x.MinAgeDays) { [int]$x.MinAgeDays } else { 30 }
        foreach ($p in (Resolve-TargetPath $x.Path)) { Clear-Directory $p 'ExtraPaths' $min }
    }
}

# ----------------------------------------------------------------------------- orphan report
function ConvertTo-NameKey([string]$s) {
    if (-not $s) { return '' }
    return ($s.ToLowerInvariant() -replace '[^\p{L}\p{Nd}]', '')
}

function Get-InstalledNameKeys {
    $keys = New-Object 'System.Collections.Generic.HashSet[string]'
    $add = { param($v) $k = ConvertTo-NameKey $v; if ($k.Length -ge 3) { [void]$keys.Add($k) } }

    $roots = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    $roots += Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue |
        ForEach-Object { "Registry::$($_.Name)\Software\Microsoft\Windows\CurrentVersion\Uninstall" }
    foreach ($r in $roots) {
        if (-not (Test-Path $r)) { continue }
        foreach ($e in (Get-ItemProperty "$r\*" -ErrorAction SilentlyContinue)) {
            & $add $e.PSChildName
            & $add $e.DisplayName
            & $add $e.Publisher
            if ($e.DisplayName) { & $add (($e.DisplayName -split '\s+')[0]) }
            if ($e.InstallLocation) {
                $loc = "$($e.InstallLocation)".Trim('"', ' ', '\')
                & $add (Split-Path $loc -Leaf)
                & $add (Split-Path (Split-Path $loc -Parent) -Leaf)
            }
        }
    }
    try {
        $appx = if ($script:IsAdmin) { Get-AppxPackage -AllUsers -ErrorAction Stop } else { Get-AppxPackage -ErrorAction Stop }
        foreach ($a in $appx) {
            & $add $a.Name
            foreach ($part in ($a.Name -split '\.')) { if ($part.Length -ge 4) { & $add $part } }
        }
    } catch { }
    return , $keys
}

function Test-KnownName([string]$Name, $Keys) {
    $n = ConvertTo-NameKey $Name
    if ($n.Length -lt 3) { return $true }   # too ambiguous to judge
    foreach ($k in $Keys) {
        if ($k.Contains($n) -or ($k.Length -ge 4 -and $n.Contains($k))) { return $true }
    }
    return $false
}

function Step-OrphanReport {
    $installed = Get-InstalledNameKeys
    # For AppData/ProgramData, an existing Program Files folder also proves the app is present.
    $withProgramDirs = New-Object 'System.Collections.Generic.HashSet[string]' -ArgumentList (, $installed)
    foreach ($pf in (Resolve-TargetPath '%ProgramFiles%') + (Resolve-TargetPath '%ProgramFiles(x86)%')) {
        Get-ChildItem -LiteralPath $pf -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
            $k = ConvertTo-NameKey $_.Name; if ($k.Length -ge 3) { [void]$withProgramDirs.Add($k) }
            Get-ChildItem -LiteralPath $_.FullName -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
                $k2 = ConvertTo-NameKey $_.Name; if ($k2.Length -ge 3) { [void]$withProgramDirs.Add($k2) }
            }
        }
    }
    $programRoots = @((Resolve-TargetPath '%ProgramFiles%') + (Resolve-TargetPath '%ProgramFiles(x86)%'))
    $ignore  = @($script:Config.OrphanIgnore)
    $minSize = [int64]$script:Config.OrphanMinSizeMB * 1MB
    $idleCut = (Get-Date).AddDays(-[int]$script:Config.OrphanMinIdleDays)

    $found = foreach ($pattern in $script:Config.OrphanScanRoots) {
        foreach ($root in (Resolve-TargetPath $pattern)) {
            $keys = if ($programRoots -contains $root) { $installed } else { $withProgramDirs }
            foreach ($dir in (Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue)) {
                if (Test-IsLink $dir) { continue }
                $name = $dir.Name
                if (@($ignore | Where-Object { $name -like $_ }).Count -gt 0) { continue }
                if (Test-KnownName $name $keys) { continue }
                $st = Get-DirectoryStats $dir.FullName
                if ($st.Size -lt $minSize -or $st.Newest -gt $idleCut) { continue }
                [pscustomobject]@{
                    SizeMB      = [math]::Round($st.Size / 1MB, 1)
                    LastChanged = $st.Newest.ToString('yyyy-MM-dd')
                    Path        = $dir.FullName
                }
            }
        }
    }
    $found = @($found | Sort-Object SizeMB -Descending)
    $reportFile = Join-Path $script:Config.LogDir ('orphans_{0:yyyyMMdd_HHmmss}.txt' -f (Get-Date))
    $header = @(
        'Possible leftovers of uninstalled programs (REPORT ONLY - nothing was deleted).',
        "Criteria: no matching installed program, size >= $($script:Config.OrphanMinSizeMB) MB, unchanged for >= $($script:Config.OrphanMinIdleDays) days.",
        'Verify each folder manually before deleting it.', ''
    )
    $body = if ($found.Count) { $found | Format-Table -AutoSize | Out-String -Width 400 } else { 'Nothing found.' }
    ($header + $body) | Set-Content -LiteralPath $reportFile -Encoding UTF8
    $total = ($found | Measure-Object SizeMB -Sum).Sum
    Write-Log ("[OrphanReport] {0} candidate folder(s), {1:N1} MB total -> {2}" -f $found.Count, [double]$total, $reportFile)
}

# ----------------------------------------------------------------------------- main
Merge-Config $ConfigPath
if ($LogDir) { $script:Config.LogDir = $LogDir }
$script:Config.LogDir = [Environment]::ExpandEnvironmentVariables([string]$script:Config.LogDir)
New-Item -ItemType Directory -Force -Path $script:Config.LogDir | Out-Null
$script:LogFile = Join-Path $script:Config.LogDir ('cleanup_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

$mutex = New-Object Threading.Mutex($false, 'Global\DiskCleanup_Invoke')
if (-not $mutex.WaitOne(0)) { Write-Log 'Another cleanup run is in progress, exiting.' 'WARN'; exit 0 }

try {
    $script:Profiles = Get-UserProfilePaths
    Read-CleanupState
    $freeBefore = Get-FreeSpace
    Write-Log ("Disk cleanup start. DryRun={0}, Admin={1}, Profiles={2}, Free on {3}: {4}" -f `
        [bool]$DryRun, $script:IsAdmin, ($script:Profiles -join '; '), $script:Config.SystemDrive, (Format-Size $freeBefore))

    Invoke-Step 'Temp'                 { Step-Temp }
    Invoke-Step 'WindowsLogs'          { Step-WindowsLogs } -RequiresAdmin
    Invoke-Step 'CrashDumps'           { Step-CrashDumps }
    Invoke-Step 'UpdateCache'          { Step-UpdateCache } -RequiresAdmin
    Invoke-Step 'DeliveryOptimization' { Step-DeliveryOptimization } -RequiresAdmin
    Invoke-Step 'AppCaches'            { Step-AppCaches } -PerItemState
    Invoke-Step 'RecycleBin'           { Step-RecycleBin }
    Invoke-Step 'ExtraPaths'           { Step-ExtraPaths }
    Invoke-Step 'ComponentStore'       { Step-ComponentStore } -RequiresAdmin
    Invoke-Step 'OrphanReport'         { Step-OrphanReport }

    # log rotation
    $logCut = (Get-Date).AddDays(-[int]$script:Config.LogRetentionDays)
    Get-ChildItem -LiteralPath $script:Config.LogDir -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $logCut } | Remove-Item -Force -ErrorAction SilentlyContinue

    $verb = if ($DryRun) { 'would free' } else { 'freed' }
    Write-Log '----- summary -----'
    $totalBytes = [int64]0
    foreach ($k in $script:Stats.Keys) {
        $s = $script:Stats[$k]; $totalBytes += $s.Bytes
        Write-Log ("{0,-26} {1} {2,10}  files: {3,6}  skipped(locked): {4}" -f $k, $verb, (Format-Size $s.Bytes), $s.Files, $s.Errors)
    }
    $freeAfter = Get-FreeSpace
    Write-Log ("TOTAL {0}: {1}. Free space: {2} -> {3}" -f $verb, (Format-Size $totalBytes), (Format-Size $freeBefore), (Format-Size $freeAfter))
} finally {
    Save-CleanupState
    $mutex.ReleaseMutex(); $mutex.Dispose()
}
