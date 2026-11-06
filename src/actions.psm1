Import-Module (Join-Path $PSScriptRoot 'spec.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'schema.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'provider-runtime.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'download.psm1') -ErrorAction Stop

$Script:MaximumRemoteBytes = 16MB

function Get-RemoteScript {
    param([uri]$Uri, [string]$Sha256, [int]$TimeoutSeconds = 300,
        [scriptblock]$Progress, [Diagnostics.Stopwatch]$DeadlineTimer)
    $integrity = if ($Sha256) { 'Pinned' } else { 'Unpinned' }
    $result = Receive-WinSpecDownload -Uri $Uri -Sha256 $Sha256 `
        -Directory ([IO.Path]::GetTempPath()) -MaximumBytes $Script:MaximumRemoteBytes `
        -Extension '.ps1' -FilePrefix 'winspec-script-' -ErrorPrefix RemoteScript `
        -HttpsOnly:($integrity -eq 'Unpinned') -TimeoutSeconds $TimeoutSeconds `
        -DeadlineTimer $DeadlineTimer -Progress $Progress
    $result | Add-Member NoteProperty Integrity $integrity
    return $result
}

function Invoke-PowerShellScript {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$Arguments,
        [switch]$Interactive,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [scriptblock]$Progress,
        [Diagnostics.Stopwatch]$DeadlineTimer
    )

    if (-not $DeadlineTimer) { $DeadlineTimer = [Diagnostics.Stopwatch]::StartNew() }
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = Get-CurrentPowerShellPath
    $parts = @('-NoProfile')
    if (-not $Interactive) { $parts += '-NonInteractive' }
    $parts += @('-File', $Path)
    $parts += @($Arguments)
    $start.Arguments = (($parts | ForEach-Object {
                ConvertTo-ProcessArgument ([string]$_)
            }) -join ' ')
    $start.WorkingDirectory = [IO.Path]::GetDirectoryName($Path)
    $start.UseShellExecute = [bool]$Interactive
    $start.CreateNoWindow = -not $Interactive
    if (-not $Interactive) {
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
    }
    if ($Interactive) { $Progress = $null }
    $streams = Invoke-BoundedProcess -StartInfo $start -TimeoutSeconds $TimeoutSeconds `
        -DeadlineTimer $DeadlineTimer -Progress $Progress -StdoutLimit 1MB -StderrLimit 1MB `
        -Activity 'executing child; captured output will be shown after completion' `
        -StartFailureMessage (New-WinSpecException ScriptStartFailed "'$Path'") `
        -TimeoutMessage (New-WinSpecException ScriptTimeout "'$Path' exceeded $TimeoutSeconds seconds")
    return [pscustomobject]@{
        Status = if ($streams.ExitCode -eq 0) { 'Succeeded' } else { 'Failed' }
        ExitCode = $streams.ExitCode
        Stdout = $streams.Stdout
        Stderr = $streams.Stderr
        StdoutTruncated = $streams.StdoutTruncated
        StderrTruncated = $streams.StderrTruncated
        DurationMilliseconds = $streams.DurationMilliseconds
        Interpreter = $start.FileName
        Arguments = @($Arguments)
        Interactive = [bool]$Interactive
    }
}
function Get-ScriptActionPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Configuration,
        [string]$BasePath = $PWD,
        [string[]]$Arguments
    )

    $configuredArguments = if ($Configuration.ContainsKey('Args')) {
        @($Configuration.Args)
    }
    else {
        @()
    }
    $allArguments = @($configuredArguments) + @($Arguments)
    if ($Configuration.ContainsKey('File')) {
        $path = Resolve-WinSpecPath $Configuration.File $BasePath
        if (-not [IO.File]::Exists($path)) { throw "ScriptNotFound: '$path'" }
        $source = $path
    }
    else {
        $uri = New-Object Uri($Configuration.Uri, [UriKind]::Absolute)
        $digest = $Configuration.Sha256
        return [pscustomobject]@{
            Status = 'Planned'
            Source = $Configuration.Uri
            RequestedUri = $uri.AbsoluteUri
            Arguments = $allArguments
            Integrity = if ($digest) { 'Pinned' } else { 'Unpinned' }
            ExpectedSha256 = if ($digest) { $digest.ToLowerInvariant() } else { $null }
            Opaque = $true
            Interactive = [bool]$Configuration.Interactive
        }
    }
    return [pscustomobject]@{
        Status = 'Planned'
        Source = $source
        Arguments = $allArguments
        Opaque = $true
        Interactive = [bool]$Configuration.Interactive
    }
}

