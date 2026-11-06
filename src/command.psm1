Import-Module (Join-Path $PSScriptRoot 'cli.psm1') -ErrorAction Stop

function Assert-Specification {
    param([hashtable]$Spec, [object[]]$Catalog)
    $validation = Test-WinSpecSchema -Spec $Spec -ProviderCatalog $Catalog
    if (-not $validation.Valid) {
        throw 'InvalidSpecification: ' + ($validation.Errors -join '; ')
    }
    return $validation
}

function Get-ProviderValidationSubjects {
    param([hashtable]$Spec, [object[]]$Catalog)

    $subjects = @()
    foreach ($provider in @($Catalog | Where-Object {
                $_.Execution -eq 'Protocol' -and $_.Kind -eq 'State'
            })) {
        if ($Spec.ContainsKey($provider.Name)) {
            $subjects += [pscustomobject][ordered]@{
                path = [string]$provider.Name
                provider = [string]$provider.Name
                status = 'NotRun'
            }
        }
    }
    if ($Spec.ContainsKey('Actions') -and $Spec.Actions -is [hashtable]) {
        foreach ($name in @($Spec.Actions.psbase.Keys | Sort-Object)) {
            $action = $Spec.Actions[$name]
            if ($action -isnot [hashtable] -or
                $action.Use -isnot [string]) {
                continue
            }
            $provider = @($Catalog | Where-Object {
                    $_.Execution -eq 'Protocol' -and
                    $_.Kind -eq 'Action' -and $_.Name -ieq $action.Use
                })[0]
            if ($provider) {
                $subjects += [pscustomobject][ordered]@{
                    path = "Actions.$name"
                    provider = [string]$provider.Name
                    status = 'NotRun'
                }
            }
        }
    }
    return @($subjects | Sort-Object path)
}

function Get-CommandFailureExitCode {
    param([string]$Code)

    if ($Code -match 'Timeout|Cancel') { return 4 }
    if ($Code -match 'ProviderFailed|ProcessFailed|ScriptStart|Checkpoint|Rollback|OutputExists|OutputIdentityUnavailable|RequiresAdministrator|ServiceNotFound|AuthorizationRequired|AuthorizationVerificationFailed|UnsupportedAuthorizationScope') {
        return 3
    }
    return 2
}

function Get-StateFailureExitCode {
    param([object[]]$Diagnostics)
    if (@($Diagnostics | Where-Object code -Match 'Timeout|Cancel').Count) { return 4 }
    return 3
}

