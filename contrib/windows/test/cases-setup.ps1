# Cases of test.ps1: servers whose clients are silent, slow, late or too many, and
# tests that must be exact in time or form.

# A client asks for a test and then says nothing. One that comes meanwhile is told that
# the server is busy, the server does not spin, and others that keep coming do not keep
# the setup going: one is served. The server needs -V, which makes it write that it ends
# a setup.
function Test-SilentSetup([string]$Parameters) {
    # A busy computer can start the second client after the setup has ended. It is then
    # served, or reset while the server waits for the silent client.
    foreach ($try in 1..3) {
        $idle = Get-Listens
        $over = Measure-Lines $serverLog 'Server restart'
        $silent = Connect-Client $Parameters
        if ($silent.States -ne '9 10') { Fail "'$Parameters': the server sent the states $($silent.States)" }
        $second = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '-t', '1') "$dir\second"
        $before = $server.CpuMs
        $clock = [Diagnostics.Stopwatch]::StartNew()
        # What the server had written when that client ended, not later.
        $atEnd = $used = $null
        while ($null -eq $atEnd -or $null -eq $used) {
            if ($null -ne $atEnd) { Start-Sleep -Milliseconds 50 }
            elseif ($second.Wait(50)) { $atEnd = Measure-Lines $serverLog 'Server restart' }
            if ($null -eq $used -and $clock.ElapsedMilliseconds -ge 3000) { $used = $server.CpuMs - $before }
            if ($clock.ElapsedMilliseconds -gt 45000) { $null = Wait-Program $second 0 "$dir\second" }
        }
        if ($used -ge 1500) {
            Fail "'$Parameters': with a second client the server used $used ms of CPU time in 3 s"
        }
        $said = Read-Text "$dir\second"
        if ($said.Contains('server is busy')) { break }
        # While the setup runs, any other answer is a fault.
        if ($atEnd -le $over -or $try -eq 3) {
            Fail "'$Parameters': a second client was not told that the server is busy: $(Get-End "$dir\second")"
        }
        Close-Abruptly $silent.Sockets
        # The server listens again after the setup, and after a test it served.
        Wait-ServerIdle $idle
        if ($said.Contains('iperf Done')) { Wait-ServerIdle ($idle + 1) }
    }
    foreach ($try in 1..15) {
        Invoke-Client 30 '-t 1 -b 10M'
        if ($code -eq 0) { break }
        Start-Sleep 1
    }
    Assert-Client "'$Parameters': the setup did not end"
    Close-Abruptly $silent.Sockets
    Wait-ServerIdle ($idle + 1)
}

# --rcv-timeout ends a test whose client has gone silent, and the server then serves the
# next one.
function case_udp_timeout {
    Start-Server '-B 127.0.0.1 --rcv-timeout 5000'
    $idle = Get-Listens
    $half = Connect-HalfClient 2 2
    Wait-ServerIdle $idle
    Close-Abruptly $half.Sockets
    $idle = Get-Listens
    Invoke-TextClient 15 '-t 1' -File $oldClient
    if ($code -ne 0 -or (Measure-ReceivedStreams) -ne 1) { Fail "TCP: exit code ${code}: $(Get-End "$dir\out")" }
    Wait-ServerIdle $idle
    Invoke-UdpTest 2 '-t 1 -P 2'

    # The same during the setup, while stray datagrams keep arriving.
    $idle = Get-Listens
    $half = Connect-HalfClient 2 1
    $stray = Connect-Udp
    for ($i = 0; $i -lt 20 -and (Get-Listens) -le $idle; $i++) {
        try { $null = $stray.Send([byte[]]::new(100)) } catch [Net.Sockets.SocketException] { }
        Start-Sleep 1
    }
    if ((Get-Listens) -le $idle) { Fail 'the server waited until the datagrams stopped' }
    Close-Abruptly (@($stray) + $half.Sockets)
    Invoke-UdpTest 2 '-t 1 -P 2'
    Stop-Server

    # The same while another client connects.
    Start-Server '-B 127.0.0.1 --rcv-timeout 10000 -V'
    Test-SilentSetup '{"udp":true,"time":10,"parallel":2,"len":1000}'
}

