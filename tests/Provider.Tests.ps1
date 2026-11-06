BeforeAll {
    $script:Root = Join-Path $PSScriptRoot '../src'
    Import-Module (Join-Path $script:Root 'providers/registry.psm1')
    Import-Module (Join-Path $script:Root 'providers/service.psm1')
    Import-Module (Join-Path $script:Root 'providers/feature.psm1')
    Import-Module (Join-Path $script:Root 'state-result.psm1')
    InModuleScope feature {
        function script:Get-WindowsOptionalFeature { [CmdletBinding()]param([switch]$Online, [string]$FeatureName) throw 'Feature read must be mocked' }
        function script:Enable-WindowsOptionalFeature { [CmdletBinding()]param([switch]$Online, [string]$FeatureName, [switch]$NoRestart, [switch]$All) throw 'Feature enable must be mocked' }
        function script:Disable-WindowsOptionalFeature { [CmdletBinding()]param([switch]$Online, [string]$FeatureName, [switch]$NoRestart) throw 'Feature disable must be mocked' }
    }
}

Describe 'core State API boundaries' -Tag Unit {
    It 'exports exactly the three owned <Name> operations' -ForEach @(@{Name = 'Registry' }, @{Name = 'Service' }, @{Name = 'Feature' }) {
        @((Get-Module $Name).ExportedFunctions.Keys | Sort-Object) | Should -Be @("Compare-${Name}State", "Get-${Name}State", "Set-${Name}State")
    }
    It 'compares declared fields without reading the machine' {
        $observed = New-WinSpecStateResult Succeeded @{Values = @{WSearch = @{State = 'Running'; Startup = 'Manual' } }; Missing = @() }
        (Compare-ServiceState $observed @{WSearch = @{State = 'running' } }).Status | Should -Be Unchanged
        $result = Compare-ServiceState $observed @{WSearch = @{Startup = 'automatic' } }
        $result.Output.Differences.Count | Should -Be 1
        $result.Output.Differences[0].Path | Should -Be Service.WSearch.Startup
    }
    It 'does not convert a failed observation into an unchanged comparison' {
        $observed = New-WinSpecStateResult Failed @{Values = @{}; Missing = @() } @((New-WinSpecStateDiagnostic ReadDenied Service denied))
        (Compare-ServiceState $observed @{}).Status | Should -Be Failed
    }
    It 'does not coerce raw strings into Boolean facts' {
        $observed = New-WinSpecStateResult Succeeded @{Values = @{Explorer = @{ShowHidden = 'true' } }; Missing = @() }
        (Compare-RegistryState $observed @{Explorer = @{ShowHidden = $true } }).Status | Should -Be Different
    }
}

