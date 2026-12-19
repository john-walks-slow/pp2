<#
.SYNOPSIS
    Integration tests for the watchdog's auto-restart loop.

.DESCRIPTION
    These start a real watchdog against a real crashing service, because the
    regression they guard against was invisible to every other kind of test: a
    parameter named $Config in lib/pp2-watchdog.ps1 was the same variable as
    pp2-core's $script:Config, so Get-Setting threw inside the monitoring loop
    and ended the script. Services simply stopped being restarted, and the only
    trace was on a hidden process's stderr.

    Keep the service set small: each case runs a real watchdog for ~25s.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
    Import-Module (Join-Path (Get-Pp2ModuleRoot) 'pp2.psd1') -Force -ErrorAction Stop
}

AfterAll {
    Remove-Module pp2 -Force -ErrorAction SilentlyContinue
}

Describe 'Watchdog auto-restart' {
    AfterEach {
        # PP2_HOME is process-global; stop whatever this case left running.
        try { pp2 watchdog-stop *> $null } catch { }
        try { pp2 stop all *> $null } catch { }
        if ($TestHome) { Remove-Pp2TestHome $TestHome }
    }

    It 'restarts a service that dies after it started' {
        # Dies ~3s in, so the PID file exists and the watchdog sees a dead
        # process -- the path that calls Get-Setting 'restartTimeout'.
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2; startupVerifyWait = 8000 } -Services ([ordered]@{
                dying = @{
                    command     = 'pwsh'
                    arguments   = @('-NoProfile', '-Command', 'Start-Sleep -Seconds 3; exit 1')
                    autoRestart = $true
                    maxRetries  = 2
                }
            })

        pp2 start dying *> $null
        pp2 watchdog-start *> $null

        $LogPath = Join-Path $TestHome 'logs\watchdog.log'
        # Wait for the outcome, not for the attempt: "auto-restarting" is logged
        # before the restart subprocess has even been spawned, so breaking on it
        # races the "restart succeeded" line this test actually asserts.
        $Deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $Deadline) {
            if ((Test-Path $LogPath) -and (Get-Content $LogPath -Raw) -match 'restart succeeded for dying') { break }
            Start-Sleep -Milliseconds 500
        }

        $Log = if (Test-Path $LogPath) { Get-Content $LogPath -Raw } else { '' }
        $Log | Should -Match 'dying crashed'
        $Log | Should -Match 'auto-restarting dying'
        $Log | Should -Match 'restart succeeded for dying'
    }

    It 'reads its interval from settings instead of the built-in default' {
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 3 } -Services ([ordered]@{
                idle = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'exit 0') }
            })

        pp2 watchdog-start *> $null

        $LogPath = Join-Path $TestHome 'logs\watchdog.log'
        $Deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $Deadline) {
            if (Test-Path $LogPath) { break }
            Start-Sleep -Milliseconds 300
        }

        (Get-Content $LogPath -Raw) | Should -Match 'watchdog started.*interval=3'
    }

    It 'leaves services it was not started for alone' {
        # A PID file left behind by a service that was running before the
        # machine went down used to make the watchdog revive it at logon, even
        # when the logon task asked for one service only.
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2; startupVerifyWait = 8000 } -Services ([ordered]@{
                wanted   = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'while ($true) { Start-Sleep -Seconds 1 }'); autoRestart = $true }
                leftover = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'exit 0'); autoRestart = $true }
            })

        # A stale PID file: the process it names is gone.
        $Dead = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-Command', 'exit 0') -PassThru -Wait
        New-Item -ItemType Directory -Path (Join-Path $TestHome 'run') -Force | Out-Null
        Set-Content (Join-Path $TestHome 'run\leftover.pid') -Value $Dead.Id -NoNewline

        pp2 start wanted *> $null

        $LogPath = Join-Path $TestHome 'logs\watchdog.log'
        Start-Sleep -Seconds 7

        $Log = if (Test-Path $LogPath) { Get-Content $LogPath -Raw } else { '' }
        $Log | Should -Not -Match 'leftover crashed'
        $Log | Should -Not -Match 'auto-restarting leftover'
    }

    It 'stops watching a service once it is stopped' {
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2; startupVerifyWait = 8000 } -Services ([ordered]@{
                wanted = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'while ($true) { Start-Sleep -Seconds 1 }'); autoRestart = $true }
            })

        pp2 start wanted *> $null
        pp2 stop wanted *> $null
        Start-Sleep -Seconds 6

        $LogPath = Join-Path $TestHome 'logs\watchdog.log'
        $Log = if (Test-Path $LogPath) { Get-Content $LogPath -Raw } else { '' }
        $Log | Should -Not -Match 'wanted crashed'
    }

    It 'keeps running after a settings lookup' {
        # The loop aborted on the first Get-Setting throw, so "the watchdog
        # process still exists" is not enough -- assert it is still doing its
        # job by observing a second, later tick in the log.
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2 } -Services ([ordered]@{
                dying = @{
                    command     = 'pwsh'
                    arguments   = @('-NoProfile', '-Command', 'Start-Sleep -Seconds 2; exit 1')
                    autoRestart = $true
                    maxRetries  = 3
                }
            })

        pp2 start dying *> $null
        pp2 watchdog-start *> $null

        $LogPath = Join-Path $TestHome 'logs\watchdog.log'
        $Deadline = (Get-Date).AddSeconds(60)
        while ((Get-Date) -lt $Deadline) {
            if ((Test-Path $LogPath) -and (Get-Content $LogPath -Raw) -match 'retry 2/3') { break }
            Start-Sleep -Milliseconds 500
        }

        (Get-Content $LogPath -Raw) | Should -Match 'retry 2/3'
    }

    It 'keeps exactly one watchdog when several pp2 starts race' {
        # Two per-service logon tasks start at the same moment, and the user
        # may run `pp2 start` while they are still loading. Starting a
        # watchdog was not serialized: both writers used the same
        # watchdog.pid.new, so one failed with "path does not exist", and a
        # starter that read watchdog.pid after its new watchdog had written it
        # killed the process it was starting.
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2; startupVerifyWait = 500 } -Services ([ordered]@{
                wanted = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'while ($true) { Start-Sleep -Seconds 1 }'); autoRestart = $true }
            })

        $ModuleRoot = Get-Pp2ModuleRoot
        $Runners = 1..3 | ForEach-Object {
            $RunnerPath = Join-Path $TestHome "runner-$_.ps1"
            @"
`$env:PP2_HOME = '$TestHome'
Import-Module '$ModuleRoot\pp2.psd1' -Force
pp2 start wanted
"@ | Set-Content -Path $RunnerPath -Encoding UTF8
            $StdOut = Join-Path $TestHome "runner-$_.out"
            $StdErr = Join-Path $TestHome "runner-$_.err"
            [pscustomobject]@{
                Out = $StdOut
                Err = $StdErr
                Process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-File', $RunnerPath) -PassThru -WindowStyle Hidden -RedirectStandardOutput $StdOut -RedirectStandardError $StdErr
            }
        }

        try {
            $Runners.Process | Wait-Process -Timeout 90 -ErrorAction SilentlyContinue

            foreach ($Runner in $Runners) {
                Get-Content $Runner.Err -Raw -ErrorAction SilentlyContinue | Should -Not -Match 'Move-Item|WARNING: watchdog failed to start'
                (Get-Content $Runner.Out -Raw -ErrorAction SilentlyContinue) | Should -Not -Match 'Move-Item|WARNING: watchdog failed to start'
            }

            Start-Sleep -Milliseconds 500
            $Live = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" | Where-Object {
                    $_.CommandLine -like '*pp2-watchdog.ps1*' -and $_.CommandLine -like "*$TestHome*"
                })
            $WatchPid = [int](Get-Content (Join-Path $TestHome 'run\watchdog.pid') -Raw)
            $Live.Count | Should -Be 1
            $Live[0].ProcessId | Should -Be $WatchPid
            (Get-Content (Join-Path $TestHome 'run\watchdog.services') -Raw) | Should -Match 'wanted'
        }
        finally {
            foreach ($Runner in $Runners) {
                if (Get-Process -Id $Runner.Process.Id -ErrorAction SilentlyContinue) {
                    Stop-Process -Id $Runner.Process.Id -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    It 'a watchdog whose starter was interrupted does not start a second instance' {
        # If pp2 start is interrupted after spawning the watchdog but before it
        # claims watchdog.pid, the next pp2 start sees no PID file and spawns
        # another one. The late loader must back off instead of running twice.
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2; startupVerifyWait = 500 } -Services ([ordered]@{
                wanted = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'while ($true) { Start-Sleep -Seconds 1 }'); autoRestart = $true }
            })

        pp2 start wanted *> $null

        $Extra = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
            (Join-Path (Get-Pp2ModuleRoot) 'lib\pp2-watchdog.ps1'),
            '-Interval', '2', '-Root', $TestHome, '-ConfigPath', (Join-Path $TestHome 'services.json')
        ) -PassThru -WindowStyle Hidden
        try {
            $Extra | Wait-Process -Timeout 30 -ErrorAction SilentlyContinue
            Get-Process -Id $Extra.Id -ErrorAction SilentlyContinue | Should -BeNullOrEmpty

            $Live = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" | Where-Object {
                    $_.CommandLine -like '*pp2-watchdog.ps1*' -and $_.CommandLine -like "*$TestHome*"
                })
            $Live.Count | Should -Be 1
            (Get-Content (Join-Path $TestHome 'logs\watchdog.log') -Raw) | Should -Match 'another watchdog is already running'
        }
        finally {
            if (Get-Process -Id $Extra.Id -ErrorAction SilentlyContinue) {
                Stop-Process -Id $Extra.Id -Force -ErrorAction SilentlyContinue
            }
        }
    }

    It 'does not kill a non-watchdog process that recycled the recorded PID' {
        # After a reboot the watchdog.pid left on disk can name a PID that now
        # belongs to something else. The old restart logic checked only that
        # the PID existed and killed it.
        $TestHome = New-Pp2TestHome -Settings @{ watchdogInterval = 2; startupVerifyWait = 500 } -Services ([ordered]@{
                wanted = @{ command = 'pwsh'; arguments = @('-NoProfile', '-Command', 'while ($true) { Start-Sleep -Seconds 1 }'); autoRestart = $true }
            })

        $Other = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 60') -PassThru -WindowStyle Hidden
        try {
            New-Item -ItemType Directory -Path (Join-Path $TestHome 'run') -Force | Out-Null
            Set-Content (Join-Path $TestHome 'run\watchdog.pid') -Value $Other.Id -NoNewline

            pp2 start wanted *> $null

            Get-Process -Id $Other.Id -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
            $WatchPid = [int](Get-Content (Join-Path $TestHome 'run\watchdog.pid') -Raw)
            $WatchPid | Should -Not -Be $Other.Id
            Get-Process -Id $WatchPid -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
        }
        finally {
            Get-Process -Id $Other.Id -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
}
