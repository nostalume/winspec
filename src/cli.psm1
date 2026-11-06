# One inventory owns admission, Help and the option reference.
$Script:Options = [ordered]@{
    '-spec' = @{ Type = 'String'; Variable = 'SpecPath'; Display = '-Spec <file>'; Description = 'Read this explicit configuration file.' }
    '-file' = @{ Type = 'String'; Variable = 'ScriptFile'; Display = '-File <file.ps1>'; Description = 'Run a local PowerShell script.' }
    '-uri' = @{ Type = 'String'; Variable = 'ScriptUri'; Display = '-Uri <http(s)-uri>'; Description = 'Run a remote PowerShell script.' }
    '-provider' = @{ Type = 'String'; Variable = 'Provider'; Display = '-Provider <name>'; Description = 'Run an Action provider with empty configuration.' }
    '-providers' = @{ Type = 'List'; Variable = 'Providers'; Display = '-Providers <names>'; Description = 'Select State providers within the spec, if supplied. Comma-separated or repeatable.' }
    '-providerpath' = @{ Type = 'List'; Variable = 'ProviderPath'; Display = '-ProviderPath <root>'; Description = 'Add one literal package directory. Repeat for more roots.' }
    '-against' = @{ Type = 'String'; Variable = 'Against'; Display = '-Against <file>'; Description = 'Second State input for comparison or merge.' }
    '-output' = @{ Type = 'String'; Variable = 'Output'; Display = '-Output <file>'; Description = 'Publish a PSD1 or JSON file at this path.' }
    '-strategy' = @{ Type = 'String'; Variable = 'Strategy'; Display = '-Strategy <name>'; Description = 'auto reports conflicts; ours/theirs selects a side. Default: {0}.'; Default = 'auto' }
    '-dryrun' = @{ Type = 'Switch'; Variable = 'DryRun'; Display = '-DryRun'; Description = 'Plan without applying State or running the Action.' }
    '-previewactions' = @{ Type = 'Switch'; Variable = 'PreviewActions'; Display = '-PreviewActions'; Description = 'Include trusted external Action previews in validation.' }
    '-checkpoint' = @{ Type = 'Switch'; Variable = 'Checkpoint'; Display = '-Checkpoint'; Description = 'Request a restore point before a changing apply.' }
    '-force' = @{ Type = 'Switch'; Variable = 'Force'; Display = '-Force'; Description = 'Allow output replacement; loaded inputs remain protected.' }
    '-interactive' = @{ Type = 'Switch'; Variable = 'Interactive'; Display = '-Interactive'; Description = 'Local File only; inherit the terminal. Excludes Json/DryRun.' }
    '-sha256' = @{ Type = 'String'; Variable = 'Sha256'; Display = '-Sha256 <hex>'; Description = 'Verify remote bytes against 64 hexadecimal digits; required for HTTP.' }
    '-timeoutseconds' = @{ Type = 'Integer'; Variable = 'TimeoutSeconds'; Display = '-TimeoutSeconds <n>'; Description = 'Managed-operation budget, 1..3600 seconds. Default: {0}.'; Default = 300 }
    '-last' = @{ Type = 'Switch'; Variable = 'Last'; Display = '-Last'; Description = 'Select the latest Windows restore point.' }
    '-sequencenumber' = @{ Type = 'Integer'; Variable = 'SequenceNumber'; Display = '-SequenceNumber <n>'; Description = 'Select a restore point by positive sequence number.' }
    '-json' = @{ Type = 'Switch'; Variable = 'Json'; Display = '-Json'; Description = 'Return one structured result on stdout.' }
    '-help' = @{ Type = 'Switch'; Variable = 'Help'; Display = '-Help'; Description = 'Show Help without loading configuration.' }
}

