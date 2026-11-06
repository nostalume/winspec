BeforeAll {
    $script:Source = Join-Path $PSScriptRoot '../src'
    Import-Module (Join-Path $script:Source 'providers/registry.psm1')
    Import-Module (Join-Path $script:Source 'providers/service.psm1')
    Import-Module (Join-Path $script:Source 'workflow.psm1')
    Import-Module (Join-Path $script:Source 'cli.psm1')
    Import-Module (Join-Path $script:Source 'command.psm1')
}

Describe 'Workflow admission precedes effects' -Tag 'Unit' {
    BeforeEach {
        $script:Local = Join-Path $TestDrive 'local.ps1'
        Set-Content $script:Local 'exit 0'
        $script:Document = [pscustomobject]@{
            Path = Join-Path $TestDrive 'spec.json'
            SourcePaths = @()
            Spec = @{
                SchemaVersion = 2
                Actions = @{ local = @{ Use = 'Script'; With = @{ File = $script:Local; Interactive = $true } } }
                Workflows = @{ setup = @{ Steps = @(@{ Run = 'local' }) } }
            }
        }
        $script:Catalog = @([pscustomobject]@{ Name = 'Script'; Kind = 'Action'; Execution = 'Core' })
    }

    It 'admits an interactive local Script for a normal Workflow' {
        InModuleScope actions {
            Mock Invoke-PowerShellScript {
                [pscustomobject]@{ Status = 'Succeeded'; ExitCode = 0; Interactive = [bool]$Interactive }
            }
        }
        $r = Invoke-WinSpecWorkflow -Document $script:Document -Name setup -Catalog $script:Catalog
        $r.Status | Should -Be Succeeded
        $r.Steps[0].Result.Interactive | Should -BeTrue
        Should -Invoke Invoke-PowerShellScript -ModuleName actions -Times 1
    }

    It 'rejects interactive <Mode> before execution' -ForEach @(
        @{ Mode = 'JSON'; Switches = @{ MachineOutput = $true } }
        @{ Mode = 'preview'; Switches = @{ DryRun = $true } }
    ) {
        InModuleScope actions { Mock Invoke-PowerShellScript { throw 'unexpected child' } }
        { Invoke-WinSpecWorkflow -Document $script:Document -Name setup -Catalog $script:Catalog @Switches } | Should -Throw
        Should -Invoke Invoke-PowerShellScript -ModuleName actions -Times 0
    }

    It 'refuses an invalid Capture destination before any Action effect' {
        $script:Document.Spec.Actions.local.With.Interactive = $false
        $script:Document.Spec.Workflows.setup.Steps += @{ Capture = @{ Output = './invalid.txt' } }
        InModuleScope actions { Mock Invoke-PowerShellScript { throw 'unexpected child' } }
        { Invoke-WinSpecWorkflow -Document $script:Document -Name setup -Catalog $script:Catalog } | Should -Throw
        Should -Invoke Invoke-PowerShellScript -ModuleName actions -Times 0
        Test-Path (Join-Path $TestDrive 'invalid.txt') | Should -BeFalse
    }

    It 'records later steps as skipped after a failed Action' {
        $script:Document.Spec.Actions.local.With.Interactive = $false
        $script:Document.Spec.Workflows.setup.Steps += @{ Run = 'local' }
        InModuleScope actions {
            Mock Invoke-PowerShellScript { [pscustomobject]@{ Status = 'Failed'; ExitCode = 7 } }
        }
        $r = Invoke-WinSpecWorkflow -Document $script:Document -Name setup -Catalog $script:Catalog
        $r.Status | Should -Be Failed
        @($r.Steps.Status) | Should -Be @('Failed', 'Skipped')
        Should -Invoke Invoke-PowerShellScript -ModuleName actions -Times 1
    }
    It 'preserves earlier effects and the old capture when observation cannot become configuration' {
        $target = Join-Path $TestDrive 'preserved.json'
        [IO.File]::WriteAllText($target, '{"SchemaVersion":2}')
        $before = (Get-FileHash -LiteralPath $target).Hash
        $script:Document.Spec.Actions.local.With.Interactive = $false
        $script:Document.Spec.Service = @{}
        $script:Document.Spec.Workflows.setup.Steps += @(
            @{ Capture = @{ Output = $target; Force = $true; Providers = @('Service') } },
            @{ Run = 'local' }
        )
        $script:Catalog += [pscustomobject]@{Name = 'Service'; Kind = 'State'; Execution = 'Core' }
        Mock Invoke-PowerShellScript -ModuleName actions { [pscustomobject]@{Status = 'Succeeded'; ExitCode = 0 } }
        Mock Get-WinSpecObservedState -ModuleName workflow {
            [pscustomobject]@{Status = 'Succeeded'; Output = @{Values = @{Service = @{WSearch = @{State = 'paused' } } } }; Diagnostics = @() }
        }
        $result = Invoke-WinSpecWorkflow -Document $script:Document -Name setup -Catalog $script:Catalog
        @($result.Steps.Status) | Should -Be @('Succeeded', 'Failed', 'Skipped')
        $result.Steps[1].Diagnostics[0].Code | Should -Be InvalidCapturedState
        (Get-FileHash -LiteralPath $target).Hash | Should -Be $before
        Should -Invoke Invoke-PowerShellScript -ModuleName actions -Times 1 -Exactly
    }
}

Describe 'direct CLI admission and command outcomes' -Tag 'Unit' {
    It 'retains defaults and literal child arguments in an admitted invocation' {
        $r = Read-WinSpecInvocation @('run', '-File', './local.ps1', '--', '-Json', '', 'two words')
        $r.Result | Should -BeNullOrEmpty
        $r.Values.TimeoutSeconds | Should -Be 300
        $r.Values.Strategy | Should -Be auto
        $r.Values.Json | Should -BeFalse
        $r.Values.RunSelection | Should -Be File
        $r.Values.RemainingArguments | Should -Be @('-Json', '', 'two words')
    }

    It 'returns an admission failure without loading configuration or discovering providers' {
        $modules = @(Get-Module).Count
        $r = Read-WinSpecInvocation @('run', 'one', 'extra', '-Spec', 'missing.json', '-ProviderPath', 'missing')
        $r.ExitCode | Should -Be 2
        $r.Result.status | Should -Be Failed
        $r.Result.diagnostics[0].code | Should -Be UnexpectedOperand
        @(Get-Module).Count | Should -Be $modules
    }

    It 'returns an operation result without writing or exiting the caller' {
        $path = Join-Path $TestDrive 'empty.json'
        Set-Content $path '{"SchemaVersion":2}'
        $r = Invoke-WinSpecCommand (Read-WinSpecInvocation @('diff', '-Spec', $path, '-Against', $path)).Values
        $r.ExitCode | Should -Be 0
        $r.Result.status | Should -Be Unchanged
        $r.Result.results.Providers.Count | Should -Be 0
    }
}
