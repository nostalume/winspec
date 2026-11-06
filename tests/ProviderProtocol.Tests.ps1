BeforeAll {
    $script:WinSpecRoot = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')) 'src'
    Import-Module (Join-Path $script:WinSpecRoot 'provider-runtime.psm1')
    Import-Module (Join-Path $script:WinSpecRoot 'actions.psm1')
    Import-Module (Join-Path $script:WinSpecRoot 'download.psm1')

    function Invoke-TestBundledPreview {
        param($Provider, [hashtable]$Configuration, [string[]]$Arguments = @())
        Import-Module (Join-Path $script:WinSpecRoot 'providers/bundled/common.psm1')
        Mock Get-BundledDownload -ModuleName common { throw 'Preview attempted acquisition' }
        Mock Invoke-BundledProcess -ModuleName common { throw 'Preview attempted execution' }
        $request = @{
            protocolVersion = 2; requestId = [guid]::NewGuid().ToString(); operation = 'preview'
            input = @{
                configuration = $Configuration; arguments = $Arguments
                executionPolicy = @{ timeoutSeconds = 10; workingDirectory = $TestDrive; temporaryDirectory = $TestDrive }
            }
        }
        $original = [Console]::In
        $reader = New-Object IO.StringReader(($request | ConvertTo-Json -Depth 8 -Compress))
        try {
            [Console]::SetIn($reader)
            $response = (& $Provider.EntryPoint) | ConvertFrom-Json -ErrorAction Stop
        }
        finally { [Console]::SetIn($original); $reader.Dispose() }
        Should -Invoke Get-BundledDownload -ModuleName common -Times 0 -Exactly
        Should -Invoke Invoke-BundledProcess -ModuleName common -Times 0 -Exactly
        $response.requestId | Should -Be $request.requestId
        return $response
    }


    function Start-TestHttpServer {
        param([string]$ContentPath, [int]$RedirectCount = 0, [switch]$OmitContentLength, [int]$ChunkDelayMilliseconds = 0, [int]$HeaderDelayMilliseconds = 0)
        $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $requestLog = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.requests')
        $worker = [PowerShell]::Create()
        $null = $worker.AddCommand((Join-Path $PSScriptRoot 'fixtures/http-server.ps1')).
        AddParameter('Listener', $listener).AddParameter('ContentPath', $ContentPath).
        AddParameter('RequestLogPath', $requestLog).AddParameter('RequestCount', ($RedirectCount + 1)).
        AddParameter('RedirectCount', $RedirectCount).AddParameter('OmitContentLength', [bool]$OmitContentLength).
        AddParameter('ChunkDelayMilliseconds', $ChunkDelayMilliseconds).AddParameter('HeaderDelayMilliseconds', $HeaderDelayMilliseconds)
        try {
            $null = $worker.BeginInvoke()
            return [pscustomobject]@{ Listener = $listener; Worker = $worker
                Uri = "http://127.0.0.1:$($listener.LocalEndpoint.Port)/start"; RequestLogPath = $requestLog }
        }
        catch { $listener.Stop(); $worker.Dispose(); throw }
    }

    function Stop-TestHttpServer {
        param($Server)
        if (-not $Server) { return }
        try { $Server.Listener.Stop(); $Server.Worker.Stop() }
        finally { $Server.Worker.Dispose() }
    }

    function New-CopiedBundledProvider {
        param([Parameter(Mandatory)][string]$Name)
        $copiedRoot = Join-Path $TestDrive ('runtime-' + [Guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $script:WinSpecRoot -Destination $copiedRoot -Recurse
        $package = Join-Path (Join-Path $copiedRoot 'providers/bundled') $Name
        return [pscustomobject]@{
            Name = $Name
            Kind = 'Action'
            ProtocolVersion = 2
            Operations = @('run', 'preview')
            EntryPointType = 'PowerShell'
            EntryPoint = Join-Path $package 'provider.ps1'
            PackageRoot = $package
            Origin = 'Explicit'
            Execution = 'Protocol'
        }
    }
}

Describe 'static provider catalog' -Tag 'Boundary' {
    It 'ships a complete inert package for every bundled Action' {
        $catalog = @(Get-ProviderCatalog | Where-Object Origin -EQ 'Bundled')

        $catalog.Name | Should -Be @(
            'MicrosoftActivation', 'OfficeDeployment', 'WindowsDebloat')
        foreach ($provider in $catalog) {
            Test-Path (Join-Path $provider.PackageRoot 'provider.json') |
                Should -BeTrue
            Test-Path -LiteralPath $provider.EntryPoint -PathType Leaf | Should -BeTrue
            $provider.Operations | Should -Contain 'preview'
        }
    }

    It 'previews current-script launchers without resolving or downloading them' -ForEach @(
        @{
            Name = 'MicrosoftActivation'
            Uri = 'https://get.activated.win/'
        }
        @{
            Name = 'WindowsDebloat'
            Uri = 'https://debloat.raphi.re/'
        }
    ) {
        $provider = Get-ProviderCatalog | Where-Object Name -EQ $Name

        $response = Invoke-TestBundledPreview $provider @{ Args = @('-Configured'); Interactive = $true } @('-Forwarded')

        $response.Status | Should -Be 'Planned'
        $response.Output.requestedUri | Should -Be $Uri
        @($response.Output.arguments) | Should -Be @('-Configured', '-Forwarded')
        $response.Output.interactive | Should -BeTrue
        $response.Output.downloadsCurrentCode | Should -BeTrue
        $response.Output.opaque | Should -BeTrue
    }

    It 'previews the Office online installer with Path and Cache only' {
        $provider = Get-ProviderCatalog |
            Where-Object Name -EQ 'OfficeDeployment'

        $response = Invoke-TestBundledPreview $provider @{ Path = './office'; Cache = $true }

        $response.Status | Should -Be 'Planned'
        $response.Output.requestedUri | Should -Match '^https://c2rsetup[.]officeapps[.]live[.]com/'
        $response.Output.path | Should -Be (
            [IO.Path]::GetFullPath((Join-Path $TestDrive 'office')))
        $response.Output.cache | Should -BeTrue
        $response.Output.downloadsCurrentInstaller | Should -BeTrue
    }

    It 'rejects unknown configuration before acquisition for <Name>' -ForEach @(
        @{ Name = 'MicrosoftActivation' }
        @{ Name = 'WindowsDebloat' }
        @{ Name = 'OfficeDeployment' }
    ) {
        $provider = Get-ProviderCatalog | Where-Object Name -EQ $Name

        $response = Invoke-TestBundledPreview $provider @{ Unexpected = $true }

        $response.Status | Should -Be 'Failed'
        $response.Diagnostics[0].code | Should -Be 'UnknownConfigurationField'
    }

    It 'lists a manifest without executing its entrypoint' {
        $root = Join-Path $TestDrive 'providers'
        $package = Join-Path $root 'acme'
        New-Item -ItemType Directory -Path $package -Force | Out-Null
        $sentinel = Join-Path $TestDrive 'executed'
        Set-Content -LiteralPath (Join-Path $package 'provider.ps1') -Encoding UTF8 -Value (
            "Set-Content -LiteralPath '$sentinel' -Value bad")
        Set-Content -LiteralPath (Join-Path $package 'provider.json') -Encoding UTF8 -Value (
            '{"schemaVersion":1,"name":"Acme","kind":"State","protocolVersion":2,' +
            '"script":"provider.ps1","operations":["capture","compare","apply"]}')

        $catalog = Get-ProviderCatalog -ProviderPath $root

        @($catalog | Where-Object Name -EQ 'Acme').Count | Should -Be 1
        Test-Path -LiteralPath $sentinel | Should -BeFalse
    }

    It 'rejects a provider name colliding with a built-in' {
        $root = Join-Path $TestDrive 'collision'
        $package = Join-Path $root 'registry'
        New-Item -ItemType Directory -Path $package -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $package 'provider.ps1') -Value ''
        Set-Content -LiteralPath (Join-Path $package 'provider.json') -Value (
            '{"schemaVersion":1,"name":"registry","kind":"State","protocolVersion":2,' +
            '"script":"provider.ps1","operations":["capture","compare","apply"]}')

        { Get-ProviderCatalog -ProviderPath $root } | Should -Throw '*DuplicateProvider*'
    }
}

Describe 'external provider process protocol' -Tag 'Boundary' {
    It 'forwards the Action envelope and arguments without reshaping them' {
        $root = Join-Path $TestDrive 'action-runtime'
        $package = Join-Path $root 'record'
        $record = Join-Path $TestDrive 'request.json'
        New-Item -ItemType Directory -Path $package -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $package 'provider.ps1') `
            -Encoding UTF8 -Value @"
`$request = [Console]::In.ReadToEnd() | ConvertFrom-Json
`$request | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath '$record' -Encoding UTF8
@{
    protocolVersion = 2
    requestId = `$request.requestId
    status = 'Succeeded'
    output = @{ echoed = `$request.input.configuration.Value; literal = '2026-11-06T12:34:56Z' }
    diagnostics = @()
} | ConvertTo-Json -Depth 10 -Compress
"@
        Set-Content -LiteralPath (Join-Path $package 'provider.json') `
            -Encoding UTF8 -Value (
            '{"schemaVersion":1,"name":"Record","kind":"Action","protocolVersion":2,' +
            '"script":"provider.ps1","operations":["run","preview"]}')
        $provider = Get-ProviderCatalog -ProviderPath $root |
            Where-Object Name -EQ 'Record'

        $value = -join @([char]0x4f60, [char]0x597d, [char]0x20, [char]0x220e)
        $oldEncoding = [Console]::InputEncoding
        try {
            [Console]::InputEncoding = New-Object Text.UnicodeEncoding($false, $true)
            $response = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Definition @{Use = 'Record'; With = @{Value = $value } } -Provider $provider -Arguments @('one', 'two')) -TimeoutSeconds 10
        } finally { [Console]::InputEncoding = $oldEncoding }
        $response.Status | Should -Be Succeeded
        $response.Output.echoed | Should -BeExactly $value
        $response.Output.literal | Should -BeOfType ([string])
        $response.Output.literal | Should -BeExactly '2026-11-06T12:34:56Z'

        $request = Get-Content -Raw -LiteralPath $record | ConvertFrom-Json
        $request.input.configuration.Value | Should -BeExactly $value
        @($request.input.arguments) | Should -Be @('one', 'two')
        $request.input.executionPolicy.timeoutSeconds | Should -Be 10
        $request.PSObject.Properties.Name | Should -Not -Contain 'mode'
        $request.input.executionPolicy.PSObject.Properties.Name |
            Should -Not -Contain 'allowUnverifiedCode'
        $temporaryDirectory = $request.input.executionPolicy.temporaryDirectory
        $temporaryDirectory | Should -Match 'winspec-provider-[0-9a-f-]+$'
        Test-Path -LiteralPath $temporaryDirectory | Should -BeFalse
    }

    Context 'response admission after bounded transport' {
        It 'rejects <Case> and removes its invocation directory' -ForEach @(
            @{Case = 'unknown field'; Kind = 'Action'; Operation = 'run'; Status = 'Succeeded'; Field = 'extra'; Value = $true; Code = 'InvalidProviderResponse' }
            @{Case = 'Action run Planned'; Kind = 'Action'; Operation = 'run'; Status = 'Planned'; Code = 'InvalidProviderStatus' }
            @{Case = 'Action preview Succeeded'; Kind = 'Action'; Operation = 'preview'; Status = 'Succeeded'; Code = 'InvalidProviderStatus' }
            @{Case = 'State capture Different'; Kind = 'State'; Operation = 'capture'; Status = 'Different'; Code = 'InvalidProviderStatus' }
            @{Case = 'State compare Succeeded'; Kind = 'State'; Operation = 'compare'; Status = 'Succeeded'; Code = 'InvalidProviderStatus' }
            @{Case = 'State apply Planned'; Kind = 'State'; Operation = 'apply'; Status = 'Planned'; Code = 'InvalidProviderStatus' }
            @{Case = 'array output'; Kind = 'Action'; Operation = 'run'; Status = 'Succeeded'; Field = 'output'; Value = @(); Code = 'InvalidProviderResponse' }
            @{Case = 'non-object diagnostic'; Kind = 'Action'; Operation = 'run'; Status = 'Succeeded'; Field = 'diagnostics'; Value = @('bad'); Code = 'InvalidProviderResponse' }
        ) {
            InModuleScope provider-runtime -Parameters @{Root = $TestDrive; Kind = $Kind; Operation = $Operation; Status = $Status; Field = $Field; Value = $Value; Code = $Code } {
                param($Root, $Kind, $Operation, $Status, $Field, $Value, $Code)
                Mock Invoke-BoundedProcess {
                    param($InputText, $Complete)
                    $request = $InputText | ConvertFrom-Json
                    $script:Response.requestId = $request.requestId
                    $script:ResponseTemporary = $request.input.executionPolicy.temporaryDirectory
                    & $Complete ([pscustomobject]@{ExitCode = 0; Stdout = ($script:Response | ConvertTo-Json -Depth 10 -Compress); Stderr = ''; StdoutTruncated = $false; StderrTruncated = $false })
                }
                $script:Response = @{protocolVersion = 2; status = $Status; output = @{}; diagnostics = @() }
                if ($Field) { $script:Response[$Field] = $Value }
                $provider = [pscustomobject]@{Name = 'Admission'; Kind = $Kind; Execution = 'Protocol'; Operations = @($Operation); EntryPointType = 'Executable'; EntryPoint = 'never-started.exe'; PackageRoot = $Root }
                $failure = $null
                try { Invoke-ExternalProvider $provider $Operation } catch { $failure = $_.Exception.Message }
                ($failure -split ':')[0] | Should -Be $Code
                Test-Path $script:ResponseTemporary | Should -BeFalse
                Should -Invoke Invoke-BoundedProcess -Times 1 -Exactly
            }
        }
    }

    It 'allows a provider to own and wait for a child process' {
        $root = Join-Path $TestDrive 'child-runtime'
        $package = Join-Path $root 'child'
        $sentinel = Join-Path $TestDrive 'child-finished'
        New-Item -ItemType Directory -Path $package -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $package 'child.ps1') `
            -Encoding UTF8 -Value @'
param([string]$Path)
Set-Content -LiteralPath $Path -Value 'finished'
'@
        Set-Content -LiteralPath (Join-Path $package 'provider.ps1') `
            -Encoding UTF8 -Value @'
$request = [Console]::In.ReadToEnd() | ConvertFrom-Json
$hostPath = (Get-Process -Id $PID).Path
$childPath = Join-Path $PSScriptRoot 'child.ps1'
& $hostPath -NoProfile -NonInteractive -File $childPath $request.input.configuration.sentinel
$exitCode = $LASTEXITCODE
@{
    protocolVersion = 2
    requestId = $request.requestId
    status = if ($exitCode -eq 0) { 'Succeeded' } else { 'Failed' }
    output = @{ childExitCode = $exitCode }
    diagnostics = @()
} | ConvertTo-Json -Depth 10 -Compress
'@
        Set-Content -LiteralPath (Join-Path $package 'provider.json') `
            -Encoding UTF8 -Value (
            '{"schemaVersion":1,"name":"Child","kind":"Action","protocolVersion":2,' +
            '"script":"provider.ps1","operations":["run"]}')
        $provider = Get-ProviderCatalog -ProviderPath $root |
            Where-Object Name -EQ 'Child'

        $result = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Definition @{ Use = 'Child'; With = @{ sentinel = $sentinel } } -Provider $provider) -TimeoutSeconds 10

        $result.Status | Should -Be 'Succeeded'
        (Get-Content -Raw -LiteralPath $sentinel).Trim() | Should -Be 'finished'
    }

    It 'times out without interpreting partial output as success' {
        $root = Join-Path $TestDrive 'timeout'
        $package = Join-Path $root 'slow'
        New-Item -ItemType Directory -Path $package -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $package 'provider.ps1') -Value (
            '[Console]::In.ReadToEnd() | Out-Null; Start-Sleep -Seconds 5')
        Set-Content -LiteralPath (Join-Path $package 'provider.json') -Value (
            '{"schemaVersion":1,"name":"Slow","kind":"Action","protocolVersion":2,' +
            '"script":"provider.ps1","operations":["run"]}')
        $provider = Get-ProviderCatalog -ProviderPath $root | Where-Object Name -EQ 'Slow'

        { Invoke-ExternalProvider -Provider $provider -Operation run -Input @{} -TimeoutSeconds 1 } |
            Should -Throw '*ProviderTimeout*'
    }

    It 'removes its temporary directory when request serialization exceeds the bound' {
        $provider = [pscustomobject]@{
            Name = 'NeverStarted'
            Operations = @('run')
            Execution = 'Protocol'
            EntryPointType = 'PowerShell'
            EntryPoint = Join-Path $TestDrive 'missing.ps1'
            PackageRoot = $TestDrive
        }
        $temporaryRoot = Join-Path $TestDrive 'provider-temporary-root'
        New-Item -ItemType Directory -Path $temporaryRoot | Out-Null
        $previousTemp = $env:TEMP
        $previousTmp = $env:TMP
        try {
            $env:TEMP = $temporaryRoot
            $env:TMP = $temporaryRoot
            { Invoke-ExternalProvider -Provider $provider -Operation run -Input @{
                    configuration = @{ value = ('x' * (4MB + 1)) }
                } -TimeoutSeconds 10 } |
                Should -Throw '*ProviderRequestTooLarge*'

            @(Get-ChildItem -LiteralPath $temporaryRoot -Directory `
                    -Filter 'winspec-provider-*').Count | Should -Be 0
        }
        finally {
            $env:TEMP = $previousTemp
            $env:TMP = $previousTmp
        }
    }
}

