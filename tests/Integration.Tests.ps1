BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    $script:Root = Join-Path $PSScriptRoot '../src'
    Import-Module (Join-Path $script:Root 'state.psm1')
    Import-Module (Join-Path $script:Root 'command.psm1')
    Import-Module (Join-Path $script:Root 'provider-runtime.psm1')
}

Describe 'external State selection and orchestration' -Tag 'Flow' {
    BeforeEach {
        $script:Calls = New-Object Collections.ArrayList
        $script:Different = $false
        $script:Catalog = @(
            [pscustomobject]@{Name = 'Acme'; Kind = 'State'; Execution = 'Protocol'; Operations = @('capture', 'compare', 'apply') }
            [pscustomobject]@{Name = 'Dormant'; Kind = 'State'; Execution = 'Protocol'; Operations = @('capture', 'compare', 'apply') }
        )
        Mock Get-ProviderCatalog -ModuleName command { $script:Catalog }
        Mock Invoke-ExternalProvider -ModuleName state {
            param($Provider, $Operation, $RequestInput)
            $null = $script:Calls.Add([pscustomobject]@{Name = $Provider.Name; Operation = $Operation; Input = $RequestInput })
            $status = if ($Operation -eq 'compare') { if ($script:Different) { 'Different' } else { 'Unchanged' } } else { 'Succeeded' }
            @{Status = $status; Output = @{value = 'observed'; differences = @() }; Diagnostics = @() }
        }
        $script:Spec = Join-Path $TestDrive 'machine.json'
        @{SchemaVersion = 2; Acme = @{value = 'desired' } } | ConvertTo-Json -Depth 10 | Set-Content $script:Spec
    }

    It 'validates provider-owned configuration without execution' {
        $r = Invoke-TestCommand @('validate', '-Spec', $script:Spec)
        $r.ExitCode | Should -Be 0
        $r.Result.results.validation.subjects[0].status | Should -Be NotRun
        $script:Calls.Count | Should -Be 0
    }

    It 'restricts explicit selection to declared State when a spec is present' {
        { Get-WinSpecObservedState -Catalog $script:Catalog -Spec @{Acme = @{} } -Providers Dormant } |
            Should -Throw '*UndeclaredStateProvider*'
        $script:Calls.Count | Should -Be 0
        $r = Get-WinSpecObservedState -Catalog $script:Catalog -Providers Dormant
        $r.Output.Values.Keys | Should -Be @('Dormant')
        $script:Calls.Name | Should -Be @('Dormant')
        $script:Calls[0].Input.configuration.Count | Should -Be 0
    }

    It 'does not start any discovered external State without selection' {
        $r = Get-WinSpecObservedState -Catalog $script:Catalog
        $r.Output.Values.Count | Should -Be 0
        $script:Calls.Count | Should -Be 0
    }

    It 'defaults spec-scoped observation to its present State sections' {
        $r = Get-WinSpecObservedState -Catalog $script:Catalog -Spec @{Acme = @{value = 'desired' } }
        $r.Output.Values.Acme.value | Should -Be observed
        $script:Calls.Name | Should -Be @('Acme')
        $script:Calls[0].Input.configuration.value | Should -Be desired
    }

    It 'keeps unrelated packages inert for diff apply and Workflow Apply' {
        foreach ($command in 'diff', 'apply') {
            $r = Invoke-TestCommand @($command, '-Spec', $script:Spec)
            $r.ExitCode | Should -Be 0
            $r.Result.status | Should -Be Unchanged
        }
        @{SchemaVersion = 2; Acme = @{}; Workflows = @{setup = @{Steps = @(@{Apply = @{} }) } } } | ConvertTo-Json -Depth 10 | Set-Content $script:Spec
        $r = Invoke-TestCommand @('workflow', 'setup', '-Spec', $script:Spec, '-DryRun')
        $r.ExitCode | Should -Be 0
        @($script:Calls.Name | Select-Object -Unique) | Should -Be @('Acme')
        @($script:Calls.Operation) | Should -Be @('capture', 'compare', 'capture', 'compare', 'capture', 'compare')
    }

    It 'delegates fresh observation and convergence to the apply owner' {
        $script:Different = $true
        $r = Invoke-TestCommand @('apply', '-Spec', $script:Spec)
        $r.ExitCode | Should -Be 0
        @($script:Calls.Operation) | Should -Be @('capture', 'compare', 'apply')
        @($script:Calls.Name | Select-Object -Unique) | Should -Be @('Acme')
        $script:Calls[2].Input.configuration.value | Should -Be desired
    }
    It 'retains an external provider failure while applying the remaining selected provider' {
        Mock Invoke-ExternalProvider -ModuleName state {
            param($Provider, $Operation)
            if ($Provider.Name -eq 'Acme') {
                return @{Status = 'Failed'; Output = @{changed = $true }; Diagnostics = @(@{code = 'ControlledFailure'; message = 'controlled'; severity = 'error' }) }
            }
            return @{Status = 'Succeeded'; Output = @{changed = $true }; Diagnostics = @() }
        }
        $result = Invoke-WinSpecStateApply -Spec @{Acme = @{}; Dormant = @{} } -Catalog $script:Catalog
        @($result.Providers.Status) | Should -Be @('Failed', 'Succeeded')
        $result.Status | Should -Be Failed
        $result.Providers[0].Output.changed | Should -BeTrue
        $result.Providers[0].Diagnostics[0].code | Should -Be ControlledFailure
        Should -Invoke Invoke-ExternalProvider -ModuleName state -Times 2 -Exactly -ParameterFilter { $Operation -eq 'apply' }
    }
    It 'retains timeout classification after a failed execution phase' {
        Mock Invoke-ExternalProvider -ModuleName state {
            param($Operation)
            if ($Operation -eq 'apply') { throw (New-WinSpecException ProviderTimeout 'controlled timeout') }
            @{Status = $(if ($Operation -eq 'compare') { 'Different' } else { 'Succeeded' }); Output = @{}; Diagnostics = @() }
        }
        $result = Invoke-TestCommand @('apply', '-Spec', $script:Spec, '-Json')
        $result.ExitCode | Should -Be 4
        $result.Result.results.providers[0].Diagnostics[0].code | Should -Be ProviderTimeout
    }
}