$Script:CommandHelp = [ordered]@{
    status = @{ Group = 'Inspect'; Summary = 'Observe current State.'; MinOperands = 0; MaxOperands = 0; Required = @(); Options = @('-spec', '-providers', '-providerpath', '-timeoutseconds', '-json'); Usage = @('winspec status [-Spec <file>] [-Providers <names>]'); Default = 'Without Spec, observe core State.'; Effects = 'Observation only; use diff to compare with a target.'; Examples = @('winspec status -Spec machine.psd1') }
    diff = @{ Group = 'Inspect'; Summary = 'Compare desired and observed State.'; MinOperands = 0; MaxOperands = 0; Required = @('-spec'); Options = @('-spec', '-against', '-providers', '-providerpath', '-timeoutseconds', '-json'); Usage = @('winspec diff -Spec <file> [-Against <file>]'); Default = 'Without Against, observe the machine.'; Effects = 'Exit 1 means differences, not a failed comparison.'; Examples = @('winspec diff -Spec machine.psd1') }
    validate = @{ Group = 'Inspect'; Summary = 'Check configuration and validation coverage.'; MinOperands = 0; MaxOperands = 0; Required = @('-spec'); Options = @('-spec', '-previewactions', '-providerpath', '-timeoutseconds', '-json'); Usage = @('winspec validate -Spec <file> [-PreviewActions [-TimeoutSeconds <n>]]'); Default = 'Check data and common schema.'; Effects = 'PreviewActions starts trusted previews; acceptance does not prove execution success.'; Examples = @('winspec validate -Spec machine.psd1') }
    actions = @{ Group = 'Inspect'; Summary = 'List configured Actions.'; MinOperands = 0; MaxOperands = 0; Required = @('-spec'); Options = @('-spec', '-providerpath', '-json'); Usage = @('winspec actions -Spec <file>'); Default = 'List Actions in this configuration and its Includes.'; Effects = 'Does not run or preview Actions.'; Examples = @('winspec actions -Spec machine.psd1') }
    providers = @{ Group = 'Inspect'; Summary = 'List available implementations.'; MinOperands = 0; MaxOperands = 0; Required = @(); Options = @('-providerpath', '-json'); Usage = @('winspec providers [-ProviderPath <root>]'); Default = 'Core, bundled and user packages.'; Effects = 'Static discovery only.'; Examples = @('winspec providers') }
    apply = @{ Group = 'Execute'; Summary = 'Apply desired State.'; MinOperands = 0; MaxOperands = 0; Required = @('-spec'); Options = @('-spec', '-providers', '-dryrun', '-checkpoint', '-providerpath', '-timeoutseconds', '-json'); Usage = @('winspec apply -Spec <file> [-DryRun]'); Default = 'Apply State sections present in the configuration.'; Effects = 'Runs no Actions. A Service startup change may request authorization in the current terminal.'; Examples = @('winspec apply -Spec machine.psd1 -DryRun') }
    run = @{ Group = 'Execute'; Summary = 'Run one Action, script or provider.'; MinOperands = 0; MaxOperands = 1; Required = @(); Options = @('-spec', '-file', '-uri', '-provider', '-providerpath', '-interactive', '-sha256', '-dryrun', '-timeoutseconds', '-json'); Usage = @('winspec run <action> -Spec <file> [-ProviderPath <root>] [-- args]', 'winspec run -File <file.ps1> [-Interactive] [-- args]', 'winspec run -Uri <http(s)-uri> [-Sha256 <hex>] [-- args]', 'winspec run -Provider <name> [-ProviderPath <root>] [-- args]'); Default = "Choose one form. In PowerShell, quote '--' to forward arguments."; Effects = 'Script plans do not download/run. Provider previews may execute trusted code.'; Examples = @("winspec run hello -Spec machine.psd1 '--' Alice") }
    workflow = @{ Group = 'Execute'; Summary = 'Run an ordered sequence.'; MinOperands = 1; MaxOperands = 1; Required = @('-spec'); Options = @('-spec', '-dryrun', '-providerpath', '-timeoutseconds', '-json'); Usage = @('winspec workflow <name> -Spec <file> [-DryRun]'); Default = 'Run the selected Workflow in step order.'; Effects = 'Stops after failure; completed effects remain and later steps are skipped.'; Examples = @('winspec workflow setup -Spec machine.psd1 -DryRun') }
    capture = @{ Group = 'Files'; Summary = 'Save observed State.'; MinOperands = 0; MaxOperands = 0; Required = @('-output'); Options = @('-output', '-spec', '-providers', '-force', '-providerpath', '-timeoutseconds', '-json'); Usage = @('winspec capture -Output <file> [-Spec <file>] [-Force]'); Default = 'Without Spec, capture core State.'; Effects = 'Publishes State only; never replaces a loaded input.'; Examples = @('winspec capture -Output observed.psd1 -Providers Registry'); OptionDescriptions = @{ '-output' = 'Required. Save observed State to this PSD1 or JSON file.'; '-spec' = 'Optional. Observe only the State declared in this file.' } }
    merge = @{ Group = 'Files'; Summary = 'Merge core State snapshots.'; MinOperands = 0; MaxOperands = 0; Required = @('-spec', '-against'); Options = @('-spec', '-against', '-output', '-strategy', '-force', '-json'); Usage = @('winspec merge -Spec <file> -Against <file> [-Output <file>]'); Default = 'Report conflicts without writing.'; Effects = 'Core State only; use Include to compose configurations.'; Examples = @('winspec merge -Spec a.psd1 -Against b.psd1 -Output merged.psd1') }
    rollback = @{ Group = 'Recovery'; Summary = 'Request Windows System Restore.'; MinOperands = 0; MaxOperands = 0; Required = @(); Options = @('-last', '-sequencenumber', '-dryrun', '-json'); Usage = @('winspec rollback (-Last|-SequenceNumber <n>) [-DryRun]'); Default = 'Select one restore point explicitly.'; Effects = 'Not an Action undo; request acceptance is not completed recovery.'; Examples = @('winspec rollback -Last -DryRun') }
    help = @{ Group = 'Help'; Summary = 'Show command help.'; MinOperands = 0; MaxOperands = 1; Required = @(); Options = @('-json'); Usage = @('winspec help [command]', 'winspec <command> -Help'); Default = 'Show the command inventory.'; Effects = 'No configuration or provider loading.'; Examples = @('winspec help run') }
}

