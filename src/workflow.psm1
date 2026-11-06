Import-Module (Join-Path $PSScriptRoot 'actions.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'state.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'spec.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'schema.psm1') -ErrorAction Stop

function Get-WorkflowStepKind {
    param([hashtable]$Step)
    return [string]@($Step.psbase.Keys)[0]
}

function Test-WorkflowPreflight {
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][hashtable]$Workflow,
        [string]$BasePath,
        [Parameter(Mandatory)][object[]]$Catalog,
        [switch]$DryRun,
        [switch]$MachineOutput,
        [int]$TimeoutSeconds,
        [scriptblock]$Progress
    )
    $spec = $Document.Spec
    # Admit interaction for the entire Workflow before any provider preview.
    if ($MachineOutput -or $DryRun) {
        foreach ($step in @($Workflow.Steps)) {
            if ((Get-WorkflowStepKind $step) -ne 'Run') { continue }
            $action = $spec.Actions[$step.Run]
            if ($action.Use -ieq 'Script' -and
                $action.ContainsKey('With') -and
                $action.With.ContainsKey('Interactive') -and
                $action.With.Interactive) {
                throw "InteractiveWorkflowOutput: action '$($step.Run)' cannot use JSON or DryRun"
            }
        }
    }
    $destinations = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $plans = @()
    $index = 0
    foreach ($step in @($Workflow.Steps)) {
        $kind = Get-WorkflowStepKind $step
        $value = $step[$kind]
        switch ($kind) {
            'Run' {
                $action = $spec.Actions[$value]
                $provider = @($Catalog | Where-Object {
                        $_.Kind -eq 'Action' -and $_.Name -ieq $action.Use
                    })[0]
                $actionBase = Get-WinSpecOriginDirectory $Document.Origins.Actions $value ([IO.Path]::GetDirectoryName($Document.Path))
                $call = Resolve-WinSpecAction -Definition $action -Provider $provider -DeclarationDirectory $actionBase
                if ($provider.Name -ieq 'Script') { $preview = $call.ScriptPlan }
                else { $preview = Invoke-WinSpecAction -Invocation $call -DryRun -TimeoutSeconds $TimeoutSeconds -Progress $Progress }
                if ($preview.Status -eq 'Failed') {
                    throw "ProviderPreviewFailed: '$value'"
                }
                $plans += [pscustomobject]@{
                    Index = $index
                    Kind = $kind
                    Name = $value
                    Invocation = $call
                    Preview = $preview
                }
            }
            'Apply' {
                $selected = Resolve-WinSpecStateProviders -Catalog $Catalog `
                    -Providers @($value.Providers) -Spec $spec -SpecScoped
                foreach ($provider in $selected) {
                    if ($provider.Execution -eq 'Protocol' -and
                        'apply' -notin @($provider.Operations)) {
                        throw "UnsupportedProviderOperation: '$($provider.Name)' lacks 'apply'"
                    }
                }
                $comparison = Compare-WinSpecState -Spec $spec `
                    -Catalog $Catalog -Providers @($selected.Name) `
                    -TimeoutSeconds $TimeoutSeconds -Progress $Progress `
                    -Origins $Document.Origins.State -BasePath ([IO.Path]::GetDirectoryName($Document.Path))
                if ($comparison.Status -eq 'Failed') { throw 'ProviderFailed: State preflight failed' }
                if (-not $DryRun -and $comparison.ApplyBlockers.Count) {
                    $blocker = $comparison.ApplyBlockers[0]
                    throw "$($blocker.code): $($blocker.resource). $($blocker.message)"
                }
                $plans += [pscustomobject]@{
                    Index = $index
                    Kind = $kind
                    Providers = @($value.Providers)
                    Preview = $comparison
                }
            }
            'Capture' {
                try {
                    $outputPath = Resolve-WinSpecOutputPath -Path $value.Output -BasePath $BasePath `
                        -Force:([bool]$value.Force) -SourcePaths $Document.SourcePaths
                }
                catch {
                    if ($_.Exception.Message.StartsWith('OutputOverwritesInput:')) {
                        throw ($_.Exception.Message -replace '^OutputOverwritesInput:', 'CaptureOverwritesInput:')
                    }
                    throw
                }
                if (-not $destinations.Add($outputPath) -and -not $value.Force) {
                    throw "OutputExists: an earlier Capture publishes '$outputPath'"
                }
                $null = Resolve-WinSpecStateProviders -Catalog $Catalog `
                    -Providers @($value.Providers) -Spec $spec -SpecScoped
                $plans += [pscustomobject]@{
                    Index = $index
                    Kind = $kind
                    Providers = @($value.Providers)
                    OutputPath = $outputPath
                    Force = [bool]$value.Force
                    Preview = [pscustomobject]@{
                        Status = 'Planned'
                        Path = $outputPath
                        Publishes = $false
                    }
                }
            }
        }
        $index++
    }
    if ($Workflow.ContainsKey('Checkpoint') -and $Workflow.Checkpoint -and
        -not $DryRun) {
        Import-Module (Join-Path $PSScriptRoot 'checkpoint.psm1') -Force
        $capability = Test-CheckpointCapability
        if (-not $capability.CanCreateCheckpoint) {
            throw 'CheckpointUnavailable: system restore and administrator privileges are required'
        }
    }
    return @($plans)
}

