#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
<#
  Black-box tests: every case runs the real script in a separate Windows PowerShell 5.1
  process (exactly like the scheduled task does, via -File) against temporary folders,
  with a config that enables only the step under test.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Variables set in BeforeAll/BeforeEach are used in It blocks (Pester scoping).')]
param()

BeforeAll {
    $script:ScriptPath = (Resolve-Path (Join-Path $PSScriptRoot '..\Invoke-DiskCleanup.ps1')).Path
    $script:PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $script:AllOff = @{
        Temp = $false; WindowsLogs = $false; CrashDumps = $false; UpdateCache = $false
        DeliveryOptimization = $false; AppCaches = $false; RecycleBin = $false; ComponentStore = $false
        OrphanReport = $false; ExtraPaths = $false; GrowthReport = $false; LowSpaceAlert = $false
    }

    function New-TestRoot {
        $p = Join-Path ([IO.Path]::GetTempPath()) ('dc-test-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $p | Out-Null
        return $p
    }

    function New-TestFile([string]$Path, [int]$AgeDays = 0, [int]$SizeKB = 1) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
        [IO.File]::WriteAllBytes($Path, (New-Object byte[] ($SizeKB * 1KB)))
        (Get-Item -LiteralPath $Path).LastWriteTime = (Get-Date).AddDays(-$AgeDays)
    }

    function Set-Age([string]$Path, [int]$AgeDays) {
        (Get-Item -LiteralPath $Path -Force).LastWriteTime = (Get-Date).AddDays(-$AgeDays)
    }

    # Writes a config (all steps off unless enabled in $Config.Tasks) and runs the script.
    function Invoke-Cleanup {
        param([string]$Root, [hashtable]$Config = @{}, [string[]]$Arguments = @(), [string]$Script = $script:ScriptPath, [switch]$NoConfigPath)
        $cfg = @{
            LogDir = (Join-Path $Root 'logs'); StateFile = (Join-Path $Root 'state.json')
            AlertTaskName = ''; AlertToast = $false
        }
        foreach ($k in $Config.Keys) { if ($k -ne 'Tasks') { $cfg[$k] = $Config[$k] } }
        $tasks = $script:AllOff.Clone()
        if ($Config.Tasks) { foreach ($k in $Config.Tasks.Keys) { $tasks[$k] = $Config.Tasks[$k] } }
        $cfg.Tasks = $tasks
        $cfgPath = Join-Path (Split-Path -Parent $Script) 'cleanup.config.json'
        if (-not $NoConfigPath) { $cfgPath = Join-Path $Root 'config.json' }
        $cfg | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $cfgPath -Encoding UTF8

        $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $Script)
        if (-not $NoConfigPath) { $argList += @('-ConfigPath', $cfgPath) }
        $out = & $script:PsExe @argList @Arguments 2>&1
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($out | Out-String) }
    }
}

