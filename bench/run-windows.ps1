#Requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$HeyPath,
    [Parameter(Mandatory)][uri]$Target,
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9_-]+$')][string]$RunId,
    [Parameter(Mandatory)][string]$OutRoot,
    [Parameter(Mandatory)][string]$Commit,
    [int]$GatewayWorkers = 0,
    [int]$UpstreamWorkers = 2,
    [int]$Concurrency = 10,
    [int]$Seconds = 30,
    [int]$WarmupSeconds = 5,
    [string]$GatewayVm = '',
    [string]$UpstreamVm = '',
    [switch]$DirectUpstream
)
$ErrorActionPreference = 'Stop'
if ($Concurrency -lt 1 -or $Seconds -lt 1 -or $WarmupSeconds -lt 0 -or
    $GatewayWorkers -lt 0 -or $UpstreamWorkers -lt 0) { throw 'Invalid duration, concurrency or worker count.' }
if ($Target.Scheme -notin @('http', 'https')) { throw 'Target must be an HTTP(S) URL.' }
if (-not $DirectUpstream -and -not $env:GATEWAY_API_KEY) { throw 'Set GATEWAY_API_KEY first.' }

$heyExe = (Resolve-Path -LiteralPath $HeyPath).Path
$runDir = Join-Path $OutRoot $RunId
if (Test-Path -LiteralPath $runDir) { throw "Output directory already exists: $runDir" }
$null = New-Item -ItemType Directory -Force -Path $runDir

function Invoke-BenchHey([int]$WindowSeconds, [string]$LogName, [bool]$Sample) {
    $start = [System.Diagnostics.ProcessStartInfo]::new($heyExe)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $arguments = @('-z', "$($WindowSeconds)s", '-c', "$Concurrency", '-t', '5', '-disable-redirects')
    if ($DirectUpstream) { $arguments += '-disable-keepalive' }
    else { $arguments += @('-H', "Authorization: Bearer $env:GATEWAY_API_KEY") }
    $arguments += $Target.AbsoluteUri
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }

    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if ($Sample) {
            $sampleFile = Join-Path $runDir 'client-process.csv'
            'run_id,ts_ms,cpu_pct,working_set_bytes' | Set-Content -LiteralPath $sampleFile -Encoding utf8
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $lastTime = $clock.Elapsed.TotalSeconds
            $lastCpu = 0
            while (-not $process.WaitForExit(1000)) {
                try {
                    $process.Refresh()
                    $cpu = $process.TotalProcessorTime.TotalSeconds
                    $workingSet = $process.WorkingSet64
                } catch [InvalidOperationException] {
                    if ($process.HasExited) { break }
                    throw
                }
                $now = $clock.Elapsed.TotalSeconds
                $cpuPct = (100 * ($cpu - $lastCpu) / ($now - $lastTime)).ToString('F2', [cultureinfo]::InvariantCulture)
                $ts = [datetimeoffset]::UtcNow.ToUnixTimeMilliseconds()
                "$RunId,$ts,$cpuPct,$workingSet" | Add-Content -LiteralPath $sampleFile -Encoding utf8
                $lastTime = $now
                $lastCpu = $cpu
            }
        } else {
            $process.WaitForExit()
        }
        $out = $stdout.GetAwaiter().GetResult()
        $out + $stderr.GetAwaiter().GetResult() | Set-Content -LiteralPath (Join-Path $runDir $LogName) -Encoding utf8
        if ($process.ExitCode -ne 0) { throw "hey exited with code $($process.ExitCode). See $LogName." }
        return $out
    } finally {
        if (-not $process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}

function Read-ReportNumber([string]$Pattern) {
    $match = [regex]::Match($report, $Pattern)
    if ($match.Success) { return [double]::Parse($match.Groups[1].Value, [cultureinfo]::InvariantCulture) }
}

$metadata = [ordered]@{
    run_id = $RunId
    commit = $Commit
    target = $Target.AbsoluteUri
    direct_upstream = [bool]$DirectUpstream
    gateway_workers = $(if (-not $DirectUpstream) { $GatewayWorkers })
    upstream_workers = $UpstreamWorkers
    gateway_vm = $GatewayVm
    upstream_vm = $UpstreamVm
    concurrency = $Concurrency
    warmup_seconds = $WarmupSeconds
    duration_seconds = $Seconds
    request_timeout_seconds = 5
    hey_sha256 = (Get-FileHash -LiteralPath $heyExe).Hash
    start_ts_ms = $null
    end_ts_ms = $null
}
$metaFile = Join-Path $runDir 'run.json'
$metadata | ConvertTo-Json | Set-Content -LiteralPath $metaFile -Encoding utf8
if ($WarmupSeconds -gt 0) {
    $warmup = Invoke-BenchHey $WarmupSeconds 'hey-warmup.txt' $false
    if ($warmup -notmatch '(?m)^\s*\[200\]\s+[1-9]\d*\s+responses?') {
        throw 'Warmup did not get HTTP 200. See hey-warmup.txt.'
    }
}

$metadata.start_ts_ms = [datetimeoffset]::UtcNow.ToUnixTimeMilliseconds()
Write-Host "Running $RunId at concurrency $Concurrency for $Seconds seconds"
try {
    $report = Invoke-BenchHey $Seconds 'hey.txt' $true
} finally {
    $metadata.end_ts_ms = [datetimeoffset]::UtcNow.ToUnixTimeMilliseconds()
    $metadata | ConvertTo-Json | Set-Content -LiteralPath $metaFile -Encoding utf8
}

$http200 = 0
$non200 = 0
foreach ($item in [regex]::Matches($report, '(?m)^\s*\[(\d{3})\]\s+(\d+)\s+responses?')) {
    if ($item.Groups[1].Value -eq '200') { $http200 += [int64]$item.Groups[2].Value }
    else { $non200 += [int64]$item.Groups[2].Value }
}
$transportErrors = 0
$timeouts = 0
$errors = [regex]::Match($report, '(?s)Error distribution:\s*(.*)').Groups[1].Value
foreach ($item in [regex]::Matches($errors, '(?m)^\s*\[(\d+)\][ \t]+(.+)$')) {
    $count = [int64]$item.Groups[1].Value
    $transportErrors += $count
    if ($item.Groups[2].Value -match 'deadline exceeded|timed out|timeout') { $timeouts += $count }
}
$elapsed = Read-ReportNumber '(?m)^\s*Total:\s*([0-9.]+)\s*secs'
$p95 = Read-ReportNumber '(?m)^\s*95%+\s+in\s+([0-9.]+)\s*secs'
$p99 = Read-ReportNumber '(?m)^\s*99%+\s+in\s+([0-9.]+)\s*secs'
$failed = $non200 + $transportErrors
$summary = [pscustomobject]@{
    run_id = $RunId
    concurrency = $Concurrency
    gateway_workers = $metadata.gateway_workers
    seconds = $elapsed
    success_qps = $(if ($elapsed -gt 0) { [math]::Round($http200 / $elapsed, 2) })
    p95_ms = $(if ($null -ne $p95) { $p95 * 1000 })
    p99_ms = $(if ($null -ne $p99) { $p99 * 1000 })
    http_200 = $http200
    non_200 = $non200
    transport_errors = $transportErrors
    timeouts = $timeouts
    error_pct = $(if ($http200 + $failed -gt 0) { [math]::Round(100 * $failed / ($http200 + $failed), 4) })
}
$summary | Export-Csv -LiteralPath (Join-Path $runDir 'summary.csv') -NoTypeInformation -Encoding utf8
$summary
Write-Host "Results: $runDir"
