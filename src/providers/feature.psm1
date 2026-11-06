Import-Module (Join-Path $PSScriptRoot '../state-result.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '../windows.psm1') -ErrorAction Stop

function Get-FeatureState {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]]$Selection)
    $scoped = $PSBoundParameters.ContainsKey('Selection')
    $values = @{}; $missing = New-Object 'Collections.Generic.List[object]'
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    if ($scoped -and -not $Selection.Count) { return New-WinSpecStateResult Succeeded @{ Values = $values; Missing = @() } }
    if (-not (Test-IsAdmin)) {
        return New-WinSpecStateResult Failed @{ Values = $values; Missing = @() } @(
            (New-WinSpecStateDiagnostic RequiresAdministrator Feature 'Feature observation requires Administrator privileges'))
    }
    $names = @(''); if ($scoped) { $names = @($Selection | Select-Object -Unique) }
    foreach ($name in $names) {
        try {
            $parameters = @{ Online = $true; ErrorAction = 'Stop' }
            if ($scoped) { $parameters.FeatureName = $name }
            $features = @(Get-WindowsOptionalFeature @parameters)
            $found = $false
            foreach ($feature in $features) {
                if ($scoped -and $feature.FeatureName -ine $name) { continue }
                if (-not $scoped -and $feature.State.ToString() -in @('Removed', 'DisabledWithPayloadRemoved')) { continue }
                $values[$feature.FeatureName] = $feature.State.ToString().ToLowerInvariant()
                $found = $true
            }
            if ($scoped -and -not $found) { $missing.Add("Feature.$name") }
        }
        catch {
            if ($scoped -and $_.CategoryInfo.Category -eq 'ObjectNotFound') { $missing.Add("Feature.$name") }
            else { $diagnostics.Add((New-WinSpecStateDiagnostic FeatureReadFailed $(if ($scoped) { "Feature.$name" } else { 'Feature' }) $_.Exception.Message)) }
        }
    }
    $status = if ($diagnostics.Count) { 'Failed' } else { 'Succeeded' }
    New-WinSpecStateResult $status @{ Values = $values; Missing = @($missing.ToArray()) } $diagnostics.ToArray()
}

function Compare-FeatureState {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observed, [Parameter(Mandatory)][hashtable]$Desired)
    Compare-WinSpecDeclaredState Feature $Observed $Desired
}

function Set-FeatureState {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$Desired)
    Assert-WinSpecCoreDesired Feature $Desired
    $resources = New-Object 'Collections.Generic.List[object]'
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    foreach ($name in @($Desired.Keys | Sort-Object)) {
        # Enable -All can change later targets; query each target at its effect seam.
        $observed = Get-FeatureState -Selection @($name)
        foreach ($diagnostic in @($observed.Diagnostics)) { $diagnostics.Add($diagnostic) }
        $comparison = Compare-FeatureState $observed @{ $name = $Desired[$name] }
        $before = $observed.Output.Values[$name]
        $target = $Desired[$name].ToLowerInvariant()
        $status = 'Unchanged'
        if ($observed.Status -eq 'Failed') { $status = 'Failed' }
        elseif (-not $observed.Output.Values.ContainsKey($name)) {
            $status = 'Failed'; $diagnostics.Add((New-WinSpecStateDiagnostic FeatureNotFound "Feature.$name" 'Selected feature does not exist'))
        }
        elseif ($comparison.Status -eq 'Different') {
            $status = 'Planned'
            if ($PSCmdlet.ShouldProcess($name, "Set feature to $target")) {
                try {
                    if ($target -eq 'enabled') { $null = Enable-WindowsOptionalFeature -Online -FeatureName $name -NoRestart -All -ErrorAction Stop }
                    else { $null = Disable-WindowsOptionalFeature -Online -FeatureName $name -NoRestart -ErrorAction Stop }
                    $status = 'Applied'
                    $diagnostics.Add((New-WinSpecStateDiagnostic RestartMayBeRequired "Feature.$name" 'A restart may be required' warning))
                }
                catch { $status = 'Failed'; $diagnostics.Add((New-WinSpecStateDiagnostic FeatureApplyFailed "Feature.$name" $_.Exception.Message)) }
            }
        }
        $resources.Add([pscustomobject]@{ Path = "Feature.$name"; Status = $status; Before = $before; Desired = $target })
    }
    Complete-WinSpecStateApply $resources.ToArray() $diagnostics.ToArray()
}

Export-ModuleMember -Function Get-FeatureState, Compare-FeatureState, Set-FeatureState
