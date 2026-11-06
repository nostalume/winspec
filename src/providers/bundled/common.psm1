Import-Module (Join-Path $PSScriptRoot '../../provider-runtime.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '../../spec.psm1') -ErrorAction Stop

Import-Module (Join-Path $PSScriptRoot '../../download.psm1') -ErrorAction Stop

$Script:MaximumScriptBytes = 16MB

function Assert-BundledOperation {
    param($Request)
    if ($Request.operation -isnot [string] -or $Request.operation -cnotin @('run', 'preview')) {
        throw (New-WinSpecException UnsupportedProviderOperation 'Bundled Actions require run or preview')
    }
}

function Read-BundledProviderRequest {
    $buffer = New-Object char[] 4096
    $builder = New-Object Text.StringBuilder
    while (($read = [Console]::In.Read($buffer, 0, $buffer.Length)) -gt 0) {
        if ($builder.Length + $read -gt 4MB) { throw (New-WinSpecException ProviderRequestTooLarge 'Request exceeds 4 MiB') }
        $null = $builder.Append($buffer, 0, $read)
    }
    $text = $builder.ToString()
    if ([Text.Encoding]::UTF8.GetByteCount($text) -gt 4MB) { throw (New-WinSpecException ProviderRequestTooLarge 'Request exceeds 4 MiB') }
    try { $request = ConvertFrom-WinSpecJsonObject $text 'provider request' }
    catch { throw (New-WinSpecException InvalidProviderRequest 'Expected one JSON request object') }
    if (($request.protocolVersion -isnot [int] -and $request.protocolVersion -isnot [long]) -or $request.protocolVersion -ne 2) {
        throw (New-WinSpecException InvalidProviderRequest 'Protocol version 2 is required')
    }
    foreach ($property in $request.psbase.Keys) {
        if ($property -notin @('protocolVersion', 'requestId', 'operation', 'input')) { throw (New-WinSpecException InvalidProviderRequest "Unknown field '$property'") }
    }
    $id = [guid]::Empty
    if ($request.requestId -isnot [string] -or -not [guid]::TryParse($request.requestId, [ref]$id)) { throw (New-WinSpecException InvalidProviderRequest 'requestId must be a UUID') }
    Assert-BundledOperation $request
    if ($request.input -isnot [hashtable] -or $request.input.configuration -isnot [hashtable] -or
        $request.input.arguments -isnot [Array] -or $request.input.executionPolicy -isnot [hashtable]) {
        throw (New-WinSpecException InvalidProviderRequest 'Expected configuration, arguments and executionPolicy')
    }
    foreach ($argument in $request.input.arguments) { if ($argument -isnot [string]) { throw (New-WinSpecException InvalidActionArguments 'Arguments must be strings') } }
    $null = Get-BundledTimeoutSeconds $request
    foreach ($field in 'workingDirectory', 'temporaryDirectory') {
        $path = $request.input.executionPolicy.$field
        if ($path -isnot [string] -or [string]::IsNullOrWhiteSpace($path) -or -not [IO.Path]::IsPathRooted($path)) {
            throw (New-WinSpecException InvalidProviderRequest "An absolute $field is required")
        }
    }
    return $request
}

function Write-BundledProviderResponse {
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)][string]$Status,
        [hashtable]$Output = @{}, [object[]]$Diagnostics = @())
    $response = [ordered]@{ protocolVersion = 2; requestId = $Request.requestId; status = $Status; output = $Output; diagnostics = @($Diagnostics) }
    $json = $response | ConvertTo-Json -Depth 32 -Compress
    if ([Text.Encoding]::UTF8.GetByteCount($json) -le 4MB) { return $json }

    $copy = @{}; foreach ($key in $Output.Keys) { $copy[$key] = $Output[$key] }
    $logs = @{}
    foreach ($stream in 'stdout', 'stderr') {
        if ($copy.ContainsKey($stream) -and $copy[$stream] -is [string] -and $copy[$stream].Length) {
            $logs[$stream] = $copy[$stream]; $copy[$stream] = ''; $copy[$stream + 'Truncated'] = $true
        }
    }
    $response.output = $copy
    $baseJson = $response | ConvertTo-Json -Depth 32 -Compress
    $remaining = 4MB - [Text.Encoding]::UTF8.GetByteCount($baseJson)
    if ($remaining -ge 0 -and $logs.Count) {
        # One UTF-16 code unit needs at most six JSON UTF-8 bytes. This bound
        # avoids repeated serialization searches and never splits a surrogate pair.
        $perStream = [int][Math]::Floor($remaining / (6 * $logs.Count))
        foreach ($stream in $logs.Keys) {
            $length = [Math]::Min($logs[$stream].Length, $perStream)
            if ($length -gt 0 -and [char]::IsHighSurrogate($logs[$stream][$length - 1])) { $length-- }
            $copy[$stream] = $logs[$stream].Substring(0, $length)
        }
        $json = $response | ConvertTo-Json -Depth 32 -Compress
        if ([Text.Encoding]::UTF8.GetByteCount($json) -le 4MB) { return $json }
    }
    $summary = @{ operationStatus = $Status; effectsMayHaveOccurred = ($Request.operation -eq 'run') }
    if ($Output.ContainsKey('exitCode')) { $summary.exitCode = $Output.exitCode }
    [ordered]@{
        protocolVersion = 2; requestId = $Request.requestId; status = 'Failed'; output = $summary
        diagnostics = @(@{code = 'ProviderResponseTooLarge'; message = 'Result metadata exceeds the 4 MiB message budget' })
    } | ConvertTo-Json -Depth 6 -Compress
}

