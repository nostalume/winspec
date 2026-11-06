BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../src/cli.psm1')
}

Describe 'explicit CLI selection' -Tag 'Unit', 'Quick' {
    It 'admits exactly one run selector, with Spec only for a name' {
        for ($mask = 0; $mask -lt 32; $mask++) {
            $tokens = @('run')
            if ($mask -band 1) { $tokens += 'hello.ps1' }
            if ($mask -band 2) { $tokens += @('-File', './hello.ps1') }
            if ($mask -band 4) { $tokens += @('-Uri', 'https://example.test/hello.ps1') }
            if ($mask -band 8) { $tokens += @('-Provider', 'Acme') }
            if ($mask -band 16) { $tokens += @('-Spec', './machine.psd1') }
            $r = Read-WinSpecInvocation $tokens
            $expected = $mask -in @(17, 2, 4, 8)
            ($null -eq $r.Result) | Should -Be $expected -Because "selector mask $mask"
            if ($mask -eq 17) { $r.Values.RunSelection | Should -Be Named; $r.Values.Target | Should -BeExactly 'hello.ps1' }
        }
    }

    It 'rejects <Case> before loading configuration or providers' -ForEach @(
        @{ Case = 'positional Spec'; Tokens = @('validate', 'machine.psd1'); Code = 'UnexpectedOperand' }
        @{ Case = 'missing Spec'; Tokens = @('diff'); Code = 'MissingOption' }
        @{ Case = 'capture without output'; Tokens = @('capture'); Code = 'MissingOption' }
        @{ Case = 'merge Force without output'; Tokens = @('merge', '-Spec', 'a.psd1', '-Against', 'b.psd1', '-Force'); Code = 'InvalidOption' }
        @{ Case = 'union'; Tokens = @('merge', '-Spec', 'a.psd1', '-Against', 'b.psd1', '-Strategy', 'union'); Code = 'InvalidStrategy' }
        @{ Case = 'local pin'; Tokens = @('run', '-File', 'a.ps1', '-Sha256', ('0' * 64)); Code = 'InvalidOption' }
        @{ Case = 'named Interactive'; Tokens = @('run', 'a', '-Spec', 'a.psd1', '-Interactive'); Code = 'InvalidSelection' }
        @{ Case = 'URI Interactive'; Tokens = @('run', '-Uri', 'https://example.test/a.ps1', '-Interactive'); Code = 'InvalidSelection' }
        @{ Case = 'interactive JSON'; Tokens = @('run', '-File', 'a.ps1', '-Interactive', '-Json'); Code = 'InteractiveOutputConflict' }
        @{ Case = 'interactive plan'; Tokens = @('run', '-File', 'a.ps1', '-Interactive', '-DryRun'); Code = 'InteractiveOutputConflict' }
        @{ Case = 'script provider roots'; Tokens = @('run', '-File', 'a.ps1', '-ProviderPath', 'providers'); Code = 'InvalidOption' }
        @{ Case = 'untrusted URI scheme'; Tokens = @('run', '-Uri', 'file:///a.ps1'); Code = 'InvalidScriptUri' }
        @{ Case = 'unpinned HTTP'; Tokens = @('run', '-Uri', 'http://example.test/a.ps1'); Code = 'InsecureRemoteScript' }
        @{ Case = 'bad pin'; Tokens = @('run', '-Uri', 'https://example.test/a.ps1', '-Sha256', 'bad'); Code = 'InvalidSha256' }
        @{ Case = 'duplicate scalar'; Tokens = @('validate', '-Spec', 'a', '-Spec', 'b'); Code = 'DuplicateOption' }
        @{ Case = 'duplicate switch'; Tokens = @('providers', '-Json', '-jSoN'); Code = 'DuplicateOption' }
        @{ Case = 'missing option value'; Tokens = @('validate', '-Spec', '-Json'); Code = 'MissingOptionValue' }
        @{ Case = 'empty option value'; Tokens = @('validate', '-Spec', ''); Code = 'InvalidOptionValue' }
        @{ Case = 'empty list member'; Tokens = @('status', '-Providers', 'Registry,,Service'); Code = 'InvalidOptionValue' }
        @{ Case = 'fractional timeout'; Tokens = @('run', '-File', 'a.ps1', '-TimeoutSeconds', '1.5'); Code = 'InvalidOptionValue' }
        @{ Case = 'zero timeout'; Tokens = @('run', '-File', 'a.ps1', '-TimeoutSeconds', '0'); Code = 'InvalidTimeout' }
        @{ Case = 'unknown option'; Tokens = @('providers', '-All'); Code = 'UnknownOption' }
        @{ Case = 'non-run separator'; Tokens = @('providers', '--'); Code = 'UnexpectedArguments' }
        @{ Case = 'both restore selectors'; Tokens = @('rollback', '-Last', '-SequenceNumber', '1'); Code = 'InvalidRollbackTarget' }
        @{ Case = 'zero restore sequence'; Tokens = @('rollback', '-SequenceNumber', '0'); Code = 'InvalidSequenceNumber' }
    ) {
        $r = Read-WinSpecInvocation $Tokens
        $r.ExitCode | Should -Be 2
        $r.Result.status | Should -Be Failed
        $r.Result.diagnostics[0].code | Should -Be $Code
    }

    It 'preserves forwarded tokens and package paths and deduplicates selection' {
        $args = @('-Json', '-Help', '', 'two words', 'a"b', 'tail\')
        $r = Read-WinSpecInvocation (@('run', '-File', 'a.ps1', '--') + $args)
        $r.Result | Should -BeNullOrEmpty
        $r.Values.Json | Should -BeFalse
        $r.Values.RemainingArguments | Should -Be $args
        $r = Read-WinSpecInvocation @('status', '-Providers', ' Registry,registry ', '-Providers', 'Service',
            '-ProviderPath', './provider,packages', '-ProviderPath', './other packages', '-ProviderPath', './PROVIDER,PACKAGES')
        $r.Result | Should -BeNullOrEmpty
        $r.Values.Providers | Should -Be @('Registry', 'Service')
        $r.Values.ProviderPath | Should -Be @('./provider,packages', './other packages')
    }
}
