<#
.SYNOPSIS
    Unit tests for CLI argument dispatch.
#>

BeforeAll {
    . (Join-Path $PSScriptRoot '..\TestHelpers.ps1')
    Import-Module (Join-Path (Get-Pp2ModuleRoot) 'pp2.psd1') -Force -ErrorAction Stop
}

AfterAll {
    Remove-Module pp2 -Force -ErrorAction SilentlyContinue
}

Describe 'CLI dispatch' {
    BeforeEach { $TestHome = New-Pp2TestHome }
    AfterEach { Remove-Pp2TestHome $TestHome }

    It 'shows help when called without arguments' {
        $Output = pp2 *>&1 | Out-String
        $Output | Should -Match 'Usage: pp2 <action> \[name\] \[options\]'
    }

    It 'matches pp2 help when called without arguments' {
        $Bare = pp2 *>&1 | Out-String
        $Help = pp2 help *>&1 | Out-String
        $Bare | Should -Be $Help
    }

    It 'keeps explicit status working' {
        @{
            settings = @{}
            services = @{ web = @{ command = 'pwsh' } }
        } | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $TestHome 'services.json') -Encoding UTF8

        $Output = pp2 status -Format json *>&1 | Out-String
        $Output | Should -Match '"web"'
    }
}
