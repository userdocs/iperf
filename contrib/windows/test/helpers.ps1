# Sourced by test.ps1: what its cases share. Each case runs in a process of its
# own, so these variables belong to one case:
#   $dir     its folder, which starts empty
#   $exe     the iperf3.exe to test; $oldClient the one for several UDP streams
#   $port    the port of the server that was started last, and $server that program
#   $code    the exit code of the last client
#   $result  the last client's JSON, or $null

function Fail([string]$Why) { throw [Iperf3Test.FailException]::new($Why) }
function Skip([string]$Why) { throw [Iperf3Test.SkipException]::new($Why) }

# Why the block fails, or '' if it does not: for what must fail.
function Get-Failure([scriptblock]$Block) {
    try { $null = & $Block; '' }
    catch [Iperf3Test.FailException] { $_.Exception.Message }
}

# Note what the case does now, with the time. test.ps1 shows the end of these notes
# for a case that failed or did not end.
function Step([string]$What) {
    [IO.File]::AppendAllText("$dir\steps", "$([datetime]::Now.ToString('HH:mm:ss.fff')) $What`n")
}

# Lines for the log of the run that do not fail the case.
function Note([string]$What) { [IO.File]::AppendAllText("$dir\note", "$What`n") }

# ------------------------------------------------------------------ files

# The text of a file, which a program may be writing. '' if there is no such file.
function Read-Text([string]$Path) {
    if (![IO.File]::Exists($Path)) { return '' }
    $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read,
        [IO.FileShare]'ReadWrite, Delete')
    try { [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false)).ReadToEnd() }
    finally { $stream.Dispose() }
}

function Read-Lines([string]$Path) {
    $text = (Read-Text $Path) -replace '\r?\n\z'
    if ($text) { $text -split '\r?\n' }
}

# The lines that match a pattern, in the letter case given
function Find-Lines([string]$Path, [string]$Pattern) { @(Read-Lines $Path) -cmatch $Pattern }
function Measure-Lines([string]$Path, [string]$Pattern) { @(Find-Lines $Path $Pattern).Count }

# The end of a file, for a message
function Get-End([string]$Path, [int]$Count = 3) { (@(Read-Lines $Path) | Select-Object -Last $Count) -join "`n" }

# --------------------------------------------------------------- programs

# Options can be given as one text: '-R -t 1'. Those with a space in them are
# given as a list.
function Split-Options([string[]]$Options) {
    if (!$Options) { return , [string[]]@() }
    if ($Options.Count -eq 1) { $Options = $Options[0] -split ' ' -ne '' }
    , $Options
}

# Start a program and go on. Its errors go to the file of its output unless they
# are given another, and its input is empty.
function Start-Program([string]$File, [string[]]$Arguments, [string]$Output, [string]$ErrorFile,
    [string]$InputFile, [uint32]$Flags = 0) {
    Step "start $([IO.Path]::GetFileName($File)) $Arguments"
    $none = [NullString]::Value
    [Iperf3Test.Program]::Start($File, $Arguments, $PWD.ProviderPath,
        ($Output ? $Output : $none), ($ErrorFile ? $ErrorFile : $none), ($InputFile ? $InputFile : $none),
        $Flags, $null)
}

# What Windows says that a program is doing. It only looks.
function Get-ProgramState([int]$Id) {
    try {
        $process = [Diagnostics.Process]::GetProcessById($Id)
        "process $Id $($process.ProcessName): $($process.TotalProcessorTime.TotalSeconds) s of CPU time"
        foreach ($thread in $process.Threads) {
            $why = $thread.ThreadState -eq 'Wait' ? $thread.WaitReason : ''
            "thread $($thread.Id): $($thread.ThreadState) $why"
        }
        "modules: $($process.Modules.ModuleName -join ' ')"
    }
    catch { "process ${Id}: no state: $($_.Exception.Message)" }
}

# Wait for a program to end and give its exit code. After $Limit seconds, say what
# it is doing, end it and fail.
function Wait-Program($Program, [int]$Limit, [string]$Output) {
    if (!$Program.Wait($Limit * 1000)) {
        $state = (Get-ProgramState $Program.Id) -join "`n"
        $Program.Kill()
        $said = $Output ? (Read-Text $Output) : ''
        $said = $said.Substring([math]::Max(0, $said.Length - 2000))
        Fail "$([IO.Path]::GetFileName($Program.File)) still running after $Limit s`n$state`nit had printed: $said"
    }
    $Program.ExitCode
}