# A caller that comes late in a silent setup, after 5 s of 8, must not give the setup
# another 8 s. $Says is what the caller sends.
function Test-LateCaller([string]$Parameters, [byte[]]$Says) {
    foreach ($try in 1..3) {
        $idle = Get-Listens
        $silent = Connect-Client $Parameters
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Start-Sleep 5
        # A busy computer can make the caller so late that the setup has ended. It would
        # be taken for the next client, or find no server.
        if ($clock.ElapsedMilliseconds -lt 7000) {
            $caller = Connect-Tcp
            if ($Says) { $null = $caller.Send($Says) }
            $called = $clock.ElapsedMilliseconds
            $states = "$($silent.States) $(Read-Byte $silent.Control 30000)"           # SERVER_ERROR
            $ended = $clock.ElapsedMilliseconds
            Close-Abruptly $silent.Control, $caller
            if ($states -ne '9 10 254') { Fail "'$Parameters': the server sent the states $states" }
            Wait-ServerIdle $idle
            if ($called -lt 7000) {
                if ($ended -le 7000 -or $ended -ge 11000) {
                    Fail "'$Parameters': a setup with a limit of 8 s ended after $ended ms"
                }
                return
            }
        }
        else {
            Close-Abruptly $silent.Control
            Wait-ServerIdle $idle
        }
    }
    Fail "'$Parameters': the caller was never in time"
}

# The same for the other kinds of setup, and a slow setup that must not end.
function case_setup_timeout {
    Start-Server '-B 127.0.0.1 --rcv-timeout 10000 -V'
    Test-SilentSetup '{"udp":true,"reverse":true,"time":10,"parallel":2,"len":1000}'
    Test-SilentSetup '{"tcp":true,"time":10,"parallel":2,"len":1000}'
    Test-SilentSetup '{"tcp":true,"reverse":true,"time":10,"parallel":2,"len":1000}'

    # A slow setup is not a stalled one: the wait starts again with each stream. Here it
    # takes longer than --rcv-timeout altogether, with callers that are told that the
    # server is busy.
    $idle = Get-Listens
    $half = Connect-HalfClient 6 6 {
        $caller = Connect-Tcp
        $answer = Read-Byte $caller                                                     # ACCESS_DENIED
        if ($answer -ne 255) { Fail "during a slow setup: a caller was told '$answer', not that the server is busy" }
        $caller.Dispose()
        Start-Sleep 2
    }
    if ($half.States -ne '9 10 1 2') { Fail "a slow setup: the server sent the states $($half.States)" }
    Close-Abruptly $half.Sockets
    Wait-ServerIdle $idle
    Invoke-UdpTest 2 '-t 1 -P 2' -File $exe
    Stop-Server

    # A connection that says nothing, ahead of a client's two streams: the server waits
    # 10 s for its cookie. That the limit passes meanwhile must not end a setup whose
    # streams are there.
    Start-Server '-B 127.0.0.1 --rcv-timeout 3000'
    $idle = Get-Listens
    $client = Connect-Client '{"tcp":true,"time":1,"parallel":2,"len":1000}'
    $silent = Connect-Tcp
    $streams = foreach ($i in 1, 2) {
        $stream = Connect-Tcp
        $null = $stream.Send((Get-Cookie half-a-client))
        $stream
    }
    $states = "$($client.States) $(Read-Byte $client.Control 30000) $(Read-Byte $client.Control)"
    foreach ($socket in @($client.Control, $silent) + $streams) { $socket.Dispose() }
    if ($states -ne '9 10 1 2') { Fail "a silent connection ahead: the server sent the states $states" }
    Wait-ServerIdle $idle
    Stop-Server

    # The limit counts from the last stream, not from the last caller.
    Start-Server '-B 127.0.0.1 --rcv-timeout 8000'
    Test-LateCaller '{"tcp":true,"time":10,"parallel":2,"len":1000}' (Get-Cookie another-client)
    Test-LateCaller '{"udp":true,"reverse":true,"time":10,"parallel":2,"len":1000}'
}

# A second server on the same port must fail, whichever form of address it uses, unless
# the two really are separate.
function case_port_in_use {
    foreach ($first in '', '-4', '-B 127.0.0.1') {
        Start-Server $first
        foreach ($second in '', '-4', '-B 127.0.0.1') {
            $ended = Invoke-Program 45 $exe (@('-s', '-1', '-p', "$port") + (Split-Options $second)) "$dir\second"
            if ($ended -eq 0) { Fail "'$second' after '$first' was accepted" }
            if ((Read-Text "$dir\second") -notmatch 'in use') {
                Fail "'$second' after '$first': unclear error: $(Read-Text "$dir\second")"
            }
        }
        Stop-Server
    }
    Start-Server '-4'
    $other = Start-Program $exe @('-s', '-1', '-p', "$port", '-6', '--forceflush') "$dir\second"
    Wait-Text 45 'Server listening' "$dir\second" $other
    if (!(Read-Text "$dir\second").Contains('Server listening')) {
        Fail "IPv6 server refused beside an IPv4 one: $(Read-Text "$dir\second")"
    }
}

