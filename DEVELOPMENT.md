# Developing WinSpec

Use Windows PowerShell 5.1 and PowerShell 7 on Windows. Development checks
require Pester 5.7.1 or later and PSScriptAnalyzer 1.24.0 or later. The
[API](docs/API.md) owns user-visible behavior. The [provider protocol](docs/PROVIDERS.md)
owns the extension boundary.

## Ownership

```text
host -> CLI admission -> command dispatch
                           |-- spec composition -> schema admission
                           |-- State -> core adapters or external Provider
                           |-- Action -> Script or external Provider
                           |-- Workflow -> ordered State and Action steps
     <- human projection or structured result
```

| Change | Owner |
| --- | --- |
| Command selection, options and Help | `src/cli.psm1` |
| Dispatch, presentation context and exit | `src/command.psm1`, `src/winspec.ps1` |
| Data, origins and atomic publication | `src/spec.psm1`, with shapes in `src/schema.psm1` |
| Observation, comparison and convergence | `src/state.psm1` and core adapters |
| Explicit Service startup authorization | `src/authorized-apply.psm1` |
| Action planning, acquisition and execution | `src/actions.psm1`, shared download in `src/download.psm1` |
| Catalog, process lifetime and wire protocol | `src/provider-runtime.psm1` |
| Ordered preflight, checkpoint and receipts | `src/workflow.psm1` |
| Human result projection | `src/console.psm1` |

Keep origins with named declarations when composing configuration. Pass that
origin to the operation owner. Resolve path fields where their meaning is
known and pass argument tokens literally. State comparison consumes an
observation, and apply adapters check current conditions at the effect boundary.

Keep provider discovery static and external providers process-isolated.
Run uses one explicit Action. Workflow coordinates ordered effects and keeps
completed and skipped receipts. Human projection reads existing results and
context. It has no authority to load config, discover providers or run work.
Keep authorization explicit. Run under the caller's execution policy and
preserve literal argument tokens across child boundaries.

The existing publication boundary owns output checks, temporary siblings and
atomic move/replace. Transport owns limits, monotonic deadlines and cleanup.
Preserve the primary failure and report cleanup failures separately. Owned
cleanup uses the recorded process identity. Detached or separately elevated
descendants can outlive an immediate-child receipt.

## Checks

Run affected state and boundary tests first. From the checkout root:

```powershell
.\tools\test.ps1 -Profile Quick
.\tools\update-help-reference.ps1 -Check
.\tools\format.ps1 -Check
git diff --check
```

Quick selects Unit and Quick tags. Run unfiltered Full in each fresh host for
CLI or protocol changes and final candidate verification:

```powershell
pwsh.exe -NoProfile -File .\tools\test.ps1 -Profile Full
powershell.exe -NoProfile -File .\tools\test.ps1 -Profile Full
```

`-ResultPath` writes JSON counts, selection and timing, plus NUnit XML. Record
the host and wall-clock time. After changing the CLI inventory, regenerate the
API option table with `tools/update-help-reference.ps1`. Maintained source and
Markdown use LF and UTF-8 without BOM.

## Test effects

Assert selected resources, structured status and diagnostic codes, real file
publication, order, process lifetime and exit behavior. Call admission and
dispatch directly where isolation is irrelevant. Use a fresh host for argument
transfer, stream isolation and real process cleanup. Keep genuine loopback
transport, digest and independent deadline cases, and mock repeated pure setup.

Use disposable files, fake providers and loopback endpoints. Never run real
upstreams, package managers, licensing, restore or live State mutations from
tests. Use state assertions for behavior. Review human help and display at
representative widths, with long paths, Unicode, failures and skipped steps.

## Release

Set `version`, `url` and `extract_dir` in `winspec.json` for the new version.
Use `src/winspec.ps1` as `bin`. Once both Full jobs pass on that commit on
`main`, push its matching `vMAJOR.MINOR.PATCH` tag. For a prerelease, append
`-alpha`, `-beta` or `-rc`, optionally followed by a number.

The release workflow verifies the tagged commit's CI and the Scoop ZIP
before creating the GitHub Release. For a local layout check, run
`src/winspec.ps1` from the extracted archive.
