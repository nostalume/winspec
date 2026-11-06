# Human projection only. Never load configuration, discover providers or perform
# an operation here. Context is supplied by the CLI's existing decision owner;
# the result document remains owned by the machine interface.
function Get-HumanField {
    param($Value, [string]$Name, $Default = $null)
    if ($null -eq $Value) { return $Default }
    if ($Value -is [Collections.IDictionary]) {
        if ($Value.Contains($Name)) { return $Value[$Name] }
        return $Default
    }
    $property = $Value.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $Default
}

function ConvertTo-HumanText {
    param($Value)
    $text = ([string]$Value).Replace("`r`n", "`n")
    $text = [regex]::Replace($text, '(?i)https?://[^\s"''<>]+', {
            param($match)
            $uri = $null
            if ([uri]::TryCreate($match.Value, [UriKind]::Absolute, [ref]$uri)) {
                $builder = New-Object UriBuilder($uri)
                $builder.UserName = ''
                $builder.Password = ''
                $builder.Query = ''
                $builder.Fragment = ''
                return $builder.Uri.AbsoluteUri
            }
            return '[invalid URI]'
        })
    # Escape terminal controls, including CR, ANSI/OSC and bidi formatting.
    [regex]::Replace($text, '[\x00-\x08\x0b-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]', {
            param($match)
            '\u{0:x4}' -f [int][char]$match.Value
        })
}

function Get-HumanCell {
    param($Value)
    $text = if ($null -eq $Value) { 'null' }
    elseif ($Value -is [bool]) { ([string]$Value).ToLowerInvariant() }
    elseif ($Value -is [Collections.IDictionary]) { "object ($($Value.Count) fields; use -Json)" }
    elseif ($Value -is [pscustomobject] -and $Value -isnot [string]) { "object ($(@($Value.PSObject.Properties).Count) fields; use -Json)" }
    elseif ($Value -is [Collections.IList]) { "list ($($Value.Count) items; use -Json)" }
    else { ConvertTo-HumanText $Value }
    $text = $text.Replace("`n", '\n').Replace("`t", '\t')
    if ($text.Length -gt 256) {
        $suffix = '... [display truncated; use -Json]'
        $length = 256 - $suffix.Length
        if ([char]::IsHighSurrogate($text[$length - 1])) { $length-- }
        return $text.Substring(0, $length) + $suffix
    }
    return $text
}

function Write-HumanLine {
    param([IO.TextWriter]$Writer, [string]$Text)
    $Writer.WriteLine((ConvertTo-HumanText $Text).Replace("`n", '\n').Replace("`t", '\t'))
}

function Get-HumanQuotedArgument {
    param([string]$Value, [switch]$Always)
    if (-not $Always -and $Value -match '^[A-Za-z0-9_.-]+$') { return $Value }
    # Copyable Next commands use PowerShell quoting, never executable config.
    '"' + $Value.Replace('`', '``').Replace('$', '`$').Replace('"', '`"') + '"'
}

function Get-HumanPlanCommand {
    param([hashtable]$Context, [switch]$Apply)
    $spec = Get-HumanQuotedArgument $Context.Spec -Always
    $command = if ($Apply) { "winspec apply -Spec $spec" }
    else { "winspec run $(Get-HumanQuotedArgument $Context.NextAction) -Spec $spec" }
    if ($Apply -and $Context.Providers.Count) {
        $command += " -Providers $(Get-HumanQuotedArgument ($Context.Providers -join ','))"
    }
    foreach ($path in $Context.ProviderPath) {
        $command += " -ProviderPath $(Get-HumanQuotedArgument $path -Always)"
    }
    return "$command -DryRun"
}

