# WinSpec

Describe Windows **State**, name an **Action** for each one-off operation, and
order them in a **Workflow**. A **Provider** implements the operation. The
built-in Script provider runs a PowerShell script. Configuration uses PSD1 or
JSON data.

Run on Windows with Windows PowerShell 5.1 or PowerShell 7. Use the installed
`winspec` command or the checkout's `src/winspec.ps1` entry point.

## First run

From the checkout root, validate and run a local greeting. This example needs
no elevation, network access or Windows State changes. In PowerShell, pass
`'--'` in quotes when forwarding script arguments.

<!-- executable: offline-tour -->
```powershell
$winspec = '.\src\winspec.ps1'
$spec = '.\examples\offline-tour.winspec.psd1'
& $winspec validate -Spec $spec
& $winspec run hello -Spec $spec '--' appended
```
<!-- end executable: offline-tour -->

Both commands exit 0. The greeting receives the configured argument followed
by `appended`. Run `& $winspec help run` to find other Action selectors.
To build your own example from an empty directory, see
[Write your first Workflow](docs/API.md#write-your-first-workflow).

For a spec containing State, use `diff` to inspect differences, `apply -DryRun`
to review the plan, and `apply` to converge. Use `capture -Output` to save an
observation and `-Json` for automation.

- [Commands and configuration](docs/API.md)
- [Build a Provider](docs/PROVIDERS.md)
- [Develop and test WinSpec](DEVELOPMENT.md)
