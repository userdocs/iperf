#Requires -Version 7
# Unit tests for contrib/windows/public-test.ps1 using injected fetch/run hooks.
$ErrorActionPreference = 'Stop'

$script = Join-Path $PSScriptRoot 'public-test.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) "iperf3-public-test-$PID"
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

function Invoke-Case {
    param(
        [string]$Name,
        [scriptblock]$FetchJson,
        [scriptblock]$RunIperf,
        [int]$MaxCandidates = 5
    )
    $summary = Join-Path $tmp "$Name.md"
    if (Test-Path $summary) { Remove-Item -Force $summary }
    $out = & $script `
        -Iperf3 'fake-iperf3.exe' `
        -SummaryPath $summary `
        -MaxCandidates $MaxCandidates `
        -PauseSeconds 0 `
        -FetchJson $FetchJson `
        -RunIperf $RunIperf 2>&1 | Out-String
    $code = $LASTEXITCODE
    $md = if (Test-Path $summary) { Get-Content -Raw -LiteralPath $summary } else { '' }
    [pscustomobject]@{ ExitCode = $code; Output = $out; Summary = $md }
}

try {
    # 1. city-first: prefers same city + country over other servers in country
    $calls = [Collections.Generic.List[string]]::new()
    $res = Invoke-Case -Name 'city-first' -FetchJson {
        param($Uri)
        if ($Uri -like '*ipinfo*') {
            return [pscustomobject]@{ city = 'London'; country = 'GB' }
        }
        return @(
            [pscustomobject]@{ 'IP/HOST' = 'man.example.net'; PORT = '5201'; SITE = 'Manchester'; COUNTRY = 'GB' }
            [pscustomobject]@{ 'IP/HOST' = 'lon.example.net'; PORT = '5202-5209'; SITE = 'London'; COUNTRY = 'GB' }
            [pscustomobject]@{ 'IP/HOST' = 'nyc.example.net'; PORT = '5201'; SITE = 'New York'; COUNTRY = 'US' }
        )
    } -RunIperf {
        param($Exe, $Arguments)
        $calls.Add(($Arguments -join ' '))
        if ($Arguments -contains '-R') {
            return [pscustomobject]@{ ExitCode = 0; Output = '[SUM] 0.00-10.00 sec 1.20 GBytes 1.03 Gbits/sec receiver' }
        }
        return [pscustomobject]@{ ExitCode = 0; Output = '[SUM] 0.00-10.00 sec 950 MBytes 797 Mbits/sec sender' }
    }
    Assert-True 'city-first exit 0' ($res.ExitCode -eq 0) "exit=$($res.ExitCode) out=$($res.Output)"
    Assert-True 'city-first two calls' ($calls.Count -eq 2) "calls=$($calls -join '; ')"
    Assert-True 'city-first download args' ($calls[0] -eq '-c lon.example.net -p 5202 --connect-timeout 5000 -R -P 4') "got=$($calls[0])"
    Assert-True 'city-first upload args' ($calls[1] -eq '-c lon.example.net -p 5202 --connect-timeout 5000 -P 4') "got=$($calls[1])"
    Assert-True 'city-first summary server' ($res.Summary.Contains('lon.example.net:5202')) "summary=$($res.Summary)"
    Assert-True 'city-first summary download' ($res.Summary.Contains('1.03 Gbits/sec')) "summary=$($res.Summary)"
    Assert-True 'city-first summary upload' ($res.Summary.Contains('797 Mbits/sec')) "summary=$($res.Summary)"

    # 2. dedupe-and-fallback: failing same-city server is not retried twice; falls back to country server
    $triedHosts = [Collections.Generic.List[string]]::new()
    $res = Invoke-Case -Name 'dedupe-and-fallback' -FetchJson {
        param($Uri)
        if ($Uri -like '*ipinfo*') {
            return [pscustomobject]@{ city = 'London'; country = 'GB' }
        }
        return @(
            [pscustomobject]@{ 'IP/HOST' = 'busy.example.net'; PORT = '5201'; SITE = 'London'; COUNTRY = 'GB' }
            [pscustomobject]@{ 'IP/HOST' = 'good.example.net'; PORT = '5201'; SITE = 'Manchester'; COUNTRY = 'GB' }
        )
    } -RunIperf {
        param($Exe, $Arguments)
        $hostIdx = [Array]::IndexOf($Arguments, '-c') + 1
        $h = $Arguments[$hostIdx]
        $triedHosts.Add($h)
        if ($h -eq 'busy.example.net') {
            return [pscustomobject]@{ ExitCode = 1; Output = 'iperf3: error - the server is busy running a test.' }
        }
        return [pscustomobject]@{ ExitCode = 0; Output = "ok on $h" }
    }
    Assert-True 'fallback exit 0' ($res.ExitCode -eq 0) "exit=$($res.ExitCode)"
    Assert-True 'fallback no duplicate retry' ((@($triedHosts | Where-Object { $_ -eq 'busy.example.net' }).Count) -eq 1) "tried=$($triedHosts -join ',')"
    Assert-True 'fallback succeeded on second' ($res.Summary.Contains('good.example.net:5201')) "summary=$($res.Summary)"
    Assert-True 'fallback records skipped' ($res.Summary.Contains('busy.example.net:5201')) "summary=$($res.Summary)"

    # 3. port-parsing: whitespace around range and empty/null PORT default to 5201
    $seenPorts = [Collections.Generic.List[string]]::new()
    foreach ($portVal in @(' 5205 - 5209 ', '', $null)) {
        $seenPorts.Clear()
        $res = Invoke-Case -Name 'port-parsing' -FetchJson {
            param($Uri)
            if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'Berlin'; country = 'DE' } }
            return @([pscustomobject]@{ 'IP/HOST' = 'de.example.net'; PORT = $portVal; SITE = 'Berlin'; COUNTRY = 'DE' })
        } -RunIperf {
            param($Exe, $Arguments)
            $pIdx = [Array]::IndexOf($Arguments, '-p') + 1
            $seenPorts.Add($Arguments[$pIdx])
            return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
        }
        $expectedPort = if ($portVal -and $portVal.Trim()) { '5205' } else { '5201' }
        Assert-True "port-parsing '$portVal' -> $expectedPort" ($res.ExitCode -eq 0 -and $seenPorts[0] -eq $expectedPort) "got=$($seenPorts -join ',')"
    }

    # 4. no-server-in-country: writes summary and exits 1
    $res = Invoke-Case -Name 'no-server' -FetchJson {
        param($Uri)
        if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'Nowhere'; country = 'XX' } }
        return @([pscustomobject]@{ 'IP/HOST' = 'us.example.net'; PORT = '5201'; SITE = 'NYC'; COUNTRY = 'US' })
    } -RunIperf {
        param($Exe, $Arguments)
        throw 'should not invoke iperf3 when no server matches'
    }
    Assert-True 'no-server exit 1' ($res.ExitCode -eq 1) "exit=$($res.ExitCode)"
    Assert-True 'no-server summary message' ($res.Summary.Contains('No server found in XX')) "summary=$($res.Summary)"

    # 5. fetch-error: catches feed failure, writes summary, exits 1
    $res = Invoke-Case -Name 'fetch-error' -FetchJson {
        param($Uri)
        throw 'simulated network timeout'
    } -RunIperf {
        param($Exe, $Arguments)
        throw 'should not invoke iperf3 on fetch error'
    }
    Assert-True 'fetch-error exit 1' ($res.ExitCode -eq 1) "exit=$($res.ExitCode)"
    Assert-True 'fetch-error summary message' ($res.Summary.Contains('simulated network timeout')) "summary=$($res.Summary)"

    # 6. upload-failure: download passes, upload fails -> exit 1 with both outputs in summary
    $res = Invoke-Case -Name 'upload-failure' -FetchJson {
        param($Uri)
        if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'Paris'; country = 'FR' } }
        return @([pscustomobject]@{ 'IP/HOST' = 'fr.example.net'; PORT = '5201'; SITE = 'Paris'; COUNTRY = 'FR' })
    } -RunIperf {
        param($Exe, $Arguments)
        if ($Arguments -contains '-R') {
            return [pscustomobject]@{ ExitCode = 0; Output = 'download-ok-marker' }
        }
        return [pscustomobject]@{ ExitCode = 1; Output = 'upload-failed-marker' }
    }
    Assert-True 'upload-failure exit 1' ($res.ExitCode -eq 1) "exit=$($res.ExitCode)"
    Assert-True 'upload-failure summary has download' ($res.Summary.Contains('download-ok-marker')) "summary=$($res.Summary)"
    Assert-True 'upload-failure summary has upload' ($res.Summary.Contains('upload-failed-marker')) "summary=$($res.Summary)"

    # 7. malformed-ports (Important #1): invalid port strings fall back to 5201
    foreach ($badPort in @('abc-5209', '0', '99999', '5201,5202')) {
        $seenPorts.Clear()
        $res = Invoke-Case -Name 'malformed-port' -FetchJson {
            param($Uri)
            if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'Berlin'; country = 'DE' } }
            return @([pscustomobject]@{ 'IP/HOST' = 'de.example.net'; PORT = $badPort; SITE = 'Berlin'; COUNTRY = 'DE' })
        } -RunIperf {
            param($Exe, $Arguments)
            $pIdx = [Array]::IndexOf($Arguments, '-p') + 1
            $seenPorts.Add($Arguments[$pIdx])
            return [pscustomobject]@{ ExitCode = 0; Output = 'ok' }
        }
        Assert-True "malformed-port '$badPort' -> 5201" ($res.ExitCode -eq 0 -and $seenPorts[0] -eq '5201') "got=$($seenPorts -join ',')"
    }

    # 8. markdown-safety (Important #2): pipes, backticks, and triple-backtick fences are escaped/widened
    $res = Invoke-Case -Name 'markdown-safety' -FetchJson {
        param($Uri)
        if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'A | B'; country = 'GB' } }
        return @([pscustomobject]@{ 'IP/HOST' = 'h`1.example.net'; PORT = '5201'; SITE = 'A | B'; COUNTRY = 'GB' })
    } -RunIperf {
        param($Exe, $Arguments)
        return [pscustomobject]@{ ExitCode = 0; Output = "line1`n``````text`ninjected`n``````" }
    }
    Assert-True 'markdown-safety exit 0' ($res.ExitCode -eq 0) "exit=$($res.ExitCode)"
    Assert-True 'markdown-safety escapes pipe in table' ($res.Summary.Contains('A \| B')) "summary=$($res.Summary)"
    Assert-True 'markdown-safety double-backticks host' ($res.Summary.Contains('``h`1.example.net:5201')) "summary=$($res.Summary)"
    Assert-True 'markdown-safety widens fence to 4+ backticks' ($res.Summary.Contains('````text')) "summary=$($res.Summary)"

    # 9. per-call timeout (Important #3): hanging child process is killed and summary is written
    $hangSummary = Join-Path $tmp 'hang-timeout.md'
    $hangCmd = Join-Path $tmp 'hang.cmd'
    Set-Content -LiteralPath $hangCmd -Value "@echo off`r`nping -n 30 127.0.0.1 >nul`r`n"
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $hangOut = & $script `
        -Iperf3 $hangCmd `
        -SummaryPath $hangSummary `
        -TestTimeoutSeconds 1 `
        -PauseSeconds 0 `
        -FetchJson {
            param($Uri)
            if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'London'; country = 'GB' } }
            return @([pscustomobject]@{ 'IP/HOST' = 'hang.example.net'; PORT = '5201'; SITE = 'London'; COUNTRY = 'GB' })
        } 2>&1 | Out-String
    $hangCode = $LASTEXITCODE
    $sw.Stop()
    $hangMd = if (Test-Path $hangSummary) { Get-Content -Raw -LiteralPath $hangSummary } else { '' }
    Assert-True 'timeout exit 1' ($hangCode -eq 1) "exit=$hangCode out=$hangOut"
    Assert-True 'timeout finishes quickly' ($sw.Elapsed.TotalSeconds -lt 10) "elapsed=$($sw.Elapsed.TotalSeconds)s"
    Assert-True 'timeout writes summary' ($hangMd.Contains('timed out')) "summary=$hangMd"

    # 10. empty-geo (Important #4): bogon/empty geo fails cleanly instead of matching empty COUNTRY
    $res = Invoke-Case -Name 'empty-geo' -FetchJson {
        param($Uri)
        if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ bogon = $true } }
        return @([pscustomobject]@{ 'IP/HOST' = 'nocountry.example.net'; PORT = '5201'; SITE = ''; COUNTRY = '' })
    } -RunIperf {
        param($Exe, $Arguments)
        throw 'should not invoke iperf3 on empty geo'
    }
    Assert-True 'empty-geo exit 1' ($res.ExitCode -eq 1) "exit=$($res.ExitCode)"
    Assert-True 'empty-geo summary mentions country' ($res.Summary.Contains('country')) "summary=$($res.Summary)"

    # 11. bare-filename and directory -Iperf3 (Important #5)
    $bareDir = Join-Path $tmp 'bare'
    New-Item -ItemType Directory -Force $bareDir | Out-Null
    $bareExe = Join-Path $bareDir 'fakeiperf.cmd'
    Set-Content -LiteralPath $bareExe -Value "@echo off`r`necho bare-ok`r`nexit /b 0`r`n"
    $bareSummary = Join-Path $tmp 'bare.md'
    Push-Location $bareDir
    try {
        $bareOut = & $script `
            -Iperf3 'fakeiperf.cmd' `
            -SummaryPath $bareSummary `
            -PauseSeconds 0 `
            -FetchJson {
                param($Uri)
                if ($Uri -like '*ipinfo*') { return [pscustomobject]@{ city = 'London'; country = 'GB' } }
                return @([pscustomobject]@{ 'IP/HOST' = 'bare.example.net'; PORT = '5201'; SITE = 'London'; COUNTRY = 'GB' })
            } 2>&1 | Out-String
        $bareCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    $bareMd = if (Test-Path $bareSummary) { Get-Content -Raw -LiteralPath $bareSummary } else { '' }
    Assert-True 'bare-filename exit 0' ($bareCode -eq 0) "exit=$bareCode out=$bareOut"
    Assert-True 'bare-filename ran binary' ($bareMd.Contains('bare-ok')) "summary=$bareMd"

    $dirSummary = Join-Path $tmp 'dir.md'
    & $script -Iperf3 $bareDir -SummaryPath $dirSummary -PauseSeconds 0 | Out-Null
    $dirCode = $LASTEXITCODE
    $dirMd = if (Test-Path $dirSummary) { Get-Content -Raw -LiteralPath $dirSummary } else { '' }
    Assert-True 'directory-path rejected' ($dirCode -eq 1 -and $dirMd.Contains('not found')) "exit=$dirCode summary=$dirMd"
} finally {
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}

if ($script:failed) { exit 1 }
Write-Host 'PASS  public-test'
exit 0
