BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    $script:Root = Join-Path $PSScriptRoot '../src'
    Import-Module (Join-Path $script:Root 'spec.psm1')
    Import-Module (Join-Path $script:Root 'schema.psm1')
    Import-Module (Join-Path $script:Root 'cli.psm1')
    Import-Module (Join-Path $script:Root 'provider-runtime.psm1')
    function Write-OriginJson {
        param([string]$Path, [hashtable]$Value)
        $Value | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $Path -Encoding utf8
    }
}

Describe 'versioned data and declaration ownership' -Tag 'Unit', 'Quick' {
    It 'rejects manifest versions before provider code can start' -ForEach @(
        @{ Version = '1'; Layout = '1' }, @{ Version = '"2"'; Layout = '1' },
        @{ Version = '2.0'; Layout = '1' }, @{ Version = 'true'; Layout = '1' },
        @{ Version = '2'; Layout = '"1"' }
    ) {
        $root = Join-Path $TestDrive 'packages'
        $package = Join-Path $root 'Acme'
        $null = New-Item -ItemType Directory $package -Force
        Set-Content (Join-Path $package 'provider.ps1') "throw 'discovery executed code'"
        Set-Content (Join-Path $package 'provider.json') ('{"schemaVersion":' + $Layout + ',"name":"Acme","kind":"Action","protocolVersion":' + $Version + ',"script":"provider.ps1","operations":["run"]}')
        { Get-ProviderCatalog -ProviderPath $root } | Should -Throw '*UnsupportedProviderProtocol:*'
    }

    It 'rejects non-version-2 data in every source, including shadowed Includes' -ForEach @(
        @{ Version = 1 }, @{ Version = '2' }, @{ Version = $true }, @{ Version = 2.0 }, @{ Version = $null }
    ) {
        $child = Join-Path $TestDrive 'child.json'
        $path = Join-Path $TestDrive 'root.psd1'
        $literal = if ($null -eq $Version) { 'null' } elseif ($Version -is [double]) { '2.0' } else { ConvertTo-Json -InputObject $Version -Compress }
        Set-Content $child ('{"SchemaVersion":' + $literal + ',"Name":"hidden"}')
        Save-Configuration @{ SchemaVersion = 2; Include = './child.json'; Name = 'root' } $path -Force | Out-Null
        { Get-SpecDocument $path } | Should -Throw '*UnsupportedSchemaVersion:*'
        (Test-WinSpecSchema @{ SchemaVersion = $Version }).Valid | Should -BeFalse
    }

    It 'merges core fields but replaces whole Actions, Workflows and private State with their origins' {
        $shared = Join-Path $TestDrive 'shared'
        $null = New-Item -ItemType Directory $shared
        $first = Join-Path $shared 'first.json'
        $second = Join-Path $shared 'second.json'
        $path = Join-Path $TestDrive 'root.json'
        Write-OriginJson $first @{
            SchemaVersion = 2; Registry = @{ Explorer = @{ ShowHidden = $true; ShowFileExt = $false } }
            Actions = @{ hello = @{ Use = 'Script'; With = @{ File = './first.ps1'; Args = @('first') } } }
            Workflows = @{ setup = @{ Checkpoint = $true; Steps = @(@{Run = 'hello' }) } }
            Private = @{ File = './first.dat'; Extra = 'first' }
        }
        Write-OriginJson $second @{
            SchemaVersion = 2; Registry = @{ Explorer = @{ ShowFileExt = $true } }
            Actions = @{ hello = @{ Use = 'Script'; With = @{ File = './second.ps1' } } }
            Workflows = @{ setup = @{ Steps = @(@{Run = 'hello' }) } }; Private = @{ File = './second.dat' }
        }
        Write-OriginJson $path @{ SchemaVersion = 2; Include = @('./shared/first.json', './shared/second.json') }
        $doc = Get-SpecDocument $path
        $doc.Spec.Registry.Explorer.ShowHidden | Should -BeTrue
        $doc.Spec.Registry.Explorer.ShowFileExt | Should -BeTrue
        $doc.Spec.Actions.hello.With.Keys | Should -Be @('File')
        $doc.Spec.Workflows.setup.ContainsKey('Checkpoint') | Should -BeFalse
        $doc.Spec.Private.ContainsKey('Extra') | Should -BeFalse
        $doc.Origins.Actions.hello | Should -Be $second
        $doc.Origins.Workflows.setup | Should -Be $second
        $doc.Origins.State.Private | Should -Be $second
        $doc.SourcePaths.Count | Should -Be 3
        Write-OriginJson $path @{ SchemaVersion = 2; Include = './shared/first.json'; Actions = @{ hello = @{ Use = 'Script'; With = @{ Args = @('override') } } } }
        $doc = Get-SpecDocument $path
        $doc.Spec.Actions.hello.With.ContainsKey('File') | Should -BeFalse
        $doc.Origins.Actions.hello | Should -Be $path
        (Test-WinSpecSchema $doc.Spec -ProviderCatalog (Get-ProviderCatalog)).Valid | Should -BeFalse
    }

    It 'uses captured PowerShell location for CLI paths instead of process current directory' {
        $old = [Environment]::CurrentDirectory
        try {
            [Environment]::CurrentDirectory = $env:SystemRoot
            Push-Location $TestDrive
            try {
                $r = Read-WinSpecInvocation @('capture', '-Output', './empty.json')
                $r.Values.BaseDirectory | Should -Be $TestDrive
                (Resolve-WinSpecPath './empty.json' $r.Values.BaseDirectory) | Should -Be (Join-Path $TestDrive 'empty.json')
                { Resolve-WinSpecPath 'C:relative.json' } | Should -Throw '*InvalidPath:*'
                { Resolve-WinSpecPath 'C:' } | Should -Throw '*InvalidPath:*'
            } finally { Pop-Location }
        } finally { [Environment]::CurrentDirectory = $old }
    }

    It 'protects every loaded source from forced capture and merge publication' {
        $child = Join-Path $TestDrive 'source.json'
        $path = Join-Path $TestDrive 'root.json'
        Write-OriginJson $child @{ SchemaVersion = 2 }
        Write-OriginJson $path @{ SchemaVersion = 2; Include = './source.json' }
        $before = (Get-FileHash $child).Hash
        foreach ($tokens in @(
                , @('capture', '-Spec', $path, '-Output', $child, '-Force', '-Json')
                , @('merge', '-Spec', $path, '-Against', $child, '-Output', $child, '-Force', '-Json')
            )) {
            $r = Invoke-TestCommand $tokens
            $r.ExitCode | Should -Be 2
            $r.Result.diagnostics[0].code | Should -Be OutputOverwritesInput
        }
        (Get-FileHash $child).Hash | Should -Be $before
    }

    It 'restricts merge to core State snapshots' -ForEach @(
        @{ Field = 'Actions' }, @{ Field = 'Workflows' }, @{ Field = 'Private' }
    ) {
        Import-Module (Join-Path $script:Root 'merge.psm1')
        $spec = @{ SchemaVersion = 2 }; $spec[$Field] = @{}
        { Merge-Configuration $spec @{SchemaVersion = 2 } } | Should -Throw '*InvalidMergeInput:*'
    }
}