function Invoke-WinSpecCommand {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Invocation, [scriptblock]$Progress,
        [scriptblock]$ConfirmAuthorization)
    foreach ($key in $Invocation.Keys) { Set-Variable -Name $key -Value $Invocation[$key] }
    $root = $PSScriptRoot
    Import-Module (Join-Path $root 'spec.psm1') -ErrorAction Stop
    Import-Module (Join-Path $root 'schema.psm1') -ErrorAction Stop
    Import-Module (Join-Path $root 'provider-runtime.psm1') -ErrorAction Stop
    $humanProgress = $Progress
    $humanContext = @{
        Target = $Target; RunSelection = $RunSelection; TimeoutSeconds = $TimeoutSeconds
        ExplicitProviders = ($Providers.Count -gt 0); Force = $Force; Checkpoint = $Checkpoint
        Providers = @($Providers); ProviderPath = @($ProviderPath)
    }
    $exitCode = 0
    $comparison = $null
    try {
        $ProviderPath = @($ProviderPath | ForEach-Object { Resolve-WinSpecPath $_ $BaseDirectory })
        $catalog = if ($RunSelection -in @('File', 'Uri') -or $Command -eq 'merge') { @() }
        else { @(Get-ProviderCatalog -ProviderPath $ProviderPath) }
        $document = $null
        $spec = $null
        $againstDocument = $null
        $stateContext = @{ BasePath = $BaseDirectory; Origins = @{} }
        if ($SpecPath) {
            $document = Get-SpecDocument -Path $SpecPath -BasePath $BaseDirectory
            $spec = $document.Spec
            $humanContext.Spec = $document.Path
            $stateContext = @{ BasePath = [IO.Path]::GetDirectoryName($document.Path); Origins = $document.Origins.State }
            if ($Command -notin @('validate', 'merge')) { $null = Assert-Specification $spec $catalog }
        }
        if ($Against) {
            $againstDocument = Get-SpecDocument -Path $Against -BasePath $BaseDirectory
            $humanContext.Against = $againstDocument.Path
            if ($Command -eq 'diff') { $null = Assert-Specification $againstDocument.Spec $catalog }
        }
        switch ($Command) {
            'providers' {
                $items = @($catalog | Select-Object Name, Kind, ProtocolVersion,
                    Operations, EntryPointType, Origin)
                $result = New-WinSpecResult $Command 'Succeeded' @{ providers = $items }
            }
            'actions' {
                $items = @()
                if ($document.Spec.ContainsKey('Actions')) {
                    foreach ($name in @($document.Spec.Actions.psbase.Keys | Sort-Object)) {
                        $action = $document.Spec.Actions[$name]
                        $selected = @($catalog | Where-Object {
                                $_.Kind -eq 'Action' -and
                                $_.Name -ieq $action.Use
                            })[0]
                        $items += [pscustomobject][ordered]@{
                            name = [string]$name
                            provider = [string]$selected.Name
                            origin = [string]$selected.Origin
                            declarationFile = $document.Origins.Actions[$name]
                            operations = @($selected.Operations)
                        }
                    }
                }
                $humanContext.NextAction = @($items | Select-Object -First 1).name
                $result = New-WinSpecResult $Command 'Succeeded' @{ actions = @($items) }
            }
            'validate' {
                $validation = Test-WinSpecSchema -Spec $spec `
                    -ProviderCatalog $catalog
                $diagnostics = @()
                foreach ($message in $validation.Errors) {
                    $diagnostics += @{
                        severity = 'error'
                        code = ($message -split ':')[0]
                        message = $message
                    }
                }
                foreach ($message in $validation.Warnings) {
                    $diagnostics += @{
                        severity = 'warning'
                        code = ($message -split ':')[0]
                        message = $message
                    }
                }
                $subjects = @(Get-ProviderValidationSubjects $spec $catalog)
                $valid = [bool]$validation.Valid
                $providerExitCode = 0
                if ($PreviewActions -and $validation.Valid) {
                    Import-Module (Join-Path $root 'actions.psm1') -ErrorAction Stop
                    foreach ($subject in @($subjects | Where-Object {
                                $_.path.StartsWith('Actions.')
                            })) {
                        $name = $subject.path.Substring('Actions.'.Length)
                        $action = $spec.Actions[$name]
                        $selected = @($catalog | Where-Object {
                                $_.Kind -eq 'Action' -and
                                $_.Name -ieq $action.Use
                            })[0]
                        if ('preview' -notin @($selected.Operations)) {
                            $subject.status = 'Unavailable'
                            continue
                        }
                        try {
                            $preview = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Definition $action -Provider $selected -DeclarationDirectory (Get-WinSpecOriginDirectory $document.Origins.Actions $name $stateContext.BasePath)) -DryRun -TimeoutSeconds $TimeoutSeconds -Progress $humanProgress
                        }
                        catch {
                            $subject.status = 'Unavailable'
                            $message = $_.Exception.Message
                            $code = ($message -split ':')[0]
                            $diagnostics += @{
                                severity = 'error'
                                code = $code
                                message = $message
                                subject = $subject.path
                            }
                            $valid = $false
                            $providerExitCode = Get-CommandFailureExitCode $code
                            break
                        }
                        if ($preview.Status -eq 'Failed') {
                            $subject.status = 'Invalid'
                            $valid = $false
                            $previewDiagnostics = @($preview.Diagnostics)
                            if ($previewDiagnostics.Count -eq 0) {
                                $previewDiagnostics = @([pscustomobject]@{
                                        code = 'ProviderValidationFailed'
                                        message = "Action '$name' was rejected by '$($selected.Name)'"
                                    })
                            }
                            foreach ($item in $previewDiagnostics) {
                                $diagnostics += @{
                                    severity = 'error'
                                    code = [string]$item.code
                                    message = [string]$item.message
                                    subject = $subject.path
                                }
                            }
                        }
                        else {
                            $subject.status = 'Valid'
                        }
                    }
                }
                $results = @{
                    valid = $valid
                    validation = [ordered]@{
                        mode = if ($PreviewActions) {
                            'ActionPreview'
                        }
                        else {
                            'Structural'
                        }
                        subjects = @($subjects)
                    }
                }
                if ($providerExitCode -gt 0) {
                    $result = New-WinSpecResult $Command 'Failed' $results $diagnostics
                    $exitCode = $providerExitCode
                }
                elseif ($valid) {
                    if (-not $Json -and $spec.Actions) {
                        $humanContext.NextAction = $spec.Actions.psbase.Keys | Where-Object {
                            $action = $spec.Actions[$_]
                            $action.Use -ieq 'Script' -and $action.With.File -and -not $action.With.Interactive
                        } | Sort-Object | Select-Object -First 1
                    }
                    $result = New-WinSpecResult $Command 'Succeeded' $results $diagnostics
                }
                else {
                    $result = New-WinSpecResult $Command 'Failed' $results $diagnostics
                    $exitCode = 2
                }
            }
            'capture' {
                $sources = if ($document) { $document.SourcePaths } else { @() }
                $path = Resolve-WinSpecOutputPath -Path $Output -BasePath $BaseDirectory -Force:$Force -SourcePaths $sources
                Import-Module (Join-Path $root 'state.psm1') -ErrorAction Stop
                $parameters = @{ Catalog = $catalog; Providers = $Providers; TimeoutSeconds = $TimeoutSeconds; Progress = $humanProgress }
                if ($document) { $parameters.Spec = $spec }
                $observed = Get-WinSpecObservedState @parameters @stateContext
                if ($observed.Status -eq 'Failed') {
                    $exitCode = Get-StateFailureExitCode $observed.Diagnostics
                    $result = New-WinSpecResult $Command Failed @{ state = $observed.Output.Values } $observed.Diagnostics
                    break
                }
                $state = $observed.Output.Values
                $state.SchemaVersion = 2
                $validation = Test-WinSpecSchema -Spec $state -ProviderCatalog $catalog
                if (-not $validation.Valid) {
                    $exitCode = 3
                    $result = New-WinSpecResult $Command Failed @{} @(@{code = 'InvalidCapturedState'; message = ($validation.Errors -join '; '); severity = 'error' })
                    break
                }
                Save-Configuration -Config $state -Path $path -Force:$Force -SourcePaths $sources | Out-Null
                $result = New-WinSpecResult $Command Succeeded @{
                    path = $path; providers = @($state.psbase.Keys | Where-Object { $_ -ne 'SchemaVersion' })
                } $observed.Diagnostics
            }
            'status' {
                Import-Module (Join-Path $root 'state.psm1') -ErrorAction Stop
                $parameters = @{ Catalog = $catalog; Providers = $Providers; TimeoutSeconds = $TimeoutSeconds; Progress = $humanProgress }
                if ($document) { $parameters.Spec = $spec }
                $observed = Get-WinSpecObservedState @parameters @stateContext
                if ($observed.Status -eq 'Failed') { $exitCode = Get-StateFailureExitCode $observed.Diagnostics }
                $result = New-WinSpecResult $Command $observed.Status @{ state = $observed.Output.Values } $observed.Diagnostics
            }
            'diff' {
                Import-Module (Join-Path $root 'state.psm1') -ErrorAction Stop
                $againstContext = @{}
                $againstValue = $null
                if ($againstDocument) {
                    $againstValue = $againstDocument.Spec
                    $againstContext = @{ AgainstOrigins = $againstDocument.Origins.State; AgainstBasePath = [IO.Path]::GetDirectoryName($againstDocument.Path) }
                }
                $comparison = Compare-WinSpecState -Spec $spec -Catalog $catalog `
                    -Against $againstValue -Providers $Providers -TimeoutSeconds $TimeoutSeconds `
                    -Progress $humanProgress @stateContext @againstContext
                $result = New-WinSpecResult $Command $comparison.Status $comparison
                if ($comparison.Status -eq 'Different') { $exitCode = 1 }
                elseif ($comparison.Status -eq 'Failed') { $exitCode = Get-StateFailureExitCode $comparison.Diagnostics; $result.diagnostics = @($comparison.Diagnostics) }
            }
            'apply' {
                Import-Module (Join-Path $root 'state.psm1') -ErrorAction Stop
                $comparison = Compare-WinSpecState -Spec $spec -Catalog $catalog `
                    -Providers $Providers -TimeoutSeconds $TimeoutSeconds -Progress $humanProgress @stateContext
                if ($comparison.Status -eq 'Failed') {
                    $exitCode = Get-StateFailureExitCode $comparison.Diagnostics
                    $result = New-WinSpecResult $Command Failed @{ comparison = $comparison } $comparison.Diagnostics
                    break
                }
                if ($DryRun -or $comparison.Status -eq 'Unchanged') {
                    $unchanged = $comparison.Status -eq 'Unchanged'
                    $status = if ($unchanged) { 'Unchanged' } else { 'Planned' }
                    $planResults = @{ comparison = $comparison; providers = @() }
                    if ($DryRun -and $Checkpoint) {
                        $checkpointStatus = if ($unchanged) { 'NotNeeded' } else { 'NotChecked' }
                        $planResults.checkpoint = @{ requested = $true; status = $checkpointStatus }
                    }
                    $result = New-WinSpecResult $Command $status $planResults
                    break
                }
                $blockers = @($comparison.ApplyBlockers | Where-Object { $null -ne $_ })
                if (@($blockers | Where-Object code -NE RequiresAdministrator).Count) {
                    $exitCode = 3
                    $result = New-WinSpecResult $Command Failed @{ comparison = $comparison } $blockers
                    break
                }
                if ($blockers.Count -and $Checkpoint) {
                    throw 'CheckpointUnavailable: This authorization covers a service setting only'
                }
                $checkpointValue = $null
                if ($Checkpoint) {
                    Import-Module (Join-Path $root 'checkpoint.psm1') -ErrorAction Stop
                    $capability = Test-CheckpointCapability
                    if (-not $capability.CanCreateCheckpoint) {
                        throw 'CheckpointUnavailable: system restore and administrator privileges are required'
                    }
                    $checkpointValue = New-Checkpoint
                    if (-not $checkpointValue.Success) {
                        throw "CheckpointFailed: $($checkpointValue.Reason)"
                    }
                }
                $applyParameters = @{ Spec = $spec; Catalog = $catalog; Providers = $Providers; TimeoutSeconds = $TimeoutSeconds; Progress = $humanProgress }
                if ($blockers.Count) {
                    Import-Module (Join-Path $root 'authorized-apply.psm1') -ErrorAction Stop
                    $applied = Invoke-WinSpecAuthorizedApply @applyParameters @stateContext `
                        -ConfirmAuthorization $ConfirmAuthorization
                }
                else { $applied = Invoke-WinSpecStateApply @applyParameters @stateContext }
                if ($applied.Status -eq 'Failed') {
                    $exitCode = 3
                    foreach ($providerResult in $applied.Providers) {
                        if (@($providerResult.Diagnostics | Where-Object code -Match 'Timeout|Cancel').Count) { $exitCode = 4 }
                    }
                }
                $result = New-WinSpecResult $Command $applied.Status @{
                    comparison = $comparison
                    checkpoint = $checkpointValue
                    providers = $applied.Providers
                }
            }
            'run' {

                Import-Module (Join-Path $root 'actions.psm1') -ErrorAction Stop
                $forwarded = @($RemainingArguments)
                if ($RunSelection -eq 'Provider') {
                    $matches = @($catalog | Where-Object Name -ieq $Provider)
                    if ($matches.Count -ne 1) {
                        throw "UnknownProvider: '$Provider'"
                    }
                    $selected = $matches[0]
                    if ($selected.Kind -ne 'Action') {
                        throw "WrongProviderKind: '$Provider' is not an Action provider"
                    }
                    if ($selected.Name -ieq 'Script') {
                        throw 'InvalidSelection: direct Script execution requires a path or URI'
                    }
                    $humanContext.ActionProvider = $selected.Name
                    $action = @{ Use = $selected.Name; With = @{} }
                    $runValue = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Definition $action -Provider $selected -DeclarationDirectory $BaseDirectory -Arguments $forwarded) -DryRun:$DryRun -TimeoutSeconds $TimeoutSeconds -Progress $humanProgress
                    if ($runValue.Status -eq 'Failed') { $exitCode = 3 }
                    $result = New-WinSpecResult $Command $runValue.Status @{
                        actions = @([pscustomobject][ordered]@{
                                provider = [string]$selected.Name
                                result = $runValue
                            })
                    }
                }
                elseif ($RunSelection -in @('File', 'Uri')) {
                    $with = if ($RunSelection -eq 'Uri') { @{ Uri = $ScriptUri } }
                    else { @{ File = $ScriptFile } }
                    if ($Sha256) { $with.Sha256 = $Sha256 }
                    if ($Interactive) { $with.Interactive = $true }
                    $humanContext.ActionProvider = 'Script'
                    $humanContext.Source = if ($ScriptFile) { $with.File } else { $ScriptUri }
                    $scriptProvider = [pscustomobject]@{ Name = 'Script'; Kind = 'Action'; Execution = 'Core'; Operations = @('run', 'preview') }
                    $call = Resolve-WinSpecAction -Provider $scriptProvider -Definition @{ Use = 'Script'; With = $with } `
                        -DeclarationDirectory $BaseDirectory -Arguments $forwarded
                    $humanContext.Source = $call.ScriptPlan.Source
                    $runResult = Invoke-WinSpecAction -Invocation $call -DryRun:$DryRun -TimeoutSeconds $TimeoutSeconds -Progress $humanProgress
                    if ($runResult.Status -eq 'Failed') { $exitCode = 3 }
                    $result = New-WinSpecResult $Command $runResult.Status @{ actions = @($runResult) }
                }
                else {
                    if (-not $spec.ContainsKey('Actions') -or
                        -not $spec.Actions.ContainsKey($Target)) {
                        throw "UnknownAction: '$Target'"
                    }
                    $action = $spec.Actions[$Target]
                    $actionBase = Get-WinSpecOriginDirectory $document.Origins.Actions $Target $stateContext.BasePath
                    $humanContext.ActionName = $Target
                    $humanContext.ActionProvider = $action.Use
                    if ($action.Use -ieq 'Script') {
                        if ($action.With.Uri) { $humanContext.Source = $action.With.Uri }
                        elseif ($action.With.File) { $humanContext.Source = $action.With.File }
                    }
                    $provider = @($catalog | Where-Object {
                            $_.Kind -eq 'Action' -and $_.Name -ieq $action.Use
                        })[0]
                    $configuredInteractive = $action.Use -ieq 'Script' -and
                    $action.ContainsKey('With') -and
                    $action.With.ContainsKey('Interactive') -and
                    $action.With.Interactive
                    if ($configuredInteractive -and ($Json -or $DryRun)) {
                        throw 'InteractiveOutputConflict: interactive Actions cannot use -Json or -DryRun'
                    }
                    $call = Resolve-WinSpecAction -Definition $action -Provider $provider -DeclarationDirectory $actionBase -Arguments $forwarded
                    if ($call.ScriptPlan) { $humanContext.Source = $call.ScriptPlan.Source }
                    $runValue = Invoke-WinSpecAction -Invocation $call -DryRun:$DryRun -TimeoutSeconds $TimeoutSeconds -Progress $humanProgress
                    if ($runValue.Status -eq 'Failed') { $exitCode = 3 }
                    $result = New-WinSpecResult $Command $runValue.Status @{
                        actions = @([pscustomobject]@{
                                name = $Target
                                result = $runValue
                            })
                    }
                }
            }
            'workflow' {

                if ($document.Spec.Workflows -and $document.Spec.Workflows.ContainsKey($Target)) {
                    $humanContext.Steps = @($document.Spec.Workflows[$Target].Steps | ForEach-Object {
                            $step = $_
                            $kind = [string]@($_.psbase.Keys)[0]
                            $identity = switch ($kind) {
                                'Run' { [string]$step.Run }
                                'Apply' { @($step.Apply.Providers) -join ', ' }
                                'Capture' { [string]$step.Capture.Output }
                            }
                            [pscustomobject]@{ Identity = $identity }
                        })
                }
                Import-Module (Join-Path $root 'workflow.psm1') -ErrorAction Stop
                $workflowValue = Invoke-WinSpecWorkflow -Document $document `
                    -Name $Target -Catalog $catalog -DryRun:$DryRun `
                    -MachineOutput:$Json `
                    -TimeoutSeconds $TimeoutSeconds -Progress $humanProgress
                if ($workflowValue.Status -eq 'Failed') {
                    $exitCode = Get-StateFailureExitCode @($workflowValue.Steps.Diagnostics)
                }
                $result = New-WinSpecResult $Command $workflowValue.Status $workflowValue
            }
            'merge' {
                $humanContext.Base = $document.Path
                $humanContext.Incoming = $againstDocument.Path
                $sources = @($document.SourcePaths) + @($againstDocument.SourcePaths)
                $outputPath = if ($Output) { Resolve-WinSpecOutputPath $Output -BasePath $BaseDirectory -Force:$Force -SourcePaths $sources } else { $null }
                $humanContext.Output = $outputPath
                Import-Module (Join-Path $root 'merge.psm1') -ErrorAction Stop
                $merged = Merge-Configuration -Base $spec -Incoming $againstDocument.Spec -Output $outputPath `
                    -Strategy $Strategy -Force:$Force -SourcePaths $sources
                if (-not $merged.Success) { $exitCode = 2 }
                $result = New-WinSpecResult $Command $(if ($merged.Success) { 'Succeeded' } else { 'Failed' }) $merged
            }
            'rollback' {

                Import-Module (Join-Path $root 'checkpoint.psm1') -ErrorAction Stop
                if ($DryRun) {
                    $result = New-WinSpecResult $Command 'Planned' @{
                        last = [bool]$Last
                        sequenceNumber = $SequenceNumber
                    }
                }
                else {
                    $value = Invoke-Rollback -Last:$Last `
                        -SequenceNumber $SequenceNumber
                    if (-not $value.Success) {
                        throw "RollbackFailed: $($value.Reason)"
                    }
                    $result = New-WinSpecResult $Command 'Succeeded' @{ rollback = $value }
                }
            }
        }
    }
    catch {
        $message = $_.Exception.Message
        $code = ($message -split ':')[0]
        foreach ($key in @('ProcessCleanupError', 'TemporaryCleanupError', 'RemoteScriptCleanupError', 'DownloadCleanupError')) {
            if ($_.Exception.Data.Contains($key)) { $humanContext.CleanupFailed = $true }
        }
        $exitCode = Get-CommandFailureExitCode $code
        $diagnostics = @(@{
                severity = 'error'
                code = $code
                message = $message
            })
        foreach ($key in @('ProcessCleanupError', 'TemporaryCleanupError', 'RemoteScriptCleanupError', 'DownloadCleanupError')) {
            if ($_.Exception.Data.Contains($key)) { $diagnostics += @{ severity = 'error'; code = $key; message = [string]$_.Exception.Data[$key] } }
        }
        $failureResults = if ($Command -eq 'apply' -and $comparison) { @{ comparison = $comparison } } else { @{} }
        $result = New-WinSpecResult $Command 'Failed' $failureResults $diagnostics
    }
    return [pscustomobject]@{ Result = $result; ExitCode = $exitCode; Context = $humanContext }
}

Export-ModuleMember -Function 'Invoke-WinSpecCommand'
