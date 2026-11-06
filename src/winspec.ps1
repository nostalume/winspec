#!/usr/bin/env pwsh
Import-Module (Join-Path $PSScriptRoot 'cli.psm1') -ErrorAction Stop
$width = if ([Console]::IsOutputRedirected) { 80 } else { [Math]::Max(40, [Console]::WindowWidth) }
$outcome = Read-WinSpecInvocation -Arguments $args -BaseDirectory $PWD.Path
$invocation = $outcome.Values
if (-not $outcome.Result -and ($invocation.Help -or $invocation.Command -eq 'help')) {
    try {
        $topic = if ($invocation.Command -ne 'help') { $invocation.Command } else { $invocation.Target }
        $help = Get-WinSpecHelp -Topic $topic -Json:$invocation.Json -Command $invocation.Command -Width $width
        if ($invocation.Json) { $help | ConvertTo-Json -Depth 16 -Compress }
        else { $help }
        exit 0
    }
    catch {
        $message = $_.Exception.Message
        $outcome.ExitCode = 2
        $outcome.Result = New-WinSpecResult $invocation.Command 'Failed' @{} @(@{
                severity = 'error'; code = ($message -split ':')[0]; message = $message
            })
    }
}
if (-not $invocation.Json) { Import-Module (Join-Path $PSScriptRoot 'console.psm1') -ErrorAction Stop }
if (-not $outcome.Result) {
    Import-Module (Join-Path $PSScriptRoot 'command.psm1') -ErrorAction Stop
    $progress = $null
    $confirmAuthorization = $null
    if (-not $invocation.Json -and -not [Console]::IsOutputRedirected -and -not [Console]::IsErrorRedirected) {
        $identity = $invocation.Command
        if ($invocation.Target) { $identity += " $($invocation.Target)" }
        $progress = {
            param($Activity, $Elapsed, $Budget)
            Write-WinSpecHumanWait -Identity $identity -Activity $Activity -Elapsed $Elapsed -Budget $Budget
        }.GetNewClosure()
        if ($invocation.Command -eq 'apply' -and -not $invocation.DryRun -and -not [Console]::IsInputRedirected) {
            $confirmAuthorization = {
                param($Name, $Startup)
                (Read-Host "Request Windows authorization to set Service $Name startup to $Startup and continue this apply? [y/N]") -in @('y', 'yes')
            }
        }
    }
    $outcome = Invoke-WinSpecCommand -Invocation $invocation -Progress $progress -ConfirmAuthorization $confirmAuthorization
}
if ($invocation.Json) { $outcome.Result | ConvertTo-Json -Depth 64 -Compress }
else { Write-WinSpecHumanResult $outcome.Result $outcome.Context -ExitCode $outcome.ExitCode -Width $width }
exit $outcome.ExitCode