Describe 'cross-file execution and publication' -Tag 'Boundary' {
    It 'protects loaded sources behind junctions and hard links' {
        $source = Join-Path $TestDrive 'source.json'
        $root = Join-Path $TestDrive 'root.json'
        $workflow = Join-Path $TestDrive 'workflow.json'
        $junction = Join-Path $TestDrive 'alias'
        $hardLink = Join-Path $TestDrive 'hard-link.json'
        Write-OriginJson $source @{ SchemaVersion = 2; Name = 'preserve' }
        Write-OriginJson $root @{ SchemaVersion = 2; Include = './source.json' }
        Write-OriginJson $workflow @{
            SchemaVersion = 2
            Include = './source.json'
            Workflows = @{ save = @{ Steps = @(@{ Capture = @{ Output = './alias/source.json'; Force = $true } }) } }
        }
        $before = (Get-FileHash -LiteralPath $source).Hash
        try {
            $null = New-Item -ItemType Junction -Path $junction -Target $TestDrive
            $null = New-Item -ItemType HardLink -Path $hardLink -Target $source
            foreach ($output in @((Join-Path $junction 'source.json'), $hardLink)) {
                foreach ($tokens in @(
                        , @('capture', '-Spec', $root, '-Output', $output, '-Force', '-Json')
                        , @('merge', '-Spec', $root, '-Against', $source, '-Output', $output, '-Force', '-Json')
                    )) {
                    $outcome = Invoke-TestCommand $tokens
                    $outcome.ExitCode | Should -Be 2
                    $outcome.Result.diagnostics[0].code | Should -Be OutputOverwritesInput
                }
            }
            $outcome = Invoke-TestCommand @('workflow', 'save', '-Spec', $workflow, '-Json')
            $outcome.ExitCode | Should -Be 2
            $outcome.Result.diagnostics[0].code | Should -Be CaptureOverwritesInput
            (Get-FileHash -LiteralPath $source).Hash | Should -BeExactly $before
        }
        finally {
            if ([IO.Directory]::Exists($junction)) { [IO.Directory]::Delete($junction, $false) }
        }
    }

    It 'keeps Action, Workflow Capture and private State bases independent across roots and CWDs' {
        $parts = Join-Path $TestDrive 'parts'
        $flows = Join-Path $TestDrive 'flows'
        $other = Join-Path $TestDrive 'other'
        foreach ($dir in $parts, $flows, $other) { $null = New-Item -ItemType Directory $dir }
        $marker = Join-Path $parts 'ran.json'
        Set-Content (Join-Path $parts 'hello.ps1') 'param([string]$Relative); @{ cwd=$PWD.Path; argument=$Relative } | ConvertTo-Json | Set-Content ./ran.json'
        Write-OriginJson (Join-Path $parts 'actions.json') @{
            SchemaVersion = 2; Actions = @{ 'hello.ps1' = @{Use = 'Script'; With = @{File = './hello.ps1'; Args = @('./opaque.dat') } } }
        }
        Write-OriginJson (Join-Path $flows 'flows.json') @{
            SchemaVersion = 2; Workflows = @{ setup = @{Steps = @(@{Run = 'hello.ps1' }, @{Capture = @{Output = './saved.json'; Force = $true } }) } }
        }
        $root = Join-Path $TestDrive 'root.json'
        $alternate = Join-Path $other 'root.json'
        Write-OriginJson $root @{SchemaVersion = 2; Include = @('./parts/actions.json', './flows/flows.json') }
        Write-OriginJson $alternate @{SchemaVersion = 2; Include = @('../parts/actions.json', '../flows/flows.json') }
        Push-Location $other
        try {
            $listed = Invoke-TestCommand @('actions', '-Spec', $alternate, '-Json')
            $listed.ExitCode | Should -Be 0
            $listed.Result.results.actions[0].declarationFile | Should -Be (Join-Path $parts 'actions.json')
            $validation = Invoke-TestCommand @('validate', '-Spec', $alternate)
            $validation.ExitCode | Should -Be 0
            $validation.Context.NextAction | Should -BeExactly 'hello.ps1'
            Test-Path -LiteralPath $marker | Should -BeFalse
            foreach ($path in $root, $alternate) {
                $tokens = @('workflow', 'setup', '-Spec', $path, '-Json')
                if ($path -eq $alternate) { $tokens += '-DryRun' }
                $r = Invoke-TestCommand $tokens
                $r.ExitCode | Should -Be 0
                @($r.Result.results.Steps.Status) | Should -Be $(if ($path -eq $alternate) { @('Planned', 'Planned') } else { @('Succeeded', 'Succeeded') })
                if ($path -eq $alternate) {
                    $r.Result.results.Steps[0].Result.Source | Should -Be (Join-Path $parts 'hello.ps1')
                    $r.Result.results.Steps[1].Result.Path | Should -Be (Join-Path $flows 'saved.json')
                }
                (Get-Content -Raw $marker | ConvertFrom-Json).cwd | Should -Be $parts
                (Get-Content -Raw $marker | ConvertFrom-Json).argument | Should -BeExactly './opaque.dat'
                (Import-Configuration (Join-Path $flows 'saved.json')).SchemaVersion | Should -Be 2
                Test-Path (Join-Path $other 'saved.json') | Should -BeFalse
            }
            $r = Invoke-TestCommand @('run', 'hello.ps1', '-Spec', $alternate, '-DryRun', '-Json')
            $r.ExitCode | Should -Be 0
            $r.Result.results.actions[0].result.Source | Should -Be (Join-Path $parts 'hello.ps1')
        } finally { Pop-Location }
    }

    It 'rejects repeated Capture targets before execution unless the later step has Force' {
        $path = Join-Path $TestDrive 'duplicate.json'
        $output = Join-Path $TestDrive 'result.json'
        foreach ($force in $false, $true) {
            Write-OriginJson $path @{SchemaVersion = 2; Workflows = @{ save = @{Steps = @(
                            @{Capture = @{Output = './result.json' } }, @{Capture = @{Output = './result.json'; Force = $force } }
                        ) } } }
            $r = Invoke-TestCommand @('workflow', 'save', '-Spec', $path, '-Json')
            $r.ExitCode | Should -Be $(if ($force) { 0 } else { 3 })
            Test-Path $output | Should -Be $force
            if ($force) { (Import-Configuration $output).SchemaVersion | Should -Be 2 }
        }
    }

    It 'sends both declaration bases through the actual State provider protocol' {
        $root = Join-Path $TestDrive 'providers'
        $package = Join-Path $root 'Private'
        $desiredDir = Join-Path $TestDrive 'desired'
        $observedDir = Join-Path $TestDrive 'observed'
        foreach ($dir in $package, $desiredDir, $observedDir) { $null = New-Item -ItemType Directory $dir -Force }
        $log = Join-Path $package 'requests.jsonl'
        Write-OriginJson (Join-Path $package 'provider.json') @{
            schemaVersion = 1; name = 'Private'; kind = 'State'; protocolVersion = 2; script = 'provider.ps1'; operations = @('capture', 'compare', 'apply')
        }
        Set-Content (Join-Path $package 'provider.ps1') @'
$r = [Console]::In.ReadToEnd() | ConvertFrom-Json
$r | ConvertTo-Json -Depth 30 -Compress | Add-Content ./requests.jsonl
$status = if ($r.operation -eq 'compare') { 'Different' } else { 'Succeeded' }
$output = if ($r.operation -eq 'capture') { @{ File=[IO.Path]::Combine($r.input.executionPolicy.workingDirectory,'actual.dat') } } else { @{ differences=@(@{path='File'; desired=$r.input.configuration.File; observed=$r.input.observed.File}) } }
@{ protocolVersion=2; requestId=$r.requestId; status=$status; output=$output; diagnostics=@() } | ConvertTo-Json -Depth 20 -Compress
'@
        $desired = Join-Path $desiredDir 'state.json'
        $observed = Join-Path $observedDir 'state.json'
        Write-OriginJson $desired @{SchemaVersion = 2; Private = @{File = './desired.dat' } }
        Write-OriginJson $observed @{SchemaVersion = 2; Private = @{File = './observed.dat' } }
        $spec = Join-Path $TestDrive 'machine.json'
        Write-OriginJson $spec @{SchemaVersion = 2; Include = './desired/state.json' }
        $r = Invoke-TestCommand @('diff', '-Spec', $spec, '-Against', $observed, '-ProviderPath', $root, '-Json')
        $r.ExitCode | Should -Be 1
        $request = Get-Content $log | Select-Object -Last 1 | ConvertFrom-Json
        $request.protocolVersion | Should -Be 2
        $request.input.executionPolicy.workingDirectory | Should -Be $desiredDir
        $request.input.executionPolicy.observedDirectory | Should -Be $observedDir
        $request.input.configuration.File | Should -BeExactly './desired.dat'
        $request.input.observed.File | Should -BeExactly './observed.dat'
        $output = Join-Path $TestDrive 'snapshot.json'
        $r = Invoke-TestCommand @('capture', '-Spec', $spec, '-Output', $output, '-ProviderPath', $root, '-Json')
        $r.ExitCode | Should -Be 0
        (Import-Configuration $output).Private.File | Should -Be (Join-Path $desiredDir 'actual.dat')
        $requests = @(Get-Content $log | ForEach-Object { ConvertFrom-Json $_ })
        @($requests.operation) | Should -Be @('compare', 'capture')
        $requests[1].input.executionPolicy.workingDirectory | Should -Be $desiredDir
    }
}

