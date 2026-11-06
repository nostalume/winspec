Import-Module (Join-Path $PSScriptRoot 'spec.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'state-result.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'provider-runtime.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'windows.psm1') -ErrorAction Stop

function Get-Managers {
    return @(
        [pscustomobject]@{Name = 'Registry'; Type = 'State'; Path = (Join-Path $PSScriptRoot 'providers/registry.psm1') }
        [pscustomobject]@{Name = 'Service'; Type = 'State'; Path = (Join-Path $PSScriptRoot 'providers/service.psm1') }
        [pscustomobject]@{Name = 'Feature'; Type = 'State'; Path = (Join-Path $PSScriptRoot 'providers/feature.psm1') }
    )
}

function Resolve-ProviderList {
    param([object[]]$Available, [string[]]$Providers)
    if (-not $Providers -or $Providers.Count -eq 0) { return @($Available) }
    $result = @()
    foreach ($name in $Providers) {
        $match = @($Available | Where-Object Name -ieq $name)
        if ($match.Count -ne 1) { throw "UnknownProvider: '$name'" }
        $result += $match[0]
    }
    return $result
}

function Get-ProviderCommand {
    param($Provider, [string]$Verb)
    $module = Import-Module $Provider.Path -PassThru -ErrorAction Stop
    $name = "$Verb-$($Provider.Name)State"
    $command = $module.ExportedCommands[$name]
    if (-not $command) { return $null }
    return $command
}

function Resolve-WinSpecStateProviders {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Catalog,
        [string[]]$Providers,
        [hashtable]$Spec,
        [switch]$SpecScoped
    )
    $available = @($Catalog | Where-Object Kind -EQ 'State')
    if ($Providers -and $Providers.Count -gt 0) {
        $selected = @(Resolve-ProviderList $available $Providers)
        if ($SpecScoped) {
            foreach ($provider in $selected) {
                if ($null -eq $Spec -or -not $Spec.ContainsKey($provider.Name)) {
                    throw "UndeclaredStateProvider: '$($provider.Name)' has no section in the selected spec"
                }
            }
        }
        return $selected
    }
    if ($SpecScoped) {
        if ($null -eq $Spec) { return @() }
        return @($available | Where-Object {
                $Spec.ContainsKey($_.Name)
            })
    }
    return @($available | Where-Object Execution -EQ 'Core')
}

function Assert-WinSpecStateCapability {
    param([object[]]$Providers, [string]$Operation)
    foreach ($provider in $Providers) {
        if ($provider.Execution -eq 'Protocol' -and
            $Operation -notin @($provider.Operations)) {
            throw "UnsupportedProviderOperation: '$($provider.Name)' lacks '$Operation'"
        }
    }
}


function Get-CoreStateSelection {
    param([string]$Name, [hashtable]$Desired)
    if ($Name -eq 'Feature') { return , @($Desired.Keys) }
    $selection = @{}
    foreach ($category in $Desired.Keys) { $selection[$category] = @($Desired[$category].Keys) }
    return $selection
}

function Invoke-CoreState {
    param([string]$Name, [string]$Operation, [hashtable]$Desired, $Observed, [switch]$Scoped, [switch]$DryRun)
    $manager = Get-Managers | Where-Object Name -EQ $Name
    $verb = switch ($Operation) { capture { 'Get' } compare { 'Compare' } apply { 'Set' } }
    $command = Get-ProviderCommand $manager $verb
    if (-not $command) { throw "MissingProviderCapability: '$Name' lacks '$Operation'" }
    switch ($Operation) {
        capture {
            if ($Scoped) { return & $command -Selection (Get-CoreStateSelection $Name $Desired) }
            return & $command
        }
        compare { return & $command -Observed $Observed -Desired $Desired }
        apply { return & $command -Desired $Desired -WhatIf:$DryRun }
    }
}

