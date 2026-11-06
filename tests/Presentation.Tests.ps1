BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/console.psm1')
    Import-Module (Join-Path $PSScriptRoot '../src/provider-runtime.psm1')
    Import-Module (Join-Path $PSScriptRoot '../src/actions.psm1')
}

Describe 'presentation has no operation ownership' -Tag 'Unit' {
    It 'preserves receipts and context without loading operation modules' {
        $result = [ordered]@{
            schemaVersion = 1; command = 'workflow'; status = 'Failed'; diagnostics = @()
            results = @{Name = 'setup'; Steps = @(
                    @{Index = 0; Kind = 'Run'; Name = 'hello'; Status = 'Succeeded'; Result = @{Stdout = 'child'; Stderr = 'child note'; ExitCode = 0 } }
                    @{Index = 1; Kind = 'Apply'; Status = 'Failed'; Result = @{Providers = @(@{Name = 'Private'; Status = 'Failed'; Diagnostics = @(@{code = 'TestFailure'; message = 'controlled'; resource = 'resource' }) }) } }
                    @{Index = 2; Kind = 'Capture'; Status = 'Skipped' }
                ) }
        }
        $context = @{ Spec = (Join-Path $TestDrive 'machine.json'); Target = 'setup' }
        $before = $result | ConvertTo-Json -Depth 30 -Compress
        $beforeContext = $context | ConvertTo-Json -Compress
        $modules = @(Get-Module).Count
        foreach ($width in 80, 120) {
            $stdout = New-Object IO.StringWriter
            $stderr = New-Object IO.StringWriter
            try { Write-WinSpecHumanResult $result $context -ExitCode 3 -OutputWriter $stdout -ErrorWriter $stderr -Width $width }
            finally { $stdout.Dispose(); $stderr.Dispose() }
        }
        ($result | ConvertTo-Json -Depth 30 -Compress) | Should -BeExactly $before
        ($context | ConvertTo-Json -Compress) | Should -BeExactly $beforeContext
        @(Get-Module).Count | Should -Be $modules
        @(Get-ChildItem $TestDrive).Count | Should -Be 0
    }
}

Describe 'operation progress observation' -Tag 'Boundary' {
    It 'reports initial and throttled elapsed callbacks without changing the receipt' {
        $path = Join-Path $TestDrive 'wait.ps1'
        Set-Content $path 'Start-Sleep -Milliseconds 1100; [Console]::Write("payload")'
        $events = New-Object Collections.ArrayList
        $observer = { param($Activity, $Elapsed, $Budget) $null = $events.Add(@{Activity = $Activity; Elapsed = $Elapsed; Budget = $Budget }) }.GetNewClosure()
        $receipt = Invoke-PowerShellScript $path -TimeoutSeconds 15 -Progress $observer
        $receipt.ExitCode | Should -Be 0
        $receipt.Stdout | Should -Be 'payload'
        $events.Count | Should -BeGreaterOrEqual 2
        $events[0].Elapsed | Should -Be 0
        foreach ($event in $events) { $event.Budget | Should -Be 15 }
        $receipt.PSObject.Properties.Name | Should -Not -Contain 'Progress'
    }
}
