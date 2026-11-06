# WinSpec API

CLI, specification schema 2, and command result schema 1. Packaged extensions
use the [Provider contract](PROVIDERS.md). Use [the first run](../readme.md#first-run)
for a runnable checkout example.

## Commands

```text
winspec status [-Spec file] [-Providers names]
winspec diff -Spec file [-Against file] [-Providers names]
winspec validate -Spec file [-PreviewActions [-TimeoutSeconds n]]
winspec actions -Spec file
winspec providers [-ProviderPath root]
winspec apply -Spec file [-Providers names] [-DryRun] [-Checkpoint]
winspec run <action> -Spec file [-ProviderPath root] [-- arguments]
winspec run -File file.ps1 [-Interactive] [-- arguments]
winspec run -Uri http(s)-uri [-Sha256 hex] [-- arguments]
winspec run -Provider name [-ProviderPath root] [-- arguments]
winspec workflow <name> -Spec file [-DryRun]
winspec capture -Output file [-Spec file] [-Providers names] [-Force]
winspec merge -Spec file -Against file [-Output file] [-Strategy auto|ours|theirs] [-Force]
winspec rollback (-Last|-SequenceNumber n) [-DryRun]
winspec help [command]
```

Use `winspec help <command>` for supported options and examples. Commands and
options are case-insensitive. Repeat only `-Providers` and `-ProviderPath`.
`-Providers` accepts comma-separated names. Quote the list in PowerShell,
for example `-Providers 'Registry,Service'`. Each `-ProviderPath` takes one
literal directory, including any commas. Both deduplicate values.
Prefix paths that look like options with `./`.

In PowerShell, pass `'--'` in quotes with `run` to forward subsequent tokens
literally. Choose one run selector. A positional token names an Action even if
it ends in `.ps1`.
`-Spec` is explicit. Only the named run form takes it. Direct File and Uri skip
provider discovery. Direct Provider supplies an empty `With` map.

`-TimeoutSeconds` is the budget for a supported operation, from 1 to 3600
seconds, default 300. It applies to managed processes and remote acquisition.
Workflow steps use individual budgets. Synchronous Windows calls may outlast
that budget. `validate` accepts the option with `-PreviewActions`.

Help is available as `help [command]` or `<command> -Help` with optional `-Json`.
It reads the CLI inventory without loading configuration or providers. JSON Help
uses `results.help` for topic, summary, usage, options, defaults, effects,
examples and related documents.

### Option reference

<!-- BEGIN GENERATED CLI OPTIONS: tools/update-help-reference.ps1 -->
The following inventory is generated from the CLI option/command records.
Only listed commands accept each option; `-Help` is the separate help-only form.

| Option | Value / repetition | Commands | Meaning and default |
| --- | --- | --- | --- |
| `-Spec <file>` | String; once | status, diff, validate, actions, apply, run, workflow, capture, merge | Read this explicit configuration file. |
| `-File <file.ps1>` | String; once | run | Run a local PowerShell script. |
| `-Uri <http(s)-uri>` | String; once | run | Run a remote PowerShell script. |
| `-Provider <name>` | String; once | run | Run an Action provider with empty configuration. |
| `-Providers <names>` | List; repeatable | status, diff, apply, capture | Select State providers within the spec, if supplied. Comma-separated or repeatable. |
| `-ProviderPath <root>` | List; repeatable | status, diff, validate, actions, providers, apply, run, workflow, capture | Add one literal package directory. Repeat for more roots. |
| `-Against <file>` | String; once | diff, merge | Second State input for comparison or merge. |
| `-Output <file>` | String; once | capture, merge | Publish a PSD1 or JSON file at this path. |
| `-Strategy <name>` | String; once | merge | auto reports conflicts; ours/theirs selects a side. Default: auto. |
| `-DryRun` | Switch; once | apply, run, workflow, rollback | Plan without applying State or running the Action. |
| `-PreviewActions` | Switch; once | validate | Include trusted external Action previews in validation. |
| `-Checkpoint` | Switch; once | apply | Request a restore point before a changing apply. |
| `-Force` | Switch; once | capture, merge | Allow output replacement; loaded inputs remain protected. |
| `-Interactive` | Switch; once | run | Local File only; inherit the terminal. Excludes Json/DryRun. |
| `-Sha256 <hex>` | String; once | run | Verify remote bytes against 64 hexadecimal digits; required for HTTP. |
| `-TimeoutSeconds <n>` | Integer; once | status, diff, validate, apply, run, workflow, capture | Managed-operation budget, 1..3600 seconds. Default: 300. |
| `-Last` | Switch; once | rollback | Select the latest Windows restore point. |
| `-SequenceNumber <n>` | Integer; once | rollback | Select a restore point by positive sequence number. |
| `-Json` | Switch; once | status, diff, validate, actions, providers, apply, run, workflow, capture, merge, rollback, help | Return one structured result on stdout. |
| `-Help` | Switch; once | all commands (help-only) | Show Help without loading configuration. |
<!-- END GENERATED CLI OPTIONS -->

## Configuration

A PSD1 or JSON root map contains integer `SchemaVersion = 2`. Each source
admits strings, maps, arrays, Booleans, signed 64-bit integers, finite numbers
and null. File size is limited to 4 MiB and nesting to 64. Map keys are strings
and duplicates are rejected case-insensitively. PSD1 is loaded as data. JSON
preserves literal strings, including date-shaped values.

Optional root fields are `Name` and `Description` strings, `Include`, core State
maps `Registry`, `Service` and `Feature`, named `Actions` and `Workflows` maps,
and a same-named map for each discovered external State provider. Unknown root
fields fail validation.

### Include and paths

`Include` accepts a path or array of paths. Each file declares version 2.
Includes resolve from the including file and compose depth-first in order.
Local declarations win. Core State merges recursively by field. Each Action,
Workflow and external State section is replaced as a unit with its origin.
Include cycles fail loading.

| Path | Relative base |
| --- | --- |
| CLI Spec, Against, Output, File and ProviderPath | Calling PowerShell location |
| Include | Including file |
| Script File and Office Path | Declaring Action file |
| Workflow Capture Output | Declaring Workflow file |
| Workflow Run | Referenced Action's own origin |
| Provider-private paths | Provider's policy, with declaration directories in the request |

Argument strings are opaque. For a local Script, the child working directory
is the script directory. External providers receive the declaration directory
in their execution policy.

A small configuration with a local Action and a State target:

```powershell
@{
    SchemaVersion = 2
    Registry = @{ Explorer = @{ ShowFileExt = $true } }
    Actions = @{
        hello = @{ Use = 'Script'; With = @{ File = './scripts/hello.ps1' } }
    }
    Workflows = @{
        setup = @{
            Steps = @(
                @{ Apply = @{ Providers = @('Registry') } }
                @{ Run = 'hello' }
                @{ Capture = @{ Output = './observed.psd1'; Providers = @('Registry') } }
            )
        }
    }
}
```

Save beside a `scripts/hello.ps1` file. To share declarations, put them in
another version-2 spec and add `Include = './parts/common.psd1'` to the root.

## State

| Command | Effect and result |
| --- | --- |
| `status` | Read selected state into `results.state`. |
| `diff` | Compare declared values with live state or Against. Exit 1 means different. |
| `apply` | Preflight before writes, then converge. Already equal returns Unchanged without a checkpoint. DryRun stops at the plan. |
| `capture` | Validate a state-only snapshot and atomically publish it to Output. |
| `merge` | Compare core State snapshots. Auto reports conflicts. Ours and theirs choose a side. Omit Output to preview without writing. Use Include for composition. |
| `rollback` | Ask Windows to restore the latest or numbered restore point. DryRun describes the selector without resolving it. |

With Spec, `-Providers` narrows declared State sections. Core observation is
limited to declared resources and fields. Empty sections select no resources.
Without Spec, status and capture observe the full scope of the named providers,
defaulting to Registry, Service and Feature. Omitted fields request no deletion.

Comparisons report `Source` as Live or File. Live comparisons and apply dry-runs
report known Service write blockers in `ApplyBlockers`. A failed required read
retains available observations and other providers' comparisons. A value such
as a paused service or pending feature can be observable but invalid as desired
state. Failed capture preserves an existing destination.

Apply reports per-provider status, resource receipts and diagnostics. A
successful write receipt records the platform effect. Use another live diff
to verify convergence. Recoverable failures preserve successful sibling
receipts. Cleanup failure stops scheduling.

### Registry

Registry manages per-user HKCU settings. Values must use the listed types.
Missing values are omitted from capture and read failures remain failures.
Applying one field preserves unspecified siblings.

| Category | Field | Values | Windows may require |
| --- | --- | --- | --- |
| Clipboard | EnableHistory | Boolean | |
| Explorer | ShowHidden, ShowFileExt | Boolean | Explorer restart |
| Taskbar | Alignment | left, center | Explorer restart |
| Taskbar | SearchMode | hidden, icon, box | Explorer restart |
| Taskbar | ShowTaskViewButton, ShowWidgets, ShowChat | Boolean | Explorer restart |
| Start | ShowRecommendations, ShowRecentlyAddedApps, ShowRecentlyOpenedItems | Boolean | Explorer restart |
| Theme | AppTheme, SystemTheme | light, dark | |
| Desktop | MenuShowDelay | String | Sign out |
| Desktop | ForegroundLockTimeout | Integer 0–4294967295 | Sign out |

### Service and Feature

`Service` maps maintained service names to `State` (running or stopped),
`Startup` (automatic, manual or disabled), or both. For example,
`Service = @{ WSearch = @{ Startup = 'manual' } }`.

```text
WinDefend  WdNisSvc  SecurityHealthService
DiagTrack  dmwappushservice  WSearch
wuauserv   UsoSvc    BITS
Dnscache   Dhcp      NlaSvc
RemoteRegistry  TermService  WinRM
SysMain    WerSvc   Spooler
```

Names and enumerated values are case-insensitive. A missing desired service
fails apply. Changing a service may affect dependent applications or system
functions. For one Service Startup change with optional Registry state,
interactive apply can request explicit Windows authorization before effects.
WinSpec verifies the service change and continues Registry work as the
original user. Declining leaves State unchanged. Workflow, JSON and redirected
calls report blockers. Other privileged changes require a suitably authorized
shell. Requesting a checkpoint also requires an already authorized shell.

`Feature = @{ TelnetClient = 'disabled' }` maps optional-feature names to
`enabled` or `disabled`. Observation and mutation require Administrator access.
Unscoped default observation omits inaccessible Feature state with a warning.
Explicit nonempty Feature observation fails without access. A missing desired
feature fails apply. Feature changes may report `RestartMayBeRequired`.

### Publication and restore points

Capture and merge write a temporary sibling and atomically move or replace it.
Without Force, a concurrent destination is left in place. Before forced
replacement, WinSpec compares Windows file identities with loaded sources,
including junction and hard-link aliases. An unavailable identity blocks
replacement. Concurrent changes to paths or links can still affect path-based
replacement. PSD1 output uses UTF-8 with BOM.

`apply -Checkpoint` requests a Windows restore point before changing State.
A dry run reports the request. Eligibility is checked only during a changing
apply.
A Workflow can request one before its first effect. Both require Administrator
access and usable System Restore. Rollback is explicit. Its success means
Windows accepted the request.

## Actions

Each named Action has a required `Use` selecting a discovered Action provider
and an optional `With` map, default empty. External providers own the meaning
of their fields. `providers` lists implementations. `actions -Spec` lists
configured names with their provider and declaring file, including Actions from
an Include. Both are static.

### Write your first Workflow

In an empty directory, set `$winspec` to `'winspec'` for an installed command
or to the absolute path of the checkout's `src/winspec.ps1`. Create a script,
bind two named Actions to it, then run them in order.

<!-- executable: author-workflow -->
```powershell
New-Item -ItemType Directory -Path ./scripts | Out-Null
@'
param([string]$Phase)
Write-Output $Phase
'@ | Set-Content -LiteralPath ./scripts/report.ps1 -Encoding utf8

@'
@{
    SchemaVersion = 2
    Actions = @{
        prepare = @{ Use = 'Script'; With = @{ File = './scripts/report.ps1'; Args = @('prepare') } }
        finish  = @{ Use = 'Script'; With = @{ File = './scripts/report.ps1'; Args = @('finish') } }
    }
    Workflows = @{
        setup = @{ Steps = @(@{ Run = 'prepare' }, @{ Run = 'finish' }) }
    }
}
'@ | Set-Content -LiteralPath ./machine.psd1 -Encoding utf8

& $winspec validate -Spec ./machine.psd1
& $winspec actions -Spec ./machine.psd1
& $winspec workflow setup -Spec ./machine.psd1 -DryRun
& $winspec workflow setup -Spec ./machine.psd1
```
<!-- end executable: author-workflow -->

Validation checks the declarations. The plan checks both local script paths.
The final run prints `prepare` then `finish`.

### Script

| With field | Contract |
| --- | --- |
| File | Nonempty `.ps1` path. Choose File or Uri. |
| Uri | Nonempty absolute HTTP or HTTPS URI. |
| Args | Array of literal strings, default empty. Appended CLI arguments follow it. |
| Sha256 | 64 hex characters, Uri only, required for HTTP. |
| Interactive | Boolean, default false. Local File only. |

```powershell
winspec run hello -Spec ./machine.psd1 -DryRun
winspec run -File ./scripts/hello.ps1 '--' first
winspec run -Uri https://example.test/current.ps1 -DryRun
```

Script dry-run is offline and checks local file existence. Noninteractive run
waits for the immediate child and captures up to 1 MiB per stream. Interactive
local run inherits the terminal and excludes JSON and DryRun.

Remote execution streams up to 16 MiB, follows up to five redirects, runs the
temporary script out of process and removes it. Unpinned acquisition requires
HTTPS throughout. A supplied digest verifies expected bytes. Receipts report
requested/final URI, byte count, received SHA-256 and digest verification. An
observed digest identifies the received content.

### Validation

`validate` checks common structure and core fields. It returns `results.valid`
and `results.validation` with mode and provider-owned subjects. Subjects have
path, provider and status. Structural mode leaves external semantics
`NotRun` and starts no code. Core Script file existence belongs to the run plan.
Human output can suggest a plan for a configured noninteractive local Script.
Run `winspec run <action> -Spec <file> -DryRun` to check its path.

`-PreviewActions` uses mode `ActionPreview` and starts trusted configured
external previews in Action-name order. A Planned response maps to `Valid`.
Provider rejection maps to `Invalid` and exits 2. Missing preview is
`Unavailable`. Transport failure returns its diagnostic and failure exit.
External State remains `NotRun`.

### Bundled Actions

All three packages use the [Provider protocol](PROVIDERS.md) and offer offline
preview. Run uses the caller's OS token. Preview reports the planned endpoint,
arguments or destination. Real execution waits for the immediate child,
bounds captured streams to 1 MiB each and removes the outer temporary download.

| Use | With | Effect |
| --- | --- | --- |
| MicrosoftActivation | Args (string array, empty); Interactive (Boolean, false) | Current bootstrap from `https://get.activated.win/` |
| WindowsDebloat | Args (string array, empty); Interactive (Boolean, false) | Current bootstrap from `https://debloat.raphi.re/` |
| OfficeDeployment | Path (directory, declaration directory by default); Cache (Boolean, false) | Current Microsoft online installer, saved as `Path/OfficeSetup.exe` |

MicrosoftActivation and WindowsDebloat append CLI arguments after Args. They
stream at most 16 MiB and record the received digest without a pin. Interactive
mode lets their visible child own the UI. Upstream code can change licensing,
applications or policy and fetch further content outside the outer receipt.

OfficeDeployment takes no forwarded CLI arguments. It streams at most 64 MiB,
checks a valid Microsoft Authenticode publisher, and stages and verifies the
replacement before publishing it. `Cache = $true` saves only. Otherwise the
provider starts the installer and waits for the immediate exit. Its receipt
includes the verified publisher, destination and received digest. The
installer can acquire further payloads. WinSpec requests Microsoft's
O365ProPlusRetail installer for x64, en-us and the Office 16 generation.

```powershell
winspec run -Provider MicrosoftActivation -DryRun '--' /HWID
winspec run -Provider WindowsDebloat -DryRun '--' -RunDefaultsLite -Silent
```

[Workstation configuration](../examples/workstation.winspec.psd1) shows all
three declarations and a Workflow. Its run steps have real system effects.

## Workflow

A Workflow has a nonempty ordered `Steps` array and optional Boolean
`Checkpoint`, default false. A step has one operation:

| Step | Input |
| --- | --- |
| Apply | Map with optional Providers list. |
| Run | One declared Action name. |
| Capture | Map with required Output and optional Providers and Boolean Force. |

Apply and Capture use the spec's State scope. Preflight checks references,
capabilities, output conflicts and known Apply blockers. A repeated Capture
destination requires Force on each later step. Action previews provide
provider-owned semantic checks. A requested checkpoint precedes the first
effect. After a failed step, later steps report `Skipped`.

Dry-run creates no checkpoint or output. Apply observes and compares. Run
uses preview when available and otherwise yields an opaque plan. A Capture
step plans its destination. Use a regular terminal for interactive Actions.

## Results and exit codes

`-Json` emits one result object on stdout. Use structured fields for automation.

```json
{
  "schemaVersion": 1,
  "command": "run",
  "status": "Succeeded",
  "results": {},
  "diagnostics": []
}
```

Command diagnostics contain severity, code and message. Provider diagnostics
remain in the provider or step receipt. Status values include Succeeded,
Unchanged, Different, Planned, Failed and Skipped. Compare uses provider
differences. Apply uses provider/resource receipts. Workflow reports step
order and outcomes. The main result fields are:

| Command | Fields inside results |
| --- | --- |
| providers | `providers` lists name, kind, protocolVersion, operations, entryPointType and origin. |
| actions | `actions` lists name, provider, declarationFile, provider origin and operations. |
| validate | `valid` and `validation`, with mode and subjects. |
| status | `state` holds the observed provider maps. |
| diff | `Status`, `Source`, `Providers` and `ApplyBlockers`. |
| apply | `comparison`, `providers` and a `checkpoint` receipt when available. With both `-Checkpoint` and `-DryRun`, `checkpoint` has `requested: true` and status `NotChecked` or `NotNeeded` (State unchanged). |
| capture | Published `path` and `providers` on success. |
| merge | `Success`, `Merged`, `Conflicts` and `Strategy`. |
| run | `actions` contains a Script receipt for direct File/Uri, or `name` (named) or `provider` (direct Provider) with nested `result`. |
| workflow | `Name`, `CheckpointCreated` and `Steps` with indices, kinds, statuses and available receipts. |

Core write receipts in a provider's `Output.Resources` include `Path`,
`Status`, `Desired` and the observed `Before` value when available. Resource
statuses are Unchanged, Planned, Applied and Failed. Read and comparison
receipts preserve diagnostics separately from values and differences.

| Exit | Meaning |
| ---: | --- |
| 0 | Successful operation, unchanged State or successful plan |
| 1 | Comparison found differences |
| 2 | Input, schema, selection, manifest or wire admission failure |
| 3 | Action, provider, checkpoint, publication or rollback failure |
| 4 | Cancellation or managed timeout, including a Workflow Script timeout |

Human output summarizes status and receipts. It bounds display separately from
runtime capture, escapes control characters, and sends diagnostics, child
stderr and terminal progress to stderr. Child stderr alone does not indicate
failure. Use JSON for full captured data and handle payloads as potentially
sensitive.

Display caps include 8 KiB per child stream, 100 rows per table and 256
characters per value cell. Command diagnostics display up to 100 items
with 4 KiB per message. Notices distinguish display omission from runtime
capture truncation. Terminal progress is suppressed for JSON, redirected
streams and interactive Script children.