function Invoke-WinSpecWorkflow {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Document,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object[]]$Catalog,
        [switch]$DryRun,
        [switch]$MachineOutput,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 300,
        [scriptblock]$Progress
    )
    $spec = $Document.Spec
    if (-not $spec.ContainsKey('Workflows') -or
        -not $spec.Workflows.ContainsKey($Name)) {
        throw "UnknownWorkflow: '$Name'"
    }
    $workflow = $spec.Workflows[$Name]
    $basePath = Get-WinSpecOriginDirectory $Document.Origins.Workflows $Name ([IO.Path]::GetDirectoryName($Document.Path))
    $plans = Test-WorkflowPreflight -Document $Document -Workflow $workflow `
        -Catalog $Catalog -BasePath $basePath -DryRun:$DryRun -MachineOutput:$MachineOutput `
        -TimeoutSeconds $TimeoutSeconds -Progress $Progress
    $receipts = @()
    $failed = $false
    $checkpointCreated = $false
    foreach ($plan in $plans) {
        if ($failed) {
            $receipts += [pscustomobject]@{
                Index = $plan.Index
                Kind = $plan.Kind
                Name = $plan.Name
                Status = 'Skipped'
            }
            continue
        }
        if ($DryRun) {
            $plannedStatus = if ($plan.Kind -eq 'Apply' -and
                $plan.Preview.Status -eq 'Unchanged') {
                'Unchanged'
            }
            else {
                'Planned'
            }
            $receipts += [pscustomobject]@{
                Index = $plan.Index
                Kind = $plan.Kind
                Name = $plan.Name
                Status = $plannedStatus
                Result = $plan.Preview
            }
            continue
        }
        try {
            if ($workflow.Checkpoint -and -not $checkpointCreated) {
                $checkpoint = New-Checkpoint -Name "WinSpec-$Name"
                if (-not $checkpoint.Success) {
                    throw "CheckpointFailed: $($checkpoint.Reason)"
                }
                $checkpointCreated = $true
            }
            switch ($plan.Kind) {
                'Run' {
                    $value = Invoke-WinSpecAction -Invocation $plan.Invocation `
                        -TimeoutSeconds $TimeoutSeconds -Progress $Progress
                }
                'Apply' {
                    $value = Invoke-WinSpecStateApply -Spec $spec `
                        -Catalog $Catalog -Providers $plan.Providers `
                        -TimeoutSeconds $TimeoutSeconds -Progress $Progress `
                        -Origins $Document.Origins.State -BasePath ([IO.Path]::GetDirectoryName($Document.Path))
                }
                'Capture' {
                    $captured = Get-WinSpecObservedState -Catalog $Catalog `
                        -Spec $spec -Providers $plan.Providers `
                        -TimeoutSeconds $TimeoutSeconds -Progress $Progress `
                        -Origins $Document.Origins.State -BasePath ([IO.Path]::GetDirectoryName($Document.Path))
                    if ($captured.Status -eq 'Failed') { throw 'ProviderFailed: State capture failed' }
                    $snapshot = $captured.Output.Values
                    $snapshot.SchemaVersion = 2
                    $validation = Test-WinSpecSchema -Spec $snapshot -ProviderCatalog $Catalog
                    if (-not $validation.Valid) { throw ('InvalidCapturedState: ' + ($validation.Errors -join '; ')) }
                    Save-Configuration -Config $snapshot `
                        -Path $plan.OutputPath -Force:$plan.Force -SourcePaths $Document.SourcePaths | Out-Null
                    $value = [pscustomobject]@{
                        Status = 'Succeeded'
                        Path = $plan.OutputPath
                        Diagnostics = @($captured.Diagnostics)
                    }
                }
            }
            $status = if ($value.Status) { $value.Status } else { 'Succeeded' }
            if ($status -in @('Failed', 'Error')) { $failed = $true }
            $receipts += [pscustomobject]@{
                Index = $plan.Index
                Kind = $plan.Kind
                Name = $plan.Name
                Status = $status
                Result = $value
            }
        }
        catch {
            $failed = $true
            $code = $_.Exception.Data['WinSpecCode']
            if (-not $code) { $code = ($_.Exception.Message -split ':')[0] }
            $diagnostics = @([pscustomobject]@{ Code = $code; Message = $_.Exception.Message })
            foreach ($key in @('ProcessCleanupError', 'TemporaryCleanupError', 'RemoteScriptCleanupError', 'DownloadCleanupError')) {
                if ($_.Exception.Data.Contains($key)) { $diagnostics += [pscustomobject]@{ Code = $key; Message = [string]$_.Exception.Data[$key] } }
            }
            $receipts += [pscustomobject]@{
                Index = $plan.Index
                Kind = $plan.Kind
                Name = $plan.Name
                Status = 'Failed'
                Diagnostics = $diagnostics
            }
        }
    }
    return [pscustomobject]@{
        Status = if ($failed) { 'Failed' } elseif ($DryRun) { 'Planned' } else { 'Succeeded' }
        Name = $Name
        CheckpointCreated = $checkpointCreated
        Steps = @($receipts)
    }
}

Export-ModuleMember -Function 'Invoke-WinSpecWorkflow'