function Write-HumanTable {
    param([IO.TextWriter]$Writer, [string[]]$Columns, [object[]]$Rows, [int]$Total = -1, [int]$Width = 80)
    $shown = @($Rows | Select-Object -First 100)
    if ($Total -lt 0) { $Total = @($Rows).Count }
    $widths = @($Columns | ForEach-Object { $_.Length })
    $unicode = $false
    $cells = @(foreach ($row in $shown) {
            $values = @()
            for ($i = 0; $i -lt $Columns.Count; $i++) {
                $value = Get-HumanCell (Get-HumanField $row $Columns[$i])
                $widths[$i] = [Math]::Max($widths[$i], $value.Length)
                if ($value -match '[^\x20-\x7e]') { $unicode = $true }
                $values += $value
            }
            , $values
        })
    $totalWidth = ($widths | Measure-Object -Sum).Sum + 2 * ($Columns.Count - 1)
    if ($unicode -or $totalWidth -gt $Width) {
        foreach ($row in $cells) {
            for ($i = 0; $i -lt $Columns.Count; $i++) { Write-HumanLine $Writer ("{0}: {1}" -f $Columns[$i], $row[$i]) }
            $Writer.WriteLine()
        }
    }
    elseif ($shown.Count) {
        $Writer.WriteLine((@($(for ($i = 0; $i -lt $Columns.Count; $i++) { $Columns[$i].PadRight($widths[$i]) })) -join '  ').TrimEnd())
        foreach ($row in $cells) {
            $Writer.WriteLine((@($(for ($i = 0; $i -lt $Columns.Count; $i++) { $row[$i].PadRight($widths[$i]) })) -join '  ').TrimEnd())
        }
    }
    if ($Total -gt $shown.Count) { $Writer.WriteLine("... $($Total - $shown.Count) more rows; use -Json.") }
}

function Add-HumanLeaves {
    param($Value, [string]$Path, [hashtable]$Buffer, [int]$Depth = 0)
    $keys = @()
    if ($Value -is [Collections.IDictionary]) { $keys = @($Value.Keys | Sort-Object) }
    elseif ($Value -is [pscustomobject]) { $keys = @($Value.PSObject.Properties.Name | Sort-Object) }
    elseif ($Value -is [Collections.IList]) { $keys = @(0..($Value.Count - 1) | Where-Object { $_ -ge 0 -and $_ -lt $Value.Count }) }
    if ($keys.Count -gt 0 -and $Depth -lt 64) {
        foreach ($key in $keys) {
            # Input configuration and argument vectors are not default output.
            if ([string]$key -in @('With', 'Args', 'Arguments', 'Configuration')) { continue }
            $next = if ($Path) { "$Path.$key" } else { [string]$key }
            $child = if ($Value -is [Collections.IList]) { $Value[[int]$key] } else { Get-HumanField $Value $key }
            Add-HumanLeaves $child $next $Buffer ($Depth + 1)
        }
        return
    }
    $Buffer.Total++
    if ($Buffer.Rows.Count -lt 100) {
        $display = if ($Depth -ge 64) { '[display depth limit]' }
        elseif ($Value -is [Collections.IDictionary] -or $Value -is [pscustomobject]) { '(empty object)' }
        elseif ($Value -is [Collections.IList]) { '(empty list)' }
        else { $Value }
        $null = $Buffer.Rows.Add([pscustomobject]@{ Key = $Path; Value = $display; Resource = $Path; Observed = $display })
    }
}

function Get-HumanSegment {
    param([string]$Text, [int]$Budget, [switch]$Tail)
    $encoding = New-Object Text.UTF8Encoding($false)
    $low = 0
    $high = [Math]::Min($Text.Length, $Budget)
    while ($low -lt $high) {
        $length = [int][Math]::Ceiling(($low + $high) / 2.0)
        $part = if ($Tail) { $Text.Substring($Text.Length - $length) } else { $Text.Substring(0, $length) }
        if ($encoding.GetByteCount((ConvertTo-HumanText $part)) -le $Budget) { $low = $length }
        else { $high = $length - 1 }
    }
    # Do not split a UTF-16 surrogate pair at a head/tail boundary.
    if ($low -gt 0 -and $low -lt $Text.Length) {
        $boundary = if ($Tail) { $Text.Length - $low } else { $low - 1 }
        if (($Tail -and [char]::IsLowSurrogate($Text[$boundary])) -or
            (-not $Tail -and [char]::IsHighSurrogate($Text[$boundary]))) { $low-- }
    }
    $part = if ($Tail) { $Text.Substring($Text.Length - $low) } else { $Text.Substring(0, $low) }
    [pscustomobject]@{ Text = (ConvertTo-HumanText $part); Bytes = $encoding.GetByteCount($part) }
}