# A client that comes during a test must be told that the server is busy.
function case_busy {
    Start-Server
    $first = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '-t', '90') "$dir\first"
    Wait-Text 45 'Accepted connection' $serverLog $server
    Start-Sleep 1
    foreach ($i in 1..5) {
        Invoke-Client 30 '-t 1'
        if ($code -eq 0) { Fail 'a second test ran at the same time' }
        if ("$($result.error)" -cnotmatch 'server is busy') { Fail "attempt $i, unclear error: $(Get-ClientError)" }
    }
    if ($first.HasExited) { Fail "the first test stopped: $(Get-End "$dir\first")" }
}

# A client that comes while a test's results are exchanged is told that the server is
# busy, and its socket gets the number of a stream socket just closed. The server must not
# close that number again: the caller would be reset, and what sends it the answer could
# go on to close a socket of the next test. The test before it is one stream by hand, to
# place the caller. Each round takes about a second and a half, and without that fix the
# caller is reset within a few.
function case_busy_at_end {
    $results = '{"cpu_util_total":0,"cpu_util_user":0,"cpu_util_system":0,"sender_has_retransmits":0,' +
        '"streams":[{"id":1,"bytes":0,"retransmits":0,"jitter":0,"errors":0,"packets":0,"start_time":0,"end_time":1}]}'
    Start-Server
    foreach ($round in 1..10) {
        $idle = Get-Listens
        $client = Connect-Client '{"tcp":true,"time":10,"parallel":1,"len":1000}'
        $stream = Connect-Tcp
        $null = $stream.Send((Get-Cookie half-a-client))
        $states = "$($client.States) $(Read-Byte $client.Control) $(Read-Byte $client.Control)"
        $null = $client.Control.Send([byte[]]@(4))                                      # TEST_END
        $states += " $(Read-Byte $client.Control)"                                      # EXCHANGE_RESULTS
        if ($states -ne '9 10 1 2 13') { Fail "round ${round}: the server sent the states $states" }
        $caller = Connect-Tcp
        $null = $caller.Send((Get-Cookie another-client))
        # The results and IPERF_DONE together: the server then takes the caller and ends
        # the test in the same breath.
        $null = $client.Control.Send([byte[]]((Get-Message $results) + [byte]16))
        # The server's results, a text without control characters, then DISPLAY_RESULTS.
        # Their length comes first, in four bytes.
        foreach ($i in 1..4) { $null = Read-Byte $client.Control }
        do { $byte = Read-Byte $client.Control } until ($null -eq $byte -or $byte -eq 14)
        if ($null -eq $byte) { Fail "round ${round}: no results from the server" }
        $client.Control.Dispose()
        $stream.Dispose()
        # The next test, as soon as the server listens again: what sends the answer gives up
        # after half a second. Between two tests the server closes the socket it listens on,
        # which resets a client that is waiting there.
        Wait-ServerLines ($idle + 1) 'Server listening'
        Invoke-Client 30 '-t 1 -P 4'
        Assert-Client "round ${round}: the next test"
        $answer = Read-Byte $caller                                                     # ACCESS_DENIED
        if ($answer -ne 255) { Fail "round ${round}: the caller was told '$answer', not that the server is busy" }
        $caller.Dispose()
        # Two tests have ended. Until the server listens again, the next round would be
        # told that it is busy, or be reset.
        Wait-ServerLines ($idle + 2) 'Server listening'
    }
}

