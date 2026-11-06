# Data admission, specification composition, and publication for WinSpec.

$Script:MaximumDataDepth = 64
$Script:MaximumSpecBytes = 4MB

function ConvertTo-WinSpecHashtable {
    param($Value, [int]$Depth = 0, [switch]$JsonStringsPrefixed)
    if ($Depth -gt $Script:MaximumDataDepth) { throw 'DataDepthExceeded: specification exceeds depth 64' }
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Collections.IDictionary]) {
        $result = @{}
        foreach ($key in $Value.psbase.Keys) {
            if ($key -isnot [string]) { throw 'InvalidMapKey: map keys must be strings' }
            $name = if ($JsonStringsPrefixed) { $key.Substring(1) } else { $key }
            if ($result.ContainsKey($name)) { throw "DuplicateKey: '$name'" }
            $result[$name] = ConvertTo-WinSpecHashtable $Value[$key] ($Depth + 1) -JsonStringsPrefixed:$JsonStringsPrefixed
        }
        return $result
    }
    if ($Value -is [pscustomobject]) {
        $result = @{}
        foreach ($property in $Value.PSObject.Properties) {
            $name = if ($JsonStringsPrefixed) { $property.Name.Substring(1) } else { $property.Name }
            if ($result.ContainsKey($name)) { throw "DuplicateKey: '$name'" }
            $result[$name] = ConvertTo-WinSpecHashtable $property.Value ($Depth + 1) -JsonStringsPrefixed:$JsonStringsPrefixed
        }
        return $result
    }
    if (($Value -is [System.Collections.IEnumerable]) -and ($Value -isnot [string])) {
        $items = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in $Value) {
            $null = $items.Add((ConvertTo-WinSpecHashtable $item ($Depth + 1) -JsonStringsPrefixed:$JsonStringsPrefixed))
        }
        return , $items.ToArray()
    }
    if ($JsonStringsPrefixed -and $Value -is [string]) { return $Value.Substring(1) }
    return $Value
}

function Assert-WinSpecValue {
    param($Value, [string]$Path = '$', [int]$Depth = 0)
    if ($Depth -gt $Script:MaximumDataDepth) { throw "DataDepthExceeded: '$Path'" }
    if ($null -eq $Value -or $Value -is [string] -or $Value -is [bool]) { return }
    if ($Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or
        $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or
        $Value -is [int64] -or $Value -is [decimal]) { return }
    if ($Value -is [single] -or $Value -is [double]) {
        if ([double]::IsNaN([double]$Value) -or [double]::IsInfinity([double]$Value)) {
            throw "InvalidNumber: '$Path' must be finite"
        }
        return
    }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in $Value.psbase.Keys) {
            if ($key -isnot [string]) { throw "InvalidMapKey: '$Path'" }
            Assert-WinSpecValue $Value[$key] "$Path.$key" ($Depth + 1)
        }
        return
    }
    if (($Value -is [System.Collections.IEnumerable]) -and ($Value -isnot [string])) {
        $index = 0
        foreach ($item in $Value) {
            Assert-WinSpecValue $item ($Path + '[' + $index + ']') ($Depth + 1)
            $index++
        }
        return
    }
    throw "InvalidValueType: '$Path' has unsupported type '$($Value.GetType().FullName)'"
}

