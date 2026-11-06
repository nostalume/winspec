BeforeAll {
    . (Join-Path $PSScriptRoot 'TestSupport.ps1')
    $script:Repo = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    Import-Module (Join-Path $script:Repo 'src/provider-runtime.psm1')
    $script:Executable = Get-CurrentPowerShellPath
    function Invoke-DocumentationProcess {
        param([string]$Path, [string[]]$Arguments = @())
        Invoke-TestProcess -Executable $script:Executable -Path $Path -Arguments $Arguments -WorkingDirectory $script:Repo -TimeoutSeconds 90
    }
}

Describe 'Executable user documentation and CLI reference' -Tag 'Flow' {
    It 'runs the exact marked offline first-run guide with no live State or upstream' {
        $text = Get-Content -Raw -LiteralPath (Join-Path $script:Repo 'readme.md')
        $block = [regex]::Match($text, '(?s)<!-- executable: offline-tour -->\s*```powershell\r?\n(.*?)\r?\n```').Groups[1].Value
        $block | Should -Not -BeNullOrEmpty
        $lines = @('$ErrorActionPreference = ''Stop''')
        foreach ($line in $block -split '\r?\n') {
            $lines += $line
            if ($line.StartsWith('& $winspec ')) {
                $lines += 'if ($LASTEXITCODE -ne 0) { throw "OfflineTourFailed: $LASTEXITCODE" }'
            }
        }
        $path = Join-Path $TestDrive 'offline-tour.ps1'
        [IO.File]::WriteAllText($path, ($lines -join "`n"))
        $result = Invoke-DocumentationProcess $path
        $result.ExitCode | Should -Be 0 -Because ($result.Stderr + $result.Stdout)
        $result.Stderr | Should -BeNullOrEmpty
    }

    It 'checks the generated option reference without changing the file' {
        $api = Join-Path $script:Repo 'docs/API.md'
        $before = (Get-FileHash -LiteralPath $api).Hash
        $result = Invoke-DocumentationProcess (Join-Path $script:Repo 'tools/update-help-reference.ps1') @('-Check')
        $result.ExitCode | Should -Be 0
        $result.Stderr | Should -BeNullOrEmpty
        (Get-FileHash -LiteralPath $api).Hash | Should -Be $before
    }

    It 'resolves local links and section anchors in the maintained user/developer guides' {
        $files = @('readme.md', 'AGENTS.md', 'DEVELOPMENT.md', 'docs/API.md', 'docs/PROVIDERS.md')
        foreach ($name in $files) {
            $path = Join-Path $script:Repo $name
            $text = [IO.File]::ReadAllText($path)
            foreach ($link in [regex]::Matches($text, '(?<!!)\[[^\]]+\]\(([^)]+)\)')) {
                $target = $link.Groups[1].Value
                if ($target -match '^[a-z]+:') { continue }
                $parts = $target -split '#', 2
                $dest = if ($parts[0]) {
                    [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetDirectoryName($path)) ([Uri]::UnescapeDataString($parts[0]))))
                } else { $path }
                $current = $script:Repo
                foreach ($part in ($dest.Substring($current.Length).TrimStart('\', '/') -split '[\\/]')) {
                    @(Get-ChildItem -LiteralPath $current -Name -Force) -ccontains $part |
                        Should -BeTrue -Because "$name links to $target with its actual path casing"
                    $current = Join-Path $current $part
                }
                if ($parts.Count -eq 2 -and $parts[1]) {
                    $headings = @([regex]::Matches([IO.File]::ReadAllText($dest), '(?m)^#{1,6} (.+)\r?$') |
                            ForEach-Object { ($_.Groups[1].Value.Trim().ToLowerInvariant() -replace '[^\p{L}\p{N}_\- ]', '') -replace ' ', '-' })
                    $headings | Should -Contain $parts[1] -Because "$name links to $target"
                }
            }
        }
    }
}