function Write-HumanPayload {
    param([IO.TextWriter]$Writer, [string]$Label, [string]$Text, [bool]$CaptureTruncated = $false, [int]$Budget = 8192)
    if ($Text) {
        $encoding = New-Object Text.UTF8Encoding($false)
        $bytes = $encoding.GetByteCount($Text)
        $head = Get-HumanSegment $Text $Budget
        if ($Label -eq 'Reason:' -and $head.Bytes -eq $bytes) {
            $Writer.WriteLine('Reason: ' + $head.Text.TrimEnd("`n"))
            if ($CaptureTruncated) { $Writer.WriteLine('Warning: child capture itself was truncated; discarded bytes cannot be recovered.') }
            return
        }
        $Writer.WriteLine($Label)
        if ($head.Bytes -eq $bytes) {
            foreach ($line in ($head.Text.TrimEnd("`r", "`n") -split "`n")) { $Writer.WriteLine("  $line") }
        }
        else {
            $head = Get-HumanSegment $Text ([int]($Budget / 2))
            $tail = Get-HumanSegment $Text ([int]($Budget / 2)) -Tail
            foreach ($line in ($head.Text -split "`n")) { $Writer.WriteLine("  $line") }
            $Writer.WriteLine("... display omitted $($bytes - $head.Bytes - $tail.Bytes) captured bytes; use -Json for retained output.")
            foreach ($line in ($tail.Text.TrimEnd("`r", "`n") -split "`n")) { $Writer.WriteLine("  $line") }
        }
    }
    if ($CaptureTruncated) { $Writer.WriteLine('Warning: child capture itself was truncated; discarded bytes cannot be recovered.') }
}

function Write-HumanDiagnostics {
    param([IO.TextWriter]$Writer, [object[]]$Diagnostics, [string]$Resource, [string]$HeaderCode,
        [hashtable]$Budget, [string]$Owner)
    if (-not $Owner) { $Owner = $Resource }
    foreach ($diagnostic in $Diagnostics) {
        if ($null -eq $diagnostic) { continue }
        $code = [string](Get-HumanField $diagnostic 'code')
        $message = [string](Get-HumanField $diagnostic 'message')
        $subject = [string](Get-HumanField $diagnostic 'subject')
        if (-not $subject) { $subject = [string](Get-HumanField $diagnostic 'resource') }
        if (-not $subject) { $subject = $Resource }
        $identity = "$($Owner.Length):$Owner|$($subject.Length):$subject|$($code.Length):$code"
        if (-not $Budget.Seen.Add("$identity|$($message.Length):$message")) { continue }
        if ($Budget.Count -ge 100) { $Budget.Omitted++; continue }
        $Budget.Count++
        if ($subject) { Write-HumanLine $Writer "Resource: $(Get-HumanCell $subject)" }
        if ($code -and $code -ne $HeaderCode -and $Budget.Codes.Add($identity)) { Write-HumanLine $Writer "Code: $(Get-HumanCell $code)" }
        if ($message -eq $code -and $HeaderCode -eq $code) { continue }
        $prefix = $code + ':'
        if ($code -and $message.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
            $message = $message.Substring($prefix.Length).Trim()
        }
        Write-HumanPayload $Writer 'Reason:' $message -Budget 4096
    }
}

function Get-HumanDifferences {
    param($Comparison)
    foreach ($provider in @(Get-HumanField $Comparison 'Providers')) {
        foreach ($difference in @(Get-HumanField $provider 'Differences')) {
            if ($null -eq $difference) { continue }
            $path = [string](Get-HumanField $difference Path 'not reported')
            if ($provider.Name -and -not $path.StartsWith($provider.Name + '.', [StringComparison]::OrdinalIgnoreCase)) { $path = "$($provider.Name).$path" }
            [pscustomobject]@{
                Resource = $path
                Observed = Get-HumanField $difference 'SystemValue' (Get-HumanField $difference 'observed' '(absent)')
                Desired = Get-HumanField $difference 'ConfigValue' (Get-HumanField $difference 'desired' '(absent)')
                Against = Get-HumanField $difference 'SystemValue' (Get-HumanField $difference 'observed' '(absent)')
                Spec = Get-HumanField $difference 'ConfigValue' (Get-HumanField $difference 'desired' '(absent)')
            }
        }
    }
}

