#Requires -Version 7
# Runs download (-R -P 4) and upload (-P 4) tests against a nearby public
# iperf3 server and writes the result to the GitHub Actions job summary.
param(
    [string]$Iperf3 = (Join-Path $PSScriptRoot '..\..\dist\windows-x86_64\iperf3.exe'),
    [string]$SummaryPath = $env:GITHUB_STEP_SUMMARY,
    [int]$MaxCandidates = 5,
    [int]$ConnectTimeoutMs = 5000,
    [int]$TestTimeoutSeconds = 45,
    [int]$PauseSeconds = 2,
    [string]$IpInfoUri = 'https://ipinfo.io/json',
    [string]$ServerListUri = 'https://export.iperf3serverlist.net/listed_iperf3_servers.json',
    [scriptblock]$FetchJson,
    [scriptblock]$RunIperf
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

function Write-Summary([string[]]$Lines) {
    if (-not [string]::IsNullOrWhiteSpace($SummaryPath)) {
        $Lines | Out-File -FilePath $SummaryPath -Encoding utf8 -Append
    }
}

function ConvertTo-CodeSpan([string]$Text) {
    $single = ($Text -replace '\r\n|\r|\n', ' ')
    $maxRun = 0
    foreach ($m in [regex]::Matches($single, '`+')) {
        if ($m.Length -gt $maxRun) { $maxRun = $m.Length }
    }
    $delim = '`' * ($maxRun + 1)
    if ($single.StartsWith('`') -or $single.EndsWith('`')) {
        return "$delim $single $delim"
    }
    return "$delim$single$delim"
}

function ConvertTo-TableCell([string]$Text) {
    return (($Text -replace '\r\n|\r|\n', ' ') -replace '\|', '\|')
}

function Get-Fence([string]$Text) {
    $maxRun = 0
    if ($Text) {
        foreach ($m in [regex]::Matches($Text, '`+')) {
            if ($m.Length -gt $maxRun) { $maxRun = $m.Length }
        }
    }
    return '`' * [Math]::Max(3, $maxRun + 1)
}

function Resolve-Port($PortValue) {
    $text = if ($null -ne $PortValue) { "$PortValue".Trim() } else { '' }
    if (-not $text) { return '5201' }
    $first = ($text -split '-')[0].Trim()
    $num = 0
    if ($first -match '^\d+$' -and
        [int]::TryParse($first, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$num) -and
        $num -ge 1 -and $num -le 65535) {
        return "$num"
    }
    return '5201'
}

if (-not $RunIperf) {
    if (-not (Test-Path -LiteralPath $Iperf3 -PathType Leaf)) {
        $msg = "iperf3 binary not found: $Iperf3"
        Write-Host $msg
        Write-Summary @(
            '## Public iperf3 Server Test'
            ''
            "**Error:** iperf3 binary not found: $(ConvertTo-CodeSpan $Iperf3)"
        )
        exit 1
    }
    $Iperf3 = (Resolve-Path -LiteralPath $Iperf3).Path
}

if (-not $FetchJson) {
    $FetchJson = {
        param($Uri)
        Invoke-RestMethod -Uri $Uri -TimeoutSec 15
    }
}

if (-not $RunIperf) {
    $RunIperf = {
        param($Exe, $Arguments)
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = $Exe
        foreach ($arg in $Arguments) {
            [void]$psi.ArgumentList.Add("$arg")
        }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = [Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        try {
            if (-not $proc.Start()) {
                return [pscustomobject]@{ ExitCode = -1; Output = "Failed to start $Exe" }
            }
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $timeoutMs = [Math]::Max(1, $TestTimeoutSeconds) * 1000
            if (-not $proc.WaitForExit($timeoutMs)) {
                try { $proc.Kill($true) } catch {}
                try { $proc.WaitForExit(5000) | Out-Null } catch {}
                $partialOut = if ($outTask.IsCompleted) { $outTask.Result } else { '' }
                $partialErr = if ($errTask.IsCompleted) { $errTask.Result } else { '' }
                $combined = (@($partialOut, $partialErr, "iperf3 timed out after ${TestTimeoutSeconds}s") |
                    Where-Object { $_ }) -join "`n"
                return [pscustomobject]@{ ExitCode = -1; Output = $combined.TrimEnd() }
            }
            $stdout = $outTask.GetAwaiter().GetResult()
            $stderr = $errTask.GetAwaiter().GetResult()
            $combined = (@($stdout, $stderr) | Where-Object { $_ }) -join "`n"
            return [pscustomobject]@{
                ExitCode = $proc.ExitCode
                Output   = $combined.TrimEnd()
            }
        } finally {
            $proc.Dispose()
        }
    }
}

$fetchUri = $IpInfoUri
try {
    $geo = & $FetchJson $IpInfoUri
    $fetchUri = $ServerListUri
    $serversRaw = & $FetchJson $ServerListUri
} catch {
    $err = $_.Exception.Message
    Write-Host "Failed to fetch server metadata from ${fetchUri}: $err"
    Write-Summary @(
        '## Public iperf3 Server Test'
        ''
        "**Error:** Failed to fetch $(ConvertTo-CodeSpan $fetchUri): $(ConvertTo-CodeSpan $err)"
    )
    exit 1
}

$country = if ($null -ne $geo -and $geo -isnot [string] -and $null -ne $geo.PSObject.Properties['country'] -and $null -ne $geo.country) {
    "$($geo.country)".Trim()
} else {
    ''
}
$city = if ($null -ne $geo -and $geo -isnot [string] -and $null -ne $geo.PSObject.Properties['city'] -and $null -ne $geo.city) {
    "$($geo.city)".Trim()
} else {
    ''
}

if (-not $country) {
    $msg = "Geolocation response from $IpInfoUri did not include a country"
    Write-Host $msg
    Write-Summary @(
        '## Public iperf3 Server Test'
        ''
        "**Error:** $(ConvertTo-CodeSpan $msg)"
    )
    exit 1
}

$servers = @($serversRaw | Where-Object { $null -ne $_ -and $_ -isnot [string] })
$runnerLoc = if ($city) { "$city, $country" } else { $country }
$cityMatches = if ($city) {
    @($servers | Where-Object {
        $null -ne $_.SITE -and "$($_.SITE)".Trim() -eq $city -and
        $null -ne $_.COUNTRY -and "$($_.COUNTRY)".Trim() -eq $country
    })
} else {
    @()
}
$countryMatches = @($servers | Where-Object {
    $null -ne $_.COUNTRY -and "$($_.COUNTRY)".Trim() -eq $country
})
$rawCandidates = @($cityMatches) + @($countryMatches)

$candidates = [Collections.Generic.List[object]]::new()
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($entry in $rawCandidates) {
    if ($candidates.Count -ge $MaxCandidates) { break }
    $serverHost = if ($null -ne $entry.'IP/HOST') { "$($entry.'IP/HOST')".Trim() } else { '' }
    if (-not $serverHost) { continue }
    $port = Resolve-Port $entry.PORT
    $key = "${serverHost}:${port}"
    if ($seen.Add($key)) {
        $candidates.Add([pscustomobject]@{
            Host    = $serverHost
            Port    = $port
            Site    = if ($null -ne $entry.SITE) { "$($entry.SITE)".Trim() } else { '' }
            Country = if ($null -ne $entry.COUNTRY) { "$($entry.COUNTRY)".Trim() } else { '' }
        })
    }
}

if ($candidates.Count -eq 0) {
    $msg = "No server found in $country"
    Write-Host $msg
    Write-Summary @(
        '## Public iperf3 Server Test'
        ''
        '| Field | Value |'
        '| --- | --- |'
        "| Runner | $(ConvertTo-TableCell (ConvertTo-CodeSpan $runnerLoc)) |"
        "| Result | $(ConvertTo-TableCell (ConvertTo-CodeSpan $msg)) |"
    )
    exit 1
}

function Invoke-IperfSafe([string]$Exe, [string[]]$Arguments) {
    try {
        return (& $RunIperf $Exe $Arguments)
    } catch {
        return [pscustomobject]@{
            ExitCode = -1
            Output   = "Failed to run iperf3: $($_.Exception.Message)"
        }
    }
}

$skipped = [Collections.Generic.List[object]]::new()
$selected = $null
$downloadResult = $null
$uploadResult = $null

foreach ($cand in $candidates) {
    $label = "$($cand.Host):$($cand.Port) ($($cand.Site), $($cand.Country))"
    Write-Host "Server: $label"
    Write-Host '--- DOWNLOAD ---'
    $dlArgs = @('-c', $cand.Host, '-p', $cand.Port, '--connect-timeout', "$ConnectTimeoutMs", '-R', '-P', '4')
    $dl = Invoke-IperfSafe $Iperf3 $dlArgs
    Write-Host $dl.Output
    if ($dl.ExitCode -ne 0) {
        $skipped.Add([pscustomobject]@{
            Label    = $label
            ExitCode = $dl.ExitCode
            Output   = $dl.Output
        })
        continue
    }

    $selected = $cand
    $downloadResult = $dl
    if ($PauseSeconds -gt 0) {
        Start-Sleep -Seconds $PauseSeconds
    }
    Write-Host '--- UPLOAD ---'
    $ulArgs = @('-c', $cand.Host, '-p', $cand.Port, '--connect-timeout', "$ConnectTimeoutMs", '-P', '4')
    $uploadResult = Invoke-IperfSafe $Iperf3 $ulArgs
    Write-Host $uploadResult.Output
    break
}

$summaryLines = [Collections.Generic.List[string]]::new()
$summaryLines.Add('## Public iperf3 Server Test')
$summaryLines.Add('')
$summaryLines.Add('| Field | Value |')
$summaryLines.Add('| --- | --- |')
$summaryLines.Add("| Runner | $(ConvertTo-TableCell (ConvertTo-CodeSpan $runnerLoc)) |")

if ($selected) {
    $selLabel = "$($selected.Host):$($selected.Port) ($($selected.Site), $($selected.Country))"
    $dlStatus = 'PASS'
    $ulStatus = if ($uploadResult.ExitCode -eq 0) { 'PASS' } else { "FAIL (exit $($uploadResult.ExitCode))" }
    $dlFence = Get-Fence $downloadResult.Output
    $ulFence = Get-Fence $uploadResult.Output
    $summaryLines.Add("| Server | $(ConvertTo-TableCell (ConvertTo-CodeSpan $selLabel)) |")
    $summaryLines.Add("| Download (``-R -P 4``) | $dlStatus |")
    $summaryLines.Add("| Upload (``-P 4``) | $ulStatus |")
    $summaryLines.Add('')
    $summaryLines.Add('### Download (`-R -P 4`)')
    $summaryLines.Add('')
    $summaryLines.Add("${dlFence}text")
    $summaryLines.Add($downloadResult.Output)
    $summaryLines.Add($dlFence)
    $summaryLines.Add('')
    $summaryLines.Add('### Upload (`-P 4`)')
    $summaryLines.Add('')
    $summaryLines.Add("${ulFence}text")
    $summaryLines.Add($uploadResult.Output)
    $summaryLines.Add($ulFence)
} else {
    $summaryLines.Add("| Server | None (tried $($skipped.Count) candidate(s), all failed) |")
    $summaryLines.Add('| Download (`-R -P 4`) | FAIL |')
    $summaryLines.Add('| Upload (`-P 4`) | Not run |')
}

if ($skipped.Count -gt 0) {
    $summaryLines.Add('')
    $summaryLines.Add("<details><summary>Skipped candidates ($($skipped.Count))</summary>")
    $summaryLines.Add('')
    foreach ($s in $skipped) {
        $summaryLines.Add("- $(ConvertTo-CodeSpan $s.Label) (exit $($s.ExitCode))")
        if ($s.Output) {
            $sFence = Get-Fence $s.Output
            $summaryLines.Add('')
            $summaryLines.Add("${sFence}text")
            $summaryLines.Add($s.Output)
            $summaryLines.Add($sFence)
            $summaryLines.Add('')
        }
    }
    $summaryLines.Add('</details>')
}

Write-Summary $summaryLines.ToArray()

if ($selected -and $uploadResult.ExitCode -eq 0) {
    exit 0
}
exit 1