Describe 'Registry observation and effects' -Tag Unit {
    BeforeEach {
        Mock Get-ItemProperty -ModuleName registry { [pscustomobject]@{} }
        Mock Test-Path -ModuleName registry { $true }
        Mock Set-ItemProperty -ModuleName registry { throw 'Unexpected write' }
    }
    It 'recognizes mapped <Category>.<Property> without writing' -ForEach @(
        @{Category = 'Explorer'; Property = 'ShowHidden'; Desired = $true; Native = 'Hidden'; Raw = 1 }
        @{Category = 'Explorer'; Property = 'ShowFileExt'; Desired = $false; Native = 'HideFileExt'; Raw = 1 }
        @{Category = 'Taskbar'; Property = 'Alignment'; Desired = 'left'; Native = 'TaskbarAl'; Raw = 0 }
        @{Category = 'Theme'; Property = 'AppTheme'; Desired = 'dark'; Native = 'AppsUseLightTheme'; Raw = 0 }
    ) {
        InModuleScope registry -Parameters @{Category = $Category; Property = $Property; Desired = $Desired; Native = $Native; Raw = $Raw } {
            param($Category, $Property, $Desired, $Native, $Raw)
            Mock Get-ItemProperty { [pscustomobject]@{$Native = $Raw } }
            $read = Get-RegistryState -Selection @{$Category = @($Property) }
            $read.Output.Values[$Category][$Property] | Should -Be $Desired
            (Compare-RegistryState $read @{$Category = @{$Property = $Desired } }).Status | Should -Be Unchanged
            (Set-RegistryState @{$Category = @{$Property = $Desired } }).Status | Should -Be Unchanged
            Should -Invoke Set-ItemProperty -Times 0 -Exactly
        }
    }
    It 'reads two selected fields from their shared key once' {
        Mock Get-ItemProperty -ModuleName registry { [pscustomobject]@{Hidden = 1; HideFileExt = 0 } }
        $read = Get-RegistryState -Selection @{Explorer = @('ShowHidden', 'ShowFileExt') }
        $read.Output.Values.Explorer.ShowHidden | Should -BeTrue
        $read.Output.Values.Explorer.ShowFileExt | Should -BeTrue
        Should -Invoke Get-ItemProperty -ModuleName registry -Times 1 -Exactly
    }
    It 'preserves the unsigned DWORD domain when Windows returns a negative Int32' {
        Mock Get-ItemProperty -ModuleName registry { [pscustomobject]@{ForegroundLockTimeout = [int]-1 } }
        $desired = @{Desktop = @{ForegroundLockTimeout = [long]4294967295 } }
        $read = Get-RegistryState -Selection @{Desktop = @('ForegroundLockTimeout') }
        $read.Output.Values.Desktop.ForegroundLockTimeout | Should -Be 4294967295
        (Compare-RegistryState $read $desired).Status | Should -Be Unchanged
        (Set-RegistryState $desired).Status | Should -Be Unchanged
        Should -Invoke Set-ItemProperty -ModuleName registry -Times 0 -Exactly
    }
    It 'treats absence as missing and explicitly writes the desired value' {
        Mock Set-ItemProperty -ModuleName registry {}
        $read = Get-RegistryState -Selection @{Explorer = @('ShowFileExt') }
        $read.Output.Missing | Should -Be @('Registry.Explorer.ShowFileExt')
        (Compare-RegistryState $read @{Explorer = @{ShowFileExt = $false } }).Output.Differences[0].Type | Should -Be Added
        (Set-RegistryState @{Explorer = @{ShowFileExt = $false } }).Output.Resources[0].Status | Should -Be Applied
        Should -Invoke Set-ItemProperty -ModuleName registry -Times 1 -Exactly -ParameterFilter { $Value -eq 1 -and $Name -eq 'HideFileExt' }
    }
    It 'preserves access failure and performs no write or default substitution' {
        Mock Get-ItemProperty -ModuleName registry { throw [UnauthorizedAccessException]::new('denied') }
        $read = Get-RegistryState -Selection @{Explorer = @('ShowFileExt') }
        $read.Status | Should -Be Failed
        $read.Diagnostics[0].code | Should -Be RegistryReadFailed
        (Set-RegistryState @{Explorer = @{ShowFileExt = $false } }).Status | Should -Be Failed
        Should -Invoke Set-ItemProperty -ModuleName registry -Times 0 -Exactly
    }
    It 'preserves a successful sibling when another write emits a nonterminating error' {
        Mock Get-ItemProperty -ModuleName registry { [pscustomobject]@{MenuShowDelay = '400'; ForegroundLockTimeout = 200 } }
        Mock Set-ItemProperty -ModuleName registry { if ($Name -eq 'ForegroundLockTimeout') { Write-Error 'controlled denial' } }
        $result = Set-RegistryState @{Desktop = @{MenuShowDelay = '0'; ForegroundLockTimeout = 0 } }
        $result.Status | Should -Be Failed
        @($result.Output.Resources.Status | Sort-Object) | Should -Be @('Applied', 'Failed')
        $result.Diagnostics[0].resource | Should -Be Registry.Desktop.ForegroundLockTimeout
    }
    It 'does not read an explicitly empty selection or write during WhatIf' {
        (Get-RegistryState -Selection @{}).Output.Values.Count | Should -Be 0
        Should -Invoke Get-ItemProperty -ModuleName registry -Times 0 -Exactly
        $result = Set-RegistryState @{Explorer = @{ShowHidden = $true } } -WhatIf
        $result.Status | Should -Be Planned
        Should -Invoke Set-ItemProperty -ModuleName registry -Times 0 -Exactly
    }
}

