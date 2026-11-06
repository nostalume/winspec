BeforeAll {
    $script:Root = Join-Path $PSScriptRoot '../src'
    Import-Module (Join-Path $script:Root 'providers/bundled/common.psm1') -Prefix Audit
    Import-Module (Join-Path $script:Root 'actions.psm1')
    Import-Module (Join-Path $script:Root 'download.psm1')
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    function New-AuditRequest {
        @{protocolVersion = 2; requestId = [guid]::NewGuid().ToString(); operation = 'preview'; input = @{
                configuration = @{}; arguments = @(); executionPolicy = @{timeoutSeconds = 30; workingDirectory = $TestDrive; temporaryDirectory = $TestDrive }
            } }
    }
    function Read-AuditRequest {
        param([string]$Text)
        $original = [Console]::In
        $reader = New-Object IO.StringReader($Text)
        try { [Console]::SetIn($reader); Read-AuditBundledProviderRequest }
        finally { [Console]::SetIn($original); $reader.Dispose() }
    }
}

Describe 'shared download trust policy' -Tag Unit {
    It 'rejects an HTTPS downgrade before creating the next transport request' {
        InModuleScope download -Parameters @{Root = $TestDrive } {
            param($Root)
            $response = [pscustomobject]@{StatusCode = 302; Headers = @{Location = 'http://example.invalid/payload' }; Disposed = $false }
            $response | Add-Member ScriptMethod Dispose { $this.Disposed = $true }
            $pending = New-Object 'Threading.Tasks.TaskCompletionSource[object]'
            $pending.SetResult($response)
            $request = [pscustomobject]@{Timeout = 0; ReadWriteTimeout = 0; Pending = $pending; Aborted = $false }
            $request | Add-Member ScriptMethod GetResponseAsync { $this.Pending.Task }
            $request | Add-Member ScriptMethod Abort { $this.Aborted = $true }
            Mock New-WinSpecDownloadRequest { $request }
            { Receive-WinSpecDownload -Uri 'https://example.invalid/start' -Directory $Root -MaximumBytes 1024 -HttpsOnly } | Should -Throw '*InsecureDownloadRedirect*'
            Should -Invoke New-WinSpecDownloadRequest -Times 1 -Exactly -ParameterFilter { $Uri.Scheme -eq 'https' }
            Should -Invoke New-WinSpecDownloadRequest -Times 0 -Exactly -ParameterFilter { $Uri.Scheme -eq 'http' }
            $response.Disposed | Should -BeTrue
            @(Get-ChildItem -LiteralPath $Root -File).Count | Should -Be 0
        }
    }
}

