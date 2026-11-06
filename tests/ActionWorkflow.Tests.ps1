BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    Import-Module (Join-Path $PSScriptRoot '../src/provider-runtime.psm1')
    $script:RepoRoot = Resolve-Path (Join-Path $PSScriptRoot '..')
    $script:WinSpec = Join-Path (Join-Path $script:RepoRoot 'src') 'winspec.ps1'

    function Invoke-WinSpecProcess {
        param([string[]]$Arguments)
        $r = Invoke-TestCommand $Arguments
        [pscustomobject]@{ ExitCode = $r.ExitCode; Text = ($r.Result | ConvertTo-Json -Depth 64 -Compress) }
    }

    function Write-TestJson {
        param([string]$Path, [hashtable]$Value)
        $Value | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding utf8
    }
}

Describe 'custom Script Actions' -Tag 'Flow' {
    It 'preserves configured special arguments and forwarded fixed parameters in the named Use and With envelope' {
        $scriptPath = Join-Path $TestDrive 'arguments.ps1'
        $specPath = Join-Path $TestDrive 'arguments.winspec.json'
        Set-Content -LiteralPath $scriptPath -Encoding utf8 -Value @'
param([string]$Space, [string]$Empty, [string]$Quote, [string]$Slash, [string]$First, [string]$Second)
@{
    values = @($Space, $Empty, $Quote, $Slash, $First, $Second) + @($args)
    envelope = "$First|$Second"
} | ConvertTo-Json -Depth 3 -Compress
'@
        $configured = @('two words', '', 'quote"inside', 'trailing\', 'configured')
        Write-TestJson $specPath @{
            SchemaVersion = 2
            Actions = @{
                arguments = @{
                    Use = 'Script'
                    With = @{ File = './arguments.ps1'; Args = $configured }
                }
            }
        }

        $result = Invoke-WinSpecProcess @(
            'run', 'arguments', '-Spec', $specPath, '-Json', '--', 'forwarded')

        $result.ExitCode | Should -Be 0
        $stdout = (ConvertFrom-Json $result.Text).results.actions[0].result.stdout
        $payload = ConvertFrom-Json -InputObject $stdout
        $actual = [object[]]$payload.values
        $expected = @($configured) + @('forwarded')
        $actual.Count | Should -Be $expected.Count
        for ($index = 0; $index -lt $expected.Count; $index++) {
            $actual[$index] | Should -BeExactly $expected[$index]
        }
        $payload.envelope | Should -Be 'configured|forwarded'
    }

    It 'rejects a digest on a local Script instead of silently ignoring it' {
        $scriptPath = Join-Path $TestDrive 'local.ps1'
        Set-Content -LiteralPath $scriptPath -Encoding utf8 -Value 'exit 0'
        $specPath = Join-Path $TestDrive 'digest.winspec.json'
        Write-TestJson $specPath @{
            SchemaVersion = 2
            Actions = @{
                local = @{
                    Use = 'Script'
                    With = @{
                        File = './local.ps1'
                        Sha256 = ('0' * 64)
                    }
                }
            }
        }

        $result = Invoke-WinSpecProcess @('validate', '-Spec', $specPath, '-Json')

        $result.ExitCode | Should -Be 2
        (ConvertFrom-Json $result.Text).diagnostics[0].code | Should -Be 'InvalidSha256'
    }

    It 'rejects Script fields outside With' {
        $specPath = Join-Path $TestDrive 'flat.winspec.json'
        Write-TestJson $specPath @{
            SchemaVersion = 2
            Actions = @{ old = @{ Use = 'Script'; File = './old.ps1' } }
        }

        $result = Invoke-WinSpecProcess @('validate', '-Spec', $specPath, '-Json')

        $result.ExitCode | Should -Be 2
        (ConvertFrom-Json $result.Text).diagnostics[0].code | Should -Be 'UnknownActionField'
    }

    It 'rejects interactive machine output before starting the script' {
        $scriptPath = Join-Path $TestDrive 'sentinel.ps1'
        $sentinel = Join-Path $TestDrive 'started'
        Set-Content -LiteralPath $scriptPath -Encoding utf8 -Value (
            "Set-Content -LiteralPath '$sentinel' -Value started")

        $result = Invoke-WinSpecProcess @(
            'run', '-File', $scriptPath, '-Interactive', '-Json')

        $result.ExitCode | Should -Be 2
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    It 'previews a named unpinned HTTPS Script through a Workflow' {
        $specPath = Join-Path $TestDrive 'remote-workflow.winspec.json'
        Write-TestJson $specPath @{
            SchemaVersion = 2
            Actions = @{
                remote = @{
                    Use = 'Script'
                    With = @{ Uri = 'https://example.test/current.ps1' }
                }
            }
            Workflows = @{
                setup = @{ Steps = @(@{ Run = 'remote' }) }
            }
        }

        $result = Invoke-WinSpecProcess @(
            'workflow', 'setup', '-Spec', $specPath, '-DryRun', '-Json')

        $result.ExitCode | Should -Be 0
        $step = ($result.Text | ConvertFrom-Json).results.steps[0]
        $step.status | Should -Be 'Planned'
        $step.result.integrity | Should -Be 'Unpinned'
        $step.result.requestedUri | Should -Be (
            'https://example.test/current.ps1')
    }

    It 'rejects a named unpinned HTTP Script during validation' {
        $specPath = Join-Path $TestDrive 'insecure-remote.winspec.json'
        Write-TestJson $specPath @{
            SchemaVersion = 2
            Actions = @{
                remote = @{
                    Use = 'Script'
                    With = @{ Uri = 'http://example.test/current.ps1' }
                }
            }
        }

        $result = Invoke-WinSpecProcess @('validate', '-Spec', $specPath, '-Json')

        $result.ExitCode | Should -Be 2
        ($result.Text | ConvertFrom-Json).diagnostics[0].code |
            Should -Be 'InsecureRemoteScript'
    }

    It 'plans a pinned HTTP Script with the same digest in both run forms' {
        $uri = 'http://127.0.0.1:1/current.ps1'
        $digest = 'a' * 64
        $path = Join-Path $TestDrive 'pinned.json'
        Write-TestJson $path @{
            SchemaVersion = 2
            Actions = @{ Keys = @{ Use = 'Script'; With = @{ Uri = $uri; Sha256 = $digest } } }
        }
        foreach ($selection in @(
                , @('-Uri', $uri, '-Sha256', $digest)
                , @('Keys', '-Spec', $path)
            )) {
            $outcome = Invoke-TestCommand (@('run') + $selection + @('-DryRun', '-Json'))
            $outcome.ExitCode | Should -Be 0
            $plan = $outcome.Result.results.actions[0]
            if ($plan.result) { $plan = $plan.result }
            $plan.Status | Should -Be Planned
            $plan.Integrity | Should -Be Pinned
            $plan.ExpectedSha256 | Should -BeExactly $digest
        }
        (Invoke-TestCommand @('actions', '-Spec', $path, '-Json')).Result.results.actions[0].name | Should -BeExactly Keys
    }

    It 'rejects a non-ps1 Script source during static validation' {
        $path = Join-Path $TestDrive 'wrong-extension.json'
        Write-TestJson $path @{ SchemaVersion = 2; Actions = @{ demo = @{ Use = 'Script'; With = @{ File = './script.txt' } } } }
        $outcome = Invoke-TestCommand @('validate', '-Spec', $path, '-Json')
        $outcome.ExitCode | Should -Be 2
        $outcome.Result.diagnostics[0].code | Should -Be InvalidScriptFile
    }
}

Describe 'top-level Workflows' -Tag 'Flow' {
    BeforeEach {
        $scriptPath = Join-Path $TestDrive 'append.ps1'
        $script:orderPath = Join-Path $TestDrive 'order.txt'
        Remove-Item -LiteralPath $script:orderPath -Force -ErrorAction SilentlyContinue
        $script:specPath = Join-Path $TestDrive 'workflow.winspec.json'
        Set-Content -LiteralPath $scriptPath -Encoding utf8 -Value (
            'param([string]$Path,[string]$Value); Add-Content -LiteralPath $Path -Value $Value')
        Write-TestJson $script:specPath @{
            SchemaVersion = 2
            Actions = @{
                first = @{
                    Use = 'Script'
                    With = @{ File = './append.ps1'; Args = @($script:orderPath, 'first') }
                }
                second = @{
                    Use = 'Script'
                    With = @{ File = './append.ps1'; Args = @($script:orderPath, 'second') }
                }
            }
            Workflows = @{
                ordered = @{
                    Steps = @(
                        @{ Run = 'first' }
                        @{ Run = 'second' }
                    )
                }
            }
        }
    }

    It 'runs named Actions sequentially and publishes a forced Capture' {
        Import-Module (Join-Path $script:RepoRoot 'src/actions.psm1')
        Mock Invoke-PowerShellScript -ModuleName actions {
            param($Arguments)
            Add-Content -LiteralPath $Arguments[0] -Value $Arguments[1]
            [pscustomobject]@{Status = 'Succeeded'; ExitCode = 0 }
        }

        $output = Join-Path $TestDrive 'workflow-captured.json'
        [IO.File]::WriteAllText($output, '{"SchemaVersion":2,"BeforeOverwrite":true}')
        $value = Get-Content -Raw -LiteralPath $script:specPath | ConvertFrom-Json
        # No State sections: spec-scoped Capture observes no live providers.
        $value.Workflows.ordered.Steps = @($value.Workflows.ordered.Steps) + @(
            [pscustomobject]@{ Capture = [pscustomobject]@{ Output = './workflow-captured.json'; Force = $true } })
        $value | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $script:specPath -Encoding utf8
        $result = Invoke-WinSpecProcess @(
            'workflow', 'ordered', '-Spec', $script:specPath, '-Json')

        $result.ExitCode | Should -Be 0
        @(Get-Content -LiteralPath $script:orderPath) | Should -Be @('first', 'second')
        $document = ConvertFrom-Json $result.Text
        @($document.results.steps).Count | Should -Be 3
        @($document.results.steps.status) | Should -Be @('Succeeded', 'Succeeded', 'Succeeded')
        $document.results.steps[2].Kind | Should -Be 'Capture'
        $published = Get-Content -Raw -LiteralPath $output | ConvertFrom-Json
        $published.SchemaVersion | Should -Be 2
        @($published.PSObject.Properties.Name) | Should -Be @('SchemaVersion')
    }

    It 'does not start Actions during dry-run' {
        $result = Invoke-WinSpecProcess @(
            'workflow', 'ordered', '-Spec', $script:specPath, '-DryRun', '-Json')

        $result.ExitCode | Should -Be 0
        Test-Path -LiteralPath $script:orderPath | Should -BeFalse
        @((ConvertFrom-Json $result.Text).results.steps.status) |
            Should -Be @('Planned', 'Planned')
    }

    It 'records the remaining steps as skipped after failure' {
        $failurePath = Join-Path $TestDrive 'fail.ps1'
        Set-Content -LiteralPath $failurePath -Encoding utf8 -Value 'exit 7'
        $value = Get-Content -Raw -LiteralPath $script:specPath | ConvertFrom-Json
        $value.Actions.first.With.File = './fail.ps1'
        $value | ConvertTo-Json -Depth 20 |
            Set-Content -LiteralPath $script:specPath -Encoding utf8

        $result = Invoke-WinSpecProcess @(
            'workflow', 'ordered', '-Spec', $script:specPath, '-Json')

        $result.ExitCode | Should -Be 3
        Test-Path -LiteralPath $script:orderPath | Should -BeFalse
        @((ConvertFrom-Json $result.Text).results.steps.status) |
            Should -Be @('Failed', 'Skipped')
    }

    It 'rejects a later capture conflict before starting an earlier Action' {
        $value = Get-Content -Raw -LiteralPath $script:specPath |
            ConvertFrom-Json
        $capture = [pscustomobject]@{
            Output = $script:specPath
            Force = $true
        }
        $value.Workflows.ordered.Steps = @(
            [pscustomobject]@{ Run = 'first' }
            [pscustomobject]@{ Capture = $capture }
        )
        $value | ConvertTo-Json -Depth 20 |
            Set-Content -LiteralPath $script:specPath -Encoding utf8

        $result = Invoke-WinSpecProcess @(
            'workflow', 'ordered', '-Spec', $script:specPath, '-Json')

        $result.ExitCode | Should -Be 2
        Test-Path -LiteralPath $script:orderPath | Should -BeFalse
        (ConvertFrom-Json $result.Text).diagnostics[0].code | Should -Be 'CaptureOverwritesInput'
    }
}
