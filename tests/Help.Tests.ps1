BeforeAll {
    $script:Repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    Import-Module (Join-Path $script:Repo 'src/cli.psm1')
    Import-Module (Join-Path $script:Repo 'src/provider-runtime.psm1')
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
}

Describe 'static Help admission and structure' -Tag 'Unit', 'Quick' {
    It 'describes the current <Topic> command without importing effects' -ForEach @(
        @{ Topic = 'capture' }, @{ Topic = 'status' }, @{ Topic = 'validate' },
        @{ Topic = 'diff' }, @{ Topic = 'apply' }, @{ Topic = 'run' },
        @{ Topic = 'workflow' }, @{ Topic = 'merge' }, @{ Topic = 'providers' },
        @{ Topic = 'actions' }, @{ Topic = 'rollback' }, @{ Topic = 'help' }
    ) {
        $before = @(Get-Module).Count
        $r = Get-WinSpecHelp -Topic $Topic -Json
        $r.schemaVersion | Should -Be 1
        $r.command | Should -Be help
        $r.status | Should -Be Succeeded
        $r.results.help.topic | Should -Be $Topic
        @($r.diagnostics).Count | Should -Be 0
        $r.results.help.options.name | Should -Contain '-help'
        foreach ($option in $r.results.help.options) {
            $option.valueType | Should -BeIn @('Switch', 'String', 'Integer', 'List')
        }
        @(Get-Module).Count | Should -Be $before
    }

    It 'lists every command once in the structured inventory' {
        $help = (Get-WinSpecHelp -Json).results.help
        @($help.commands).Count | Should -Be 12
        @($help.commands.name | Select-Object -Unique).Count | Should -Be 12
    }

    It 'admits both supported help selection forms' {
        $first = Read-WinSpecInvocation @('help', 'run', '-Json')
        $second = Read-WinSpecInvocation @('run', '-Help', '-Json')
        $first.Result | Should -BeNullOrEmpty
        $second.Result | Should -BeNullOrEmpty
        $first.Values.Target | Should -Be run
        $second.Values.Command | Should -Be run
        $second.Values.Help | Should -BeTrue
    }
}

Describe 'fresh host adapter boundaries' -Tag 'Boundary' {
    It 'keeps Help independent from configuration, discovery and command modules' {
        $isolated = Join-Path $TestDrive 'help-only'
        $null = New-Item -ItemType Directory -Path $isolated
        foreach ($file in 'winspec.ps1', 'cli.psm1') {
            Copy-Item (Join-Path $script:Repo "src/$file") $isolated
        }
        $sentinel = Join-Path $TestDrive 'effect.txt'
        $poison = "[IO.File]::WriteAllText('$($sentinel.Replace("'", "''"))', 'started'); throw 'unexpected effect'"
        foreach ($module in 'command', 'spec', 'schema', 'provider-runtime', 'console') {
            Set-Content (Join-Path $isolated "$module.psm1") $poison
        }
        $r = Invoke-TestProcess -Path (Join-Path $isolated 'winspec.ps1') -Arguments @('help', 'run', '-Json')
        $r.ExitCode | Should -Be 0
        $r.Stderr | Should -BeNullOrEmpty
        $d = ConvertFrom-Json -InputObject $r.Stdout -ErrorAction Stop
        $d.status | Should -Be Succeeded
        $d.command | Should -Be help
        $d.results.help.topic | Should -Be run
        $alias = Invoke-TestProcess -Path (Join-Path $isolated 'winspec.ps1') -Arguments @('run', '-Help', '-Json')
        $alias.ExitCode | Should -Be 0
        $alias.Stderr | Should -BeNullOrEmpty
        $d = ConvertFrom-Json -InputObject $alias.Stdout -ErrorAction Stop
        $d.command | Should -Be run
        $d.status | Should -Be Succeeded
        $d.results.help.topic | Should -Be run
        Test-Path $sentinel | Should -BeFalse
    }
}
