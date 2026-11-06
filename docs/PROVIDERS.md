# WinSpec providers

Build a package when an operation needs reusable configuration or a separate
implementation. For project-local PowerShell, start with a
[Script Action](API.md#script). For bundled configuration, see
[Bundled Actions](API.md#bundled-actions).

A packaged provider is trusted code running in a separate process under the
caller's privileges. Isolation protects WinSpec's process and transport.
Select package roots whose code and dependencies you trust.

## Discovery

Each package is an immediate child of one of these roots, searched in order:

1. The shipped `src/providers/bundled` directory.
2. `%USERPROFILE%\.config\winspec\providers`.
3. Each root supplied with `-ProviderPath`.

A package contains `provider.json` and the named entrypoint. Discovery reads
the manifest and verifies the entrypoint path without starting or importing it.
Give `-ProviderPath` one parent directory that holds packages. Repeat it for
multiple directories. Names are
case-insensitively unique across all roots and core providers. A collision
fails discovery.

`winspec providers -ProviderPath ./providers -Json` lists the catalog. It
reports name, kind, protocolVersion, operations, entryPointType and origin.
To inspect configured Action names, use `actions -Spec` with the same root.

## Manifest

`provider.json` is a data-only JSON object:

| Field | Value |
| --- | --- |
| schemaVersion | Integer 1. |
| name | Nonempty, case-insensitively unique string. |
| kind | Action or State. |
| protocolVersion | Integer 2. |
| script | Relative PowerShell entrypoint under the package directory. |
| executable | Relative native entrypoint under the package directory. |
| operations | Array of distinct capabilities for the kind. |

Choose exactly one entrypoint. Its normalized path must remain in the package
directory and name an existing file. A PowerShell entrypoint runs under the
current host with `-NoProfile` and `-NonInteractive`. A native entrypoint uses
its admitted path. Both start in the package directory.

Action requires `run` and can add `preview`. State requires `capture`,
`compare` and `apply`. Unknown or kind-incompatible operations fail discovery.

## Process contract

WinSpec starts a fresh process for each operation. Read one UTF-8 JSON request
from stdin through EOF and write one UTF-8 JSON response to stdout. Send logs
to stderr. Provider entrypoints use the wire streams and cannot prompt
through the WinSpec terminal. A provider with visible child UI owns that
child's interaction and completion, keeping its output off the wire stream.

The request has four fields:

```json
{
  "protocolVersion": 2,
  "requestId": "2a4c0f59-1bb9-4ce4-8b52-cf40849ddb31",
  "operation": "run",
  "input": {
    "configuration": {},
    "arguments": ["literal", "tokens"],
    "executionPolicy": {
      "timeoutSeconds": 300,
      "workingDirectory": "C:\\spec",
      "temporaryDirectory": "C:\\Temp\\winspec-provider-example"
    }
  }
}
```

Echo the request ID exactly. It identifies this invocation. The singular
`operation` selects one of the manifest's capabilities. It carries the mode;
there is no additional dry-run flag.

Every input contains `executionPolicy`:

| Field | Meaning |
| --- | --- |
| timeoutSeconds | Seconds available to the managed operation, from 1 to 3600. |
| workingDirectory | Absolute directory of the Action or State declaration. Direct selection uses the CLI location. |
| observedDirectory | Compare only. Directory of the Against declaration, or the desired directory for live observation. |
| temporaryDirectory | Existing private directory for disposable files in this invocation. |

Use these declaration directories to interpret provider-private relative
paths. The process still starts in its package directory. Keep durable
requested outputs outside the temporary directory.

### Operations and statuses

| Operation | Input besides executionPolicy | Effect | Valid response status |
| --- | --- | --- | --- |
| Action preview | configuration, arguments | Validate the same inputs as run and describe the plan. May observe, with no target or durable mutation. | Planned, Failed |
| Action run | configuration, arguments | Perform the selected effect. | Succeeded, Failed |
| State capture | configuration | Observe the provider's scope without mutation. | Succeeded, Failed |
| State compare | configuration, observed | Compare desired and supplied observation without mutation. | Unchanged, Different, Failed |
| State apply | configuration | Re-observe current conditions and converge. | Succeeded, Unchanged, Failed |

For Actions, `configuration` is the data-only `With` map. `arguments` is the
ordered string array after CLI `--`. The provider owns admission, defaults,
argument meaning and output. Reject unsupported configuration fields.

A dry-run for a provider without preview returns an opaque plan without
starting it. State dry-run calls capture and compare. Workflow assigns
Skipped after a step fails.

For State, `configuration` is the same-named root section. Capture without a
spec receives an empty map. Return observable State in `output`. WinSpec can
publish that map under the provider name and later send it as `observed`.
Emit absolute path-bearing values for snapshots that can be moved. Distinguish
unavailable observations from absent resources.

Compare owns semantic equality. When different, put an array at
`output.differences`. The provider owns the item shape. For example:

```json
{
  "differences": [
    {"path": "setting", "kind": "Changed", "desired": "on", "observed": "off"}
  ]
}
```

Apply receives the desired configuration and execution policy. Check current
conditions at the effect boundary, even after WinSpec preflight, and return
Unchanged for already converged state. Preserve partial receipts when an
effect fails. WinSpec reports completed effects and leaves retry and
recovery to the caller.

### Response

Return exactly these top-level fields:

```json
{
  "protocolVersion": 2,
  "requestId": "2a4c0f59-1bb9-4ce4-8b52-cf40849ddb31",
  "status": "Succeeded",
  "output": {},
  "diagnostics": []
}
```

Output is an object. Diagnostics is an array of objects with nonempty string
`code` and `message`; extra diagnostic details are provider-owned. To report
an admitted failure, return status Failed with useful diagnostics and process
exit 0. A nonzero process exit is a process failure. WinSpec rejects malformed
JSON, unexpected envelope fields, wrong identity, unsupported status and
oversized output.

### Limits and lifetime

- The complete encoded request and response stdout each have a 4 MiB limit.
  Provider stderr retains up to 1 MiB. Reserve stdout for the response.
  Bound escaped JSON logs as well as raw captures.
- Request writing and both output drains share one monotonic deadline with
  process startup, execution and response parsing. EOF alone does not mean
  the process exited. Truncation stops retention while draining continues.
- WinSpec removes its temporary directory after the operation. On timeout
  or transport/protocol failure it attempts to stop the owned process tree.
  Cleanup has bounded waits and reports additional failures alongside the
  primary failure. Cleanup failure stops later scheduling.
- Keep children joined to their operation and report immediate exit and
  truncation accurately. Detached or separately elevated descendants may
  outlive a receipt. Their work and cleanup remain the provider's responsibility.

## Minimal Action package

Create `providers/Echo/provider.json`:

```json
{
  "schemaVersion": 1,
  "name": "Echo",
  "kind": "Action",
  "protocolVersion": 2,
  "script": "provider.ps1",
  "operations": ["run", "preview"]
}
```

Create `providers/Echo/provider.ps1`. This example returns a receipt with
configuration and literal arguments. It uses no network or machine State.

```powershell
$ErrorActionPreference = 'Stop'
# Mark string values during decoding to prevent date conversion in either host.
$json = [regex]::Replace([Console]::In.ReadToEnd(), '"(?:[^"\\]|\\.)*"(\s*:)?', {
    param($token)
    if ($token.Groups[1].Success) { return $token.Value }
    return '"x' + $token.Value.Substring(1)
})
$request = $json | ConvertFrom-Json
$configuration = $request.input.configuration
$unknown = @($configuration.PSObject.Properties.Name | Where-Object { $_ -ne 'Message' })
$status = if ($request.operation.Substring(1) -eq 'preview') { 'Planned' } else { 'Succeeded' }
$output = @{ arguments = @($request.input.arguments | ForEach-Object { $_.Substring(1) }) }
$diagnostics = @()

if ($unknown.Count -or
    ($configuration.PSObject.Properties.Name -contains 'Message' -and
    $configuration.Message -isnot [string])) {
    $status = 'Failed'
    $output = @{}
    $diagnostics = @(@{ code = 'InvalidConfiguration'; message = 'Expected optional string Message' })
} else {
    $output.message = if ($null -ne $configuration.Message) { $configuration.Message.Substring(1) } else { $null }
}

$response = @{
    protocolVersion = 2
    requestId = $request.requestId.Substring(1)
    status = $status
    output = $output
    diagnostics = $diagnostics
}
[Console]::WriteLine(($response | ConvertTo-Json -Depth 8 -Compress))
```

Save this version-2 spec as `echo.psd1` beside the `providers` directory:

```powershell
@{
    SchemaVersion = 2
    Actions = @{ hello = @{ Use = 'Echo'; With = @{ Message = '2026-01-01T00:00:00Z' } } }
}
```

```powershell
winspec providers -ProviderPath ./providers
winspec validate -Spec ./echo.psd1 -ProviderPath ./providers -PreviewActions -Json
winspec run hello -Spec ./echo.psd1 -ProviderPath ./providers -Json '--' 'two words'
```

The preview validates the named Action. Run returns the date-shaped Message
as a string and one argument in the Action result.

## Verify an extension

Use disposable package roots, local fixtures and both supported hosts. Check
static discovery, every declared operation, exact request identity, argument
and path handling, preview without mutation, malformed responses, timeout,
child cleanup and output bounds. For State, also check stale observations
and partial effects. Keep stdout as exactly one response and assert
structured status and observable effects.
