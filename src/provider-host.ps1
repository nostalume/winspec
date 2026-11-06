[CmdletBinding()]
param([Parameter(Mandatory)][string]$ProviderPath)

$utf8 = New-Object Text.UTF8Encoding($false)
[Console]::InputEncoding = $utf8
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8

$reader = New-Object IO.StreamReader([Console]::OpenStandardInput(), $utf8, $false, 8192)
try {
    [Console]::SetIn($reader)
    & $ProviderPath
    if (-not $?) { exit 1 }
}
finally {
    $reader.Dispose()
}