function Write-BundledProviderFailure {
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)]$ErrorRecord)
    $code = if ($ErrorRecord.Exception.Data.Contains('WinSpecCode')) { [string]$ErrorRecord.Exception.Data['WinSpecCode'] } else { 'BundledActionFailed' }
    $diagnostics = @(@{ code = $code; message = $ErrorRecord.Exception.Message })
    foreach ($key in @('ProcessCleanupError', 'TemporaryCleanupError', 'RemoteScriptCleanupError', 'DownloadCleanupError')) {
        if ($ErrorRecord.Exception.Data.Contains($key)) { $diagnostics += @{code = $key; message = [string]$ErrorRecord.Exception.Data[$key] } }
    }
    Write-BundledProviderResponse $Request Failed @{} $diagnostics
}

function Assert-BundledProviderFields {
    param($Configuration, [string[]]$Allowed)

    if ($null -eq $Configuration) { return }
    foreach ($property in $Configuration.psbase.Keys) {
        if ($property -notin $Allowed) {
            throw (New-WinSpecException UnknownConfigurationField "'$property'")
        }
    }
}

function Get-BundledActionConfiguration {
    param([Parameter(Mandatory)]$Request)

    $configuration = $Request.input.configuration
    if ($null -eq $configuration) {
        return @{}
    }
    return $configuration
}

function Get-BundledActionArguments {
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)]$Configuration)

    $arguments = @()
    if ($Configuration.ContainsKey('Args')) {
        $arguments += @($Configuration.Args)
    }
    $arguments += @($Request.input.arguments)
    foreach ($argument in $arguments) {
        if ($argument -isnot [string]) {
            throw (New-WinSpecException InvalidActionArguments 'every argument must be a string')
        }
    }
    return @($arguments)
}

function Get-BundledInteraction {
    param([Parameter(Mandatory)]$Configuration)

    if (-not $Configuration.ContainsKey('Interactive')) {
        return $false
    }
    if ($Configuration.Interactive -isnot [bool]) {
        throw (New-WinSpecException InvalidInteractive 'Interactive must be a Boolean')
    }
    return [bool]$Configuration.Interactive
}

function Get-BundledTimeoutSeconds {
    param([Parameter(Mandatory)]$Request)

    $value = $Request.input.executionPolicy.timeoutSeconds
    if ($value -isnot [int] -and $value -isnot [long]) {
        throw (New-WinSpecException InvalidTimeout 'timeoutSeconds must be an integer')
    }
    if ($value -lt 1 -or $value -gt 3600) {
        throw (New-WinSpecException InvalidTimeout 'timeoutSeconds must be between 1 and 3600')
    }
    return [int]$value
}

function Get-BundledTemporaryDirectory {
    param([Parameter(Mandatory)]$Request)

    $path = [string]$Request.input.executionPolicy.temporaryDirectory
    if ([string]::IsNullOrWhiteSpace($path)) {
        return [IO.Path]::GetTempPath()
    }
    $fullPath = [IO.Path]::GetFullPath($path)
    if (-not [IO.Directory]::Exists($fullPath)) {
        throw (New-WinSpecException TemporaryDirectoryNotFound "'$fullPath'")
    }
    return $fullPath
}

function Get-BundledDownload {
    [CmdletBinding()]
    param([Parameter(Mandatory)][uri]$Uri, [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][ValidateRange(1, 1GB)][long]$MaximumBytes,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [Diagnostics.Stopwatch]$DeadlineTimer, [string]$Extension = '.bin')
    # Shipped sources are HTTPS; retain that requirement through every redirect.
    Receive-WinSpecDownload -Uri $Uri -Directory $Directory -MaximumBytes $MaximumBytes `
        -TimeoutSeconds $TimeoutSeconds -DeadlineTimer $DeadlineTimer -Extension $Extension `
        -HttpsOnly:($Uri.Scheme -eq 'https')
}

