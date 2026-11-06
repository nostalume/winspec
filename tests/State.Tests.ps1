BeforeAll {
    $script:Root = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')) 'src'
    Import-Module (Join-Path $script:Root 'state.psm1')
    Import-Module (Join-Path $script:Root 'merge.psm1')
    Import-Module (Join-Path $script:Root 'schema.psm1')
    Import-Module (Join-Path $script:Root 'provider-runtime.psm1')
}

Describe 'built-in state authority' -Tag 'Unit' {
    It 'uses only the three explicit built-in state managers' {
        @(Get-Managers).Name | Should -Be @('Registry', 'Service', 'Feature')
    }

    It 'rejects an unknown selected provider' {
        { Resolve-ProviderList (Get-Managers) @('missing') } | Should -Throw '*UnknownProvider*'
    }

    It 'uses core-only defaults and spec-derived defaults without ambiguity' {
        $catalog = @(
            [pscustomobject]@{Name = 'Registry'; Kind = 'State'; Execution = 'Core' }
            [pscustomobject]@{Name = 'Acme'; Kind = 'State'; Execution = 'Protocol' }
        )

        @(Resolve-WinSpecStateProviders $catalog).Name |
            Should -Be @('Registry')
        @(Resolve-WinSpecStateProviders -Catalog $catalog `
                -Spec @{Acme = @{} } -SpecScoped).Name |
            Should -Be @('Acme')
        @(Resolve-WinSpecStateProviders -Catalog $catalog `
                -Providers @('Acme')).Name |
            Should -Be @('Acme')
    }
}

Describe 'schema and merge truth' -Tag 'Unit' {
    It 'accepts the versioned core schema and rejects removed trigger fields' {
        $catalog = Get-ProviderCatalog
        (Test-WinSpecSchema @{SchemaVersion = 2; Actions = @{} } $catalog).Valid | Should -BeTrue
        (Test-WinSpecSchema @{SchemaVersion = 2; Trigger = @('old') } $catalog).Valid | Should -BeFalse
    }

    It 'propagates a nested auto conflict and does not claim success' {
        $result = Invoke-MergeEngine -Base @{A = @{B = 1 } } -Incoming @{A = @{B = 2 } } -Strategy auto
        $result.Success | Should -BeFalse
        $result.Conflicts.Count | Should -Be 1
        $result.Conflicts[0].Path | Should -Be 'A.B'
    }

    It 'replaces conflicting values under theirs' {
        $result = Invoke-MergeEngine -Base @{A = @{B = 1 } } -Incoming @{A = @{B = 2 } } -Strategy theirs
        $result.Success | Should -BeTrue
        $result.Merged.A.B | Should -Be 2
    }
}

Describe 'built-in state admission' -Tag 'Unit' {
    BeforeAll {
        $script:Catalog = Get-ProviderCatalog
    }

    It 'rejects invalid mapped and primitive Registry values' -ForEach @(
        @{ Value = 'diagonal'; Path = 'Taskbar'; Property = 'Alignment' }
        @{ Value = 12; Path = 'Desktop'; Property = 'MenuShowDelay' }
        @{ Value = -1; Path = 'Desktop'; Property = 'ForegroundLockTimeout' }
        @{ Value = 4294967296; Path = 'Desktop'; Property = 'ForegroundLockTimeout' }
    ) {
        $spec = @{ SchemaVersion = 2; Registry = @{} }
        $spec.Registry[$Path] = @{$Property = $Value }

        (Test-WinSpecSchema $spec $script:Catalog).Valid | Should -BeFalse
    }

    It 'rejects services outside the safety allow-list' {
        $spec = @{
            SchemaVersion = 2
            Service = @{ EventLog = @{ State = 'running' } }
        }

        $result = Test-WinSpecSchema $spec $script:Catalog

        $result.Valid | Should -BeFalse
        $result.Errors | Should -Match 'ServiceNotManaged'
    }

    It 'accepts case-insensitive built-in State values and DWord bounds' {
        $spec = @{
            SchemaVersion = 2
            Registry = @{ Desktop = @{ ForegroundLockTimeout = 4294967295 } }
            Service = @{ WUAUSERV = @{ State = 'RUNNING'; Startup = 'MANUAL' } }
            Feature = @{ TelnetClient = 'DISABLED' }
        }

        (Test-WinSpecSchema $spec $script:Catalog).Valid | Should -BeTrue
    }

    It 'keeps the documented Registry inventory anchored to metadata' {
        InModuleScope schema {
            $count = 0
            foreach ($category in (Get-RegistryMaps).Values) {
                $count += $category.Properties.Count
            }

            $count | Should -Be 15
        }
    }
}