function Get-WinSpecObservedState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$Catalog, [hashtable]$Spec, [string[]]$Providers,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [hashtable]$Origins = @{}, [string]$BasePath = $PWD.Path, [scriptblock]$Progress
    )
    $specScoped = $PSBoundParameters.ContainsKey('Spec')
    $selected = Resolve-WinSpecStateProviders $Catalog -Providers $Providers -Spec $Spec -SpecScoped:$specScoped
    Assert-WinSpecStateCapability $selected capture
    $values = @{}; $failedProviders = @{}
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    foreach ($provider in $selected) {
        $configuration = if ($Spec -and $Spec.ContainsKey($provider.Name)) { $Spec[$provider.Name] } else { @{} }
        if ($Progress) { $null = & $Progress "observing $($provider.Name) State" 0 $TimeoutSeconds }
        if ($provider.Execution -eq 'Core') {
            $read = Invoke-CoreState $provider.Name capture -Desired $configuration -Scoped:$specScoped
            if ($provider.Name -eq 'Feature' -and -not $specScoped -and -not $Providers.Count -and $read.Status -eq 'Failed' -and
                @($read.Diagnostics | Where-Object code -EQ RequiresAdministrator).Count) {
                $diagnostics.Add((New-WinSpecStateDiagnostic RequiresAdministrator Feature 'Feature was not observed without Administrator privileges' warning))
                continue
            }
            $observed = $read.Output.Values
        }
        else {
            $read = Invoke-ExternalProvider $provider capture -RequestInput @{
                configuration = $configuration
                executionPolicy = @{ timeoutSeconds = $TimeoutSeconds; workingDirectory = Get-WinSpecOriginDirectory $Origins $provider.Name $BasePath }
            } -TimeoutSeconds $TimeoutSeconds -Progress $Progress
            $observed = $read.Output
        }
        if ($read.Status -notin @('Succeeded', 'Failed')) { throw "InvalidProviderStatus: capture returned '$($read.Status)'" }
        $issues = @($read.Diagnostics)
        if ($read.Status -eq 'Failed') {
            if (-not @($issues | Where-Object severity -EQ error).Count) {
                $issues += New-WinSpecStateDiagnostic ProviderFailed $provider.Name 'Provider observation failed'
            }
            $failedProviders[$provider.Name] = $issues
        }
        if ($read.Status -eq 'Succeeded' -or $observed.Count) { $values[$provider.Name] = $observed }
        foreach ($diagnostic in $issues) { $diagnostics.Add($diagnostic) }
    }
    $status = if (@($diagnostics | Where-Object severity -EQ error).Count) { 'Failed' } else { 'Succeeded' }
    New-WinSpecStateResult $status @{ Values = $values; FailedProviders = $failedProviders } $diagnostics.ToArray()
}