# Run a program to its end and give its exit code. $During runs beside it and gets it
# as its argument.
function Invoke-Program([int]$Limit, [string]$File, [string[]]$Arguments, [string]$Output, [string]$ErrorFile,
    [scriptblock]$During) {
    $program = Start-Program $File $Arguments $Output $ErrorFile
    if ($During) { $null = & $During $program }
    $ended = Wait-Program $program $Limit $Output
    $script:programEnded = $program.Ended
    $script:programRanMs = $program.RanMs
    $program.Dispose()
    Step "it ended with code $ended after $([math]::Round($programRanMs)) ms"
    $ended
}

# ------------------------------------------- what the exe was built with and from

# A program of MSYS2's folder for this processor, such as nm. These are programs of
# Windows, which need no shell of MSYS2. What Zig's linker, LLVM's, makes is for
# LLVM's own tools.
function Get-Tool([string]$Name) {
    foreach ($file in $env:IPERF3_ZIG ? "llvm-$Name" : @($Name, "llvm-$Name")) {
        if ([IO.File]::Exists("$toolFolder\$file.exe")) { return "$toolFolder\$file.exe" }
    }
    Skip "no $Name in $toolFolder; name the folder of MSYS2 with -Msys2Root"
}

# What such a program prints
function Get-ToolOutput([string]$Name, [string[]]$Arguments) {
    $ended = Invoke-Program 60 (Get-Tool $Name) $Arguments "$dir\$Name"
    if ($ended -ne 0) { Fail "$Name $Arguments`: exit code ${ended}: $(Get-End "$dir\$Name")" }
    Read-Lines "$dir\$Name"
}

function Get-Version {
    $ended = Invoke-Program 45 $exe @('--version') "$dir\version"
    if ($ended -ne 0) { Fail "--version: exit code ${ended}: $(Get-End "$dir\version")" }
    Read-Text "$dir\version"
}

function Test-Authentication { (Get-Version).Contains('authentication') }

# ----------------------------------------------------- the server and clients

# Start a server on a free port and wait until it listens. -Log is the --logfile
# among its options.
function Start-Server([string[]]$Options, [string]$File = $exe, [string]$Output = "$dir\server", [string]$Log) {
    $options = Split-Options $Options
    $script:serverLog = $Log ? $Log : $Output
    foreach ($try in 1..5) {
        $script:port = Get-Random -Minimum 20000 -Maximum 45000
        # Or the log of a server started before may be read as this one's.
        if ($Log) { Remove-Item -LiteralPath $Log -ErrorAction Ignore }
        $script:server = Start-Program $File (@('-s', '-p', "$port", '--forceflush') + $options) $Output
        $until = [Environment]::TickCount64 + 15000
        while ([Environment]::TickCount64 -lt $until) {
            if ((Read-Text $serverLog).Contains('Server listening')) { return }
            if ($server.Wait(100)) { break }
        }
        $server.Kill()
    }
    Fail "server did not start: $(Get-End $Output)"
}

function Stop-Server { $server.Kill() }

# The server must end by itself after one test (-1). It waits up to 10 s for its
# client to close the connection.
function Wait-ServerEnd {
    if (!$server.Wait(30000)) {
        $server.Kill()
        Fail 'server still running after the test'
    }
    if ($server.ExitCode -ne 0) { Fail "server exit code $($server.ExitCode): $(Get-End $serverLog)" }
}

# Wait until the file has text that matches, the program has ended or the limit in
# seconds is over. What came is for the caller to look at.
function Wait-Text([int]$Limit, [string]$Pattern, [string]$Path, $Program) {
    $until = [Environment]::TickCount64 + $Limit * 1000
    while ((Read-Text $Path) -cnotmatch $Pattern -and [Environment]::TickCount64 -lt $until) {
        if ($Program.Wait(100)) { break }
    }
}

# Wait until the server's log has this many lines that match. The server flushes its
# log with each report, not with each line.
function Wait-ServerLines([int]$Count, [string]$Pattern) {
    $until = [Environment]::TickCount64 + 30000
    while ((Measure-Lines $serverLog $Pattern) -lt $Count) {
        if ([Environment]::TickCount64 -ge $until) {
            Fail "the server's log has no $Count lines with '$Pattern': $(Get-End $serverLog)"
        }
        Start-Sleep -Milliseconds 50
    }
}