function New-WinSpecResult {
    param([string]$Command, [string]$Status, $Results, [object[]]$Diagnostics = @())
    return [ordered]@{ schemaVersion = 1; command = $Command; status = $Status; results = $Results; diagnostics = @($Diagnostics) }
}

function Read-WinSpecInvocation {
    param([string[]]$Arguments, [string]$BaseDirectory = $PWD.Path)
    $values = @{
        Command = 'help'; Target = $null; SpecPath = $null; ScriptFile = $null; ScriptUri = $null
        Provider = $null; Providers = @(); ProviderPath = @(); Against = $null; Output = $null
        Force = $false; Json = $false; DryRun = $false; Checkpoint = $false; Interactive = $false
        Sha256 = $null; Last = $false; SequenceNumber = 0; Help = $false; PreviewActions = $false
        RemainingArguments = @(); RunSelection = $null; BaseDirectory = $BaseDirectory
        Strategy = $Script:Options['-strategy'].Default; TimeoutSeconds = $Script:Options['-timeoutseconds'].Default
    }
    $raw = @($Arguments)
    foreach ($token in $raw) {
        if ($token -eq '--') { break }
        if ($token -ieq '-Json') { $values.Json = $true }
    }
    $specified = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $lists = @{}
    $positionals = New-Object 'Collections.Generic.List[string]'
    $separator = $false
    $failure = $null
    $index = 0
    try {
        while ($index -lt $raw.Count) {
            $token = [string]$raw[$index]
            if ($token -eq '--') {
                $separator = $true
                if ($index + 1 -lt $raw.Count) { $values.RemainingArguments = @($raw[($index + 1)..($raw.Count - 1)]) }
                break
            }
            if (-not $token.StartsWith('-')) {
                if ([string]::IsNullOrWhiteSpace($token)) { throw 'InvalidOperand: operands cannot be empty' }
                $positionals.Add($token)
                if ($positionals.Count -eq 1) { $values.Command = $token.ToLowerInvariant() }
                $index++
                continue
            }
            if (-not $Script:Options.Contains($token)) { throw "UnknownOption: '$token'" }
            $definition = $Script:Options[$token]
            if (-not $specified.Add($token) -and $definition.Type -ne 'List') { throw "DuplicateOption: '$token'" }
            if ($definition.Type -eq 'Switch') { $values[$definition.Variable] = $true; $index++; continue }
            if ($index + 1 -ge $raw.Count) { throw "MissingOptionValue: '$token'" }
            $value = [string]$raw[$index + 1]
            if ($value -eq '--' -or $Script:Options.Contains($value)) { throw "MissingOptionValue: '$token'" }
            if ([string]::IsNullOrWhiteSpace($value)) { throw "InvalidOptionValue: '$token' cannot be empty" }
            switch ($definition.Type) {
                'Integer' {
                    $number = 0
                    if (-not [int]::TryParse($value, [ref]$number)) { throw "InvalidOptionValue: '$token' requires an integer" }
                    $values[$definition.Variable] = $number
                }
                'List' {
                    if (-not $lists.ContainsKey($definition.Variable)) {
                        $lists[$definition.Variable] = @{
                            Seen = (New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase))
                            Items = (New-Object 'Collections.Generic.List[string]')
                        }
                    }
                    $list = $lists[$definition.Variable]
                    $items = if ($token -eq '-providers') { ($value -split ',').Trim() } else { $value }
                    foreach ($item in $items) {
                        if (-not $item) { throw "InvalidOptionValue: '$token' contains an empty item" }
                        if ($list.Seen.Add($item)) { $list.Items.Add($item) }
                    }
                }
                default { $values[$definition.Variable] = $value }
            }
            $index += 2
        }
        foreach ($name in $lists.Keys) { $values[$name] = $lists[$name].Items.ToArray() }
        $command = $values.Command
        if (-not $Script:CommandHelp.Contains($command)) { throw "UnknownCommand: '$command'" }
        $definition = $Script:CommandHelp[$command]
        $count = [Math]::Max(0, $positionals.Count - 1)
        if ($count) { $values.Target = $positionals[1] }
        if ($values.Help) {
            if ($count -or $separator) { throw 'UnexpectedOperand: Help accepts no execution operands' }
            foreach ($option in $specified) { if ($option -notin @('-help', '-json')) { throw "InvalidOption: '$option' with Help" } }
        }
        else {
            foreach ($option in $specified) { if ($option -notin $definition.Options) { throw "InvalidOption: '$option' for '$command'" } }
            if ($count -lt $definition.MinOperands -or $count -gt $definition.MaxOperands) { throw "UnexpectedOperand: '$command'" }
            if ($separator -and $command -ne 'run') { throw "UnexpectedArguments: '$command' does not accept --" }
            foreach ($option in $definition.Required) { if (-not $specified.Contains($option)) { throw "MissingOption: '$option' is required" } }
            if ($values.TimeoutSeconds -lt 1 -or $values.TimeoutSeconds -gt 3600) { throw 'InvalidTimeout: expected 1..3600' }
            if ($values.Strategy -notin @('auto', 'ours', 'theirs')) { throw 'InvalidStrategy: expected auto, ours or theirs' }
            if ($command -eq 'validate' -and $specified.Contains('-timeoutseconds') -and -not $values.PreviewActions) { throw 'InvalidOption: timeout requires PreviewActions' }
            if ($command -eq 'merge' -and $values.Force -and -not $values.Output) { throw 'InvalidOption: Force requires Output' }
            if ($specified.Contains('-sequencenumber') -and $values.SequenceNumber -lt 1) { throw 'InvalidSequenceNumber: expected a positive integer' }
            if ($command -eq 'rollback' -and $specified.Contains('-last') -eq $specified.Contains('-sequencenumber')) { throw 'InvalidRollbackTarget: choose Last or SequenceNumber' }
            if ($command -eq 'help' -and $values.Target -and -not $Script:CommandHelp.Contains($values.Target)) { throw "UnknownCommand: '$($values.Target)'" }
            if ($command -eq 'run') {
                $choices = [int][bool]$values.Target + [int][bool]$values.ScriptFile + [int][bool]$values.ScriptUri + [int][bool]$values.Provider
                if ($choices -ne 1) { throw 'InvalidSelection: choose Action, File, Uri or Provider' }
                $values.RunSelection = if ($values.Target) { 'Named' } elseif ($values.ScriptFile) { 'File' } elseif ($values.ScriptUri) { 'Uri' } else { 'Provider' }
                if ($values.RunSelection -eq 'Named') {
                    if (-not $values.SpecPath) { throw 'MissingSpec: named Actions require Spec' }
                }
                elseif ($values.SpecPath) { throw 'InvalidSelection: only a named Action uses Spec' }
                if ($values.Interactive -and $values.RunSelection -ne 'File') { throw 'InvalidSelection: Interactive requires File' }
                if ($values.Sha256 -and $values.RunSelection -ne 'Uri') { throw 'InvalidOption: Sha256 requires Uri' }
                if ($values.ProviderPath.Count -and $values.RunSelection -in @('File', 'Uri')) { throw 'InvalidOption: direct scripts do not discover providers' }
                if ($values.Sha256 -and $values.Sha256 -notmatch '\A[a-fA-F0-9]{64}\z') { throw 'InvalidSha256: expected 64 hexadecimal digits' }
                if ($values.RunSelection -eq 'Uri') {
                    $uri = $null
                    if (-not [Uri]::TryCreate($values.ScriptUri, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -notin @('http', 'https')) { throw 'InvalidScriptUri: expected HTTP or HTTPS' }
                    if ($uri.Scheme -eq 'http' -and -not $values.Sha256) { throw 'InsecureRemoteScript: HTTP requires Sha256' }
                }
                if ($values.Interactive -and ($values.Json -or $values.DryRun)) { throw 'InteractiveOutputConflict: cannot combine Interactive with Json/DryRun' }
            }
        }
    }
    catch { $failure = $_.Exception.Message }
    $result = if ($failure) { New-WinSpecResult $values.Command Failed @{} @(@{ severity = 'error'; code = ($failure -split ':')[0]; message = $failure }) } else { $null }
    $context = @{ Target = $values.Target }
    if ($index + 1 -lt $raw.Count) { $context.MissingValueBefore = [string]$raw[$index + 1] }
    return [pscustomobject]@{ Values = $values; Result = $result; ExitCode = if ($failure) { 2 } else { 0 }; Context = $context }
}

