Import-Module (Join-Path $PSScriptRoot 'schema.psm1') -ErrorAction Stop

function New-WinSpecStateDiagnostic {
    param([string]$Code, [string]$Resource, [string]$Message, [string]$Severity = 'error')
    [pscustomobject]@{ severity = $Severity; code = $Code; message = $Message; resource = $Resource }
}

function New-WinSpecStateResult {
    param([string]$Status, [hashtable]$Output = @{}, [object[]]$Diagnostics = @())
    [pscustomobject]@{ Status = $Status; Output = $Output; Diagnostics = @($Diagnostics) }
}

function Assert-WinSpecCoreDesired {
    param([string]$Name, [hashtable]$Desired)
    $spec = @{ SchemaVersion = 2 }; $spec[$Name] = $Desired
    $validation = Test-WinSpecSchema $spec
    if (-not $validation.Valid) { throw ('InvalidStateConfiguration: ' + ($validation.Errors -join '; ')) }
}

function Test-WinSpecStateValue {
    param($Actual, $Desired)
    if ($Desired -is [bool]) { return $Actual -is [bool] -and $Actual -eq $Desired }
    if ($Desired -is [string]) { return $Actual -is [string] -and [string]::Equals($Actual, $Desired, [StringComparison]::OrdinalIgnoreCase) }
    if ($null -eq $Actual -or $Actual -is [bool] -or $Actual -is [string]) { return $false }
    return $Actual -eq $Desired
}

function Compare-WinSpecDeclaredState {
    param([string]$Name, [Parameter(Mandatory)]$Observed, [hashtable]$Desired)
    if ($Observed.Status -eq 'Failed') { return New-WinSpecStateResult Failed @{} $Observed.Diagnostics }
    $differences = New-Object 'Collections.Generic.List[object]'
    function Visit-Desired {
        param([hashtable]$DesiredMap, [hashtable]$ActualMap, [string]$Path)
        foreach ($key in $DesiredMap.Keys) {
            $target = $DesiredMap[$key]
            $exists = $ActualMap.ContainsKey($key)
            $actual = if ($exists) { $ActualMap[$key] } else { $null }
            $childPath = "$Path.$key"
            if ($target -is [hashtable]) {
                $child = if ($actual -is [hashtable]) { $actual } else { @{} }
                Visit-Desired $target $child $childPath
            }
            elseif (-not $exists -or -not (Test-WinSpecStateValue $actual $target)) {
                $differences.Add([pscustomobject]@{
                        Type = if ($exists) { 'Changed' } else { 'Added' }
                        Path = $childPath; SystemValue = $actual; ConfigValue = $target
                    })
            }
        }
    }
    Visit-Desired $Desired $Observed.Output.Values $Name
    $status = if ($differences.Count) { 'Different' } else { 'Unchanged' }
    New-WinSpecStateResult $status @{ Differences = @($differences.ToArray()) } $Observed.Diagnostics
}

function Complete-WinSpecStateApply {
    param([object[]]$Resources = @(), [object[]]$Diagnostics = @())
    $status = if (@($Diagnostics | Where-Object severity -EQ error).Count -or @($Resources | Where-Object Status -EQ Failed).Count) { 'Failed' }
    elseif (-not $Resources.Count -or -not @($Resources | Where-Object Status -NE Unchanged).Count) { 'Unchanged' }
    elseif (@($Resources | Where-Object Status -EQ Applied).Count) { 'Succeeded' }
    else { 'Planned' }
    New-WinSpecStateResult $status @{ Resources = @($Resources) } $Diagnostics
}

Export-ModuleMember -Function New-WinSpecStateDiagnostic, New-WinSpecStateResult,
Assert-WinSpecCoreDesired, Test-WinSpecStateValue, Compare-WinSpecDeclaredState, Complete-WinSpecStateApply