# How often the server has said that it listens. Count before a test; then
# Wait-ServerIdle COUNT waits until it has finished that test.
function Get-Listens { Measure-Lines $serverLog 'Server listening' }
function Wait-ServerIdle([int]$Before) { Wait-ServerLines ($Before + 1) 'Server listening' }

# The limit that a case gives a client only has to end a hang, and the start of the
# program alone can take 15 s on a busy computer.
function Get-HangLimit([int]$Limit) { [math]::Max($Limit, 45) }

# Run a client with JSON output: sets $code and $result.
function Invoke-Client([int]$Limit, [string[]]$Options, [scriptblock]$During) {
    $script:result = $null
    $arguments = @('-c', '127.0.0.1', '-p', "$port", '-J') + (Split-Options $Options)
    $script:code = Invoke-Program (Get-HangLimit $Limit) $exe $arguments "$dir\json" "$dir\error" $During
    # A client that fails early may have written no JSON.
    try { $script:result = Read-Text "$dir\json" | ConvertFrom-Json } catch { Step "no JSON: $($_.Exception.Message)" }
}

# What the last client says went wrong
function Get-ClientError { "exit code ${code}: $($result.error) $(Get-End "$dir\error")" }

function Assert-Client([string]$What) { if ($code -ne 0) { Fail "${What}: $(Get-ClientError)" } }

# One test on the running server that must work
function Invoke-GoodClient([int]$Limit, [string[]]$Options) {
    Invoke-Client $Limit $Options
    Assert-Client "'$Options'"
}

# Run a client with text output in Mbit/s: sets $code. -File is another iperf3.
function Invoke-TextClient([int]$Limit, [string[]]$Options, [string]$File = $exe, [scriptblock]$During) {
    $arguments = @('-c', '127.0.0.1', '-p', "$port", '-f', 'm') + (Split-Options $Options)
    $script:code = Invoke-Program (Get-HangLimit $Limit) $File $arguments "$dir\out" -During $During
}

# One test with a server of its own, that must work and move data
function Invoke-Simple([int]$Limit, [string[]]$Options) {
    Start-Server '-1'
    Invoke-GoodClient $Limit $Options
    Assert-Received
    Wait-ServerEnd
}

# -------------------------------------------------- what the JSON must say

