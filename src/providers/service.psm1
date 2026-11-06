Import-Module (Join-Path $PSScriptRoot '../state-result.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '../windows.psm1') -ErrorAction Stop
$script:ServiceNames = @((Import-PowerShellDataFile (Join-Path $PSScriptRoot 'service-policy.psd1')).Services)

function Get-ServiceState {
    [CmdletBinding()]
    param([hashtable]$Selection)
    if (-not $PSBoundParameters.ContainsKey('Selection')) {
        $Selection = @{}
        foreach ($name in $script:ServiceNames) { $Selection[$name] = @('Startup', 'State') }
    }
    $values = @{}; $missing = New-Object 'Collections.Generic.List[object]'
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    $selected = @($Selection.Keys | Where-Object { $Selection[$_].Count })
    foreach ($name in $selected) {
        if ($name -notin $script:ServiceNames) { $diagnostics.Add((New-WinSpecStateDiagnostic ServiceNotManaged "Service.$name" 'Service is outside the maintained selection')) }
    }
    if (-not $diagnostics.Count -and $selected.Count) {
        $readErrors = @()
        try { $services = @(Get-Service -Name $selected -ErrorAction SilentlyContinue -ErrorVariable readErrors) }
        catch { $services = @(); $readErrors += $_ }
        foreach ($service in $services) {
            if ($service.Name -notin $selected) { continue }
            try {
                $fields = $Selection[$service.Name]
                $entry = @{}
                if ('Startup' -in $fields) {
                    $startup = $service.StartType.ToString().ToLowerInvariant()
                    $entry.Startup = if ($startup -eq 'auto') { 'automatic' } else { $startup }
                }
                if ('State' -in $fields) { $entry.State = $service.Status.ToString().ToLowerInvariant() }
                $values[$service.Name] = $entry
            }
            catch { $diagnostics.Add((New-WinSpecStateDiagnostic ServiceReadFailed "Service.$($service.Name)" $_.Exception.Message)) }
        }
        foreach ($errorRecord in $readErrors) {
            if ($errorRecord.CategoryInfo.Category -ne 'ObjectNotFound') {
                $diagnostics.Add((New-WinSpecStateDiagnostic ServiceReadFailed Service $errorRecord.Exception.Message))
            }
        }
        if (-not $diagnostics.Count) {
            foreach ($name in $selected) { if (-not $values.ContainsKey($name)) { $missing.Add("Service.$name") } }
        }
    }
    $status = if ($diagnostics.Count) { 'Failed' } else { 'Succeeded' }
    New-WinSpecStateResult $status @{ Values = $values; Missing = @($missing.ToArray()) } $diagnostics.ToArray()
}

function Compare-ServiceState {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observed, [Parameter(Mandatory)][hashtable]$Desired)
    Compare-WinSpecDeclaredState Service $Observed $Desired
}

function Set-ServiceState {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$Desired)
    Assert-WinSpecCoreDesired Service $Desired
    $resources = New-Object 'Collections.Generic.List[object]'
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    foreach ($name in @($Desired.Keys | Sort-Object)) {
        # A previous Stop -Force can change this service: do not retain its observation.
        $observed = Get-ServiceState -Selection @{ $name = @($Desired[$name].Keys) }
        $actual = $observed.Output.Values[$name]
        foreach ($diagnostic in @($observed.Diagnostics)) { $diagnostics.Add($diagnostic) }
        $comparison = Compare-ServiceState $observed @{ $name = $Desired[$name] }
        foreach ($field in @('Startup', 'State')) {
            if (-not $Desired[$name].ContainsKey($field)) { continue }
            $path = "Service.$name.$field"
            $before = if ($actual) { $actual[$field] } else { $null }
            $target = $Desired[$name][$field].ToLowerInvariant()
            $status = 'Unchanged'
            if ($observed.Status -eq 'Failed') { $status = 'Failed' }
            elseif (-not $actual) {
                $status = 'Failed'; $diagnostics.Add((New-WinSpecStateDiagnostic ServiceNotFound $path 'Selected service does not exist'))
            }
            elseif (@($comparison.Output.Differences | Where-Object Path -EQ $path).Count) {
                $status = 'Planned'
                if ($PSCmdlet.ShouldProcess($path, "Set to $target")) {
                    if (-not (Test-IsAdmin)) {
                        $status = 'Failed'; $diagnostics.Add((New-WinSpecStateDiagnostic RequiresAdministrator $path 'Service changes require Administrator privileges'))
                    }
                    else {
                        try {
                            if ($field -eq 'Startup') { Set-Service -Name $name -StartupType $target -ErrorAction Stop }
                            elseif ($target -eq 'running') { Start-Service -Name $name -ErrorAction Stop }
                            else { Stop-Service -Name $name -Force -ErrorAction Stop }
                            $status = 'Applied'
                        }
                        catch { $status = 'Failed'; $diagnostics.Add((New-WinSpecStateDiagnostic ServiceApplyFailed $path $_.Exception.Message)) }
                    }
                }
            }
            $resources.Add([pscustomobject]@{ Path = $path; Status = $status; Before = $before; Desired = $target })
        }
    }
    Complete-WinSpecStateApply $resources.ToArray() $diagnostics.ToArray()
}

Export-ModuleMember -Function Get-ServiceState, Compare-ServiceState, Set-ServiceState
