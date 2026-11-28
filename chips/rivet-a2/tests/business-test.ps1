param(
    [switch]$CompileOnly,
    [string]$ExpectedMagic,
    [string]$ExpectedWorkloadSha256,
    [string]$ExpectedScriptSha256,
    [string]$RunIdentity,
    [string]$DevicePath,
    [string]$InputPath,
    [string]$ExpectedInputSha256,
    [string]$TracePath
)

$ErrorActionPreference = 'Stop'
$workload = Join-Path $PSScriptRoot 'Workload.cs'

function Confirm-Digest([string]$Path, [string]$Expected) {
    if ($Expected -notmatch '^[a-fA-F0-9]{64}$' -or
        (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash -ine $Expected) {
        throw "SHA-256 mismatch: $Path"
    }
}

Confirm-Digest $PSCommandPath $ExpectedScriptSha256
Confirm-Digest $workload $ExpectedWorkloadSha256
Add-Type -TypeDefinition ([IO.File]::ReadAllText($workload)) -ReferencedAssemblies 'System.dll','System.Core.dll','System.Web.Extensions.dll'

if ($CompileOnly) {
    [Console]::WriteLine('{"compile_only":true,"passed":true,"hardware_access":false}')
    exit 0
}

Confirm-Digest $InputPath $ExpectedInputSha256
$json = [RivetA2Workload]::Execute($DevicePath, $ExpectedMagic, $RunIdentity,
    $ExpectedInputSha256.ToLowerInvariant(), [IO.File]::ReadAllText($InputPath))
$raw = [Text.UTF8Encoding]::new($false).GetBytes($json)
$stream = [IO.File]::Open($TracePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
try { $stream.Write($raw, 0, $raw.Length) } finally { $stream.Dispose() }
[Console]::WriteLine($json)