function Get-WinSpecHelp {
    param([string]$Topic, [switch]$Json, [string]$Command = 'help', [int]$Width = 80)
    if ($Topic -and -not $Script:CommandHelp.Contains($Topic)) { throw "UnknownCommand: '$Topic'" }
    $item = if ($Topic) { $Script:CommandHelp[$Topic] } else { $Script:CommandHelp.help }
    if ($Json) {
        $help = [ordered]@{
            topic = [string]$Topic; summary = $item.Summary; usage = @($item.Usage)
            options = @(@($item.Options) + '-help' | ForEach-Object { [ordered]@{ name = $_; valueType = $Script:Options[$_].Type; repeatable = $Script:Options[$_].Type -eq 'List' } })
            defaults = @{ selection = $item.Default }; effects = $item.Effects; examples = @($item.Examples)
            related = @('readme.md', 'docs/API.md')
        }
        if (-not $Topic) { $help.commands = @($Script:CommandHelp.Keys | ForEach-Object { [ordered]@{ name = $_; summary = $Script:CommandHelp[$_].Summary } }) }
        return New-WinSpecResult $Command Succeeded @{ help = $help }
    }
    $lines = New-Object 'Collections.Generic.List[string]'
    if (-not $Topic) {
        $lines.Add('WinSpec - observe State, apply targets, run explicit Actions')
        foreach ($group in @('Inspect', 'Execute', 'Files', 'Recovery', 'Help')) {
            $entries = @($Script:CommandHelp.Keys | Where-Object { $Script:CommandHelp[$_].Group -eq $group })
            $lines.Add('')
            $lines.Add($group)
            foreach ($name in $entries) { $lines.Add(('  {0,-10} {1}' -f $name, $Script:CommandHelp[$name].Summary)) }
        }
        $lines.Add('')
        $lines.Add('Start: winspec diff -Spec machine.psd1')
        $lines.Add('Help:  winspec help <command>')
    }
    else {
        $lines.Add("$Topic - $($item.Summary)")
        $lines.Add('')
        foreach ($usage in $item.Usage) { $lines.Add($usage) }
        $lines.Add('')
        $lines.Add($item.Default)
        $lines.Add($item.Effects)
        $lines.Add('')
        foreach ($name in @($item.Options) + '-help') {
            $option = $Script:Options[$name]
            $description = $option.Description
            if ($item.OptionDescriptions -and $item.OptionDescriptions.ContainsKey($name)) { $description = $item.OptionDescriptions[$name] }
            if ($option.ContainsKey('Default')) { $description = $description -f $option.Default }
            $prefix = '  {0,-23} ' -f $option.Display
            $row = $prefix
            foreach ($word in $description -split ' ') {
                if ($row.Length + $word.Length -gt [Math]::Max(40, $Width) -and $row -ne $prefix) {
                    $lines.Add($row.TrimEnd())
                    $row = ' ' * $prefix.Length
                }
                $row += $word + ' '
            }
            $lines.Add($row.TrimEnd())
        }
        $lines.Add('')
        foreach ($example in $item.Examples) { $lines.Add('Example: ' + $example) }
    }
    $width = [Math]::Max(40, $Width)
    $output = foreach ($line in $lines) {
        if ($line.StartsWith('winspec ') -or $line.StartsWith('Example:') -or $line.StartsWith('  ')) { $line; continue }
        $prefix = if ($line.StartsWith('    ')) { '    ' } else { '' }
        $current = $prefix
        foreach ($word in @($line.Trim() -split ' ')) {
            if ($current.Length + $word.Length -gt $width -and $current.Trim()) { $current.TrimEnd(); $current = $prefix }
            $current += $word + ' '
        }
        $current.TrimEnd()
    }
    return $output -join [Environment]::NewLine
}

Export-ModuleMember -Function 'Read-WinSpecInvocation', 'Get-WinSpecHelp', 'New-WinSpecResult'
