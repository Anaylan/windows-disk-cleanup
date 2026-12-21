# windows-disk-cleanup

[![CI](https://github.com/Anaylan/windows-disk-cleanup/actions/workflows/ci.yml/badge.svg)](https://github.com/Anaylan/windows-disk-cleanup/actions/workflows/ci.yml)

Safe, scheduled cleanup of the Windows system drive. It removes only data that
regenerates on its own (temp files, logs, crash dumps, update caches, browser and app
caches, old Recycle Bin items) and **reports**, without deleting, folders that look
like leftovers from uninstalled programs.

It also **watches where the space goes**. A weekly report shows which folders grew, and
a desktop notification warns you when free space runs low or drops fast.

PowerShell 5.1+, no external dependencies. Works with the built-in Windows PowerShell.

## What it cleans

| Step | What | Default rule |
|---|---|---|
| `Temp` | `%SystemRoot%\Temp`, `%LOCALAPPDATA%\Temp` of every user profile | files older than 7 days |
| `WindowsLogs` | `%SystemRoot%\Logs` | older than 30 days |
| `CrashDumps` | Minidump, `MEMORY.DMP`, LiveKernelReports, WER reports, per-user CrashDumps | older than 14 days |
| `UpdateCache` | `SoftwareDistribution\Download` | older than 10 days |
| `DeliveryOptimization` | Delivery Optimization cache (via `Delete-DeliveryOptimizationCache`) | all |
| `AppCaches` | Chrome, Edge, Brave, Opera, Firefox, Discord, Steam, NVIDIA App, npm, Yarn, pip, Unreal Engine DDC | only while the owning app is **not running** |
| `RecycleBin` | Items on all fixed drives | deleted more than 30 days ago |
| `ComponentStore` | WinSxS via `DISM /StartComponentCleanup` (no `/ResetBase`, updates stay uninstallable) | – |
| `ExtraPaths` | Your own folders from the config | per-entry age |
| `OrphanReport` | AppData, ProgramData and Program Files folders with no matching installed program | **report only** |

Only cache contents are removed. Passwords, history, cookies, sessions and offline
data are never touched.

## What it monitors

| Step | What it does |
|---|---|
| `GrowthReport` | Each week, after cleanup, records the size of every folder on the system drive down to 5 levels (plus large files such as `pagefile.sys` or `.vhdx`) and compares it with the previous snapshot. `growthreport_*.txt` lists what grew by at least 500 MB. It names the most specific folder: when `C:\Users\you\AppData\Local\X` grew by 5 GB, you see that folder, not `C:\Users`. A full scan takes seconds and the snapshot is about 20 KB. |
| `LowSpaceAlert` | Every run appends free space to `history.csv`. A Windows notification appears when free space falls below 20 GB or 10 %, or drops by 10 GB or more within a week. |

The cleanup runs as `SYSTEM`, which cannot show anything on your desktop, so the
installer adds a second, lightweight task, **Disk Space Alert**. It runs as the
logged-on user at logon and once a day, only reads the history, and shows at most one
notification per 24 hours. The cleanup task also starts it immediately when it detects
a problem.

## Safety

- Symbolic links and junctions are never followed, so the script cannot escape into another folder or drive.
- Locked or in-use files are skipped, never forced.
- An app's cache is cleaned only while the app is closed.
- `-DryRun` shows exactly what would be removed and deletes nothing.
- A mutex prevents parallel runs.
- The installed copy lives in `%ProgramFiles%` (admin-only write), because the task runs as `SYSTEM`.
- Every run writes a log to `%ProgramData%\DiskCleanup\Logs`. Logs are kept for 90 days.

## Install

Run in an **elevated** PowerShell:

```powershell
git clone https://github.com/Anaylan/windows-disk-cleanup.git
cd windows-disk-cleanup

# 1. See what would be removed (nothing is deleted)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Invoke-DiskCleanup.ps1 -DryRun

# 2. Install the scheduled task (weekly, Sunday 12:00, plus at boot)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Install-DiskCleanup.ps1
```

Installer options:

```powershell
.\Install-DiskCleanup.ps1 -DayOfWeek Saturday -At 03:00   # different schedule
.\Install-DiskCleanup.ps1 -NoStartupTrigger               # weekly only, no boot run
.\Install-DiskCleanup.ps1 -NoAlertTask                    # no desktop notifications
.\Install-DiskCleanup.ps1 -AlertAt 18:00                  # daily notification check time
.\Install-DiskCleanup.ps1 -OverwriteConfig                # replace the installed config
.\Install-DiskCleanup.ps1 -Uninstall                      # remove the task and files (logs are kept)
```

Run it right away: `Start-ScheduledTask -TaskName 'Weekly Disk Cleanup'`.

## How scheduling works

The task starts weekly **and** 30 seconds after boot. Tray apps such as Discord, Steam,
NVIDIA App and browsers usually run all day, so the weekly run has to skip their caches.
The boot run catches those caches before the apps start.

The script records when each step and each app cache last ran in
`%ProgramData%\DiskCleanup\state.json`. Every item runs at most once per `IntervalDays`
(7 by default), so rebooting often does not repeat heavy work like DISM. Pass `-Force`
to ignore the state.

## Configuration

Edit `cleanup.config.json` next to the installed script
(`%ProgramFiles%\DiskCleanup\cleanup.config.json`). Any key you leave out uses the
built-in default. In paths, `{Profile}` expands to every user profile, `%VAR%` to an
environment variable, and wildcards are allowed.

```json
{
  "TempMinAgeDays": 7,
  "RecycleBinMinAgeDays": 30,
  "IntervalDays": 7,
  "Tasks": { "ComponentStore": false },
  "ExtraPaths": [
    { "Path": "{Profile}\\AppData\\Local\\SomeApp\\Cache", "MinAgeDays": 14 }
  ]
}
```

To add another application's cache, override `AppCaches`. The value replaces the
whole default list, so copy the defaults from `Invoke-DiskCleanup.ps1`:

```json
"AppCaches": [
  { "Name": "MyApp", "Processes": ["myapp"], "MinAgeDays": 0,
    "Paths": ["{Profile}\\AppData\\Roaming\\MyApp\\Cache"] }
]
```

## Run manually

```powershell
.\Invoke-DiskCleanup.ps1 -DryRun                    # preview
.\Invoke-DiskCleanup.ps1 -Force                     # run every enabled step now
.\Invoke-DiskCleanup.ps1 -AlertOnly                 # only check free-space thresholds
.\Invoke-DiskCleanup.ps1 -ConfigPath .\my.json -LogDir D:\logs
```

Without administrator rights, only the current user's data is cleaned. Admin-only
steps are skipped and logged.

## What it deliberately does not do

- It does not touch `Downloads`, Documents or any user files.
- It does not change `pagefile.sys` or hibernation. These are often the largest files
  on the system drive. Check them yourself (`powercfg /h off`, *System → About →
  Advanced system settings → Performance → Virtual memory*).
- It does not run `DISM /ResetBase`, which would make installed updates impossible to uninstall.
- It does not clear DirectX or GPU shader caches, which would make games stutter while
  the shaders are rebuilt.
- It does not delete suspected leftovers of uninstalled programs. It only lists them in
  `orphans_*.txt` so you can review them.

## Development

CI runs on every push and pull request (`.github/workflows/ci.yml`, Windows PowerShell 5.1):

- **PSScriptAnalyzer** with `PSScriptAnalyzerSettings.psd1`.
- **Pester 5+** tests in `tests/`. Each test runs the real script in a separate
  `powershell.exe -File` process, the same way the scheduled task does, against temporary
  folders. The tests check the safety guarantees: old files are deleted and recent ones
  kept, junctions are never followed, `-DryRun` deletes nothing, the once-per-interval
  state works, the config next to the script is found, the growth report points at the
  right folder, and the alert rules fire.

Run them locally:

```powershell
Install-Module Pester, PSScriptAnalyzer -Scope CurrentUser -Force -SkipPublisherCheck
Invoke-ScriptAnalyzer -Path . -Recurse -Settings .\PSScriptAnalyzerSettings.psd1
Invoke-Pester .\tests -Output Detailed
```

## License

[MIT](LICENSE)
