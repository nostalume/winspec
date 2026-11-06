Import-Module (Join-Path $PSScriptRoot '../common.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '../../../spec.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '../../../provider-runtime.psm1') -ErrorAction Stop

$sourceUri = [uri]('https://c2rsetup.officeapps.live.com/c2r/download.aspx?' +
    'ProductreleaseID=O365ProPlusRetail&platform=x64&language=en-us&version=O16GA')
$request = Read-BundledProviderRequest
try {
    $configuration = Get-BundledActionConfiguration $request
    Assert-BundledProviderFields $configuration @('Path', 'Cache')
    if (@($request.input.arguments).Count -gt 0) {
        throw (New-WinSpecException UnexpectedArguments 'OfficeDeployment does not accept -- arguments')
    }
    if ($configuration.ContainsKey('Path') -and
        ($configuration.Path -isnot [string] -or
        [string]::IsNullOrWhiteSpace($configuration.Path))) {
        throw (New-WinSpecException InvalidOfficePath 'Path must be a non-empty string')
    }
    if ($configuration.ContainsKey('Cache') -and
        $configuration.Cache -isnot [bool]) {
        throw (New-WinSpecException InvalidOfficeCache 'Cache must be a Boolean')
    }

    $base = [string]$request.input.executionPolicy.workingDirectory
    $path = if ($configuration.Path) { [string]$configuration.Path } else { $base }
    $path = Resolve-WinSpecPath $path $base
    $cache = if ($configuration.ContainsKey('Cache')) {
        [bool]$configuration.Cache
    }
    else {
        $false
    }
    $installerPath = Join-Path $path 'OfficeSetup.exe'
    if ($request.operation -eq 'preview') {
        Write-BundledProviderResponse $request 'Planned' @{
            requestedUri = $sourceUri.AbsoluteUri
            path = $path
            installerPath = $installerPath
            cache = $cache
            downloadsCurrentInstaller = $true
            verifiesMicrosoftPublisher = $true
            opaque = $true
        }
        return
    }

    $deadline = [Diagnostics.Stopwatch]::StartNew()
    $timeout = Get-BundledTimeoutSeconds $request
    $download = Get-BundledDownload -Uri $sourceUri `
        -Directory (Get-BundledTemporaryDirectory $request) `
        -MaximumBytes 64MB -TimeoutSeconds $timeout -Extension '.exe' -DeadlineTimer $deadline
    $primaryError = $null
    try {
        Test-MicrosoftSignature $download.Path
        if ($deadline.Elapsed.TotalSeconds -ge $timeout) { throw (New-WinSpecException ChildTimeout "exceeded $timeout seconds") }
        if (-not [IO.Directory]::Exists($path)) {
            $null = [IO.Directory]::CreateDirectory($path)
        }
        # Stage on the destination volume; a failed copy leaves an old installer intact.
        $staging = Join-Path $path ([IO.Path]::GetRandomFileName() + '.tmp')
        $publicationError = $null
        try {
            [IO.File]::Copy($download.Path, $staging, $false)
            if ((Get-FileHash -LiteralPath $staging -Algorithm SHA256).Hash -ine $download.Digest) {
                throw (New-WinSpecException DownloadCopyMismatch 'Installer changed during publication')
            }
            if ($deadline.Elapsed.TotalSeconds -ge $timeout) { throw (New-WinSpecException ChildTimeout 'Installer publication exhausted the operation budget') }
            if ([IO.File]::Exists($installerPath)) { [IO.File]::Replace($staging, $installerPath, [NullString]::Value) }
            else { [IO.File]::Move($staging, $installerPath) }
        }
        catch { $publicationError = $_; throw }
        finally {
            try { if ([IO.File]::Exists($staging)) { [IO.File]::Delete($staging) } }
            catch {
                if ($publicationError) { $publicationError.Exception.Data['DownloadCleanupError'] = $_.Exception.Message }
                else { throw }
            }
        }

        $output = @{
            requestedUri = $download.RequestedUri
            finalUri = $download.FinalUri
            receivedBytes = $download.Size
            receivedSha256 = $download.Digest
            digestVerified = $false
            publisherVerified = $true
            path = $path
            installerPath = $installerPath
            cache = $cache
        }
        if (-not $cache) {
            $result = Invoke-BundledProcess -FilePath $installerPath `
                -WorkingDirectory $path -TimeoutSeconds $timeout -DeadlineTimer $deadline
            $output.exitCode = $result.ExitCode
            $output.durationMilliseconds = $result.DurationMilliseconds
            $output.stdout = $result.Stdout
            $output.stderr = $result.Stderr
            $output.stdoutTruncated = $result.StdoutTruncated
            $output.stderrTruncated = $result.StderrTruncated
            $status = if ($result.ExitCode -eq 0) { 'Succeeded' } else { 'Failed' }
        }
        else {
            $status = 'Succeeded'
        }
        if ($deadline.Elapsed.TotalSeconds -ge $timeout) { throw (New-WinSpecException ChildTimeout "exceeded $timeout seconds") }
        Write-BundledProviderResponse $request $status $output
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
catch {
    Write-BundledProviderFailure $request $_
}
