Import-Module (Join-Path $PSScriptRoot 'spec.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'schema.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'comparison.psm1') -ErrorAction Stop

function Test-MergeValueEqual {
    param($Left, $Right)
    return Test-WinSpecValueEqual $Left $Right
}

function Merge-WinSpecMap {
    param([hashtable]$Base, [hashtable]$Incoming, [string]$Strategy, [string]$Path = '')
    $merged = @{}
    $conflicts = @()
    $keys = @($Base.Keys + $Incoming.Keys | Sort-Object -Unique)
    foreach ($key in $keys) {
        $itemPath = if ($Path) { "$Path.$key" } else { [string]$key }
        $inBase = $Base.ContainsKey($key)
        $inIncoming = $Incoming.ContainsKey($key)
        if (-not $inIncoming) { $merged[$key] = $Base[$key]; continue }
        if (-not $inBase) { $merged[$key] = $Incoming[$key]; continue }
        $left = $Base[$key]
        $right = $Incoming[$key]
        if ($left -is [hashtable] -and $right -is [hashtable]) {
            $nested = Merge-WinSpecMap $left $right $Strategy $itemPath
            $merged[$key] = $nested.Merged
            $conflicts += @($nested.Conflicts)
            continue
        }
        if (Test-MergeValueEqual $left $right) { $merged[$key] = $left; continue }
        switch ($Strategy) {
            'ours' { $merged[$key] = $left }
            'theirs' { $merged[$key] = $right }
            default {
                $conflicts += [pscustomobject]@{ Path = $itemPath; Base = $left; Incoming = $right }
            }
        }
    }
    return [pscustomobject]@{ Merged = $merged; Conflicts = @($conflicts) }
}

function Invoke-MergeEngine {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Base, [Parameter(Mandatory)][hashtable]$Incoming,
        [ValidateSet('auto', 'ours', 'theirs')][string]$Strategy = 'auto')
    $result = Merge-WinSpecMap $Base $Incoming $Strategy
    return [pscustomobject]@{
        Success = (@($result.Conflicts).Count -eq 0)
        Merged = $result.Merged
        Conflicts = @($result.Conflicts)
        Strategy = $Strategy
    }
}

function Merge-Configuration {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Base, [Parameter(Mandatory)][hashtable]$Incoming,
        [string]$Output, [ValidateSet('auto', 'ours', 'theirs')][string]$Strategy = 'auto',
        [switch]$Force, [string[]]$SourcePaths = @())
    foreach ($inputSpec in @($Base, $Incoming)) {
        Assert-WinSpecVersion $inputSpec 'merge input'
        foreach ($key in $inputSpec.Keys) {
            if ($key -notin @('SchemaVersion', 'Name', 'Description', 'Registry', 'Service', 'Feature')) {
                throw "InvalidMergeInput: '$key'; use Include for configuration composition"
            }
        }
        $validation = Test-WinSpecSchema $inputSpec
        if (-not $validation.Valid) { throw ('InvalidSpecification: ' + ($validation.Errors -join '; ')) }
    }
    $result = Invoke-MergeEngine -Base $Base -Incoming $Incoming -Strategy $Strategy
    if ($result.Success -and -not (Test-WinSpecSchema $result.Merged).Valid) { throw 'InvalidMergeResult: schema validation failed' }
    if ($Output -and $result.Success) {
        Save-Configuration -Config $result.Merged -Path $Output -Force:$Force -SourcePaths $SourcePaths | Out-Null
    }
    return $result
}

Export-ModuleMember -Function 'Merge-Configuration', 'Invoke-MergeEngine'