Describe 'Service observation and effects' -Tag Unit {
    BeforeEach {
        Mock Get-Service -ModuleName service { [pscustomobject]@{Name = 'WSearch'; Status = 'Running'; StartType = 'Manual' } }
        Mock Test-IsAdmin -ModuleName service { $true }
        Mock Set-Service -ModuleName service {}
        Mock Start-Service -ModuleName service {}
        Mock Stop-Service -ModuleName service {}
    }
    It 'reads only selected managed names and normalizes values without formatting' {
        Mock Format-Table -ModuleName service { throw 'Unexpected formatting' }
        $read = Get-ServiceState -Selection @{ WSearch = @('Startup', 'State') }
        $read.Output.Values.WSearch.State | Should -Be running
        $read.Output.Values.WSearch.Startup | Should -Be manual
        Should -Invoke Get-Service -ModuleName service -Times 1 -Exactly -ParameterFilter { $Name.Count -eq 1 -and $Name[0] -eq 'WSearch' }
    }
    It 'distinguishes a paused service from stopped and actually stops it' {
        Mock Get-Service -ModuleName service { [pscustomobject]@{Name = 'WSearch'; Status = 'Paused'; StartType = 'Manual' } }
        $read = Get-ServiceState -Selection @{ WSearch = @('Startup', 'State') }
        (Compare-ServiceState $read @{WSearch = @{State = 'stopped' } }).Status | Should -Be Different
        $result = Set-ServiceState @{WSearch = @{State = 'stopped' } }
        $result.Output.Resources[0].Status | Should -Be Applied
        Should -Invoke Stop-Service -ModuleName service -Times 1 -Exactly
    }
    It 'ignores undeclared fields but emits a receipt for each declared field' {
        $result = Set-ServiceState @{WSearch = @{State = 'RUNNING' } }
        $result.Status | Should -Be Unchanged
        $result.Output.Resources.Count | Should -Be 1
        Should -Invoke Set-Service -ModuleName service -Times 0 -Exactly
        Should -Invoke Start-Service -ModuleName service -Times 0 -Exactly
        Should -Invoke Stop-Service -ModuleName service -Times 0 -Exactly
    }
    It 'reports missing services instead of claiming equality' {
        Mock Get-Service -ModuleName service { @() }
        $read = Get-ServiceState -Selection @{ WSearch = @('Startup', 'State') }
        $read.Output.Missing | Should -Be @('Service.WSearch')
        (Compare-ServiceState $read @{WSearch = @{State = 'running' } }).Status | Should -Be Different
        $result = Set-ServiceState @{WSearch = @{State = 'running' } }
        $result.Diagnostics[0].code | Should -Be ServiceNotFound
        Should -Invoke Start-Service -ModuleName service -Times 0 -Exactly
    }
    It 'does not convert service access errors into missing facts' {
        Mock Get-Service -ModuleName service { throw 'denied' }
        $read = Get-ServiceState -Selection @{ WSearch = @('Startup', 'State') }
        $read.Status | Should -Be Failed
        $read.Diagnostics[0].code | Should -Be ServiceReadFailed
        (Compare-ServiceState $read @{WSearch = @{State = 'running' } }).Status | Should -Be Failed
    }
    It 'rejects unmaintained names and performs no read for an empty selection' {
        (Get-ServiceState -Selection @{ EventLog = @('State') }).Diagnostics[0].code | Should -Be ServiceNotManaged
        (Get-ServiceState -Selection @{ WSearch = @() }).Output.Values.Count | Should -Be 0
        Should -Invoke Get-Service -ModuleName service -Times 0 -Exactly
        { Set-ServiceState @{EventLog = @{State = 'stopped' } } } | Should -Throw '*InvalidStateConfiguration*'
    }
    It 'requires elevation for changes and preserves WhatIf without mutation' {
        Mock Test-IsAdmin -ModuleName service { $false }
        $result = Set-ServiceState @{WSearch = @{State = 'stopped'; Startup = 'disabled' } }
        $result.Status | Should -Be Failed
        @($result.Diagnostics.code | Select-Object -Unique) | Should -Be @('RequiresAdministrator')
        (Set-ServiceState @{WSearch = @{State = 'stopped' } } -WhatIf).Status | Should -Be Planned
        Should -Invoke Stop-Service -ModuleName service -Times 0 -Exactly
        Should -Invoke Set-Service -ModuleName service -Times 0 -Exactly
    }
    It 'preserves sibling effects after a startup failure' {
        Mock Set-Service -ModuleName service { throw 'denied' }
        $result = Set-ServiceState @{WSearch = @{Startup = 'disabled'; State = 'stopped' } }
        $result.Status | Should -Be Failed
        @($result.Output.Resources.Status | Sort-Object) | Should -Be @('Applied', 'Failed')
        Should -Invoke Stop-Service -ModuleName service -Times 1 -Exactly
    }
    It 'reobserves later services changed by an earlier dependency stop' {
        InModuleScope service {
            $script:ServiceData = @{
                SysMain = [pscustomobject]@{Name = 'SysMain'; Status = 'Running'; StartType = 'Automatic' }
                WSearch = [pscustomobject]@{Name = 'WSearch'; Status = 'Running'; StartType = 'Automatic' }
            }
            Mock Get-Service { param($Name) $script:ServiceData[$Name[0]] }
            Mock Stop-Service { param($Name) if ($Name -eq 'SysMain') { $script:ServiceData.WSearch.Status = 'Stopped' } }
            $result = Set-ServiceState @{SysMain = @{State = 'stopped' }; WSearch = @{State = 'running' } }
            $result.Status | Should -Be Succeeded
            Should -Invoke Start-Service -Times 1 -Exactly -ParameterFilter { $Name -eq 'WSearch' }
            Should -Invoke Get-Service -Times 2 -Exactly
        }
    }
}