Describe 'bundled current-script execution' -Tag 'Boundary' {
    AfterEach {
        Stop-TestHttpServer $script:testServer
        $script:testServer = $null
    }

    It 'streams, identifies, forwards, waits, and cleans up using only the current endpoint' -ForEach @(
        @{ Name = 'MicrosoftActivation'; Official = 'https://get.activated.win/'; ExitCode = 0 }
        @{ Name = 'WindowsDebloat'; Official = 'https://debloat.raphi.re/'; ExitCode = 7 }
    ) {
        $bodyPath = Join-Path $TestDrive "$Name.ps1"
        $body = @"
param([string]`$First, [string]`$Second)
[Console]::Out.WriteLine("`$First|`$Second|`$PSCommandPath")
if ('$Name' -eq 'MicrosoftActivation') { [Console]::Out.Write(('x' * (1MB + 4096))) }
exit $ExitCode
"@
        [IO.File]::WriteAllText(
            $bodyPath, $body, (New-Object Text.UTF8Encoding($false)))
        $script:testServer = Start-TestHttpServer $bodyPath -RedirectCount 1
        $provider = New-CopiedBundledProvider $Name
        $entryText = [IO.File]::ReadAllText($provider.EntryPoint)
        [IO.File]::WriteAllText(
            $provider.EntryPoint,
            $entryText.Replace($Official, $script:testServer.Uri),
            (New-Object Text.UTF8Encoding($false)))

        $response = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Definition @{
                Use = $Name
                With = @{ Args = @('configured') }
            } -Provider $provider -Arguments @('forwarded') -DeclarationDirectory $TestDrive) -TimeoutSeconds 10

        $response.Status | Should -Be $(if ($ExitCode -eq 0) {
                'Succeeded'
            }
            else {
                'Failed'
            })
        $response.Output.requestedUri | Should -Be $script:testServer.Uri
        $response.Output.finalUri | Should -Match '/redirect-0$'
        $response.Output.receivedBytes | Should -Be (
            [IO.File]::ReadAllBytes($bodyPath).Length)
        $response.Output.receivedSha256 | Should -Be (
            Get-FileHash -LiteralPath $bodyPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $response.Output.digestVerified | Should -BeFalse
        $response.Output.exitCode | Should -Be $ExitCode
        @($response.Output.arguments) | Should -Be @('configured', 'forwarded')
        $parts = (($response.Output.stdout -split '\r?\n', 2)[0]).Trim() -split '[|]'
        $parts[0..1] | Should -Be @('configured', 'forwarded')
        Test-Path -LiteralPath $parts[2] | Should -BeFalse
        if ($Name -eq 'MicrosoftActivation') {
            $response.Output.stdout.Length | Should -Be 1MB
            $response.Output.stdoutTruncated | Should -BeTrue
        }
        @(Get-Content -LiteralPath $script:testServer.RequestLogPath).Count |
            Should -Be 2
    }

    It 'publishes a verified Office installer with <Scenario>' -ForEach @(
        @{Scenario = 'new cached target'; Existing = $false; Cache = $true; Fault = $false }
        @{Scenario = 'atomic replacement and benign execution'; Existing = $true; Cache = $false; Fault = $false }
        @{Scenario = 'failed copy preserving the old target'; Existing = $true; Cache = $true; Fault = $true }
    ) {
        $bodyPath = Join-Path $env:SystemRoot 'System32/where.exe'
        $script:testServer = Start-TestHttpServer $bodyPath
        $provider = New-CopiedBundledProvider 'OfficeDeployment'
        $lines = [Collections.Generic.List[string]]@(
            [IO.File]::ReadAllLines($provider.EntryPoint))
        $sourceLine = -1
        for ($index = 0; $index -lt $lines.Count; $index++) {
            if ($lines[$index] -match '^[$]sourceUri = ') {
                $sourceLine = $index
                break
            }
        }
        $sourceLine | Should -BeGreaterOrEqual 0
        $lines[$sourceLine] = '$sourceUri = [uri]''' + $script:testServer.Uri + ''''
        $lines.RemoveAt($sourceLine + 1)
        [IO.File]::WriteAllLines(
            $provider.EntryPoint, $lines, (New-Object Text.UTF8Encoding($false)))
        $target = Join-Path $TestDrive ('office-' + [guid]::NewGuid().ToString('N'))
        $installer = Join-Path $target 'OfficeSetup.exe'
        if ($Existing) {
            $null = New-Item -ItemType Directory -Path $target
            [IO.File]::WriteAllText($installer, 'previous installer')
            $previousHash = (Get-FileHash -LiteralPath $installer).Hash
        }
        if ($Fault) {
            $entryText = [IO.File]::ReadAllText($provider.EntryPoint)
            $faultText = $entryText.Replace('[IO.File]::Copy($download.Path, $staging, $false)',
                '[IO.File]::WriteAllText($staging, ''partial''); throw (New-WinSpecException ControlledPublicationFailure ''controlled copy failure'')')
            $faultText | Should -Not -BeExactly $entryText
            [IO.File]::WriteAllText($provider.EntryPoint, $faultText, (New-Object Text.UTF8Encoding($false)))
        }

        $response = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Definition @{
                Use = 'OfficeDeployment'
                With = @{ Path = $target; Cache = $Cache }
            } -Provider $provider -DeclarationDirectory $TestDrive) -TimeoutSeconds 10

        if ($Fault) {
            $response.Status | Should -Be Failed
            $response.Diagnostics[0].code | Should -Be ControlledPublicationFailure
            (Get-FileHash -LiteralPath $installer).Hash | Should -Be $previousHash
        }
        else {
            $response.Output.publisherVerified | Should -BeTrue
            $response.Output.digestVerified | Should -BeFalse
            $response.Output.cache | Should -Be $Cache
            (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash |
                Should -Be (Get-FileHash -LiteralPath $bodyPath -Algorithm SHA256).Hash
            if ($Cache) {
                $response.Status | Should -Be Succeeded
                $response.Output.PSObject.Properties.Name | Should -Not -Contain 'exitCode'
            }
            else {
                # where.exe is Microsoft-signed and harmless; no arguments fails.
                $response.Status | Should -Be Failed
                $response.Output.exitCode | Should -BeGreaterThan 0
            }
        }
        @(Get-ChildItem -LiteralPath $target -File).Name | Should -Be @('OfficeSetup.exe')
        @(Get-Content -LiteralPath $script:testServer.RequestLogPath).Count |
            Should -Be 1
    }

    It 'deletes a partial file when the download exceeds its byte bound' {
        $bodyPath = Join-Path $TestDrive 'oversize.bin'
        [IO.File]::WriteAllBytes($bodyPath, (New-Object byte[] 1025))
        $script:testServer = Start-TestHttpServer $bodyPath -OmitContentLength
        $downloadRoot = Join-Path $TestDrive 'bounded-download'
        $null = New-Item -ItemType Directory -Path $downloadRoot
        { Receive-WinSpecDownload -Uri $script:testServer.Uri `
                -Directory $downloadRoot -MaximumBytes 1024 `
                -TimeoutSeconds 10 } | Should -Throw '*DownloadTooLarge*'

        @(Get-ChildItem -LiteralPath $downloadRoot -File).Count | Should -Be 0
    }

    It 'shares the bundled deadline and removes the acquired Script on child timeout' {
        Import-Module (Join-Path $script:WinSpecRoot 'providers/bundled/common.psm1') -Prefix Test
        InModuleScope common -Parameters @{Root = $TestDrive } {
            param($Root)
            $script:Acquired = Join-Path $Root 'acquired.ps1'
            Set-Content $script:Acquired 'exit 0'
            Mock Get-BundledDownload {
                param($DeadlineTimer)
                $script:AcquisitionBudget = $DeadlineTimer
                @{Path = $script:Acquired }
            }
            Mock Invoke-BundledProcess {
                param($DeadlineTimer, $TimeoutSeconds)
                [object]::ReferenceEquals($DeadlineTimer, $script:AcquisitionBudget) | Should -BeTrue
                $TimeoutSeconds | Should -Be 1
                throw 'ChildTimeout: controlled'
            }
            $request = @{operation = 'run'; input = @{configuration = @{}; arguments = @(); executionPolicy = @{timeoutSeconds = 1; temporaryDirectory = $Root } } }
            { Invoke-BundledCurrentScript $request 'https://example.invalid/script.ps1' } | Should -Throw 'ChildTimeout:*'
            Test-Path $script:Acquired | Should -BeFalse
            Should -Invoke Invoke-BundledProcess -Times 1 -Exactly
        }
    }

    It 'bounds <Scenario> in the shared download transport' -ForEach @(
        @{ Scenario = 'slow-stream'; ChunkDelay = 300; HeaderDelay = 0 }
        @{ Scenario = 'stalled-headers'; ChunkDelay = 0; HeaderDelay = 5000 }
        @{ Scenario = 'stalled-body'; ChunkDelay = 5000; HeaderDelay = 0 }
    ) {
        $bodyPath = Join-Path $TestDrive 'delayed.bin'
        [IO.File]::WriteAllBytes($bodyPath, (New-Object byte[] 16384))
        $script:testServer = Start-TestHttpServer $bodyPath -ChunkDelayMilliseconds $ChunkDelay -HeaderDelayMilliseconds $HeaderDelay
        $directory = Join-Path $TestDrive $Scenario
        $null = New-Item -ItemType Directory $directory
        $timer = [Diagnostics.Stopwatch]::StartNew()
        { Receive-WinSpecDownload -Uri $script:testServer.Uri -Directory $directory -MaximumBytes 1MB -TimeoutSeconds 1 } |
            Should -Throw '*DownloadTimeout*'
        $timer.Elapsed.TotalSeconds | Should -BeLessThan 3.5
        @(Get-ChildItem -LiteralPath $directory -File).Count | Should -Be 0
    }

}

Describe 'core remote Script execution' -Tag 'Boundary' {
    AfterEach {
        Stop-TestHttpServer $script:testServer
        $script:testServer = $null
    }

    It 'shares the download budget with its child without whole-second flooring' {
        InModuleScope actions -Parameters @{ Root = $TestDrive } {
            param($Root)
            $script:Downloaded = Join-Path $Root 'remaining.ps1'
            Set-Content -LiteralPath $script:Downloaded -Value 'exit 0'
            Mock Get-RemoteScript {
                param($DeadlineTimer)
                $script:DownloadBudget = $DeadlineTimer
                [pscustomobject]@{ Path = $script:Downloaded; DurationMilliseconds = 250; Integrity = 'Pinned'; RequestedUri = 'https://example.invalid/test'; FinalUri = 'https://example.invalid/test'; Size = 6; Digest = ('0' * 64); DigestVerified = $true }
            }
            Mock Invoke-PowerShellScript {
                param($TimeoutSeconds, $DeadlineTimer)
                $TimeoutSeconds | Should -Be 1
                $DeadlineTimer | Should -BeOfType ([Diagnostics.Stopwatch])
                [object]::ReferenceEquals($DeadlineTimer, $script:DownloadBudget) | Should -BeTrue
                [pscustomobject]@{ Status = 'Succeeded'; ExitCode = 0; Stdout = ''; Stderr = ''; DurationMilliseconds = 1 }
            }
            $r = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Provider ([pscustomobject]@{Name = 'Script'; Kind = 'Action'; Execution = 'Core'; Operations = @('run', 'preview') }) -Definition @{Use = 'Script'; With = @{ Uri = 'https://example.invalid/test'; Sha256 = ('0' * 64) } }) -TimeoutSeconds 1
            $r.Status | Should -Be Succeeded
            Should -Invoke Invoke-PowerShellScript -Times 1 -Exactly
            Test-Path -LiteralPath $script:Downloaded | Should -BeFalse
        }
    }

    It 'streams and executes an HTTP Script when its digest is pinned' {
        $bodyPath = Join-Path $TestDrive 'pinned.ps1'
        [IO.File]::WriteAllText(
            $bodyPath, 'Write-Output $PSCommandPath',
            (New-Object Text.UTF8Encoding($false)))
        $script:testServer = Start-TestHttpServer $bodyPath -RedirectCount 1
        $digest = (Get-FileHash -LiteralPath $bodyPath -Algorithm SHA256).Hash

        $response = Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Provider ([pscustomobject]@{Name = 'Script'; Kind = 'Action'; Execution = 'Core'; Operations = @('run', 'preview') }) -Definition @{Use = 'Script'; With = @{
                    Uri = $script:testServer.Uri
                    Sha256 = $digest
                } }) -TimeoutSeconds 10

        $response.Status | Should -Be 'Succeeded'
        $response.Integrity | Should -Be 'Pinned'
        $response.RequestedUri | Should -Be $script:testServer.Uri
        $response.FinalUri | Should -Match '/redirect-0$'
        $response.ReceivedBytes | Should -Be (
            [IO.File]::ReadAllBytes($bodyPath).Length)
        $response.ReceivedSha256 | Should -Be $digest.ToLowerInvariant()
        $response.DigestVerified | Should -BeTrue
        $downloadedPath = $response.Stdout.Trim()
        Test-Path -LiteralPath $downloadedPath | Should -BeFalse
    }

    It 'rejects a wrong digest without executing the acquired Script' {
        $bodyPath = Join-Path $TestDrive 'wrong-digest.ps1'
        $sentinel = Join-Path $TestDrive 'must-not-run'
        Set-Content $bodyPath ("[IO.File]::WriteAllText('" + $sentinel.Replace("'", "''") + "','ran')")
        $script:testServer = Start-TestHttpServer $bodyPath
        $before = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'winspec-script-*.ps1').FullName
        { Invoke-WinSpecAction -Invocation (Resolve-WinSpecAction -Provider ([pscustomobject]@{Name = 'Script'; Kind = 'Action'; Execution = 'Core'; Operations = @('run', 'preview') }) -Definition @{Use = 'Script'; With = @{Uri = $script:testServer.Uri; Sha256 = ('0' * 64) } }) -TimeoutSeconds 10 } | Should -Throw '*Sha256Mismatch*'
        Test-Path $sentinel | Should -BeFalse
        $after = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'winspec-script-*.ps1').FullName
        @($after | Where-Object { $_ -notin $before }).Count | Should -Be 0
    }

    It 'sets the core acquisition limit and leaves execution inert after a rejected download' {
        InModuleScope actions {
            Mock Receive-WinSpecDownload { throw 'RemoteScriptTooLarge: controlled' }
            Mock Invoke-PowerShellScript { throw 'Unexpected script execution' }
            $provider = [pscustomobject]@{ Name = 'Script'; Kind = 'Action'; Execution = 'Core'; Operations = @('run', 'preview') }
            $action = Resolve-WinSpecAction -Provider $provider -Definition @{ Use = 'Script'; With = @{ Uri = 'https://example.invalid/script.ps1' } }
            { Invoke-WinSpecAction -Invocation $action } | Should -Throw '*RemoteScriptTooLarge*'
            Should -Invoke Receive-WinSpecDownload -Times 1 -Exactly -ParameterFilter { $MaximumBytes -eq 16MB -and $ErrorPrefix -eq 'RemoteScript' }
            Should -Invoke Invoke-PowerShellScript -Times 0 -Exactly
        }
    }
}
