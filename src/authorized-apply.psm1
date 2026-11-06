Import-Module (Join-Path $PSScriptRoot 'state.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'provider-runtime.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'providers/service.psm1') -ErrorAction Stop

function Start-AuthorizedNativeProcess {
    param([Diagnostics.ProcessStartInfo]$StartInfo)
    # Preserve Win32 cancellation status through the shell launch boundary.
    [Diagnostics.Process]::Start($StartInfo)
}

function Invoke-AuthorizedServiceStartup {
    param([string]$Name, [string]$Startup, [int]$TimeoutSeconds)

    # The elevated program and its working directory come from Windows.
    $systemDirectory = [Environment]::SystemDirectory
    $program = Join-Path $systemDirectory 'sc.exe'
    $signature = Get-AuthenticodeSignature -LiteralPath $program -ErrorAction Stop
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(^|,\s*)O=Microsoft Corporation(,|$)') {
        throw (New-WinSpecException AuthorizationProcessFailed 'The system service controller signature could not be verified')
    }
    $mode = @{ automatic = 'auto'; manual = 'demand'; disabled = 'disabled' }[$Startup]
    if ($Name -cnotmatch '\A[A-Za-z0-9]+\z' -or -not $mode) {
        throw (New-WinSpecException UnsupportedAuthorizationScope 'Expected a service name and startup type')
    }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $program
    $start.WorkingDirectory = $systemDirectory
    $start.UseShellExecute = $true
    $start.Verb = 'runas'
    $start.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden
    $start.Arguments = "config $Name start= $mode"
    try { $process = Start-AuthorizedNativeProcess $start }
    catch {
        $cause = $_.Exception
        while ($cause -and $cause -isnot [ComponentModel.Win32Exception]) { $cause = $cause.InnerException }
        if ($cause.NativeErrorCode -eq 1223) { throw (New-WinSpecException AuthorizationCancelled 'Windows authorization was cancelled') }
        throw (New-WinSpecException AuthorizationProcessFailed $_.Exception.Message)
    }
    if (-not $process) {
        throw (New-WinSpecException AuthorizationProcessFailed 'The service controller returned no process handle. Check current state before retrying')
    }
    try {
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            throw (New-WinSpecException AuthorizationTimeout 'The service change could still complete. Check its state before retrying')
        }
        if ($process.ExitCode -ne 0) {
            throw (New-WinSpecException AuthorizationProcessFailed "The service controller exited with code $($process.ExitCode)")
        }
    }
    finally { $process.Dispose() }
}

function Invoke-WinSpecAuthorizedApply {
    param([hashtable]$Spec, [object[]]$Catalog, [string[]]$Providers,
        [scriptblock]$ConfirmAuthorization, [int]$TimeoutSeconds, [scriptblock]$Progress,
        [hashtable]$Origins, [string]$BasePath)

    $selected = @(Resolve-WinSpecStateProviders -Catalog $Catalog -Providers $Providers -Spec $Spec -SpecScoped)
    $names = @($selected.Name)
    if (@($names | Where-Object { $_ -notin @('Service', 'Registry') }).Count -or
        ('Service' -in $names -and $Spec.Service.Count -ne 1)) {
        throw (New-WinSpecException UnsupportedAuthorizationScope 'Interactive authorization covers one Service startup target and optional Registry State')
    }
    if ('Service' -in $names) {
        $service = @($Spec.Service.Keys)[0]
        $fields = $Spec.Service[$service]
        if ($fields.Count -ne 1 -or -not $fields.ContainsKey('Startup')) {
            throw (New-WinSpecException UnsupportedAuthorizationScope 'Interactive authorization covers Service Startup')
        }
    }
    $applyParameters = @{ Spec = $Spec; Catalog = $Catalog; Providers = $Providers; TimeoutSeconds = $TimeoutSeconds
        Progress = $Progress; Origins = $Origins; BasePath = $BasePath }
    if (-not $ConfirmAuthorization) {
        throw (New-WinSpecException AuthorizationRequired 'Service authorization requires an interactive terminal')
    }
    $startup = $fields.Startup.ToLowerInvariant()
    if (-not (& $ConfirmAuthorization $service $startup)) {
        throw (New-WinSpecException AuthorizationCancelled 'Service authorization was declined')
    }

    Invoke-AuthorizedServiceStartup -Name $service -Startup $startup -TimeoutSeconds $TimeoutSeconds
    $read = Get-ServiceState -Selection @{ $service = @('Startup') }
    if ((Compare-ServiceState -Observed $read -Desired $Spec.Service).Status -ne 'Unchanged') {
        throw (New-WinSpecException AuthorizationVerificationFailed "Could not confirm Service $service startup. Check current state before retrying")
    }

    $receipts = @([pscustomobject]@{
            Name = 'Service'
            Status = 'Succeeded'
            Output = @{ Resources = @([pscustomobject]@{ Path = "Service.$service.Startup"; Status = 'Applied'; Desired = $startup }) }
            Diagnostics = @()
        })
    $status = 'Succeeded'
    if ('Registry' -in $names -and $Spec.ContainsKey('Registry')) {
        # The originating process keeps ownership of HKCU, regardless of the UAC account.
        $applyParameters.Providers = @('Registry')
        $local = Invoke-WinSpecStateApply @applyParameters
        $receipts += @($local.Providers)
        if ($local.Status -eq 'Failed') { $status = 'Failed' }
    }
    [pscustomobject]@{ Status = $status; Providers = $receipts }
}

Export-ModuleMember -Function Invoke-WinSpecAuthorizedApply
