param([string]$Repo, [string]$Fixture, [string]$Result)
$ErrorActionPreference = 'Stop'
$env:TEMP = $env:TMP = Join-Path $Fixture 'temp'
$null = [IO.Directory]::CreateDirectory($env:TEMP)
Import-Module (Join-Path $Repo 'src/provider-runtime.psm1')
$provider = [pscustomobject]@{
    Name = 'Lifecycle'; Kind = 'Action'; Execution = 'Protocol'; Operations = @('run')
    EntryPointType = 'Executable'; EntryPoint = (Join-Path $Fixture 'fixture.exe'); PackageRoot = $Fixture
}
# Only the test driver is shared. Every call still starts a fresh native Provider
# with its own working directory, invocation directory and operation deadline.
$results = foreach ($mode in 'noinput', 'orphan', 'bad', 'duplex') {
    $provider.PackageRoot = Join-Path $Fixture $mode
    $null = [IO.Directory]::CreateDirectory($provider.PackageRoot)
    Set-Content -LiteralPath (Join-Path $provider.PackageRoot 'mode.txt') -Value $mode
    $before = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'winspec-provider-*' | ForEach-Object FullName)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $r = [ordered]@{ mode = $mode; driverId = $PID }
    try {
        $value = Invoke-ExternalProvider $provider run -TimeoutSeconds $(if ($mode -in @('duplex', 'bad')) { 5 } else { 1 }) `
            -RequestInput @{ configuration = @{ blob = $(if ($mode -in @('noinput', 'duplex')) { 'b' * 2MB } else { '' }) } }
        $r.status = $value.status
        $r.length = $value.output.blob.Length
    }
    catch {
        $r.error = $_.Exception.Message
        $r.cleanupError = $_.Exception.Data['ProcessCleanupError']
    }
    finally {
        $r.elapsed = $timer.Elapsed.TotalSeconds
        $r.newDirectories = @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'winspec-provider-*' |
                Where-Object FullName -NotIn $before | ForEach-Object FullName)
        $r.rootId = [int](Get-Content -LiteralPath (Join-Path $provider.PackageRoot 'root.pid'))
        $childPath = Join-Path $provider.PackageRoot 'child.pid'
        $r.childId = if (Test-Path -LiteralPath $childPath) { [int](Get-Content -LiteralPath $childPath) } else { 0 }
        $r.liveIds = @(@($r.rootId, $r.childId) | Where-Object { $_ -gt 0 } |
                ForEach-Object { Get-Process -Id $_ -ErrorAction SilentlyContinue } | ForEach-Object Id)
    }
    $r
}
$results | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Result -Encoding utf8
