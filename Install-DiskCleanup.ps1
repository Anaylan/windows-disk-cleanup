#Requires -Version 5.1
<#
.SYNOPSIS
    Installs (or removes) the weekly disk-cleanup scheduled task.

.DESCRIPTION
    Copies Invoke-DiskCleanup.ps1 (and the config, unless one is already installed) into an
    admin-only folder and registers a weekly Task Scheduler job running as SYSTEM.
    The install folder is under Program Files on purpose: a SYSTEM task must not run a
    script that ordinary users can modify.

.EXAMPLE
    .\Install-DiskCleanup.ps1                                  # Sunday 12:00
    .\Install-DiskCleanup.ps1 -DayOfWeek Saturday -At 03:00
    .\Install-DiskCleanup.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$InstallDir = "$env:ProgramFiles\DiskCleanup",
    [string]$TaskName = 'Weekly Disk Cleanup',
    [System.DayOfWeek]$DayOfWeek = 'Sunday',
    [string]$At = '12:00',
    [int]$TimeLimitHours = 3,
    # Extra run at boot, before tray apps (Discord, Steam...) start, to clean their caches.
    # The script itself limits every item to once per IntervalDays.
    [switch]$NoStartupTrigger,
    [int]$StartupDelaySeconds = 30,
    # User-context task that shows a desktop notification when free space is low or
    # dropping fast (SYSTEM tasks cannot show UI). Runs at logon and daily.
    [string]$AlertTaskName = 'Disk Space Alert',
    [string]$AlertAt = '13:00',
    [switch]$NoAlertTask,
    [switch]$OverwriteConfig,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run this script from an elevated (Administrator) PowerShell.' }

if ($Uninstall) {
    foreach ($t in @($TaskName, $AlertTaskName)) {
        if ($t -and (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue)) {
            Unregister-ScheduledTask -TaskName $t -Confirm:$false
            Write-Host "Task '$t' removed."
        }
    }
    if (Test-Path -LiteralPath $InstallDir) {
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Host "Removed $InstallDir (logs are kept)."
    }
    return
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Invoke-DiskCleanup.ps1') -Destination $InstallDir -Force
$cfgSrc = Join-Path $PSScriptRoot 'cleanup.config.json'
$cfgDst = Join-Path $InstallDir 'cleanup.config.json'
if ((Test-Path -LiteralPath $cfgSrc) -and ($OverwriteConfig -or -not (Test-Path -LiteralPath $cfgDst))) {
    Copy-Item -LiteralPath $cfgSrc -Destination $cfgDst -Force
}

$script = Join-Path $InstallDir 'Invoke-DiskCleanup.ps1'
$psExe  = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$action = New-ScheduledTaskAction -Execute $psExe `
    -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
$trigger   = @(New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DayOfWeek -At ([datetime]::Parse($At)))
if (-not $NoStartupTrigger) {
    $boot = New-ScheduledTaskTrigger -AtStartup
    $boot.Delay = 'PT{0}S' -f $StartupDelaySeconds
    $trigger += $boot
}
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Hours $TimeLimitHours) -Priority 7

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal `
    -Settings $settings -Description 'Safe weekly cleanup of temp files, caches, logs and old Recycle Bin items. Logs: %ProgramData%\DiskCleanup\Logs' `
    -Force | Out-Null

if ($NoAlertTask) {
    if (Get-ScheduledTask -TaskName $AlertTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $AlertTaskName -Confirm:$false
    }
} else {
    # conhost --headless (Windows 10 1809+) avoids a console window flashing on the desktop.
    $alertArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -AlertOnly"
    $conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
    $alertAction = if ([Environment]::OSVersion.Version.Build -ge 17763 -and (Test-Path -LiteralPath $conhost)) {
        New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$psExe`" $alertArgs"
    } else {
        New-ScheduledTaskAction -Execute $psExe -Argument $alertArgs
    }
    $logon = New-ScheduledTaskTrigger -AtLogOn
    $logon.Delay = 'PT2M'
    $alertTriggers = @($logon, (New-ScheduledTaskTrigger -Daily -At ([datetime]::Parse($AlertAt))))
    # BUILTIN\Users (by SID, locale-independent): runs in the session of whoever is logged on.
    $alertPrincipal = New-ScheduledTaskPrincipal -GroupId 'S-1-5-32-545' -RunLevel Limited
    $alertSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $AlertTaskName -Action $alertAction -Trigger $alertTriggers `
        -Principal $alertPrincipal -Settings $alertSettings `
        -Description 'Shows a notification when free space on the system drive is low or dropping fast.' -Force | Out-Null
}

Write-Host "Installed to $InstallDir"
Write-Host "Task '$TaskName': every $DayOfWeek at $At (runs at next boot if the PC was off)."
if (-not $NoStartupTrigger) { Write-Host "Also at boot (+$StartupDelaySeconds s): catches caches of apps that are usually running." }
if (-not $NoAlertTask) { Write-Host "Task '$AlertTaskName': low-space notification at logon and daily at $AlertAt." }
Write-Host "Run now:  Start-ScheduledTask -TaskName '$TaskName'"