function Write-WinSpecHumanResult {
    param($Result, [hashtable]$Context = @{}, [int]$ExitCode = 0,
        [IO.TextWriter]$OutputWriter = [Console]::Out, [IO.TextWriter]$ErrorWriter = [Console]::Error,
        [int]$Width = 80)
    $command = [string]$Result.command
    $value = $Result.results
    $failed = $Result.status -in @('Failed', 'Error')
    $planned = $Result.status -eq 'Planned'
    $spec = [string]$Context.Spec
    $identity = if ($spec) { [IO.Path]::GetFileName($spec) } else { '' }
    $writer = if ($failed) { $ErrorWriter } else { $OutputWriter }
    $diagnostics = @($Result.diagnostics | Where-Object { $null -ne $_ })
    $budget = @{ Count = 0; Omitted = 0; Seen = (New-Object 'Collections.Generic.HashSet[string]'); Codes = (New-Object 'Collections.Generic.HashSet[string]') }
    if ($failed) {
        $code = if ($diagnostics.Count) { [string](Get-HumanField $diagnostics[0] code) } else { '' }
        $label = if ($Context.Target) { " $($Context.Target)" } else { '' }
        Write-HumanLine $writer "$command$label failed$(if ($code) { " ($code)" })"
        if ($spec) { Write-HumanLine $writer "Configuration: $spec" }
        Write-HumanDiagnostics $writer $diagnostics -HeaderCode $code -Budget $budget
        if ($code -eq 'UnknownAction' -and $spec) {
            Write-HumanLine $writer "Check: winspec actions -Spec $(Get-HumanQuotedArgument $spec -Always)"
        }
        elseif ($diagnostics.Count) { Write-HumanLine $writer "Help: winspec help $command" }
    }
    switch ($command) {
        'providers' {
            if ($failed) { break }
            $rows = @($value.providers)
            Write-HumanLine $writer "Available providers: $($rows.Count)"
            Write-HumanTable $writer @('Name', 'Kind') $rows -Width $Width
        }
        'actions' {
            if ($failed) { break }
            $rows = @($value.actions | Select-Object Name, Provider, @{ Name = 'Declared in'; Expression = { $_.declarationFile } })
            Write-HumanLine $writer "Actions: $($rows.Count) - $identity"
            Write-HumanTable $writer @('Name', 'Provider', 'Declared in') $rows -Width $Width
            if ($Context.NextAction) { Write-HumanLine $writer "Plan: $(Get-HumanPlanCommand $Context)" }
        }
        'validate' {
            if ($failed) { break }
            $subjects = @(Get-HumanField $value.validation subjects @())
            $pending = @($subjects | Where-Object status -In @('NotRun', 'Unavailable'))
            Write-HumanLine $writer "Configuration valid: $identity"
            if ($subjects.Count) {
                Write-HumanLine $writer "Provider checks: $($subjects.Count - $pending.Count) accepted, $($pending.Count) not checked"
                Write-HumanTable $writer @('path', 'status') $subjects -Width $Width
            }
            Write-HumanLine $writer 'Execution success has not been verified.'
            if ($Context.NextAction) {
                Write-HumanLine $writer 'Check a local script path with a run plan:'
                Write-HumanLine $writer (Get-HumanPlanCommand $Context)
            }
        }
        { $_ -eq 'status' -or ($_ -eq 'capture' -and $failed) } {
            if ($failed -and -not $value.state) { break }
            $buffer = @{ Rows = (New-Object Collections.ArrayList); Total = 0 }
            if ($value.state.psbase.Count) { Add-HumanLeaves $value.state '' $buffer }
            $label = if ($failed) { 'Partial observation' } else { 'Current State' }
            Write-HumanLine $writer "$label$(if ($identity) { " - $identity" })"
            if (-not $buffer.Total) { Write-HumanLine $writer 'No State returned.' }
            else { Write-HumanTable $writer @('Resource', 'Observed') @($buffer.Rows) $buffer.Total -Width $Width }
        }
        'diff' {
            if ($failed -and -not @($value.Providers).Count) { break }
            $rows = @(Get-HumanDifferences $value)
            $label = if ($failed) { 'Partial comparison' } elseif ($Result.status -eq 'Different') { 'State differs' } else { 'State unchanged' }
            Write-HumanLine $writer "$label - $identity"
            $observed = if ($Context.Against) { 'Against' } else { 'Current' }
            $rows = @($rows | ForEach-Object { $row = [ordered]@{ Resource = $_.Resource }; $row[$observed] = $_.Observed; $row.Desired = $_.Desired; [pscustomobject]$row })
            Write-HumanTable $writer @('Resource', $observed, 'Desired') $rows -Width $Width
            if (-not @($value.Providers).Count) { Write-HumanLine $writer 'No State selected.' }
            elseif (-not $rows.Count) { Write-HumanTable $writer @('Name', 'Status') @($value.Providers) -Width $Width }
            Write-HumanDiagnostics $writer @($value.ApplyBlockers) -Budget $budget
            if ($Result.status -eq 'Different') {
                $hint = if ($Context.Against) { 'Plan against live State' } else { 'Plan' }
                Write-HumanLine $writer "${hint}: $(Get-HumanPlanCommand $Context -Apply)"
            }
        }
        'apply' {
            $comparison = Get-HumanField $value comparison
            $providers = @(Get-HumanField $value providers @())
            if (-not $failed) {
                $label = if ($planned) { 'Apply plan' } elseif ($Result.status -eq 'Unchanged') { 'State unchanged' } else { 'Apply completed' }
                Write-HumanLine $writer "$label - $identity"
            }
            if ($planned -or ($failed -and -not $providers.Count -and $comparison)) {
                $rows = @(Get-HumanDifferences $comparison | ForEach-Object { [pscustomobject]@{ Resource = $_.Resource; Current = $_.Observed; Desired = $_.Desired } })
                Write-HumanTable $writer @('Resource', 'Current', 'Desired') $rows -Width $Width
                if (-not $rows.Count) { Write-HumanTable $writer @('Name', 'Status') @($comparison.Providers) -Width $Width }
                Write-HumanDiagnostics $writer @($comparison.ApplyBlockers) -Budget $budget
            }
            elseif ($providers.Count) {
                Write-HumanTable $writer @('Name', 'Status') $providers -Width $Width
                foreach ($provider in $providers) { Write-HumanDiagnostics $ErrorWriter @($provider.Diagnostics) -Resource $provider.Name -Budget $budget }
                Write-HumanLine $writer 'Use diff to check the resulting State.'
            }
            elseif (@(Get-HumanField $comparison Providers @()).Count -eq 0) { Write-HumanLine $writer 'No State selected.' }
            $checkpoint = Get-HumanField $value checkpoint
            switch ($checkpoint.status) {
                'NotChecked' { Write-HumanLine $writer 'Checkpoint requested. Eligibility has not been checked.' }
                'NotNeeded' { Write-HumanLine $writer 'Checkpoint unnecessary. State is already unchanged.' }
            }
        }
        'run' {
            foreach ($action in @(Get-HumanField $value actions @())) {
                $receipt = Get-HumanField $action result $action
                $name = Get-HumanField $action name (Get-HumanField $action provider $Context.ActionProvider)
                if (-not $failed) { Write-HumanLine $writer "$(if ($planned) { 'Plan' } else { 'Completed' }): $name" }
                $source = Get-HumanField $receipt Source
                if ($source) { Write-HumanLine $writer "Source: $source" }
                if ($planned -and (Get-HumanField $receipt Opaque (Get-HumanField $receipt.output opaque $false))) { Write-HumanLine $writer 'Internal changes cannot be predicted by this plan.' }
                $childExit = Get-HumanField $receipt ExitCode (Get-HumanField $receipt.output exitCode)
                if ($null -ne $childExit) { Write-HumanLine $writer "Child exit: $childExit" }
                Write-HumanPayload $OutputWriter 'Child output:' ([string](Get-HumanField $receipt Stdout (Get-HumanField $receipt.output stdout))) ([bool](Get-HumanField $receipt StdoutTruncated (Get-HumanField $receipt.output stdoutTruncated $false)))
                Write-HumanPayload $ErrorWriter 'Child stderr:' ([string](Get-HumanField $receipt Stderr (Get-HumanField $receipt.output stderr))) ([bool](Get-HumanField $receipt StderrTruncated (Get-HumanField $receipt.output stderrTruncated $false)))
                Write-HumanDiagnostics $ErrorWriter @($receipt.Diagnostics) -Resource $name -Budget $budget
            }
        }
        'workflow' {
            $steps = @(Get-HumanField $value Steps @())
            if (-not $failed) { Write-HumanLine $writer "$($value.Name): $(if ($planned) { 'plan' } else { 'completed' }) - steps: $($steps.Count)" }
            $rows = @()
            foreach ($step in $steps) {
                $name = Get-HumanField $step Name
                if (-not $name -and $Context.Steps.Count -gt $step.Index) { $name = $Context.Steps[$step.Index].Identity }
                if (-not $name) { $name = [string](Get-HumanField $step.Result Path 'configured State') }
                $rows += [pscustomobject]@{ Step = [int]$step.Index + 1; Operation = $step.Kind; Target = $name; Status = $step.Status }
                Write-HumanDiagnostics $ErrorWriter @($step.Diagnostics) -Resource "step $([int]$step.Index + 1)" -Budget $budget
                Write-HumanDiagnostics $ErrorWriter @($step.Result.Diagnostics) -Resource "step $([int]$step.Index + 1)" -Budget $budget
                Write-HumanDiagnostics $ErrorWriter @($step.Result.ApplyBlockers) -Resource "step $([int]$step.Index + 1)" -Budget $budget
                foreach ($provider in @($step.Result.Providers)) { Write-HumanDiagnostics $ErrorWriter @($provider.Diagnostics) -Resource $provider.Name -Budget $budget }
                Write-HumanPayload $OutputWriter "Step $([int]$step.Index + 1) output:" ([string](Get-HumanField $step.Result Stdout (Get-HumanField $step.Result.output stdout))) ([bool](Get-HumanField $step.Result StdoutTruncated (Get-HumanField $step.Result.output stdoutTruncated $false)))
                Write-HumanPayload $ErrorWriter "Step $([int]$step.Index + 1) stderr:" ([string](Get-HumanField $step.Result Stderr (Get-HumanField $step.Result.output stderr))) ([bool](Get-HumanField $step.Result StderrTruncated (Get-HumanField $step.Result.output stderrTruncated $false)))
            }
            Write-HumanTable $writer @('Step', 'Operation', 'Target', 'Status') $rows -Width $Width
            if ($failed -and $steps.Count) { Write-HumanLine $writer 'Completed effects remain; inspect the failed step before running again.' }
            if ($planned) { Write-HumanLine $writer 'Scripts are not executed; their internal changes are not predicted.' }
        }
        'capture' { if (-not $failed) { Write-HumanLine $writer "State saved: $($value.path)"; Write-HumanLine $writer "Providers: $(@($value.providers) -join ', ')" } }
        'merge' {
            if (-not $failed) { Write-HumanLine $writer "State snapshots merged ($($value.Strategy))" }
            if (@($value.Conflicts).Count) { Write-HumanTable $writer @('Path', 'Base', 'Incoming') @($value.Conflicts) -Width $Width }
            elseif ($Context.Output) { Write-HumanLine $writer "Saved: $($Context.Output)" }
        }
        'rollback' { if (-not $failed) { Write-HumanLine $writer $(if ($planned) { 'System Restore plan; no restore requested.' } else { 'System Restore requested; completion has not been verified.' }) } }
    }
    if ($budget.Omitted) { Write-HumanLine $ErrorWriter "... $($budget.Omitted) diagnostics omitted; use -Json." }
}

function Write-WinSpecHumanWait {
    param([string]$Identity, [string]$Activity, [double]$Elapsed, [int]$Budget,
        [IO.TextWriter]$Writer = [Console]::Error)
    $detail = if ($Elapsed -le 0) { $Activity } else { "$([int]$Elapsed)s / $($Budget)s - $Activity" }
    Write-HumanLine $Writer "$Identity - $detail"
}

Export-ModuleMember -Function Write-WinSpecHumanResult, Write-WinSpecHumanWait
