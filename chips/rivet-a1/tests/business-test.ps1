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

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$utf8 = [System.Text.UTF8Encoding]::new($false, $true)

function Read-BoundBytes([string]$Path, [string]$Expected) {
    if ($Expected -cnotmatch '^[0-9a-f]{64}$') {
        throw "Missing or invalid SHA-256 pin for $Path"
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $actual = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant()
        if ($actual -cne $Expected) {
            throw "SHA-256 mismatch for ${Path}: expected $Expected, got $actual"
        }
    } finally {
        $sha.Dispose()
    }
    return ,$bytes
}

$null = Read-BoundBytes $PSCommandPath $ExpectedScriptSha256
$source = Read-BoundBytes (Join-Path $PSScriptRoot 'Workload.cs') $ExpectedWorkloadSha256
Add-Type -TypeDefinition ($utf8.GetString($source)) -Language CSharp
[Console]::OutputEncoding = $utf8

if ($CompileOnly) {
    [Console]::Out.Write('{"compile_only":true,"passed":true,"hardware_access":false}')
    exit 0
}

if ($ExpectedMagic -cne '0x52495645545f4131' -or
    [string]::IsNullOrWhiteSpace($RunIdentity) -or [string]::IsNullOrWhiteSpace($TracePath)) {
    throw 'Missing run/trace identity or wrong Rivet-A1 App2 magic'
}

$inputBytes = Read-BoundBytes $InputPath $ExpectedInputSha256
$document = ConvertFrom-Json -InputObject ($utf8.GetString($inputBytes))
if ($document.schema -ne 1 -or $document.workload_protocol -cne 'softreg-readback/v1' -or
    @($document.runs).Count -ne 3) {
    throw 'Invalid staged softreg-readback/v1 run envelope'
}

$plan = @(
    foreach ($run in $document.runs) {
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        if (@($run.vectors).Count -ne 10) {
            throw 'Each Rivet-A1 run must contain all ten matched jobs'
        }
        $rows = @(
            foreach ($vector in $run.vectors) {
                $id = [string]$vector.id
                if ($id -cnotmatch '^[a-zA-Z0-9_-]+$' -or -not $seen.Add($id)) {
                    throw "Invalid or duplicate job ID: $id"
                }
                $job = $vector.inputs
                [pscustomobject]@{
                    Id = $id
                    Job = [RivetA1Board.Job]::new($id, $job.direction, $job.key_mode, $job.block_count,
                                                  $job.key_hex, $job.input_hex, $job.first_tag)
                }
            }
        )
        [pscustomobject]@{ Rows = $rows }
    }
)

$workload = [RivetA1Board.Workload]::Open($DevicePath)
try {
    $observedMagic = $workload.Identify([Convert]::ToUInt64($ExpectedMagic.Substring(2), 16))
    $comparisons = 0
    $results = @(
        foreach ($run in $plan) {
            $workload.BeginRun()
            $vectors = @(
                foreach ($row in $run.Rows) {
                    $result = $workload.Execute($row.Job)
                    ++$comparisons
                    [ordered]@{
                        id = $row.Id
                        cycles = $result.Cycles
                        block_cycles = $result.BlockCycles
                        key_setup_cycles = $result.KeySetupCycles
                        key_setup_wall_ns = $result.KeySetupWallNs
                        block_mmio_poll_readback_wall_ns = $result.BlockMmioPollReadbackWallNs
                        complete_job_wall_ns = $result.CompleteJobWallNs
                        untimed_cached_warmup_jobs = $result.WarmupJobs
                        transactions = $result.Transactions
                        output_hex = $result.OutputHex
                    }
                }
            )
            [ordered]@{ vectors = $vectors }
        }
    )
    $observations = $workload.Observations
} finally {
    $workload.Dispose()
}

$trace = [ordered]@{
    workload_protocol = 'softreg-readback/v1'
    passed = $true
    hardware_access = $true
    run_identity = $RunIdentity
    device_path = $DevicePath
    input_sha256 = $ExpectedInputSha256
    expected_magic = $ExpectedMagic
    observed_magic = $observedMagic
    comparisons = $comparisons
    mismatches = 0
    comparison_scope = 'Local Role status, direction, tag and block count; Runtime independently compares every output byte.'
    timing_scope = 'Wall times include MMIO, polling, readback, retirement and host trace bookkeeping. Cached key setup and warmup are outside complete-job time.'
    observations = $observations
    runs = $results
}
$json = ConvertTo-Json -InputObject $trace -Depth 10 -Compress
$traceBytes = $utf8.GetBytes($json)
$file = [System.IO.File]::Open($TracePath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write)
try {
    $file.Write($traceBytes, 0, $traceBytes.Length)
} finally {
    $file.Dispose()
}
[Console]::Out.Write($json)
exit 0