function Compare-WinSpecState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Spec, [Parameter(Mandatory)][object[]]$Catalog,
        [hashtable]$Against, [string[]]$Providers,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [hashtable]$Origins = @{}, [string]$BasePath = $PWD.Path,
        [hashtable]$AgainstOrigins = @{}, [string]$AgainstBasePath, [scriptblock]$Progress
    )
    if (-not $AgainstBasePath) { $AgainstBasePath = $BasePath }
    $selected = Resolve-WinSpecStateProviders $Catalog -Providers $Providers -Spec $Spec -SpecScoped
    Assert-WinSpecStateCapability $selected compare
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    $live = $null -eq $Against
    $readFailed = $false
    $failedProviders = @{}
    if ($live) {
        $read = Get-WinSpecObservedState -Catalog $Catalog -Spec $Spec -Providers @($selected.Name) `
            -TimeoutSeconds $TimeoutSeconds -Origins $Origins -BasePath $BasePath -Progress $Progress
        $readFailed = $read.Status -eq 'Failed'
        if ($read.Output.FailedProviders) { $failedProviders = $read.Output.FailedProviders }
        $Against = $read.Output.Values; $AgainstOrigins = $Origins; $AgainstBasePath = $BasePath
        foreach ($diagnostic in @($read.Diagnostics)) { $diagnostics.Add($diagnostic) }
    }
    $items = New-Object 'Collections.Generic.List[object]'
    $applyBlockers = New-Object 'Collections.Generic.List[object]'
    foreach ($provider in $selected) {
        if (-not $Spec.ContainsKey($provider.Name)) { continue }
        if ($failedProviders.ContainsKey($provider.Name)) {
            $items.Add([pscustomobject]@{ Name = $provider.Name; Status = 'Failed'; Differences = @(); Diagnostics = @($failedProviders[$provider.Name]) })
            continue
        }
        $actual = if ($Against.ContainsKey($provider.Name)) { $Against[$provider.Name] } else { @{} }
        if ($provider.Execution -eq 'Core') {
            $observation = New-WinSpecStateResult Succeeded @{ Values = $actual; Missing = @() }
            $comparison = Invoke-CoreState $provider.Name compare -Desired $Spec[$provider.Name] -Observed $observation
        }
        else {
            $comparison = Invoke-ExternalProvider $provider compare -RequestInput @{
                configuration = $Spec[$provider.Name]; observed = $actual
                executionPolicy = @{
                    timeoutSeconds = $TimeoutSeconds
                    workingDirectory = Get-WinSpecOriginDirectory $Origins $provider.Name $BasePath
                    observedDirectory = Get-WinSpecOriginDirectory $AgainstOrigins $provider.Name $AgainstBasePath
                }
            } -TimeoutSeconds $TimeoutSeconds -Progress $Progress
        }
        if ($comparison.Status -notin @('Unchanged', 'Different', 'Failed')) { throw "InvalidProviderStatus: compare returned '$($comparison.Status)'" }
        foreach ($diagnostic in @($comparison.Diagnostics)) { $diagnostics.Add($diagnostic) }
        if ($live -and $provider.Name -eq 'Service' -and $comparison.Status -eq 'Different') {
            $admin = Test-IsAdmin
            foreach ($difference in $comparison.Output.Differences) {
                if ($difference.Type -eq 'Added') {
                    $applyBlockers.Add((New-WinSpecStateDiagnostic ServiceNotFound $difference.Path 'Selected service does not exist'))
                }
                elseif (-not $admin) {
                    $applyBlockers.Add((New-WinSpecStateDiagnostic RequiresAdministrator $difference.Path 'Changing this service setting requires Administrator privileges'))
                }
            }
        }
        $items.Add([pscustomobject]@{ Name = $provider.Name; Status = $comparison.Status; Differences = @($comparison.Output.Differences); Diagnostics = @($comparison.Diagnostics) })
    }
    $status = if ($readFailed -or @($items | Where-Object Status -EQ Failed).Count) { 'Failed' }
    elseif (@($items | Where-Object Status -EQ Different).Count) { 'Different' } else { 'Unchanged' }
    [pscustomobject]@{
        Status = $status
        Source = if ($live) { 'Live' } else { 'File' }
        Providers = $items.ToArray()
        Diagnostics = $diagnostics.ToArray()
        ApplyBlockers = $applyBlockers.ToArray()
    }
}

function Invoke-WinSpecStateApply {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Spec, [Parameter(Mandatory)][object[]]$Catalog,
        [string[]]$Providers, [switch]$DryRun,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [hashtable]$Origins = @{}, [string]$BasePath = $PWD.Path, [scriptblock]$Progress
    )
    if ($DryRun) {
        $comparison = Compare-WinSpecState -Spec $Spec -Catalog $Catalog -Providers $Providers `
            -TimeoutSeconds $TimeoutSeconds -Origins $Origins -BasePath $BasePath -Progress $Progress
        if ($comparison.Status -eq 'Different') { $comparison.Status = 'Planned' }
        return $comparison
    }
    $selected = Resolve-WinSpecStateProviders $Catalog -Providers $Providers -Spec $Spec -SpecScoped
    Assert-WinSpecStateCapability $selected apply
    $results = New-Object 'Collections.Generic.List[object]'
    foreach ($provider in $selected) {
        if (-not $Spec.ContainsKey($provider.Name)) { continue }
        try {
            if ($provider.Execution -eq 'Core') { $value = Invoke-CoreState $provider.Name apply -Desired $Spec[$provider.Name] }
            else {
                $value = Invoke-ExternalProvider $provider apply -RequestInput @{
                    configuration = $Spec[$provider.Name]
                    executionPolicy = @{ timeoutSeconds = $TimeoutSeconds; workingDirectory = Get-WinSpecOriginDirectory $Origins $provider.Name $BasePath }
                } -TimeoutSeconds $TimeoutSeconds -Progress $Progress
            }
            if ($value.Status -notin @('Succeeded', 'Unchanged', 'Failed')) { throw "InvalidProviderStatus: apply returned '$($value.Status)'" }
        }
        catch {
            $code = $_.Exception.Data['WinSpecCode']
            if ($code -in @('ProcessCleanupFailed', 'ProviderTemporaryCleanupFailed') -or
                $_.Exception.Data.Contains('ProcessCleanupError') -or $_.Exception.Data.Contains('TemporaryCleanupError')) { throw }
            if (-not $code) { $code = 'ProviderApplyFailed' }
            $value = New-WinSpecStateResult Failed @{} @((New-WinSpecStateDiagnostic $code $provider.Name $_.Exception.Message))
        }
        $results.Add([pscustomobject]@{ Name = $provider.Name; Status = $value.Status; Output = $value.Output; Diagnostics = @($value.Diagnostics) })
    }
    $status = if (@($results | Where-Object Status -EQ Failed).Count) { 'Failed' }
    elseif (-not @($results | Where-Object Status -NE Unchanged).Count) { 'Unchanged' } else { 'Succeeded' }
    [pscustomobject]@{ Status = $status; Providers = @($results.ToArray()) }
}

Export-ModuleMember -Function Get-Managers, Resolve-ProviderList, Resolve-WinSpecStateProviders,
Get-WinSpecObservedState, Compare-WinSpecState, Invoke-WinSpecStateApply