Describe 'uniform State execution results' -Tag Unit {
    It 'preserves provider failure and successful sibling resources without a return translator' {
        InModuleScope state {
            Mock Invoke-CoreState {
                New-WinSpecStateResult Failed @{Resources = @(
                        @{Path = 'Registry.Desktop.MenuShowDelay'; Status = 'Applied' },
                        @{Path = 'Registry.Desktop.ForegroundLockTimeout'; Status = 'Failed' }
                    ) } @((New-WinSpecStateDiagnostic RegistryApplyFailed Registry.Desktop.ForegroundLockTimeout denied))
            }
            $catalog = @([pscustomobject]@{Name = 'Registry'; Kind = 'State'; Execution = 'Core'; Operations = @('capture', 'compare', 'apply') })
            $result = Invoke-WinSpecStateApply -Spec @{Registry = @{} } -Catalog $catalog
            $result.Status | Should -Be Failed
            $result.Providers[0].Output.Resources[0].Status | Should -Be Applied
            $result.Providers[0].Diagnostics[0].code | Should -Be RegistryApplyFailed
        }
    }
    It 'continues selected providers after a recoverable execution failure' {
        InModuleScope state {
            Mock Invoke-CoreState { param($Name) if ($Name -eq 'Registry') { throw 'controlled failure' }; New-WinSpecStateResult Succeeded @{Resources = @() } }
            $catalog = @('Registry', 'Service' | ForEach-Object { [pscustomobject]@{Name = $_; Kind = 'State'; Execution = 'Core'; Operations = @('capture', 'compare', 'apply') } })
            $result = Invoke-WinSpecStateApply -Spec @{Registry = @{}; Service = @{} } -Catalog $catalog
            @($result.Providers.Status) | Should -Be @('Failed', 'Succeeded')
            $result.Status | Should -Be Failed
        }
    }
    It 'reports an unavailable default Feature but fails explicit observation' {
        InModuleScope state {
            Mock Invoke-CoreState { New-WinSpecStateResult Failed @{Values = @{}; Missing = @() } @((New-WinSpecStateDiagnostic RequiresAdministrator Feature denied)) }
            $catalog = @([pscustomobject]@{Name = 'Feature'; Kind = 'State'; Execution = 'Core'; Operations = @('capture', 'compare', 'apply') })
            $default = Get-WinSpecObservedState -Catalog $catalog
            $default.Status | Should -Be Succeeded
            $default.Diagnostics[0].severity | Should -Be warning
            $default.Output.Values.Count | Should -Be 0
            (Get-WinSpecObservedState -Catalog $catalog -Providers Feature).Status | Should -Be Failed
            (Get-WinSpecObservedState -Catalog $catalog -Spec @{Feature = @{TelnetClient = 'enabled' } }).Status | Should -Be Failed
        }
    }
    It 'stops provider scheduling when cleanup cannot be guaranteed' -ForEach @(
        @{Code = 'ProcessCleanupFailed'; Attached = $false }
        @{Code = 'ProviderTemporaryCleanupFailed'; Attached = $false }
        @{Code = 'ProviderTimeout'; Attached = $true }
    ) {
        InModuleScope state -Parameters @{Code = $Code; Attached = $Attached } {
            param($Code, $Attached)
            Mock Invoke-CoreState {
                $failure = New-WinSpecException $Code 'controlled failure'
                if ($Attached) { $failure.Data['ProcessCleanupError'] = 'controlled cleanup failure' }
                throw $failure
            }
            $catalog = @('Registry', 'Service' | ForEach-Object { [pscustomobject]@{Name = $_; Kind = 'State'; Execution = 'Core' } })
            { Invoke-WinSpecStateApply -Spec @{Registry = @{}; Service = @{} } -Catalog $catalog } | Should -Throw
            Should -Invoke Invoke-CoreState -Times 0 -Exactly -ParameterFilter { $Name -eq 'Service' }
        }
    }
}