Describe 'State request declaration context' -Tag 'Boundary' {
    BeforeAll { Import-Module (Join-Path $script:Root 'state.psm1') }
    BeforeEach {
        $script:Declared = Join-Path $TestDrive 'declared'
        $null = New-Item -ItemType Directory $script:Declared -Force
        Write-OriginJson (Join-Path $script:Declared 'state.json') @{SchemaVersion = 2; Private = @{File = './desired.dat' } }
        $script:SpecPath = Join-Path $TestDrive 'root.json'
        Write-OriginJson $script:SpecPath @{SchemaVersion = 2; Include = './declared/state.json'; Workflows = @{setup = @{Steps = @(@{Apply = @{} }) } } }
        $script:Requests = New-Object Collections.ArrayList
        Mock Get-ProviderCatalog -ModuleName command {
            @([pscustomobject]@{Name = 'Private'; Kind = 'State'; Execution = 'Protocol'; Operations = @('capture', 'compare', 'apply') })
        }
        Mock Invoke-ExternalProvider -ModuleName state {
            param($Provider, $Operation, $RequestInput)
            $null = $script:Requests.Add(@{Operation = $Operation; Input = $RequestInput })
            @{Status = $(if ($Operation -eq 'compare') { 'Different' } else { 'Succeeded' }); Output = @{File = (Join-Path $script:Declared 'actual.dat'); differences = @() }; Diagnostics = @() }
        }
    }
    It 'preserves declaration paths throughout <Command>' -ForEach @(
        @{Command = 'diff'; Operations = @('capture', 'compare'); ExitCode = 1; Status = 'Different' }
        @{Command = 'apply'; Operations = @('capture', 'compare', 'apply'); ExitCode = 0; Status = 'Succeeded' }
        @{Command = 'workflow'; Operations = @('capture', 'compare', 'apply'); ExitCode = 0; Status = 'Succeeded' }
        @{Command = 'capture'; Operations = @('capture'); ExitCode = 0; Status = 'Succeeded' }
    ) {
        $tokens = @($Command)
        if ($Command -eq 'workflow') { $tokens += 'setup' }
        $tokens += @('-Spec', $script:SpecPath, '-TimeoutSeconds', '17', '-Json')
        $output = Join-Path $TestDrive 'snapshot.json'
        if ($Command -eq 'capture') { $tokens += @('-Output', $output) }
        $r = Invoke-TestCommand $tokens
        $r.ExitCode | Should -Be $ExitCode
        $r.Result.status | Should -Be $Status
        @($script:Requests.Operation) | Should -Be $Operations
        foreach ($request in $script:Requests) {
            $request.Input.configuration.File | Should -BeExactly './desired.dat'
            $request.Input.executionPolicy.workingDirectory | Should -Be $script:Declared
            $request.Input.executionPolicy.timeoutSeconds | Should -Be 17
            if ($request.Operation -eq 'compare') {
                $request.Input.executionPolicy.observedDirectory | Should -Be $script:Declared
                $request.Input.observed.File | Should -Be (Join-Path $script:Declared 'actual.dat')
            }
        }
        if ($Command -eq 'capture') {
            (Import-Configuration $output).Private.File | Should -Be (Join-Path $script:Declared 'actual.dat')
        }
    }
}