Describe 'Feature observation and effects' -Tag Unit {
    BeforeEach {
        Mock Test-IsAdmin -ModuleName feature { $true }
        Mock Get-WindowsOptionalFeature -ModuleName feature { param($FeatureName) [pscustomobject]@{FeatureName = $(if ($FeatureName) { $FeatureName }else { 'Alpha' }); State = 'Disabled' } }
        Mock Enable-WindowsOptionalFeature -ModuleName feature {}
        Mock Disable-WindowsOptionalFeature -ModuleName feature {}
    }
    It 'enumerates the full domain once and avoids eager debug formatting' {
        Mock Out-String -ModuleName feature { throw 'Unexpected formatting' }
        Mock Get-WindowsOptionalFeature -ModuleName feature { @(
                [pscustomobject]@{FeatureName = 'Alpha'; State = 'Enabled' },
                [pscustomobject]@{FeatureName = 'Beta'; State = 'Disabled' },
                [pscustomobject]@{FeatureName = 'Removed'; State = 'DisabledWithPayloadRemoved' }
            ) }
        $read = Get-FeatureState
        @($read.Output.Values.Keys | Sort-Object) | Should -Be @('Alpha', 'Beta')
        $read.Output.Values.Alpha | Should -Be enabled
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times 1 -Exactly -ParameterFilter { -not $FeatureName }
    }
    It 'queries selected features by exact identity and observes empty selections without I/O' {
        (Get-FeatureState -Selection @()).Output.Values.Count | Should -Be 0
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times 0 -Exactly
        (Get-FeatureState -Selection Alpha).Output.Values.Alpha | Should -Be disabled
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times 1 -Exactly -ParameterFilter { $FeatureName -eq 'Alpha' }
        Mock Get-WindowsOptionalFeature -ModuleName feature { [pscustomobject]@{FeatureName = 'Other'; State = 'Enabled' } }
        (Get-FeatureState -Selection 'A*').Output.Missing | Should -Be @('Feature.A*')
    }
    It 'fails inaccessible observations and apply without executing platform commands' {
        Mock Test-IsAdmin -ModuleName feature { $false }
        (Get-FeatureState).Diagnostics[0].code | Should -Be RequiresAdministrator
        (Set-FeatureState @{Alpha = 'enabled' }).Status | Should -Be Failed
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times 0 -Exactly
        Should -Invoke Enable-WindowsOptionalFeature -ModuleName feature -Times 0 -Exactly
    }
    It 'does not turn a platform read error into an empty successful observation' {
        Mock Get-WindowsOptionalFeature -ModuleName feature { throw 'controlled read failure' }
        (Get-FeatureState -Selection Alpha).Status | Should -Be Failed
        (Set-FeatureState @{Alpha = 'enabled' }).Status | Should -Be Failed
        Should -Invoke Enable-WindowsOptionalFeature -ModuleName feature -Times 0 -Exactly
    }
    It 'reports missing features and pure case-insensitive equality' {
        Mock Get-WindowsOptionalFeature -ModuleName feature { @() }
        $read = Get-FeatureState -Selection Missing
        (Compare-FeatureState $read @{Missing = 'enabled' }).Status | Should -Be Different
        (Set-FeatureState @{Missing = 'enabled' }).Diagnostics[0].code | Should -Be FeatureNotFound
        $read = New-WinSpecStateResult Succeeded @{Values = @{Alpha = 'Enabled' }; Missing = @() }
        (Compare-FeatureState $read @{Alpha = 'ENABLED' }).Status | Should -Be Unchanged
    }
    It 'plans without effects and retains restart diagnostics after a real adapter call' {
        (Set-FeatureState @{Alpha = 'enabled' } -WhatIf).Status | Should -Be Planned
        Should -Invoke Enable-WindowsOptionalFeature -ModuleName feature -Times 0 -Exactly
        $result = Set-FeatureState @{Alpha = 'enabled' }
        $result.Status | Should -Be Succeeded
        $result.Diagnostics[0].code | Should -Be RestartMayBeRequired
        Should -Invoke Enable-WindowsOptionalFeature -ModuleName feature -Times 1 -Exactly -ParameterFilter { $NoRestart -and $All }
    }
    It 'uses one selected query per desired feature instead of repeating full enumeration' {
        $desired = @{}; foreach ($i in 1..32) { $desired["F$i"] = 'enabled' }
        (Set-FeatureState $desired).Output.Resources.Count | Should -Be 32
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times 32 -Exactly
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times 0 -Exactly -ParameterFilter { -not $FeatureName }
    }
    It 'observes dependencies changed by an earlier feature effect' {
        InModuleScope feature {
            $script:FeatureData = @{Alpha = 'Disabled'; Beta = 'Disabled' }
            Mock Get-WindowsOptionalFeature { param($FeatureName) [pscustomobject]@{FeatureName = $FeatureName; State = $script:FeatureData[$FeatureName] } }
            Mock Enable-WindowsOptionalFeature { $script:FeatureData.Beta = 'Enabled' }
            $result = Set-FeatureState @{Alpha = 'enabled'; Beta = 'disabled' }
            @($result.Output.Resources.Status) | Should -Be @('Applied', 'Applied')
            Should -Invoke Disable-WindowsOptionalFeature -Times 1 -Exactly -ParameterFilter { $FeatureName -eq 'Beta' }
        }
    }
    It 'preserves successful siblings when one feature write fails' {
        Mock Enable-WindowsOptionalFeature -ModuleName feature { if ($FeatureName -eq 'Alpha') { throw 'denied' } }
        $result = Set-FeatureState @{Alpha = 'enabled'; Beta = 'enabled' }
        $result.Status | Should -Be Failed
        @($result.Output.Resources.Status | Sort-Object) | Should -Be @('Applied', 'Failed')
    }
}