# Windows' default of 64 KB is too small for fast UDP, so a receiver asks for 4 MB. A
# sender keeps the default, and -w sets both ends.
function case_udp_buffer {
    Start-Server '--debug=1'
    Invoke-GoodClient 15 '-u -b 10M -t 1'
    $size = [long](Get-First rcvbuf_actual)
    if ($size -le 0 -or $size -ge 4MB) { Fail "a sending client has a receive buffer of $size" }
    if (!(Measure-Lines $serverLog 'RCVBUF is 4194304')) {
        Fail "receiving server: $(Find-Lines $serverLog RCVBUF | Select-Object -First 1)"
    }
    Invoke-GoodClient 15 '-u -b 10M -t 1 -R'
    if ((Get-First rcvbuf_actual) -ne '4194304') {
        Fail "a receiving client has a receive buffer of $(Get-First rcvbuf_actual)"
    }
    $seen = 0
    foreach ($options in '', '-R') {
        Invoke-GoodClient 15 "-u -b 10M -t 1 -w 256K $options"
        if ((Get-First rcvbuf_actual) -ne '262144') {
            Fail "-w 256K ${options}: receive buffer of $(Get-First rcvbuf_actual)"
        }
        $said = Measure-Lines $serverLog 'RCVBUF is 262144'
        if ($said -le $seen) {
            Fail "-w 256K $options, the server: $(Find-Lines $serverLog RCVBUF | Select-Object -Last 1)"
        }
        $seen = $said
    }
    # The socket that several streams share gets the same sizes, once. A new server, so
    # that no earlier test is still being written to its log.
    Stop-Server
    Start-Server '-B 127.0.0.1 --debug=1'
    foreach ($test in @('', 4194304), @('-w 256K', 262144)) {
        $options, $size = $test
        $seen = Measure-Lines $serverLog 'RCVBUF is'
        $idle = Get-Listens
        Invoke-GoodClient 15 "-u -b 10M -t 1 -P 2 $options"
        Wait-ServerIdle $idle
        $said = @(Find-Lines $serverLog 'RCVBUF is' | Select-Object -Skip $seen)
        if ($said.Count -ne 1 -or !$said[0].Contains("is $size,")) {
            Fail "-P 2 $options, the shared socket: $($said -join '; ')"
        }
    }
}

# In the client's JSON, the sender counted a datagram for every $Size bytes, none arrived
# out of order, and most arrived.
function Assert-WholeDatagrams([int]$Size, [string]$What) {
    $sent = $result.end.sum_sent
    if (!($sent.packets -gt 0) -or $sent.packets * $Size -ne $sent.bytes) {
        Fail "${What}: $($sent.packets) datagrams for $($sent.bytes) bytes"
    }
    $lost = $result.end.sum_received.lost_packets
    if ($null -eq $lost -or $lost * 2 -ge $sent.packets) {
        Fail "${What}: $lost of $($sent.packets) datagrams lost"
    }
    if ((Read-Text "$dir\json") -cmatch '"out_of_order":\s*[1-9]') { Fail "${What}: datagrams out of order" }
}

# --gsro hands Windows many datagrams in one write. Then a client without it, on the same
# server, sends single datagrams again.
function case_gsro {
    Start-Server '-B 127.0.0.1'
    foreach ($options in '', '-R', '-P 4', '-P 4 -R') {
        $idle = Get-Listens
        Invoke-GoodClient 30 "-u --gsro -l 1448 -b 1G -t 2 $options"
        if (Measure-Lines "$dir\error" 'not supported|sending without it|Windows refused') {
            Fail "--gsro ${options}: $(Read-Text "$dir\error")"
        }
        if ((Get-First gso) -ne '1') { Fail "--gsro ${options}: the option is off" }
        Assert-WholeDatagrams 1448 "--gsro $options"
        Wait-ServerIdle $idle
    }
    foreach ($options in '', '-R', '-P 4 -R') {
        $idle = Get-Listens
        Invoke-GoodClient 30 "-u -l 4000 -b 50M -t 1 $options"
        if ((Get-First gso) -ne '0') { Fail "without --gsro ${options}: the option is on" }
        Assert-WholeDatagrams 4000 "without --gsro $options"
        Wait-ServerIdle $idle
    }
    $refused = @(Find-Lines $serverLog 'sending without it|Windows refused')
    if ($refused) { Fail "server: $($refused[0])" }
}

# The end of a test must not wait for a paced sender to finish its sleep. A busy computer
# can be late as well, so one good try out of three is enough.
function case_ends_on_time {
    Start-Server
    foreach ($try in 1..3) {
        Invoke-GoodClient 15 '-b 5M -t 1'
        $ms = Get-TestMs
        if ($ms -ge 900 -and $ms -le 1020) { return }
        Start-Sleep 1
    }
    Fail "the server says that a 1 s test took $ms ms"
}

# Intervals need a timer finer than the 15.6 ms of Windows.
function case_intervals {
    Start-Server
    foreach ($try in 1..3) {
        Invoke-GoodClient 15 '-t 2 -i 0.1'
        # How far each interval is from 100 ms.
        $off = @($result.intervals | ForEach-Object { [math]::Abs($_.sum.seconds * 1000 - 100) } | Sort-Object)
        $median = $off ? $off[[math]::Floor(($off.Count - 1) / 2)] : 'unknown'
        if ($off.Count -ge 18 -and $median -le 3) { return }
        Start-Sleep 1
    }
    Fail "$($off.Count) intervals, typically $median ms away from 100 ms"
}