Describe 'bundled Action admission and encoded result bounds' -Tag Unit {
    It 'admits a correlated request with literal arguments' {
        $request = New-AuditRequest
        $request.input.arguments = @('two words', '', '-Literal', '2026-11-06T12:34:56Z', '/Date(1700000000000)/')
        $actual = Read-AuditRequest ($request | ConvertTo-Json -Depth 8 -Compress)
        $actual.requestId | Should -Be $request.requestId
        @($actual.input.arguments) | Should -BeExactly $request.input.arguments
        $actual.input.arguments[3] | Should -BeOfType ([string])
        $actual.input.arguments[4] | Should -BeOfType ([string])
    }
    It 'rejects <Case> before an Action can acquire code' -ForEach @(
        @{Case = 'string version'; Field = 'protocolVersion'; Value = '2' }
        @{Case = 'old version'; Field = 'protocolVersion'; Value = 1 }
        @{Case = 'unknown operation'; Field = 'operation'; Value = 'capture' }
        @{Case = 'missing operation'; Field = 'operation'; Value = $null }
        @{Case = 'bad correlation'; Field = 'requestId'; Value = 'not-a-uuid' }
        @{Case = 'unknown envelope field'; Field = 'extra'; Value = $true }
    ) {
        $request = New-AuditRequest; $request[$Field] = $Value
        { Read-AuditRequest ($request | ConvertTo-Json -Depth 8 -Compress) } | Should -Throw
    }
    It 'rejects malformed configuration arguments and execution policy' -ForEach @(
        @{Field = 'configuration'; Value = @(1) }
        @{Field = 'arguments'; Value = 'scalar' }
        @{Field = 'arguments'; Value = @(1) }
        @{Field = 'executionPolicy'; Value = @{timeoutSeconds = '30'; workingDirectory = 'relative'; temporaryDirectory = 'relative' } }
    ) {
        $request = New-AuditRequest; $request.input[$Field] = $Value
        { Read-AuditRequest ($request | ConvertTo-Json -Depth 8 -Compress) } | Should -Throw
    }
    It 'rejects oversized input before decoding a large JSON object' {
        { Read-AuditRequest ('x' * (4MB + 1)) } | Should -Throw '*ProviderRequestTooLarge*'
    }
    It 'checks a direct helper operation before crossing the acquisition boundary' {
        InModuleScope common {
            Mock Get-BundledDownload { throw 'Acquisition must remain inert' }
            { Invoke-BundledCurrentScript -Request @{operation = 'unknown' } -Uri 'https://example.invalid/script.ps1' } | Should -Throw '*UnsupportedProviderOperation*'
            Should -Invoke Get-BundledDownload -Times 0 -Exactly
        }
    }
    It 'bounds the encoded envelope and preserves the completed Action outcome' {
        $request = New-AuditRequest; $request.operation = 'run'
        $nul = ('' + [char]0) * 1MB
        $text = Write-AuditBundledProviderResponse $request Succeeded @{stdout = $nul; stderr = $nul; stdoutTruncated = $false; stderrTruncated = $false; exitCode = 0 }
        [Text.Encoding]::UTF8.GetByteCount($text) | Should -BeLessOrEqual 4MB
        $response = $text | ConvertFrom-Json
        $response.status | Should -Be Succeeded
        $response.requestId | Should -Be $request.requestId
        $response.output.exitCode | Should -Be 0
        $response.output.stdoutTruncated | Should -BeTrue
        $response.output.stderrTruncated | Should -BeTrue
        $response.output.stdout.Length | Should -BeGreaterThan 0
        [int][char]$response.output.stdout[0] | Should -Be 0
    }
    It 'reports oversized metadata without implying that completed effects did not happen' {
        $request = New-AuditRequest; $request.operation = 'run'
        $text = Write-AuditBundledProviderResponse $request Succeeded @{metadata = ('x' * 4MB); exitCode = 0 }
        [Text.Encoding]::UTF8.GetByteCount($text) | Should -BeLessOrEqual 4MB
        $response = $text | ConvertFrom-Json
        $response.status | Should -Be Failed
        $response.output.operationStatus | Should -Be Succeeded
        $response.output.effectsMayHaveOccurred | Should -BeTrue
        $response.output.exitCode | Should -Be 0
        $response.diagnostics[0].code | Should -Be ProviderResponseTooLarge
    }
}

Describe 'resolved Action invocation and capture publication' -Tag Unit {
    It 'preserves the declaration base and separates private configured arguments from forwarding' {
        $provider = [pscustomobject]@{Name = 'Acme'; Kind = 'Action'; Execution = 'Protocol'; Operations = @('run') }
        $call = Resolve-WinSpecAction -Definition @{Use = 'Acme'; With = @{Args = @('configured') } } -Provider $provider -DeclarationDirectory $TestDrive -Arguments @('literal', '')
        $call.DeclarationDirectory | Should -Be $TestDrive
        @($call.Configuration.Args) | Should -Be @('configured')
        @($call.ForwardedArguments) | Should -Be @('literal', '')
        (Invoke-WinSpecAction -Invocation $call -DryRun).Opaque | Should -BeTrue
    }
    It 'rechecks a local Script before execution when its resolved file disappears' {
        $path = Join-Path $TestDrive 'removed.ps1'; Set-Content $path 'exit 0'
        $provider = [pscustomobject]@{Name = 'Script'; Kind = 'Action'; Execution = 'Core'; Operations = @('run', 'preview') }
        $call = Resolve-WinSpecAction -Definition @{Use = 'Script'; With = @{File = $path } } -Provider $provider
        Remove-Item -LiteralPath $path
        { Invoke-WinSpecAction -Invocation $call } | Should -Throw '*ScriptNotFound*'
    }
    It 'refuses a nonconfiguration observation before replacing a capture target' {
        & (Get-Module command) { param($Root) Import-Module (Join-Path $Root 'state.psm1') } $script:Root
        $path = Join-Path $TestDrive 'preserve.json'; Set-Content $path '{"SchemaVersion":2}'
        $before = (Get-FileHash -LiteralPath $path).Hash
        Mock Get-WinSpecObservedState -ModuleName command {
            [pscustomobject]@{Status = 'Succeeded'; Output = @{Values = @{Service = @{WSearch = @{State = 'paused'; Startup = 'manual' } } } }; Diagnostics = @() }
        }
        $result = Invoke-TestCommand @('capture', '-Output', $path, '-Force', '-Providers', 'Service', '-Json')
        $result.ExitCode | Should -Be 3
        $result.Result.diagnostics[0].code | Should -Be InvalidCapturedState
        (Get-FileHash -LiteralPath $path).Hash | Should -Be $before
    }
}