function Protect-JsonStrings {
    param([string]$Json, [string]$Path)
    # Both hosts have date-like string coercions. Prefix JSON strings before
    # native parsing and remove that prefix during data normalization.
    $scan = @{ Text = $Json; Index = 0; Written = 0; Output = [Text.StringBuilder]::new() }

    function Skip-JsonWhitespace {
        while ($scan.Index -lt $scan.Text.Length -and
            [char]::IsWhiteSpace($scan.Text[$scan.Index])) { $scan.Index++ }
    }
    function Read-JsonString {
        param([switch]$AsKey)
        if ($scan.Text[$scan.Index] -ne '"') {
            throw "InvalidJson: expected string at offset $($scan.Index)"
        }
        $start = $scan.Index
        $scan.Index++
        $null = $scan.Output.Append($scan.Text, $scan.Written, $scan.Index - $scan.Written).Append('x')
        $scan.Written = $scan.Index
        while ($true) {
            $quote = $scan.Text.IndexOf('"', $scan.Index)
            if ($quote -lt 0) { throw "InvalidJson: unterminated string at offset $start" }
            $slashes = 0
            for ($i = $quote - 1; $i -gt $start -and $scan.Text[$i] -eq '\'; $i--) { $slashes++ }
            $scan.Index = $quote + 1
            if ($slashes % 2 -eq 0) { break }
        }
        if ($AsKey) {
            # Only keys need decoding for the duplicate-key guard. The full
            # document parser remains the syntax/value admission owner.
            $key = ('"x' + $scan.Text.Substring($start + 1, $scan.Index - $start - 1)) | ConvertFrom-Json -ErrorAction Stop
            return $key.Substring(1)
        }
    }
    function Read-JsonValue {
        param([int]$Depth)
        if ($Depth -gt $Script:MaximumDataDepth) { throw 'DataDepthExceeded: JSON exceeds depth 64' }
        Skip-JsonWhitespace
        if ($scan.Index -ge $scan.Text.Length) { throw 'InvalidJson: unexpected end' }
        $ch = $scan.Text[$scan.Index]
        if ($ch -eq '{') {
            $scan.Index++
            $keys = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            Skip-JsonWhitespace
            if ($scan.Index -lt $scan.Text.Length -and $scan.Text[$scan.Index] -eq '}') {
                $scan.Index++
                return
            }
            while ($true) {
                Skip-JsonWhitespace
                $key = Read-JsonString -AsKey
                if (-not $keys.Add($key)) { throw "DuplicateKey: '$key'" }
                Skip-JsonWhitespace
                if ($scan.Index -ge $scan.Text.Length -or $scan.Text[$scan.Index] -ne ':') {
                    throw "InvalidJson: expected colon at offset $($scan.Index)"
                }
                $scan.Index++
                Read-JsonValue ($Depth + 1)
                Skip-JsonWhitespace
                if ($scan.Index -ge $scan.Text.Length) { throw 'InvalidJson: incomplete object' }
                $delimiter = $scan.Text[$scan.Index]
                $scan.Index++
                if ($delimiter -eq '}') { return }
                if ($delimiter -ne ',') { throw 'InvalidJson: expected object delimiter' }
            }
        }
        if ($ch -eq '[') {
            $scan.Index++
            Skip-JsonWhitespace
            if ($scan.Index -lt $scan.Text.Length -and $scan.Text[$scan.Index] -eq ']') {
                $scan.Index++
                return
            }
            while ($true) {
                Read-JsonValue ($Depth + 1)
                Skip-JsonWhitespace
                if ($scan.Index -ge $scan.Text.Length) { throw 'InvalidJson: incomplete array' }
                $delimiter = $scan.Text[$scan.Index]
                $scan.Index++
                if ($delimiter -eq ']') { return }
                if ($delimiter -ne ',') { throw 'InvalidJson: expected array delimiter' }
            }
        }
        if ($ch -eq '"') { $null = Read-JsonString; return }
        while ($scan.Index -lt $scan.Text.Length -and
            $scan.Text[$scan.Index] -notin @(',', '}', ']') -and
            -not [char]::IsWhiteSpace($scan.Text[$scan.Index])) { $scan.Index++ }
    }

    Skip-JsonWhitespace
    if ($scan.Index -ge $scan.Text.Length -or $scan.Text[$scan.Index] -ne '{') {
        throw "InvalidSpecRoot: '$Path' must contain a map"
    }
    Read-JsonValue 0
    Skip-JsonWhitespace
    if ($scan.Index -ne $scan.Text.Length) {
        throw "InvalidJson: extra content at offset $($scan.Index)"
    }
    return $scan.Output.Append($scan.Text, $scan.Written, $scan.Text.Length - $scan.Written).ToString()
}

function ConvertTo-PowerShellValue {
    param($Value, [int]$IndentLevel = 0)
    if ($null -eq $Value) { return '$null' }
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [string]) { return "'" + $Value.Replace("'", "''") + "'" }
    if ($Value -is [single] -or $Value -is [double]) {
        return ([double]$Value).ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [decimal]) { return $Value.ToString([Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [ValueType] -and $Value -isnot [datetime]) {
        return $Value.ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        return ConvertTo-HashtableString $Value $IndentLevel
    }
    if (($Value -is [System.Collections.IEnumerable]) -and ($Value -isnot [string])) {
        $items = @($Value)
        if ($items.Count -eq 0) { return '@()' }
        $indent = '    ' * $IndentLevel
        $inner = '    ' * ($IndentLevel + 1)
        $lines = foreach ($item in $items) {
            $inner + (ConvertTo-PowerShellValue $item ($IndentLevel + 1))
        }
        return '@(' + [Environment]::NewLine + ($lines -join [Environment]::NewLine) +
        [Environment]::NewLine + $indent + ')'
    }
    throw "InvalidValueType: cannot serialize '$($Value.GetType().FullName)'"
}

function ConvertTo-HashtableString {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Hashtable, [int]$IndentLevel = 0)
    Assert-WinSpecValue $Hashtable
    $indent = '    ' * $IndentLevel
    $inner = '    ' * ($IndentLevel + 1)
    $lines = @($indent + '@{')
    foreach ($key in @($Hashtable.psbase.Keys | Sort-Object)) {
        $safeKey = if ($key -match '^[a-zA-Z_][a-zA-Z0-9_]*$') { $key }
        else { "'" + $key.Replace("'", "''") + "'" }
        $lines += $inner + $safeKey + ' = ' + (ConvertTo-PowerShellValue $Hashtable[$key] ($IndentLevel + 1))
    }
    $lines += $indent + '}'
    return ($lines -join [Environment]::NewLine)
}

function ConvertFrom-WinSpecJsonObject {
    param([string]$Json, [string]$Source)
    $protectedJson = Protect-JsonStrings $Json $Source
    try { $value = $protectedJson | ConvertFrom-Json -ErrorAction Stop }
    catch { throw "InvalidJson: '$Source': $($_.Exception.Message)" }
    ConvertTo-WinSpecHashtable $value -JsonStringsPrefixed
}

function Import-Configuration {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $fullPath = [IO.Path]::GetFullPath($Path)
    if (-not [IO.File]::Exists($fullPath)) { throw "SpecNotFound: '$fullPath'" }
    if ((New-Object IO.FileInfo($fullPath)).Length -gt $Script:MaximumSpecBytes) {
        throw "SpecTooLarge: '$fullPath'"
    }
    $extension = [IO.Path]::GetExtension($fullPath).ToLowerInvariant()
    if ($extension -eq '.psd1') {
        try { $value = Import-PowerShellDataFile -LiteralPath $fullPath -ErrorAction Stop }
        catch { throw "InvalidPsd1: '$fullPath': $($_.Exception.Message)" }
        $normalized = ConvertTo-WinSpecHashtable $value
        if ($normalized -isnot [hashtable]) { throw "InvalidSpecRoot: '$fullPath' must contain a map" }
    } elseif ($extension -eq '.json') {
        $normalized = ConvertFrom-WinSpecJsonObject ([IO.File]::ReadAllText($fullPath)) $fullPath
    } else {
        throw "UnsupportedSpecFormat: '$extension'; use .psd1 or .json"
    }
    Assert-WinSpecValue $normalized
    return $normalized
}

function Resolve-WinSpecPath {
    param([Parameter(Mandatory)][string]$Path, [string]$BasePath = $PWD.Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path -match '^[a-zA-Z]:(?![\\/])') {
        throw "InvalidPath: '$Path'"
    }
    if (-not [IO.Path]::IsPathRooted($Path)) { $Path = Join-Path $BasePath $Path }
    elseif ($Path -match '^[\\/](?![\\/])') {
        $Path = Join-Path ([IO.Path]::GetPathRoot($BasePath)) $Path.TrimStart('\', '/')
    }
    return [IO.Path]::GetFullPath($Path)
}

function Resolve-SpecPath {
    param([string]$Path, [string]$BasePath = $PWD.Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'MissingSpec: use -Spec <file>' }
    $fullPath = Resolve-WinSpecPath -Path $Path -BasePath $BasePath
    if (-not [IO.File]::Exists($fullPath)) { throw "SpecNotFound: '$fullPath'" }
    return $fullPath
}

function Assert-WinSpecVersion {
    param([hashtable]$Spec, [string]$Path)
    $version = $Spec.SchemaVersion
    if (($version -isnot [int] -and $version -isnot [long]) -or $version -ne 2) {
        throw "UnsupportedSchemaVersion: '$Path' requires integer SchemaVersion = 2"
    }
}

function Merge-WinSpecStateMap {
    param([hashtable]$Target, [hashtable]$Incoming, [int]$Depth = 0)
    if ($Depth -gt 64) { throw 'DataDepthExceeded: composition exceeds depth 64' }
    foreach ($key in $Incoming.psbase.Keys) {
        if ($Target[$key] -is [hashtable] -and $Incoming[$key] -is [hashtable]) {
            Merge-WinSpecStateMap $Target[$key] $Incoming[$key] ($Depth + 1)
        }
        else { $Target[$key] = $Incoming[$key] }
    }
}

function Add-WinSpecFile {
    param([string]$Path, $Document, $Stack)
    $fullPath = Resolve-SpecPath $Path
    if (-not $Stack.Add($fullPath)) { throw "IncludeCycle: '$fullPath'" }
    $null = $Document.SourcePaths.Add($fullPath)
    try {
        $config = Import-Configuration $fullPath
        Assert-WinSpecVersion $config $fullPath
        $directory = [IO.Path]::GetDirectoryName($fullPath)
        if ($config.ContainsKey('Include')) {
            $includes = $config.Include
            if ($includes -isnot [string] -and $includes -isnot [array]) {
                throw "InvalidInclude: '$fullPath' requires paths"
            }
            foreach ($include in @($includes)) {
                if ($include -isnot [string] -or [string]::IsNullOrWhiteSpace($include)) {
                    throw "InvalidInclude: '$fullPath' contains an invalid path"
                }
                Add-WinSpecFile (Resolve-WinSpecPath $include $directory) $Document $Stack
            }
        }
        foreach ($key in $config.psbase.Keys) {
            $value = $config[$key]
            if ($key -eq 'Include') { continue }
            if ($key -in @('Actions', 'Workflows')) {
                if ($value -isnot [hashtable]) {
                    $Document.Spec[$key] = $value
                    $Document.Origins[$key] = @{}
                    continue
                }
                if ($Document.Spec[$key] -isnot [hashtable]) { $Document.Spec[$key] = @{} }
                foreach ($name in $value.psbase.Keys) {
                    $Document.Spec[$key][$name] = $value[$name]
                    $Document.Origins[$key][$name] = $fullPath
                }
            }
            elseif ($key -in @('Registry', 'Service', 'Feature') -and
                $value -is [hashtable] -and $Document.Spec[$key] -is [hashtable]) {
                Merge-WinSpecStateMap $Document.Spec[$key] $value
            }
            else {
                $Document.Spec[$key] = $value
                if ($key -notin @('SchemaVersion', 'Name', 'Description', 'Registry', 'Service', 'Feature')) {
                    $Document.Origins.State[$key] = $fullPath
                }
            }
        }
    }
    finally { $null = $Stack.Remove($fullPath) }
}

function Get-SpecDocument {
    [CmdletBinding()]
    param([string]$Path, [string]$BasePath = $PWD.Path)
    $specPath = Resolve-SpecPath $Path $BasePath
    $document = [pscustomobject]@{
        Path = $specPath
        SourcePaths = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
        Spec = @{}
        Origins = @{ Actions = @{}; Workflows = @{}; State = @{} }
    }
    $stack = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    Add-WinSpecFile $specPath $document $stack
    $document.SourcePaths = @($document.SourcePaths | Sort-Object)
    return $document
}

function Get-Spec {
    param([string]$Path)
    return (Get-SpecDocument $Path).Spec
}

function Get-WinSpecOriginDirectory {
    param([hashtable]$Origins, [string]$Name, [string]$BasePath = $PWD.Path)
    if ($Origins -and $Origins.ContainsKey($Name)) { return [IO.Path]::GetDirectoryName($Origins[$Name]) }
    return $BasePath
}

function Get-WinSpecFileIdentity {
    param([string]$Path)
    try {
        if (-not ('WinSpec.FileIdentity' -as [type])) {
            Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace WinSpec {
    public static class FileIdentity {
        [StructLayout(LayoutKind.Sequential)]
        struct FileIdInfo {
            public ulong VolumeSerialNumber, FileIdLow, FileIdHigh;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandleEx(SafeFileHandle handle,
            int infoClass, out FileIdInfo info, int size);

        public static string Read(SafeFileHandle handle) {
            const int fileIdInfo = 18;
            FileIdInfo info;
            if (!GetFileInformationByHandleEx(handle, fileIdInfo, out info, Marshal.SizeOf(typeof(FileIdInfo))))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return String.Format("{0:X16}{1:X16}{2:X16}", info.VolumeSerialNumber, info.FileIdHigh, info.FileIdLow);
        }
    }
}
'@
        }
        $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
            ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try { return [WinSpec.FileIdentity]::Read($stream.SafeFileHandle) }
        finally { $stream.Dispose() }
    }
    catch { throw "OutputIdentityUnavailable: '$Path': $($_.Exception.Message)" }
}

function Resolve-WinSpecOutputPath {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path, [switch]$Force,
        [string[]]$SourcePaths = @(), [string]$BasePath = $PWD.Path)
    $fullPath = Resolve-WinSpecPath $Path $BasePath
    if ($fullPath -in $SourcePaths) { throw "OutputOverwritesInput: '$fullPath'" }
    $extension = [IO.Path]::GetExtension($fullPath).ToLowerInvariant()
    if ($extension -notin @('.psd1', '.json')) {
        throw "UnsupportedSpecFormat: '$extension'; use .psd1 or .json"
    }
    if ([IO.File]::Exists($fullPath)) {
        if (-not $Force) { throw "OutputExists: '$fullPath'" }
        if ($SourcePaths.Count) {
            $identity = Get-WinSpecFileIdentity $fullPath
            foreach ($source in $SourcePaths) {
                if ((Get-WinSpecFileIdentity $source) -ceq $identity) {
                    throw "OutputOverwritesInput: '$fullPath'"
                }
            }
        }
    }
    return $fullPath
}

function Save-Configuration {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config, [Parameter(Mandatory)][string]$Path, [switch]$Force,
        [string[]]$SourcePaths = @())
    Assert-WinSpecValue $Config
    $fullPath = Resolve-WinSpecOutputPath -Path $Path -Force:$Force -SourcePaths $SourcePaths
    $extension = [IO.Path]::GetExtension($fullPath).ToLowerInvariant()
    $directory = [IO.Path]::GetDirectoryName($fullPath)
    if (-not [IO.Directory]::Exists($directory)) { [IO.Directory]::CreateDirectory($directory) | Out-Null }
    $content = if ($extension -eq '.json') { $Config | ConvertTo-Json -Depth 64 }
    else { ConvertTo-HashtableString $Config }
    $tempPath = Join-Path $directory ([IO.Path]::GetRandomFileName() + '.tmp')
    try {
        $encoding = [Text.UTF8Encoding]::new($extension -eq '.psd1')
        [IO.File]::WriteAllText($tempPath, $content + [Environment]::NewLine, $encoding)
        if ($Force -and [IO.File]::Exists($fullPath)) {
            $null = Resolve-WinSpecOutputPath -Path $fullPath -Force -SourcePaths $SourcePaths
            [IO.File]::Replace($tempPath, $fullPath, [NullString]::Value)
        }
        else { [IO.File]::Move($tempPath, $fullPath) }
    } finally {
        if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) }
    }
    return $fullPath
}

Export-ModuleMember -Function @(
    'Assert-WinSpecValue', 'ConvertTo-WinSpecHashtable', 'ConvertFrom-WinSpecJsonObject', 'ConvertTo-HashtableString',
    'ConvertTo-PowerShellValue', 'Import-Configuration', 'Save-Configuration',
    'Resolve-WinSpecPath', 'Resolve-SpecPath', 'Get-Spec',
    'Get-SpecDocument', 'Get-WinSpecOriginDirectory', 'Resolve-WinSpecOutputPath', 'Assert-WinSpecVersion')
