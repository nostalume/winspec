BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    $root = Join-Path $PSScriptRoot '../src'
    Import-Module (Join-Path $root 'authorized-apply.psm1')
    Import-Module (Join-Path $root 'providers/registry.psm1')
    Import-Module (Join-Path $root 'providers/service.psm1')
    Import-Module (Join-Path $root 'providers/feature.psm1')
    Import-Module (Join-Path $root 'state-result.psm1')
    Import-Module (Join-Path $root 'checkpoint.psm1')
    InModuleScope feature {
        function script:Get-WindowsOptionalFeature { [CmdletBinding()]param([switch]$Online, [string]$FeatureName) throw 'Feature read must be mocked' }
    }
}

Describe 'single-command authorization' -Tag Unit {
    BeforeAll {
        Mock Test-IsAdmin -ModuleName state { $false }
        Mock Test-IsAdmin -ModuleName feature { $script:FeatureReadable }
        Mock Get-WindowsOptionalFeature -ModuleName feature {
            $FeatureName | Should -Be TelnetClient
            [pscustomobject]@{ FeatureName = 'TelnetClient'; State = 'Disabled' }
        }
        Mock Get-AuthenticodeSignature -ModuleName authorized-apply {
            $status = if ($script:NativeOutcome -eq 'Untrusted') { 'HashMismatch' } else { 'Valid' }
            @{ Status = $status; SignerCertificate = @{ Subject = 'CN=Microsoft Windows, O=Microsoft Corporation' } }
        }
        Mock Get-Service -ModuleName service {
            [pscustomobject]@{ Name = 'WSearch'; Status = 'Stopped'; StartType = $script:MachineStartup }
        }
        Mock Get-ItemProperty -ModuleName registry { [pscustomobject]@{ MenuShowDelay = $script:Hives.Caller } }
        Mock Test-Path -ModuleName registry { $true }
        Mock Set-ItemProperty -ModuleName registry {
            $PID | Should -Be $script:ParentProcess
            $script:MachineStartup | Should -Be Manual
            $script:Hives.Caller = $Value
            $script:CallerWrites++
        }
        Mock Start-AuthorizedNativeProcess -ModuleName authorized-apply {
            if ($script:NativeOutcome -eq 'Cancelled') {
                throw [Management.Automation.MethodInvocationException]::new('Controlled launch error', [ComponentModel.Win32Exception]::new(1223))
            }
            if ($script:NativeOutcome -eq 'Applied') { $script:MachineStartup = 'Manual' }
            $process = [pscustomobject]@{ ExitCode = 0 }
            $process | Add-Member ScriptMethod WaitForExit { param($Timeout) $true }
            $process | Add-Member ScriptMethod Dispose { }
            return $process
        }
    }

    BeforeEach {
        $script:MachineStartup = 'Automatic'
        $script:Hives = @{ Caller = '400'; OtherAdministrator = '800' }
        $script:FeatureReadable = $false
        $script:NativeOutcome = 'Unused'
        $script:ParentProcess = $PID
        $script:CallerWrites = 0
        $script:SpecPath = Join-Path $TestDrive 'machine.json'
        [IO.File]::WriteAllText($script:SpecPath, '{"SchemaVersion":2,"Registry":{"Desktop":{"MenuShowDelay":"200"}},"Service":{"WSearch":{"Startup":"manual"}}}')
    }

    It 'preserves state through <Case>' -ForEach @(
        @{ Case = 'another administrator approves'; Consent = $true; Native = 'Applied'; Code = ''; Exit = 0 }
        @{ Case = 'terminal declines'; Consent = $false; Native = 'Unused'; Code = 'AuthorizationCancelled'; Exit = 4 }
        @{ Case = 'Windows cancels'; Consent = $true; Native = 'Cancelled'; Code = 'AuthorizationCancelled'; Exit = 4 }
        @{ Case = 'native success without convergence'; Consent = $true; Native = 'Unchanged'; Code = 'AuthorizationVerificationFailed'; Exit = 3 }
        @{ Case = 'system binary signature is invalid'; Consent = $true; Native = 'Untrusted'; Code = 'AuthorizationProcessFailed'; Exit = 3 }
    ) {
        $script:NativeOutcome = $Native
        $script:Consent = $Consent
        $invocation = Read-WinSpecInvocation @('apply', '-Spec', $script:SpecPath)
        $invocation.Result | Should -BeNullOrEmpty
        $outcome = Invoke-WinSpecCommand $invocation.Values -ConfirmAuthorization {
            param($Name, $Startup)
            $PID | Should -Be $script:ParentProcess
            $script:CallerWrites | Should -Be 0
            $Name | Should -Be WSearch
            $Startup | Should -Be manual
            return $script:Consent
        }
        $outcome.ExitCode | Should -Be $Exit
        $script:Hives.OtherAdministrator | Should -Be '800'
        if ($Exit -eq 0) {
            $outcome.Result.status | Should -Be Succeeded
            $script:MachineStartup | Should -Be Manual
            $script:Hives.Caller | Should -Be '200'
            $script:CallerWrites | Should -Be 1
            $repeat = Invoke-WinSpecCommand $invocation.Values -ConfirmAuthorization { throw 'Unexpected second authorization' }
            $repeat.Result.status | Should -Be Unchanged
            $script:CallerWrites | Should -Be 1
        }
        else {
            $outcome.Result.diagnostics[0].code | Should -Be $Code
            $outcome.Result.results.comparison.Status | Should -Be Different
            $script:MachineStartup | Should -Be Automatic
            $script:Hives.Caller | Should -Be '400'
            $script:CallerWrites | Should -Be 0
        }
        $launches = [int]($Consent -and $Native -ne 'Untrusted')
        Should -Invoke Start-AuthorizedNativeProcess -ModuleName authorized-apply -Times $launches -Exactly
        if ($launches) {
            Should -Invoke Start-AuthorizedNativeProcess -ModuleName authorized-apply -Times 1 -Exactly -ParameterFilter {
                $StartInfo.FileName -eq (Join-Path ([Environment]::SystemDirectory) 'sc.exe') -and
                $StartInfo.WorkingDirectory -eq [Environment]::SystemDirectory -and $StartInfo.Verb -eq 'runas' -and
                $StartInfo.UseShellExecute -and $StartInfo.Arguments -ceq 'config WSearch start= demand'
            }
        }
    }

    It 'shares the Service blocker across preview and apply before effects' {
        Mock Test-CheckpointCapability -ModuleName command { @{ CanCreateCheckpoint = $true } }
        Mock New-Checkpoint -ModuleName command { throw 'Unexpected checkpoint' }
        $diff = Invoke-TestCommand @('diff', '-Spec', $script:SpecPath)
        $diff.ExitCode | Should -Be 1
        $diff.Result.results.Source | Should -Be Live
        $diff.Result.results.ApplyBlockers.resource | Should -Be Service.WSearch.Startup
        $preview = Invoke-TestCommand @('apply', '-Spec', $script:SpecPath, '-Checkpoint', '-DryRun', '-Json')
        $preview.Result.status | Should -Be Planned
        $preview.Result.results.comparison.ApplyBlockers.code | Should -Be RequiresAdministrator
        $preview.Result.results.checkpoint.requested | Should -BeTrue
        $preview.Result.results.checkpoint.status | Should -Be NotChecked
        $machine = Invoke-TestCommand @('apply', '-Spec', $script:SpecPath, '-Json')
        $machine.ExitCode | Should -Be 3
        $machine.Result.diagnostics[0].code | Should -Be AuthorizationRequired
        $checkpoint = Invoke-TestCommand @('apply', '-Spec', $script:SpecPath, '-Checkpoint')
        $checkpoint.Result.diagnostics[0].code | Should -Be CheckpointUnavailable
        $checkpoint.Result.results.comparison.ApplyBlockers.resource | Should -Be Service.WSearch.Startup
        Should -Invoke Test-CheckpointCapability -ModuleName command -Times 0 -Exactly
        Should -Invoke New-Checkpoint -ModuleName command -Times 0 -Exactly
        $script:CallerWrites | Should -Be 0
        Should -Invoke Start-AuthorizedNativeProcess -ModuleName authorized-apply -Times 0 -Exactly

        $config = [IO.File]::ReadAllText($script:SpecPath) | ConvertFrom-Json
        $config | Add-Member NoteProperty Workflows @{ setup = @{ Steps = @(@{ Apply = @{} }) } }
        $config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:SpecPath -Encoding utf8
        $workflow = Invoke-TestCommand @('workflow', 'setup', '-Spec', $script:SpecPath)
        $workflow.ExitCode | Should -Be 3
        $workflow.Result.diagnostics[0].code | Should -Be RequiresAdministrator
        $script:CallerWrites | Should -Be 0
        $workflowPlan = Invoke-TestCommand @('workflow', 'setup', '-Spec', $script:SpecPath, '-DryRun')
        $workflowPlan.Result.results.Steps[0].Result.ApplyBlockers.resource | Should -Be Service.WSearch.Startup

        $against = Invoke-TestCommand @('diff', '-Spec', $script:SpecPath, '-Against', $script:SpecPath)
        $against.Result.status | Should -Be Unchanged
        $against.Result.results.Source | Should -Be File
        $against.Result.results.ApplyBlockers.Count | Should -Be 0
        $script:MachineStartup = 'Manual'
        $invocation = Read-WinSpecInvocation @('apply', '-Spec', $script:SpecPath)
        $local = Invoke-WinSpecCommand $invocation.Values -ConfirmAuthorization { throw 'Unexpected authorization' }
        $local.Result.status | Should -Be Succeeded
        $script:CallerWrites | Should -Be 1
        Should -Invoke Start-AuthorizedNativeProcess -ModuleName authorized-apply -Times 0 -Exactly
    }

    It 'keeps local observations when a scoped Feature read is <Decision>' -ForEach @(
        @{ Decision = 'readable'; Readable = $true }
        @{ Decision = 'blocked'; Readable = $false }
    ) {
        [IO.File]::WriteAllText($script:SpecPath, '{"SchemaVersion":2,"Registry":{"Desktop":{"MenuShowDelay":"200"}},"Feature":{"TelnetClient":"enabled"}}')
        $capture = Join-Path $TestDrive 'previous.json'
        [IO.File]::WriteAllText($capture, '{"SchemaVersion":2,"Registry":{"Desktop":{"MenuShowDelay":"800"}}}')
        $previous = (Get-FileHash -LiteralPath $capture).Hash
        $script:FeatureReadable = $Readable
        $base = @('-Spec', $script:SpecPath)
        $cases = @(
            @{ Command = 'status'; Extra = @(); Exit = 0 },
            @{ Command = 'capture'; Extra = @('-Output', $capture, '-Force'); Exit = 0 },
            @{ Command = 'diff'; Extra = @(); Exit = 1 },
            @{ Command = 'apply'; Extra = @('-DryRun'); Exit = 0 }
        )
        foreach ($case in $cases) {
            $result = Invoke-TestCommand (@($case.Command) + $base + $case.Extra)
            $result.ExitCode | Should -Be $(if ($Readable) { $case.Exit } else { 3 })
            if (-not $Readable) {
                $result.Result.status | Should -Be Failed
                $result.Result.diagnostics[0].code | Should -Be RequiresAdministrator
            }
            if ($case.Command -eq 'status' -or ($case.Command -eq 'capture' -and -not $Readable)) {
                $result.Result.results.state.Registry.Desktop.MenuShowDelay | Should -Be '400'
                $result.Result.results.state.ContainsKey('Feature') | Should -Be $Readable
            }
            if ($case.Command -in @('diff', 'apply')) {
                $comparison = if ($case.Command -eq 'apply') { $result.Result.results.comparison } else { $result.Result.results }
                ($comparison.Providers | Where-Object Name -EQ Registry).Status | Should -Be Different
                $feature = $comparison.Providers | Where-Object Name -EQ Feature
                $feature.Status | Should -Be $(if ($Readable) { 'Different' } else { 'Failed' })
                $feature.Differences.Count | Should -Be ([int]$Readable)
            }
        }
        if ($Readable) { (Get-Content -Raw $capture | ConvertFrom-Json).Feature.TelnetClient | Should -Be disabled }
        else { (Get-FileHash -LiteralPath $capture).Hash | Should -Be $previous }
        Should -Invoke Get-WindowsOptionalFeature -ModuleName feature -Times (4 * [int]$Readable) -Exactly
        $script:FeatureReadable = $false
        $default = Invoke-TestCommand @('status')
        $default.Result.status | Should -Be Succeeded
        $default.Result.results.state.ContainsKey('Feature') | Should -BeFalse
        $blocked = Invoke-TestCommand (@('apply') + $base)
        $blocked.Result.diagnostics[0].code | Should -Be RequiresAdministrator
        $script:CallerWrites | Should -Be 0
        Should -Invoke Start-AuthorizedNativeProcess -ModuleName authorized-apply -Times 0 -Exactly
    }

    It 'captures declared fields and compares the captured values without widening scope' {
        Mock Get-Service -ModuleName service {
            [pscustomobject]@{ Name = 'WSearch'; Status = 'Paused'; StartType = 'Manual' }
        }
        Mock Get-ItemProperty -ModuleName registry {
            [pscustomobject]@{ MenuShowDelay = '400'; ForegroundLockTimeout = 1234 }
        }
        $path = Join-Path $TestDrive 'scoped.json'
        $r = Invoke-TestCommand @('capture', '-Spec', $script:SpecPath, '-Output', $path)
        $r.ExitCode | Should -Be 0
        $file = Get-Content -Raw $path | ConvertFrom-Json
        @($file.Service.WSearch.PSObject.Properties.Name) | Should -Be @('Startup')
        @($file.Registry.Desktop.PSObject.Properties.Name) | Should -Be @('MenuShowDelay')
        $file.Registry.Desktop.MenuShowDelay | Should -Be '400'
        (Invoke-TestCommand @('validate', '-Spec', $path)).ExitCode | Should -Be 0
        (Invoke-TestCommand @('diff', '-Spec', $path)).Result.status | Should -Be Unchanged
        $script:CallerWrites | Should -Be 0
    }
}
