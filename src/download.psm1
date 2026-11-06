Import-Module (Join-Path $PSScriptRoot 'provider-runtime.psm1') -ErrorAction Stop

function New-WinSpecDownloadRequest {
    param([uri]$Uri)
    $request = [Net.HttpWebRequest]::Create($Uri)
    $request.AllowAutoRedirect = $false
    $request.UserAgent = 'WinSpec/1'
    return $request
}

function Receive-WinSpecDownload {
    param(
        [uri]$Uri,
        [string]$Sha256,
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][ValidateRange(1, 1GB)][long]$MaximumBytes,
        [string]$Extension = '.bin', [string]$FilePrefix = 'winspec-download-',
        [string]$ErrorPrefix = 'Download', [switch]$HttpsOnly,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [scriptblock]$Progress,
        [Diagnostics.Stopwatch]$DeadlineTimer
    )

    if (-not $DeadlineTimer) { $DeadlineTimer = [Diagnostics.Stopwatch]::StartNew() }
    if ($Uri.Scheme -notin @('http', 'https')) { throw (New-WinSpecException InvalidDownloadUri "Unsupported URI '$Uri'") }
    if ($Sha256 -and $Sha256 -notmatch '^[0-9a-fA-F]{64}$') { throw (New-WinSpecException InvalidSha256 'Expected 64 hexadecimal characters') }
    if (-not [IO.Directory]::Exists($Directory)) { throw (New-WinSpecException DownloadDirectoryNotFound $Directory) }
    $timeoutError = New-WinSpecException "${ErrorPrefix}Timeout" "exceeded $TimeoutSeconds seconds"
    $requestedUri = $Uri.AbsoluteUri
    $currentUri = $Uri
    $redirects = 0
    $path = [IO.Path]::Combine(
        $Directory, $FilePrefix + [Guid]::NewGuid().ToString('N') + $Extension)
    $response = $null
    $inputStream = $null
    $outputStream = $null
    $algorithm = [Security.Cryptography.SHA256]::Create()
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $completed = $false
    $primaryError = $null
    try {
        while ($true) {
            if ($HttpsOnly -and
                $currentUri.Scheme -ne 'https') {
                throw (New-WinSpecException InsecureDownloadRedirect "'$currentUri'")
            }
            $request = New-WinSpecDownloadRequest $currentUri
            if ($Progress) { $null = & $Progress 'downloading remote Script' 0 $TimeoutSeconds }
            $request.Timeout = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
            $request.ReadWriteTimeout = $request.Timeout
            $pending = $request.GetResponseAsync()
            while (-not $pending.IsCompleted) {
                $wait = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
                $null = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($pending), $wait)
            }
            $null = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
            $response = $pending.GetAwaiter().GetResult()
            $statusCode = [int]$response.StatusCode
            if ($statusCode -ge 200 -and $statusCode -le 299) {
                break
            }
            if ($statusCode -notin @(301, 302, 303, 307, 308)) {
                throw "RemoteScriptHttpStatus: received $statusCode"
            }
            if ($redirects -ge 5) {
                throw 'RemoteScriptRedirectLimit: exceeds five redirects'
            }
            $location = $response.Headers['Location']
            if ([string]::IsNullOrWhiteSpace($location)) {
                throw 'InvalidRemoteScriptRedirect: Location is required'
            }
            $nextUri = New-Object Uri($currentUri, $location)
            if ($nextUri.Scheme -notin @('http', 'https')) {
                throw "InvalidRemoteScriptRedirect: '$nextUri'"
            }
            $request.Abort()
            $response.Dispose()
            $response = $null
            $currentUri = $nextUri
            $redirects++
        }
        if ($response.ContentLength -gt $MaximumBytes) {
            throw (New-WinSpecException "${ErrorPrefix}TooLarge" "exceeds $MaximumBytes bytes")
        }
        $inputStream = $response.GetResponseStream()
        $outputStream = [IO.File]::Open(
            $path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
            [IO.FileShare]::None)
        $buffer = New-Object byte[] 81920
        $size = [long]0
        while ($true) {
            $remaining = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
            if ($inputStream.CanTimeout) {
                $inputStream.ReadTimeout = $remaining
            }
            $pending = $inputStream.ReadAsync($buffer, 0, $buffer.Length)
            while (-not $pending.IsCompleted) {
                $wait = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
                $null = [Threading.Tasks.Task]::WaitAny([Threading.Tasks.Task[]]@($pending), $wait)
            }
            $null = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
            $read = $pending.GetAwaiter().GetResult()
            if ($read -eq 0) { break }
            if ($size + $read -gt $MaximumBytes) {
                throw (New-WinSpecException "${ErrorPrefix}TooLarge" "exceeds $MaximumBytes bytes")
            }
            $outputStream.Write($buffer, 0, $read)
            $null = $algorithm.TransformBlock($buffer, 0, $read, $null, 0)
            $size += $read
        }
        $empty = New-Object byte[] 0
        $null = $algorithm.TransformFinalBlock($empty, 0, 0)
        $digest = ([BitConverter]::ToString($algorithm.Hash)).Replace(
            '-', '').ToLowerInvariant()
        if ($Sha256 -and $digest -cne $Sha256.ToLowerInvariant()) {
            throw (New-WinSpecException Sha256Mismatch "expected $Sha256, received $digest")
        }
        $null = Get-ProcessRemainingMilliseconds $DeadlineTimer $TimeoutSeconds $timeoutError
        $completed = $true
        return [pscustomobject]@{
            Path = $path
            RequestedUri = $requestedUri
            FinalUri = $currentUri.AbsoluteUri
            Size = $size
            Digest = $digest
            DigestVerified = [bool]$Sha256
            DurationMilliseconds = $timer.ElapsedMilliseconds
        }
    }
    catch {
        $primaryError = $_
        try { if ($request) { $request.Abort() } } catch { $primaryError.Exception.Data['DownloadCleanupError'] = $_.Exception.Message }
        throw
    }
    finally {
        $timer.Stop()
        $cleanup = New-Object 'Collections.Generic.List[string]'
        foreach ($resource in @($outputStream, $inputStream, $response, $algorithm)) {
            if ($resource) { try { $resource.Dispose() } catch { $cleanup.Add($_.Exception.Message) } }
        }
        if ((-not $completed -or $cleanup.Count) -and [IO.File]::Exists($path)) {
            try { [IO.File]::Delete($path) } catch { $cleanup.Add($_.Exception.Message) }
        }
        if ($cleanup.Count) {
            if ($primaryError) { $primaryError.Exception.Data['DownloadCleanupError'] = $cleanup -join '; ' }
            else { throw (New-WinSpecException DownloadCleanupError ($cleanup -join '; ')) }
        }
    }
}

Export-ModuleMember -Function Receive-WinSpecDownload