function Resolve-WinSpecAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Definition, [Parameter(Mandatory)]$Provider,
        [string]$DeclarationDirectory = $PWD.Path, [string[]]$Arguments)
    if ($Provider.Kind -ne 'Action' -or $Definition.Use -ine $Provider.Name) { throw (New-WinSpecException WrongProviderKind 'Action and Provider must identify one Action implementation') }
    $errors = @(Get-WinSpecActionErrors selected $Definition @($Provider))
    if ($errors.Count) { throw (New-WinSpecException InvalidAction ($errors -join '; ')) }
    $configuration = if ($Definition.ContainsKey('With')) { $Definition.With } else { @{} }
    $base = [IO.Path]::GetFullPath($DeclarationDirectory)
    $forwarded = @($Arguments | Where-Object { $null -ne $_ })
    $plan = $null
    if ($Provider.Name -eq 'Script') {
        $plan = Get-ScriptActionPlan -Configuration $configuration -BasePath $base `
            -Arguments $forwarded
    }
    [pscustomobject]@{
        PSTypeName = 'WinSpec.ActionInvocation'; Provider = $Provider; Configuration = $configuration
        ForwardedArguments = $forwarded; DeclarationDirectory = $base; ScriptPlan = $plan
    }
}

function Invoke-WinSpecAction {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Invocation, [switch]$DryRun,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300, [scriptblock]$Progress)
    if ($Invocation.PSObject.TypeNames -notcontains 'WinSpec.ActionInvocation') { throw (New-WinSpecException InvalidActionInvocation 'Resolve the Action before invocation') }
    $Provider = $Invocation.Provider
    if ($Provider.Name -ne 'Script') {
        if ($DryRun -and 'preview' -notin @($Provider.Operations)) {
            return [pscustomobject]@{Status = 'Planned'; Provider = $Provider.Name; Opaque = $true }
        }
        $operation = if ($DryRun) { 'preview' } else { 'run' }
        return Invoke-ExternalProvider -Provider $Provider -Operation $operation -RequestInput @{
            configuration = $Invocation.Configuration; arguments = @($Invocation.ForwardedArguments)
            executionPolicy = @{timeoutSeconds = $TimeoutSeconds; workingDirectory = $Invocation.DeclarationDirectory }
        } -TimeoutSeconds $TimeoutSeconds -Progress $Progress
    }
    $plan = $Invocation.ScriptPlan
    if ($DryRun -and $plan.Interactive) { throw (New-WinSpecException InteractiveDryRun 'Interactive Scripts cannot be previewed') }
    if ($DryRun) { return $plan }
    $DeadlineTimer = [Diagnostics.Stopwatch]::StartNew()
    $temporary = $null
    if ($Invocation.Configuration.ContainsKey('File')) {
        $path = $plan.Source
        if (-not [IO.File]::Exists($path)) { throw (New-WinSpecException ScriptNotFound "'$path'") }
    }
    else {
        $temporary = Get-RemoteScript -Uri $plan.RequestedUri -Sha256 $plan.ExpectedSha256 `
            -TimeoutSeconds $TimeoutSeconds -Progress $Progress -DeadlineTimer $DeadlineTimer
        $path = $temporary.Path
    }
    $primaryError = $null
    try {
        $result = Invoke-PowerShellScript -Path $path -Arguments $plan.Arguments `
            -Interactive:$plan.Interactive -TimeoutSeconds $TimeoutSeconds -Progress $Progress `
            -DeadlineTimer $DeadlineTimer
        $result | Add-Member NoteProperty Source $plan.Source
        if ($temporary) {
            $result | Add-Member NoteProperty Integrity $temporary.Integrity
            $result | Add-Member NoteProperty RequestedUri $temporary.RequestedUri
            $result | Add-Member NoteProperty FinalUri $temporary.FinalUri
            $result | Add-Member NoteProperty ReceivedBytes $temporary.Size
            $result | Add-Member NoteProperty ReceivedSha256 $temporary.Digest
            $result | Add-Member NoteProperty DigestVerified `
                $temporary.DigestVerified
        }
        return $result
    }
    catch {
        $primaryError = $_
        throw
    }
    finally {
        if ($temporary -and [IO.File]::Exists($temporary.Path)) {
            try {
                [IO.File]::Delete($temporary.Path)
            }
            catch {
                if ($primaryError) {
                    $primaryError.Exception.Data['RemoteScriptCleanupError'] =
                    $_.Exception.Message
                }
                else {
                    throw
                }
            }
        }
    }
}

Export-ModuleMember -Function Resolve-WinSpecAction, Invoke-WinSpecAction, Invoke-PowerShellScript
