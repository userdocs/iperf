#Requires -Version 7
# Unit tests for contrib/windows/compare-ntttcp.ps1: its arithmetic and its
# table with made-up rates, how it reads the two programs' reports, and, if
# the exe is built, a real measurement of iperf3.
$ErrorActionPreference = 'Stop'

$script = Join-Path $PSScriptRoot 'compare-ntttcp.ps1'
$exe = Join-Path $PSScriptRoot '..\..\dist\windows-x86_64\iperf3.exe'
$tmp = Join-Path ([IO.Path]::GetTempPath()) "iperf3-test-compare-ntttcp-$PID"
New-Item -ItemType Directory -Force $tmp | Out-Null
$script:failed = 0

function Assert-True([string]$Name, [bool]$Condition, [string]$Detail) {
    if ($Condition) {
        Write-Host "ok    $Name"
        return
    }
    Write-Host "FAIL  ${Name}: $Detail"
    $script:failed++
}

function Invoke-Case([string]$Name, [scriptblock]$Measure, [int]$Rounds = 3) {
    $summary = Join-Path $tmp "$Name.md"
    $out = & pwsh -NoProfile -Command {
        param($script, $summary, $rounds, $measure)
        & $script -SummaryPath $summary -Rounds $rounds -Measure ([scriptblock]::Create($measure))
        exit $LASTEXITCODE
    } -args $script, $summary, $Rounds, $Measure.ToString() *>&1 | Out-String
    $md = if (Test-Path $summary) { Get-Content -Raw -LiteralPath $summary } else { '' }
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out; Summary = $md }
}

try {
    # Rates in the order of the turns: iperf3, ntttcp, ntttcp -a 2, three times.
    $r = Invoke-Case 'table' {
        param($name)
        $global:turn++
        @{ 'iperf3' = 9e9, 30e9, 10e9; 'ntttcp' = 20e9, 21e9, 19e9; 'ntttcp -a 2' = 40e9, 40e9, 40e9 }[$name][[Math]::Floor(($global:turn - 1) / 3)]
    }
    Assert-True 'table: exit code 0' ($r.ExitCode -eq 0) "exit $($r.ExitCode): $($r.Output)"
    Assert-True 'table: the median of iperf3, not the mean' ($r.Summary -match '\| iperf3 \|[^\n]*\| 9\.00, 30\.00, 10\.00 \| 10\.00 \| 50 % \| 0\.0 \|') $r.Summary
    Assert-True 'table: ntttcp is 100 % of itself' ($r.Summary -match '\| ntttcp \|[^\n]*\| 20\.00 \| 100 % \|') $r.Summary
    Assert-True 'table: ntttcp -a 2' ($r.Summary -match '\| ntttcp -a 2 \|[^\n]*\| 40\.00 \| 200 % \|') $r.Summary
    Assert-True 'table: the star of -m stays' ($r.Summary -match '-m 1,\*,127\.0\.0\.1 -l 128K -a 2') $r.Summary

    $r = Invoke-Case 'two-rounds' -Rounds 2 {
        param($name)
        $global:turn++
        if ($name -eq 'iperf3') { 1e9 * $global:turn } else { 8e9 }
    }
    Assert-True 'two rounds: the median is between them' ($r.Summary -match '\| iperf3 \|[^\n]*\| 1\.00, 4\.00 \| 2\.50 \|') $r.Summary

    $r = Invoke-Case 'failure' {
        param($name)
        if ($name -eq 'ntttcp') { throw 'ntttcp-sender ended with code 5: a | b' }
        5e9
    }
    Assert-True 'failure: exit code 1' ($r.ExitCode -eq 1) "exit $($r.ExitCode)"
    Assert-True 'failure: the row says so' ($r.Summary -match '\| ntttcp \|[^\n]*\|  \| failed \|  \|  \|') $r.Summary
    Assert-True 'failure: no share without ntttcp' ($r.Summary -match '\| iperf3 \|[^\n]*\| 5\.00 \|  \|') $r.Summary
    Assert-True 'failure: the reason, with its bar escaped' ($r.Summary -match 'round 1: ntttcp: ntttcp-sender ended with code 5: a \\\| b') $r.Summary

    . $script -FunctionsOnly -Iperf3 $exe -Seconds 2
    # What ntttcp 5.40 writes: a throughput for each thread, then the total.
    $xml = "<ntttcpr computername=`"x`" version=`"5.40`">`n`t<thread index=`"0`">`n" +
        "`t`t<throughput metric=`"Bps`">111.0</throughput>`n`t</thread>`n" +
        "`t<throughput metric=`"mbps`">8000.000</throughput>`n" +
        "`t<throughput metric=`"Bps`">1000000000.5</throughput>`n</ntttcpr>`n"
    Assert-True 'ntttcp: the total, not a thread, in bits' ((Read-NtttcpRate $xml) -eq 8000000004) "$(Read-NtttcpRate $xml)"
    $thrown = $false
    try { Read-NtttcpRate '<ntttcpr></ntttcpr>' | Out-Null } catch { $thrown = $true }
    Assert-True 'ntttcp: no throughput is an error' $thrown 'no error'
    $json = '{"end": {"sum_sent": {"bits_per_second": 2}, "sum_received": {"bits_per_second": 12345.5}}}'
    Assert-True 'iperf3: what was received' ((Read-Iperf3Rate $json) -eq 12345.5) "$(Read-Iperf3Rate $json)"
    $thrown = $false
    try { Read-Iperf3Rate '{"error": "unable to connect"}' | Out-Null } catch { $thrown = $true }
    Assert-True 'iperf3: an error is an error' $thrown 'no error'

    if (Test-Path $exe) {
        New-Item -ItemType Directory -Force $work | Out-Null
        try { $rate = Measure-Iperf3 } finally { Remove-Item -Recurse -Force -ErrorAction Ignore $work }
        Assert-True 'iperf3: a real run on loopback' ($rate -gt 1e8) "$rate bits per second"
        Assert-True 'iperf3: its processor time is counted' ($script:cpuSeconds -gt 0.2) "$script:cpuSeconds s"
        Assert-True 'the processor has a name' ((Get-Processor) -match 'logical processors') (Get-Processor)
    } else {
        Write-Host "skip  iperf3: a real run on loopback ($exe is not built)"
    }
} finally {
    Remove-Item -Recurse -Force -ErrorAction Ignore $tmp
}

if ($script:failed -gt 0) {
    Write-Host "$script:failed failed"
    exit 1
}
Write-Host 'all passed'
exit 0
