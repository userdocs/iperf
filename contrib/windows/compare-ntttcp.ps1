#Requires -Version 7
# Compares the TCP rate of iperf3.exe with that of ntttcp, Microsoft's own
# network test program, and writes the result to the GitHub Actions job summary.
#
# Microsoft's article "Three Reasons Why You Should Not Use iPerf3 on Windows"
# measured an iperf3 built with Cygwin at about 60 % of ntttcp's rate, with one
# stream and blocks of 128 KB. This runs the same test with the native exe.
# Both programs run on this computer and talk over its loopback address, taking
# turns, so that a busy computer slows both. It is not a test of a network.
#
# ntttcp is measured twice: with the options of the article, which use blocking
# calls like iperf3, and with -a, which keeps several overlapped receives and
# sends waiting, the way of working that the article credits for its speed.
param(
    [string]$Iperf3 = (Join-Path $PSScriptRoot '..\..\dist\windows-x86_64\iperf3.exe'),
    [string]$Ntttcp = 'ntttcp.exe',
    [string]$SummaryPath = $env:GITHUB_STEP_SUMMARY,
    [int]$Seconds = 10,
    [int]$Rounds = 3,
    [int]$Port = 5301,
    # More rows of iperf3, each with these options added, such as '-w 1M'. They
    # show what a setting of the sender changes; -l replaces the block size.
    [string[]]$Iperf3Also = @(),
    # For the unit tests: called with the name of a row instead of running a
    # program, and returns bits per second.
    [scriptblock]$Measure,
    # For the unit tests: define the functions and run nothing (dot-source it).
    [switch]$FunctionsOnly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

# Start-Process looks for a relative path in another folder than this one.
if (Test-Path -LiteralPath $Iperf3) { $Iperf3 = (Resolve-Path -LiteralPath $Iperf3).Path }
if (Test-Path -LiteralPath $Ntttcp) { $Ntttcp = (Resolve-Path -LiteralPath $Ntttcp).Path }

$address = '127.0.0.1'
$block = '128K'
$work = Join-Path ([IO.Path]::GetTempPath()) "iperf3-compare-ntttcp-$PID"

# The rows of the table, in the order of their turns.
# The options of an iperf3 client for a row with these added ones.
function Get-Iperf3Options([string]$More) {
    $added = @($More -split ' ' | Where-Object { $_ })
    if ($added -contains '-l') { return $added }
    return @('-l', $block) + $added
}

$rows = [ordered]@{ 'iperf3' = "iperf3 -c $address -l $block" }
$also = @{}         # the added options of each further row of iperf3
foreach ($more in $Iperf3Also) {
    $also["iperf3 $more"] = $more
    $rows["iperf3 $more"] = "iperf3 -c $address $((Get-Iperf3Options $more) -join ' ')"
}
$rows['ntttcp'] = "ntttcp -m 1,*,$address -l $block"
$rows['ntttcp -a 2'] = "ntttcp -m 1,*,$address -l $block -a 2"

function Write-Summary([string[]]$Lines) {
    if (-not [string]::IsNullOrWhiteSpace($SummaryPath)) {
        $Lines | Out-File -FilePath $SummaryPath -Encoding utf8 -Append
    }
}

# Start a program with its output in files named after $Name.
function Start-Tool([string]$Name, [string]$Exe, [string[]]$Arguments) {
    Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru -NoNewWindow `
        -RedirectStandardOutput (Join-Path $work "$Name.out") `
        -RedirectStandardError (Join-Path $work "$Name.err")
}

# Wait for a program to end, and stop it if it does not.
function Wait-Tool($Process, [string]$Name, [int]$LimitSeconds) {
    if (-not $Process.WaitForExit($LimitSeconds * 1000)) {
        $Process.Kill($true)
        throw "$Name did not end within $LimitSeconds s"
    }
    $Process.WaitForExit()      # the exit code is not there before this
    if ($Process.ExitCode -ne 0) {
        throw "$Name ended with code $($Process.ExitCode): $(Get-ToolOutput $Name)"
    }
}

function Get-ToolOutput([string]$Name) {
    $text = foreach ($kind in 'err', 'out') {
        $file = Join-Path $work "$Name.$kind"
        if (Test-Path $file) { Get-Content -LiteralPath $file -Tail 5 }
    }
    return ($text -join ' / ')
}

# The processor time that each end of one measurement used, in seconds. The end
# that keeps one processor busy is the one that limits the rate.
$script:cpuSender = 0.0
$script:cpuReceiver = 0.0
function Add-CpuTime($Process, [switch]$Sender) {
    try {
        $used = $Process.TotalProcessorTime.TotalSeconds
        if ($Sender) { $script:cpuSender += $used } else { $script:cpuReceiver += $used }
    } catch { }
}

function Stop-Tool($Process) {
    if ($null -ne $Process -and -not $Process.HasExited) { $Process.Kill($true) }
}

# What the receiving side counted, in bits per second, from iperf3's JSON.
function Read-Iperf3Rate([string]$Json) {
    $end = ($Json | ConvertFrom-Json).end
    if ($null -eq $end -or $null -eq $end.sum_received) { throw 'iperf3 reported no result' }
    return [double]$end.sum_received.bits_per_second
}

# The same from the file that ntttcp -xml writes. Each thread has a throughput of
# its own, one level further in; the total is the one with a single tab.
function Read-NtttcpRate([string]$Xml) {
    $m = [regex]::Match($Xml, '(?m)^\t<throughput metric="Bps">([0-9.]+)</throughput>')
    if (-not $m.Success) { throw 'ntttcp reported no throughput' }
    return 8 * [double]::Parse($m.Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Measure-Iperf3([string]$More = '') {
    $server = Start-Tool 'iperf3-server' $Iperf3 @('-s', '-1', '-B', $address, '-p', "$Port")
    try {
        Start-Sleep -Seconds 1
        $client = Start-Tool 'iperf3-client' $Iperf3 (@('-c', $address, '-p', "$Port", '-t', "$Seconds") + (Get-Iperf3Options $More) + @('-J'))
        try { Wait-Tool $client 'iperf3-client' ($Seconds + 30) } finally { Stop-Tool $client; Add-CpuTime $client -Sender }
        Wait-Tool $server 'iperf3-server' 15
    } finally { Stop-Tool $server; Add-CpuTime $server }
    return Read-Iperf3Rate (Get-Content -Raw -LiteralPath (Join-Path $work 'iperf3-client.out'))
}

function Measure-Ntttcp([string[]]$More) {
    $xml = Join-Path $work 'ntttcp-receiver.xml'
    Remove-Item -Force -ErrorAction Ignore $xml         # ntttcp adds to the file
    $common = @('-m', "1,*,$address", '-l', $block, '-t', "$Seconds", '-p', "$($Port + 1)") + $More
    $receiver = Start-Tool 'ntttcp-receiver' $Ntttcp (@('-r') + $common + @('-xml', $xml))
    try {
        Start-Sleep -Seconds 2
        $sender = Start-Tool 'ntttcp-sender' $Ntttcp (@('-s') + $common)
        try { Wait-Tool $sender 'ntttcp-sender' ($Seconds + 60) } finally { Stop-Tool $sender; Add-CpuTime $sender -Sender }
        Wait-Tool $receiver 'ntttcp-receiver' 30
    } finally { Stop-Tool $receiver; Add-CpuTime $receiver }
    return Read-NtttcpRate (Get-Content -Raw -LiteralPath $xml)
}

function Measure-Row([string]$Name) {
    $script:cpuSender = 0.0
    $script:cpuReceiver = 0.0
    if ($null -ne $Measure) { return [double](& $Measure $Name) }
    switch ($Name) {
        'iperf3'      { return Measure-Iperf3 }
        'ntttcp'      { return Measure-Ntttcp @() }
        'ntttcp -a 2' { return Measure-Ntttcp @('-a', '2') }
        default       { return Measure-Iperf3 $also[$Name] }
    }
}

function Get-Median([double[]]$Values) {
    $sorted = @($Values | Sort-Object)
    $n = $sorted.Count
    if ($n % 2) { return $sorted[($n - 1) / 2] }
    return ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2
}

# The processor of this computer, which decides most of what loopback reaches.
function Get-Processor {
    try {
        $cpu = @(Get-CimInstance Win32_Processor)[0]
        $system = Get-CimInstance Win32_ComputerSystem
        return "$($cpu.Name.Trim()), $($system.NumberOfLogicalProcessors) logical processors on " +
            "$(@(Get-CimInstance Win32_Processor | Measure-Object NumberOfCores -Sum).Sum) cores, " +
            "$([Environment]::OSVersion.Version)"
    } catch { return "unknown processor, $([Environment]::ProcessorCount) logical processors" }
}

function Format-Gbit([double]$BitsPerSecond) {
    return ($BitsPerSecond / 1e9).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
}

if ($FunctionsOnly) { return }

New-Item -ItemType Directory -Force $work | Out-Null
$rates = @{}
$cores = @{}        # processors kept busy by the sender: processor time by test time
$coresReceiver = @{}
foreach ($name in $rows.Keys) {
    $rates[$name] = [Collections.Generic.List[double]]::new()
    $cores[$name] = [Collections.Generic.List[double]]::new()
    $coresReceiver[$name] = [Collections.Generic.List[double]]::new()
}
$failures = [Collections.Generic.List[string]]::new()
try {
    foreach ($round in 1..$Rounds) {
        foreach ($name in $rows.Keys) {
            try {
                $rate = Measure-Row $name
                $rates[$name].Add($rate)
                $cores[$name].Add($script:cpuSender / $Seconds)
                $coresReceiver[$name].Add($script:cpuReceiver / $Seconds)
                Write-Host "round ${round}: $name $(Format-Gbit $rate) Gbit/s"
            } catch {
                $failures.Add("round ${round}: ${name}: $($_.Exception.Message)")
                Write-Host "round ${round}: $name FAILED: $($_.Exception.Message)"
            }
        }
    }
} finally {
    Remove-Item -Recurse -Force -ErrorAction Ignore $work
}

$medians = @{}
foreach ($name in $rows.Keys) {
    if ($rates[$name].Count -gt 0) { $medians[$name] = Get-Median $rates[$name].ToArray() }
}
$lines = @(
    '## iperf3 and ntttcp on loopback'
    ''
    "One TCP stream, blocks of 128 KB, $Seconds s each, in turns. Gbit/s as the receiver counted. Processors busy is the processor time of the sender + that of the receiver, by the test time: the end near 1.0 limits the rate."
    ''
    "Processor: $(Get-Processor)"
    ''
    '| Program | Options | Each round | Median | Of ntttcp | Processors busy |'
    '|---|---|---|---|---|---|'
)
foreach ($name in $rows.Keys) {
    $each = (($rates[$name] | ForEach-Object { Format-Gbit $_ }) -join ', ')
    $median = if ($medians.ContainsKey($name)) { Format-Gbit $medians[$name] } else { 'failed' }
    $share = if ($medians.ContainsKey($name) -and $medians.ContainsKey('ntttcp') -and $medians['ntttcp'] -gt 0) {
        '{0:0} %' -f (100 * $medians[$name] / $medians['ntttcp'])
    } else { '' }
    $busy = if ($cores[$name].Count -gt 0) {
        (Get-Median $cores[$name].ToArray()).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture) + ' + ' +
            (Get-Median $coresReceiver[$name].ToArray()).ToString('0.0', [Globalization.CultureInfo]::InvariantCulture)
    } else { '' }
    $lines += "| $name | ``$($rows[$name] -replace '\|', '\|')`` | $each | $median | $share | $busy |"
}
if ($failures.Count -gt 0) {
    $lines += ''
    $lines += 'Runs that failed:'
    $lines += ''
    $lines += $failures | ForEach-Object { "- $(($_ -replace '\r\n|\r|\n', ' ') -replace '\|', '\|')" }
}
Write-Summary $lines
$lines | ForEach-Object { Write-Host $_ }
if ($failures.Count -gt 0) { exit 1 }
exit 0