function Test-MicrosoftSignature {
    param([Parameter(Mandatory)][string]$Path)

    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw (New-WinSpecException InvalidPublisherSignature "'$Path' is not signed by Microsoft")
    }
}

function Invoke-BundledProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [string]$WorkingDirectory,
        [switch]$Interactive,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [Diagnostics.Stopwatch]$DeadlineTimer
    )

    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.Arguments = ((@($ArgumentList) | ForEach-Object {
                ConvertTo-ProcessArgument ([string]$_)
            }) -join ' ')
    if ($WorkingDirectory) { $start.WorkingDirectory = $WorkingDirectory }
    $start.UseShellExecute = [bool]$Interactive
    $start.CreateNoWindow = -not $Interactive
    if (-not $Interactive) {
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
    }

    $streams = Invoke-BoundedProcess -StartInfo $start -TimeoutSeconds $TimeoutSeconds `
        -DeadlineTimer $DeadlineTimer -StdoutLimit 1MB -StderrLimit 1MB `
        -StartFailureMessage (New-WinSpecException ChildStartFailed "'$FilePath'") `
        -TimeoutMessage (New-WinSpecException ChildTimeout "'$FilePath' exceeded $TimeoutSeconds seconds")
    return [pscustomobject]@{
        ExitCode = $streams.ExitCode
        Stdout = $streams.Stdout
        Stderr = $streams.Stderr
        StdoutTruncated = $streams.StdoutTruncated
        StderrTruncated = $streams.StderrTruncated
        DurationMilliseconds = $streams.DurationMilliseconds
        Interactive = [bool]$Interactive
    }
}
function Invoke-BundledCurrentScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Request,
        [Parameter(Mandatory)][uri]$Uri
    )

    Assert-BundledOperation $Request
    $configuration = Get-BundledActionConfiguration $Request
    Assert-BundledProviderFields $configuration @('Args', 'Interactive')
    $arguments = @(Get-BundledActionArguments $Request $configuration)
    $interactive = Get-BundledInteraction $configuration
    if ($Request.operation -eq 'preview') {
        return [pscustomobject]@{
            Status = 'Planned'
            Output = @{
                requestedUri = $Uri.AbsoluteUri
                arguments = @($arguments)
                interactive = $interactive
                downloadsCurrentCode = $true
                opaque = $true
            }
        }
    }

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $timeout = Get-BundledTimeoutSeconds $Request
    $download = Get-BundledDownload -Uri $Uri `
        -Directory (Get-BundledTemporaryDirectory $Request) `
        -MaximumBytes $Script:MaximumScriptBytes -TimeoutSeconds $timeout `
        -Extension '.ps1' -DeadlineTimer $deadline
    $primaryError = $null
    try {
        $hostArguments = @('-NoProfile')
        if (-not $interactive) { $hostArguments += '-NonInteractive' }
        $hostArguments += @('-File', $download.Path)
        $hostArguments += $arguments
        $result = Invoke-BundledProcess -FilePath (Get-CurrentPowerShellPath) `
            -ArgumentList $hostArguments -Interactive:$interactive `
            -TimeoutSeconds $timeout -DeadlineTimer $deadline
        $output = @{
            requestedUri = $download.RequestedUri
            finalUri = $download.FinalUri
            receivedBytes = $download.Size
            receivedSha256 = $download.Digest
            digestVerified = $false
            arguments = @($arguments)
            interactive = $interactive
            captureMode = if ($interactive) { 'Inherited' } else { 'Bounded' }
            exitCode = $result.ExitCode
            durationMilliseconds = $result.DurationMilliseconds
            stdout = $result.Stdout
            stderr = $result.Stderr
            stdoutTruncated = $result.StdoutTruncated
            stderrTruncated = $result.StderrTruncated
        }
        return [pscustomobject]@{
            Status = if ($result.ExitCode -eq 0) { 'Succeeded' } else { 'Failed' }
            Output = $output
        }
    }
    catch { $primaryError = $_; throw }
    finally {
        try { if ([IO.File]::Exists($download.Path)) { [IO.File]::Delete($download.Path) } }
        catch {
            if ($primaryError) { $primaryError.Exception.Data['DownloadCleanupError'] = $_.Exception.Message }
            else { throw }
        }
    }
}

Export-ModuleMember -Function @(
    'Read-BundledProviderRequest', 'Write-BundledProviderResponse',
    'Write-BundledProviderFailure', 'Assert-BundledProviderFields',
    'Get-BundledActionConfiguration', 'Get-BundledActionArguments',
    'Get-BundledInteraction', 'Get-BundledTimeoutSeconds',
    'Get-BundledTemporaryDirectory', 'Get-BundledDownload',
    'Test-MicrosoftSignature', 'Invoke-BundledProcess',
    'Invoke-BundledCurrentScript')