Describe 'File cleanup (ExtraPaths)' {
    BeforeEach {
        $root = New-TestRoot
        $target = Join-Path $root 'target'
        $cfg = @{ Tasks = @{ ExtraPaths = $true }; ExtraPaths = @(@{ Path = $target; MinAgeDays = 7 }) }
    }
    AfterEach { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

    It 'deletes files older than MinAgeDays and keeps recent ones' {
        New-TestFile (Join-Path $target 'old.tmp') -AgeDays 30
        New-TestFile (Join-Path $target 'sub\old2.tmp') -AgeDays 30
        New-TestFile (Join-Path $target 'new.tmp') -AgeDays 1

        $r = Invoke-Cleanup -Root $root -Config $cfg
        $r.ExitCode | Should -Be 0
        Join-Path $target 'old.tmp' | Should -Not -Exist
        Join-Path $target 'sub\old2.tmp' | Should -Not -Exist
        Join-Path $target 'new.tmp' | Should -Exist
    }

    It 'removes old empty folders, keeps recent folders and the root itself' {
        New-TestFile (Join-Path $target 'oldDir\f.tmp') -AgeDays 30
        Set-Age (Join-Path $target 'oldDir') 30
        New-Item -ItemType Directory -Path (Join-Path $target 'freshEmptyDir') | Out-Null

        Invoke-Cleanup -Root $root -Config $cfg | Out-Null
        Join-Path $target 'oldDir' | Should -Not -Exist
        Join-Path $target 'freshEmptyDir' | Should -Exist
        $target | Should -Exist
    }

    It 'never follows a junction out of the target folder' {
        $outside = Join-Path $root 'outside'
        New-TestFile (Join-Path $outside 'precious.dat') -AgeDays 365
        New-Item -ItemType Directory -Path $target | Out-Null
        New-Item -ItemType Junction -Path (Join-Path $target 'link') -Target $outside | Out-Null

        Invoke-Cleanup -Root $root -Config $cfg | Out-Null
        Join-Path $outside 'precious.dat' | Should -Exist
    }

    It 'does not delete anything in -DryRun mode but reports it' {
        New-TestFile (Join-Path $target 'old.tmp') -AgeDays 30 -SizeKB 64

        $r = Invoke-Cleanup -Root $root -Config $cfg -Arguments '-DryRun'
        Join-Path $target 'old.tmp' | Should -Exist
        $r.Output | Should -Match 'ExtraPaths\s+would free'
    }
}

Describe 'Run-state (once per IntervalDays)' {
    BeforeAll {
        $root = New-TestRoot
        $target = Join-Path $root 'target'
        $cfg = @{ Tasks = @{ ExtraPaths = $true }; ExtraPaths = @(@{ Path = $target; MinAgeDays = 7 }) }
    }
    AfterAll { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

    It 'runs a step the first time' {
        New-TestFile (Join-Path $target 'a.tmp') -AgeDays 30
        Invoke-Cleanup -Root $root -Config $cfg | Out-Null
        Join-Path $target 'a.tmp' | Should -Not -Exist
        Join-Path $root 'state.json' | Should -Exist
    }

    It 'skips the step on the next run because it is not due yet' {
        New-TestFile (Join-Path $target 'b.tmp') -AgeDays 30
        $r = Invoke-Cleanup -Root $root -Config $cfg
        $r.Output | Should -Match 'not due yet'
        Join-Path $target 'b.tmp' | Should -Exist
    }

    It 'runs it anyway with -Force' {
        Invoke-Cleanup -Root $root -Config $cfg -Arguments '-Force' | Out-Null
        Join-Path $target 'b.tmp' | Should -Not -Exist
    }
}

Describe 'Invocation like the scheduled task' {
    It 'finds cleanup.config.json next to the script when started with powershell -File' {
        # Regression: $PSScriptRoot is empty inside param() defaults under -File in PS 5.1.
        $root = New-TestRoot
        try {
            $app = Join-Path $root 'app'
            New-Item -ItemType Directory -Path $app | Out-Null
            Copy-Item -LiteralPath $script:ScriptPath -Destination $app
            $target = Join-Path $root 'target'
            New-TestFile (Join-Path $target 'old.tmp') -AgeDays 30
            $cfg = @{ Tasks = @{ ExtraPaths = $true }; ExtraPaths = @(@{ Path = $target; MinAgeDays = 7 }) }

            $r = Invoke-Cleanup -Root $root -Config $cfg -Script (Join-Path $app 'Invoke-DiskCleanup.ps1') -NoConfigPath
            $r.ExitCode | Should -Be 0
            Join-Path $target 'old.tmp' | Should -Not -Exist
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Growth report' {
    It 'points at the most specific folder that grew' {
        $root = New-TestRoot
        try {
            $data = Join-Path $root 'data'
            New-TestFile (Join-Path $data 'stable\base.bin') -SizeKB 2048
            $cfg = @{
                Tasks = @{ GrowthReport = $true }; GrowthScanRoots = @($data)
                GrowthScanDepth = 2; GrowthTrackMinMB = 1; GrowthMinDeltaMB = 1
            }
            Invoke-Cleanup -Root $root -Config $cfg -Arguments '-Force' | Out-Null
            @(Get-ChildItem (Join-Path $root 'logs') -Filter 'growth_*.csv').Count | Should -Be 1

            Start-Sleep -Seconds 1   # snapshot file names have 1 s resolution
            New-TestFile (Join-Path $data 'grow\cache\big.bin') -SizeKB 3072
            $r = Invoke-Cleanup -Root $root -Config $cfg -Arguments '-Force'
            $r.Output | Should -Match '1 growing location'

            $report = Get-ChildItem (Join-Path $root 'logs') -Filter 'growthreport_*.txt' | Select-Object -First 1
            $report | Should -Not -BeNullOrEmpty
            $text = Get-Content -LiteralPath $report.FullName -Raw
            $text | Should -Match ([regex]::Escape((Join-Path $data 'grow\cache')))
            # parents are suppressed because the child explains all of their growth
            $text | Should -Not -Match ([regex]::Escape((Join-Path $data 'grow')) + '\s*$')
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'Low-space alerts (-AlertOnly)' {
    BeforeEach { $root = New-TestRoot }
    AfterEach { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

    It 'reports when free space is below the threshold' {
        $cfg = @{ Tasks = @{ LowSpaceAlert = $true }; AlertMinFreeGB = 1000000; AlertMinFreePercent = 0; AlertMaxWeeklyDropGB = 0 }
        $r = Invoke-Cleanup -Root $root -Config $cfg -Arguments '-AlertOnly'
        $r.ExitCode | Should -Be 0
        $r.Output | Should -Match 'free on'
    }

    It 'stays silent when no threshold is reached' {
        $cfg = @{ Tasks = @{ LowSpaceAlert = $true }; AlertMinFreeGB = 0; AlertMinFreePercent = 0; AlertMaxWeeklyDropGB = 0 }
        $r = Invoke-Cleanup -Root $root -Config $cfg -Arguments '-AlertOnly'
        $r.Output.Trim() | Should -BeNullOrEmpty
    }

    It 'detects a large drop of free space over the last week from history.csv' {
        $logs = Join-Path $root 'logs'
        New-Item -ItemType Directory -Path $logs | Out-Null
        $drive = [IO.DriveInfo]::new($env:SystemDrive)
        @(
            'Timestamp,FreeBytes,TotalBytes',
            ('{0},{1},{2}' -f (Get-Date).AddDays(-7).ToString('o'), ($drive.AvailableFreeSpace + 50GB), $drive.TotalSize)
        ) | Set-Content -LiteralPath (Join-Path $logs 'history.csv') -Encoding UTF8
        $cfg = @{ Tasks = @{ LowSpaceAlert = $true }; AlertMinFreeGB = 0; AlertMinFreePercent = 0; AlertMaxWeeklyDropGB = 10 }

        $r = Invoke-Cleanup -Root $root -Config $cfg -Arguments '-AlertOnly'
        $r.Output | Should -Match 'dropped by'
    }
}