# The first value with this name anywhere in the client's JSON, as written there
function Get-First([string]$Name) {
    if ((Read-Text "$dir\json") -cmatch "`"$Name`":\s*(`"[^`"]*`"|[^,\s}]+)") { $Matches[1].Trim('"') }
}

function Assert-Received([string]$Section = 'sum_received') {
    if (!($result.end.$Section.bytes -gt 0)) { Fail "no bytes in $Section" }
}

# How long the test itself took
function Get-TestMs([string]$Section = 'sum_received') {
    $seconds = $result.end.$Section.seconds
    if ($null -eq $seconds) { Fail "no time in $Section" }
    $seconds * 1000
}

# What the last test moved each way, for the message of a failure: a sender that
# never ran and data lost on its way look the same without it.
function Get-Sums {
    $end = $result.end
    "sum_sent $($end.sum_sent.bytes) bytes in $($end.sum_sent.seconds) s, " +
    "sum_received $($end.sum_received.bytes) in $($end.sum_received.seconds) s; " +
    "the other way: sent $($end.sum_sent_bidir_reverse.bytes), received $($end.sum_received_bidir_reverse.bytes)"
}

# Many busy streams must not keep the main thread from ending the test.
function Assert-OnTime([int]$Seconds, [int]$Limit) {
    $ms = Get-TestMs
    if ($ms -lt $Seconds * 900 -or $ms -gt $Limit * 1000) { Fail "a $Seconds s test took $ms ms" }
}

# At least half of the 50 Mbit/s that the UDP cases ask for, no more than a tenth
# above it sent, and believable figures for jitter and loss
function Assert-MostArrived {
    $sent = $result.end.sum_sent
    $got = $result.end.sum_received
    if (!($got.bits_per_second -ge 25e6)) { Fail "asked for 50 Mbit/s, received $($got.bits_per_second) bit/s" }
    if (!($sent.bits_per_second -le 55e6)) { Fail "asked for 50 Mbit/s, sent $($sent.bits_per_second) bit/s" }
    # jitter_ms is in milliseconds, and no two datagrams take quite as long. Its
    # bound only catches a gross error of unit: loopback shows 0.005 to 0.016 ms, and
    # a bound that is safe on a busy computer cannot be tight. The loss is a share of
    # the datagrams sent, a few of which the receiver may not have counted.
    $share = $sent.packets -gt 0 ? $got.lost_percent - 100 * $got.lost_packets / $sent.packets : 1
    if (!($got.jitter_ms -gt 0 -and $got.jitter_ms -lt 100 -and $got.lost_percent -lt 50 -and
            [math]::Abs($share) -lt 0.1)) {
        Fail "jitter $($got.jitter_ms) ms, lost $($got.lost_packets) of $($sent.packets), $($got.lost_percent) %"
    }
}

# The client of the last test was told to receive, and did.
function Assert-Reversed {
    $reverse, $sender = (Get-First reverse), (Get-First sender)
    if ("$reverse $sender" -cne '1 false') { Fail "-R: reverse is $reverse, the client's stream sends: $sender" }
}

# --------------------------------------------------- what the text must say

# The lines of the client's report for each stream that end with "sender" or
# "receiver": Amount, Rate in Mbit/s, and Way, which --bidir labels
function Get-StreamReports([string]$End) {
    foreach ($line in Find-Lines "$dir\out" "^\[ *\d+\].* sec .* $End *$") {
        if ($line -cmatch ' sec +([\d.]+) +\S+ +([\d.]+) ') {
            [pscustomobject]@{
                Amount = [double]$Matches[1]
                Rate   = [double]$Matches[2]
                Way    = $line.Contains('[RX-') ? 'RX' : 'TX'
                Line   = $line
            }
        }
    }
}

# How many streams the client's report shows as received
function Measure-ReceivedStreams { @(Get-StreamReports receiver | Where-Object Amount -GT 0).Count }

# One UDP test on the running server. Every stream, counting both directions, must
# receive data in order, over the server's own port, at least half of the rate asked
# for with -b 20M, and be sent no more than a tenth above it.
function Invoke-UdpTest([int]$Streams, [string]$Options, [scriptblock]$During, [string]$File = $oldClient) {
    $from = @(Read-Lines $serverLog).Count
    $idle = Get-Listens
    Invoke-TextClient 20 "-u -b 20M $Options" -File $File -During $During
    if ($code -ne 0) { Fail "'$Options': exit code ${code}: $(Find-Lines "$dir\out" 'error' | Select-Object -First 3)" }
    Wait-ServerIdle $idle
    $got = Measure-ReceivedStreams
    if ($got -ne $Streams) { Fail "'$Options': $got of $Streams streams received data" }
    # The rate is summed for each direction.
    foreach ($way in Get-StreamReports receiver | Group-Object Way) {
        $rate = ($way.Group | Measure-Object Rate -Sum).Sum
        if ($rate -lt 10 * $way.Count) { Fail "'$Options': received $rate of $(20 * $way.Count) Mbit/s" }
    }
    foreach ($way in Get-StreamReports sender | Group-Object Way) {
        $rate = ($way.Group | Measure-Object Rate -Sum).Sum
        if ($rate -gt 22 * $way.Count) { Fail "'$Options': sent $rate of $(20 * $way.Count) Mbit/s" }
    }
    $log = @(Read-Lines $serverLog | Select-Object -Skip $from)
    $late = @(@(Read-Lines "$dir\out") + $log) -cmatch 'out-of-order'
    if ($late) { Fail "'$Options': $($late[0])" }
    $connected = @($log -cmatch ' connected to ').Count
    if ($connected -ne $Streams) { Fail "'$Options': the server set up $connected streams, not $Streams" }
    $connected = @($log -cmatch " port $port connected to ").Count
    if ($connected -ne $Streams) { Fail "'$Options': $connected of $Streams streams use port $port" }
}

# ------------------------------------------- clients that speak for themselves

# A real client cannot be stopped between two of its streams, so these speak just
# enough of the protocol. The states that a server sends are PARAM_EXCHANGE 9,
# CREATE_STREAMS 10, TEST_START 1 and TEST_RUNNING 2.

# The cookie that begins each connection of a test: 36 characters and a 0
function Get-Cookie([string]$Name) { , [Text.Encoding]::ASCII.GetBytes($Name.PadRight(36) + "`0") }

# A TCP connection to the server
function Connect-Tcp([int]$To = $port) {
    $socket = [Net.Sockets.Socket]::new([Net.Sockets.AddressFamily]::InterNetwork,
        [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Tcp)
    $socket.NoDelay = $true
    try { $socket.Connect([Net.IPAddress]::Loopback, $To) }
    catch { $socket.Dispose(); throw }
    $socket
}

# A UDP socket that sends to the server
function Connect-Udp {
    $socket = [Net.Sockets.Socket]::new([Net.Sockets.AddressFamily]::InterNetwork,
        [Net.Sockets.SocketType]::Dgram, [Net.Sockets.ProtocolType]::Udp)
    $socket.Connect([Net.IPAddress]::Loopback, $port)
    $socket
}

# Close connections as the end of a program does: without a goodbye.
function Close-Abruptly($Sockets) { foreach ($socket in $Sockets) { $socket.Close(0) } }

# The next byte as a number, or nothing if none comes in time or the other side ended
function Read-Byte($Socket, [int]$Milliseconds = 10000) {
    $Socket.ReceiveTimeout = $Milliseconds
    $buffer = [byte[]]::new(1)
    try { if ($Socket.Receive($buffer) -eq 1) { [int]$buffer[0] } }
    catch [Net.Sockets.SocketException] { Step "no byte: $($_.Exception.Message)" }
}

# True if a datagram comes back in time
function Read-Datagram($Socket, [int]$Milliseconds = 10000) {
    $Socket.ReceiveTimeout = $Milliseconds
    $buffer = [byte[]]::new(65536)
    try { $Socket.Receive($buffer) -gt 0 }
    catch [Net.Sockets.SocketException] { $false }
}

# A text as the protocol sends it: its length in four bytes, then the text
function Get-Message([string]$Text) {
    $bytes = [Text.Encoding]::UTF8.GetBytes($Text)
    $length = [BitConverter]::GetBytes([Net.IPAddress]::HostToNetworkOrder([int]$bytes.Length))
    , [byte[]]($length + $bytes)
}

# Connect and send these parameters, as a client does. Gives the connection and the
# two states that the server sent.
function Connect-Client([string]$Parameters, [string]$Name = 'half-a-client') {
    Step "ask the server: $Parameters"
    # A server that writes JSON does not say when it listens: try until it does.
    $until = [Environment]::TickCount64 + 45000
    while ($true) {
        try { $control = Connect-Tcp; break }
        catch {
            if ([Environment]::TickCount64 -ge $until) { Fail "cannot connect: $($_.Exception.Message)" }
            Start-Sleep -Milliseconds 100
        }
    }
    $null = $control.Send((Get-Cookie $Name))
    $states = @(Read-Byte $control)
    $null = $control.Send((Get-Message $Parameters))
    $states += Read-Byte $control
    [pscustomobject]@{ Control = $control; Sockets = @($control); States = "$states" }
}

# 20 datagrams of 100 bytes to the server's UDP port, from a sender that has no stream
function Send-Strays([int]$PauseMs = 0) {
    $socket = Connect-Udp
    $datagram = [Text.Encoding]::ASCII.GetBytes(' ' * 100)
    foreach ($i in 1..20) {
        # Windows reports here that an earlier one reached no socket.
        try { $null = $socket.Send($datagram) } catch [Net.Sockets.SocketException] { }
        if ($PauseMs) { Start-Sleep -Milliseconds $PauseMs }
    }
    $socket.Dispose()
}

# A client that asks for $Asked UDP streams and opens $Opened of them, running
# $Before ahead of each. $More is more parameters, such as '"reverse":true,'. With
# all streams open the test starts, which gives two more states.
function Connect-HalfClient([int]$Asked, [int]$Opened, [scriptblock]$Before, [string]$More = '') {
    $half = Connect-Client ('{"udp":true,' + $More + '"time":10,"parallel":' + $Asked +
        ',"len":1000,"bandwidth":1000000}')
    for ($i = 0; $i -lt $Opened; $i++) {
        if ($Before) { $null = & $Before }
        $udp = Connect-Udp
        $half.Sockets += $udp
        $null = $udp.Send([Text.Encoding]::ASCII.GetBytes('6789'))      # UDP_CONNECT_MSG
        if (!(Read-Datagram $udp)) {
            Fail "no reply for stream ${i}: states $($half.States): $(Get-End $serverLog)"
        }
    }
    if ($Opened -eq $Asked) { $half.States += " $(Read-Byte $half.Control) $(Read-Byte $half.Control)" }
    $half
}
