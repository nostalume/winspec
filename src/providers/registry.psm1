Import-Module (Join-Path $PSScriptRoot '../state-result.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'registry-maps.psm1') -ErrorAction Stop

function Get-RegistryState {
    [CmdletBinding()]
    param([AllowEmptyCollection()][hashtable]$Selection)
    $maps = Get-RegistryMaps
    if (-not $PSBoundParameters.ContainsKey('Selection')) {
        $Selection = @{}; foreach ($category in $maps.Keys) { $Selection[$category] = @($maps[$category].Properties.Keys) }
    }
    $values = @{}; $groups = @{}
    $missing = New-Object 'Collections.Generic.List[object]'
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    foreach ($category in $Selection.Keys) {
        foreach ($property in @($Selection[$category])) {
            $definition = if ($maps.ContainsKey($category)) { $maps[$category].Properties[$property] } else { $null }
            $resource = "Registry.$category.$property"
            if (-not $definition) {
                $diagnostics.Add((New-WinSpecStateDiagnostic InvalidRegistryProperty $resource 'Unknown maintained registry property'))
                continue
            }
            $path = $maps[$category].Path
            if (-not $groups.ContainsKey($path)) { $groups[$path] = New-Object 'Collections.Generic.List[object]' }
            $groups[$path].Add(@{ Category = $category; Property = $property; Definition = $definition; Resource = $resource })
        }
    }
    foreach ($path in $groups.Keys) {
        try { $key = Get-ItemProperty -LiteralPath $path -ErrorAction Stop }
        catch {
            if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { $key = $null }
            else {
                foreach ($field in $groups[$path]) { $diagnostics.Add((New-WinSpecStateDiagnostic RegistryReadFailed $field.Resource $_.Exception.Message)) }
                continue
            }
        }
        foreach ($field in $groups[$path]) {
            $entry = if ($null -ne $key) { $key.PSObject.Properties[$field.Definition.Name] } else { $null }
            if ($null -eq $entry) { $missing.Add($field.Resource); continue }
            $value = $entry.Value
            # Windows exposes DWORD as signed Int32; the configuration domain is unsigned.
            if ($field.Definition.Type -eq 'DWord' -and $value -is [int] -and $value -lt 0) {
                $value = [BitConverter]::ToUInt32([BitConverter]::GetBytes($value), 0)
            }
            if ($field.Definition.Map) {
                foreach ($candidate in $field.Definition.Map.Keys) {
                    if (Test-WinSpecStateValue $value $field.Definition.Map[$candidate]) { $value = $candidate; break }
                }
            }
            if (-not $values.ContainsKey($field.Category)) { $values[$field.Category] = @{} }
            $values[$field.Category][$field.Property] = $value
        }
    }
    $status = if ($diagnostics.Count) { 'Failed' } else { 'Succeeded' }
    New-WinSpecStateResult $status @{ Values = $values; Missing = @($missing.ToArray()) } $diagnostics.ToArray()
}

function Compare-RegistryState {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Observed, [Parameter(Mandatory)][hashtable]$Desired)
    Compare-WinSpecDeclaredState Registry $Observed $Desired
}

function Set-RegistryValue {
    param([string]$Path, [string]$Property, [string]$Type, $Value)
    if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { $null = New-Item -Path $Path -Force -ErrorAction Stop }
    Set-ItemProperty -LiteralPath $Path -Name $Property -Type $Type -Value $Value -Force -ErrorAction Stop
}

function Set-RegistryState {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$Desired)
    Assert-WinSpecCoreDesired Registry $Desired
    $selection = @{}; foreach ($category in $Desired.Keys) { $selection[$category] = @($Desired[$category].Keys) }
    $observed = Get-RegistryState -Selection $selection
    $resources = New-Object 'Collections.Generic.List[object]'
    $diagnostics = New-Object 'Collections.Generic.List[object]'
    foreach ($diagnostic in @($observed.Diagnostics)) { $diagnostics.Add($diagnostic) }
    $maps = Get-RegistryMaps
    foreach ($category in @($Desired.Keys | Sort-Object)) {
        foreach ($property in @($Desired[$category].Keys | Sort-Object)) {
            $path = "Registry.$category.$property"
            $target = $Desired[$category][$property]
            $before = if ($observed.Output.Values.ContainsKey($category)) { $observed.Output.Values[$category][$property] } else { $null }
            $status = 'Unchanged'
            if (@($observed.Diagnostics | Where-Object resource -EQ $path).Count) { $status = 'Failed' }
            elseif ($path -in @($observed.Output.Missing) -or -not (Test-WinSpecStateValue $before $target)) {
                $status = 'Planned'
                if ($PSCmdlet.ShouldProcess($path, 'Set registry value')) {
                    $definition = $maps[$category].Properties[$property]
                    $value = if ($definition.Map) { $definition.Map[$target] } else { $target }
                    try {
                        Set-RegistryValue $maps[$category].Path $definition.Name $definition.Type $value
                        $status = 'Applied'
                    }
                    catch { $status = 'Failed'; $diagnostics.Add((New-WinSpecStateDiagnostic RegistryApplyFailed $path $_.Exception.Message)) }
                }
            }
            $resources.Add([pscustomobject]@{ Path = $path; Status = $status; Before = $before; Desired = $target })
        }
    }
    Complete-WinSpecStateApply $resources.ToArray() $diagnostics.ToArray()
}

Export-ModuleMember -Function Get-RegistryState, Compare-RegistryState, Set-RegistryState
