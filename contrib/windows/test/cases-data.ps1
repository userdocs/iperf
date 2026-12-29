# Cases of test.ps1: that data arrives, as much as was asked for and on time.

function case_tcp { Invoke-Simple 15 '-t 2' }
function case_tcp6 { Invoke-Simple 15 '-6 -c ::1 -t 2' }
function case_tcp_reverse { Invoke-Simple 15 '-R -t 2'; Assert-Reversed }
function case_tcp_bidir { Invoke-Simple 15 '--bidir -t 2'; Assert-Received sum_received_bidir_reverse }
function case_tcp_options {
    Invoke-Simple 15 '-N -w 256K -t 2'
    $sizes = "$(Get-First sndbuf_actual) $(Get-First rcvbuf_actual)"
    if ($sizes -ne '262144 262144') { Fail "-w 256K: send and receive buffers of $sizes" }
}
function case_udp { Invoke-Simple 15 '-u -b 50M -t 2'; Assert-MostArrived }
function case_udp6 { Invoke-Simple 15 '-6 -c ::1 -u -b 50M -t 2'; Assert-MostArrived }
function case_udp_reverse { Invoke-Simple 15 '-u -R -b 50M -t 2'; Assert-Reversed; Assert-MostArrived }
function case_slow_rate { Invoke-Simple 15 '-b 1K -t 2' }
function case_blocks { Invoke-Simple 30 '-k 100' }
function case_snd_timeout { Invoke-Simple 15 '--snd-timeout 5000 -t 1' }

# The sender reports what Windows knows about its connections, also to a client that
# receives.
function case_tcp_stats {
    Start-Server
    Invoke-GoodClient 15 '-t 2'
    $json = Read-Text "$dir\json"
    foreach ($key in 'retransmits', 'snd_cwnd', 'snd_wnd', 'rtt', 'pmtu', 'max_rtt', 'min_rtt', 'mean_rtt') {
        if (!$json.Contains("`"$key`":")) { Fail "no `"$key`" in the JSON" }
    }
    if ("$($result.end.sum_sent.retransmits)" -notmatch '^\d+$') { Fail 'no retransmit total' }
    if ($json -cmatch '"(rtt|snd_cwnd|pmtu)":\s*-') { Fail 'negative rtt, snd_cwnd or pmtu' }

    foreach ($options in '-R -t 1', '-O 1 -t 1') {
        Invoke-GoodClient 15 $options
        if ("$($result.end.sum_sent.retransmits)" -notmatch '^\d+$') { Fail "'$options': no retransmit total" }
    }

    Invoke-TextClient 15 '-t 1'
    if ($code -ne 0) { Fail "text output: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\out" 'Retr.*Cwnd')) { Fail 'no Retr and Cwnd heading' }
}

# -C sets the algorithm at both ends, and only for that test.
function case_congestion {
    Start-Server '-B 127.0.0.1'
    # -N makes the server open a new listener for the streams.
    foreach ($options in '', '-R', '-N', '--bidir', '-P 2') {
        Invoke-GoodClient 15 "-t 1 $options"
        $usual = Get-First receiver_tcp_congestion
        $sender = Get-First sender_tcp_congestion
        if (!$sender -or !$usual -or $usual -eq 'reno') { Fail "'$options': algorithms '$sender' and '$usual'" }
        foreach ($next in @("-C reno $options", 'reno reno'), @($options, "$usual $usual")) {
            Invoke-GoodClient 15 "-t 1 $($next[0])"
            $both = "$(Get-First sender_tcp_congestion) $(Get-First receiver_tcp_congestion)"
            if ($both -cne $next[1]) { Fail "'$($next[0])' after the one before: '$both', not '$($next[1])'" }
        }
    }

    Invoke-TextClient 15 '-t 1 -C newreno --debug'
    if ($code -ne 0) { Fail "-C newreno: $(Get-End "$dir\out")" }
    if ((Read-Text "$dir\out") -cnotmatch '(?ms)^send_parameters:((?!^\}).)*"congestion":\s*"reno"') {
        Fail "newreno was not sent as reno: $(Find-Lines "$dir\out" '"congestion')"
    }

    $idle = Get-Listens
    Invoke-Client 15 '-t 1 -C nonsense'
    if ($code -eq 0 -or $result.error -cnotmatch 'congestion') { Fail "-C nonsense: $(Get-ClientError)" }
    Wait-ServerIdle $idle
    Invoke-GoodClient 15 '-t 1'

    # The Windows client stops at a name it does not know, so speak enough of the
    # protocol to send one to the server, which warns once and starts the test.
    $from = @(Read-Lines $serverLog).Count
    $idle = Get-Listens
    $client = Connect-Client -Name unknown-congestion `
        '{"tcp":true,"time":10,"parallel":1,"len":1000,"congestion":"nonsense"}'
    $data = Connect-Tcp
    $null = $data.Send((Get-Cookie unknown-congestion))
    $states = "$($client.States) $(Read-Byte $client.Control) $(Read-Byte $client.Control)"
    Close-Abruptly $data, $client.Control
    if ($states -ne '9 10 1 2') { Fail "unknown name: the server sent '$states': $(Get-End $serverLog)" }
    Wait-ServerIdle $idle
    $warnings = @(@(Read-Lines $serverLog | Select-Object -Skip $from) -cmatch 'warning: TCP congestion').Count
    if ($warnings -ne 1) { Fail "unknown name: $warnings warnings, not 1" }
    Invoke-GoodClient 15 '-t 1'
}

# -A n,m binds the client to CPU n and, for that test, the server to CPU m. After the
# test iperf3 gives the server all CPUs again (iperf_clearaffinity()), not the mask it
# was started with, so it may use every CPU it could use before, and more if it was
# started on fewer.
function case_affinity {
    $cpu = [Environment]::ProcessorCount -gt 1 ? 1 : 0
    Start-Server '-B 127.0.0.1'
    $usual = $server.Affinity
    $idle = Get-Listens
    # The rate does not matter to the masks, so leave the CPUs to the other cases.
    $client = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '-A', "$cpu,0", '-t', '5', '-b', '10M',
        '--forceflush') "$dir\out"
    Wait-Text 45 ' sec ' "$dir\out" $client
    $masks = "$($client.Affinity) $($server.Affinity)"
    $early = !$client.HasExited
    if ((Wait-Program $client 45 "$dir\out") -ne 0) { Fail "-A $cpu,0: $(Get-End "$dir\out")" }
    Wait-ServerIdle $idle
    if (!$early) { Fail 'the client had ended before its CPU mask was read' }
    if ($masks -ne "$(1 -shl $cpu) 1") { Fail "-A $cpu,0: the client and server run on CPU masks '$masks'" }
    $after = $server.Affinity
    if (($after -band $usual) -ne $usual) {
        Fail "after the test the server's CPU mask is $after, which lacks CPUs of $usual"
    }
    Invoke-TextClient 15 '-A 999'
    if ($code -ne 1 -or (Read-Text "$dir\out") -notmatch 'affinity: invalid argument') {
        Fail "CPU 999: exit code ${code}: $(Read-Text "$dir\out")"
    }
}

function case_bytes {
    Invoke-Simple 30 '-n 5M'
    if ($result.end.sum_sent.bytes -lt 5MB) { Fail "sent fewer than 5 MiB: $(Get-Sums)" }
    # The server does not count the data still on the way when the test ends.
    if ($result.end.sum_received.bytes -lt 5MB - 128KB) {
        Fail "the server received more than one block less than 5 MiB: $(Get-Sums)"
    }
}

# A test limited by -n or -k ends when the amount is there, also without interval
# reports, and reports how long that took, not the time until the next report. Every
# test here needs less than 0.6 s.
function case_limit_ends {
    Start-Server '-B 127.0.0.1'
    $udp = '-u -b 100M -l 1000'
    $tests = [ordered]@{
        '-n 5M' = 5MB; '-k 40' = 40 * 128KB; '-n 5M -R' = 5MB; '-k 40 -R' = 40 * 128KB
        '-n 5M --bidir' = 5MB; '-n 5M -O 1' = 5MB; '-k 2 -b 8M' = 2 * 128KB
        "$udp -n 1M" = 1MB; "$udp -k 1000" = 1000000; "$udp -n 1M -R" = 1MB; "$udp -k 1000 -R" = 1000000
    }
    foreach ($test in $tests.GetEnumerator()) {
        foreach ($interval in '-i 5', '-i 0') {
            $options = "$($test.Key) $interval"
            Invoke-GoodClient 15 $options
            $end = $result.end
            # With -O the server's omitted part can end after the client's, and then it
            # omits what this short test sent.
            if ($options -cnotmatch '-O') {
                if (!($end.sum_received.bytes -gt 0)) { Fail "'$options': nothing was received ($(Get-Sums))" }
                # The client's own side must have got to the amount; with --bidir
                # either direction ends the test.
                $bytes = $options -cmatch '-R' ? $end.sum_received.bytes : $end.sum_sent.bytes
                if ($options -cmatch '--bidir') {
                    $bytes = [math]::Max($bytes, $end.sum_received_bidir_reverse.bytes)
                }
                if ($bytes -lt $test.Value) {
                    Fail "'$options': ended after $bytes of $($test.Value) bytes ($(Get-Sums))"
                }
            }
            foreach ($side in 'sum_sent', 'sum_received') {
                $ms = Get-TestMs $side
                if ($ms -ge 900) { Fail "'$options': $side took $ms ms" }
            }
        }
    }
}

function case_tcp_128 {
    Invoke-Simple 40 '-P 128 -t 3'
    $sockets = [regex]::Matches((Read-Text "$dir\json"), '"socket":\s*(\d+)') | ForEach-Object { $_.Groups[1].Value }
    $count = @($sockets | Sort-Object -Unique).Count
    if ($count -ne 128) { Fail "expected 128 streams, saw $count" }
    Assert-OnTime 3 6
}

# Only the time: with both ends on one computer, hundreds of busy threads share the
# CPUs, and Windows can leave one direction waiting for seconds.
function case_bidir_64 {
    Invoke-Simple 40 '-P 64 --bidir -t 3'
    Assert-OnTime 3 6
}

# Many paced streams must all stop when the amount has been sent. They would otherwise
# go on sending while they are stopped one by one.
function case_bytes_paced {
    Invoke-Simple 30 '-P 64 -b 2M -n 40M'
    $sent = $result.end.sum_sent.bytes
    $got = $result.end.sum_received.bytes
    # Each half second sends 8 MiB. Stopped one by one, they send 65 MiB or more.
    if ($sent -lt 40MB -or $sent -gt 60000000) { Fail "asked for 40 MiB, sent $sent bytes" }
    # The test ends when the last blocks are sent, and the server does not count what it
    # reads after that: at most the last 128 KiB block of each stream.
    if ($got -lt $sent - 64 * 128KB -or $got -gt $sent) { Fail "sent $sent bytes, received $got" }
}

# The segment size is only visible in the program's own report of the option, so
# t_win32 checks the size itself.
function case_mss {
    Start-Server
    foreach ($options in '-M 1000', '-M 1000 -R', '-6 -c ::1 -M 1300', '-6 -c ::1 -M 1300 -R') {
        Invoke-GoodClient 15 "-t 1 $options"
        Assert-Received
    }
    # Windows cannot do this, and must not say that it did.
    foreach ($options in '-M 1000', '-M 1219 -R') {
        Invoke-Client 15 "-t 1 -6 -c ::1 $options"
        if ($code -eq 0) { Fail "'$options' was accepted over IPv6" }
        if ($result.error -cnotmatch 'unable to set TCP/SCTP MSS') { Fail "'$options': $(Get-ClientError)" }
    }
}

function case_rate {
    Invoke-Simple 20 '-b 20M -t 5'
    $rate = $result.end.sum_received.bits_per_second
    if ($rate -lt 18e6 -or $rate -gt 22e6) { Fail "asked for 20 Mbit/s, got $rate bit/s" }
}

# The same server must serve several clients, one after the other.
function case_repeat {
    Start-Server
    foreach ($options in '-t 1', '-u -b 10M -t 1', '-R -t 1', '-u -b 10M -t 1') {
        Invoke-GoodClient 15 $options
        Assert-Received
    }
}

# Several UDP streams on one server, which share its socket there.
function case_udp_multi {
    foreach ($address in '127.0.0.1', '::1') {
        Start-Server "-B $address"
        $to = $address -eq '::1' ? '-6 -c ::1' : ''
        Invoke-UdpTest 4 "$to -t 2 -P 4"
        Invoke-UdpTest 4 "$to -t 2 -P 4 -R"
        Invoke-UdpTest 2 "$to -t 2 --bidir"
        Invoke-UdpTest 4 "$to -t 2 --bidir -P 2"
        Stop-Server
    }
}

function case_udp_128 {
    Start-Server '-B 127.0.0.1'
    foreach ($try in 1..3) {
        Invoke-TextClient 40 '-u -P 128 -b 1M -t 3' -File $oldClient
        if ($code -ne 0) { Fail "exit code ${code}: $(Find-Lines "$dir\out" 'error' | Select-Object -First 3)" }
        $count = Measure-ReceivedStreams
        if ($count -eq 128) { return }
        Start-Sleep 2
    }
    Fail "$count of 128 streams with data"
}

# The server goes back to one connected socket, and to TCP, after sharing one.
function case_udp_one_after_many {
    Start-Server '-B 127.0.0.1'
    Invoke-UdpTest 4 '-t 1 -P 4'
    Invoke-UdpTest 1 '-t 1'
    Invoke-TextClient 15 '-t 1' -File $oldClient
    if ($code -ne 0 -or (Measure-ReceivedStreams) -ne 1) { Fail "TCP: exit code ${code}: $(Get-End "$dir\out")" }
}

# A test that does not get as far as its end must not leave the shared socket behind,
# or the next one gets no streams.
function case_udp_after_failure {
    Start-Server '-B 127.0.0.1'
    $idle = Get-Listens
    $half = Connect-HalfClient 4 2
    Close-Abruptly $half.Sockets
    Wait-ServerIdle $idle
    if ((Measure-Lines $serverLog ' connected to ') -ne 2) { Fail "not two streams: $(Read-Text $serverLog)" }
    Invoke-UdpTest 2 '-t 1 -P 2'

    # The same for a client that vanishes during its test.
    $connected = Measure-Lines $serverLog ' connected to '
    $idle = Get-Listens
    $gone = Start-Program $oldClient @('-c', '127.0.0.1', '-p', "$port", '-u', '-P', '4', '-b', '1M', '-t', '30') "$dir\gone"
    Wait-ServerLines ($connected + 4) ' connected to '
    Start-Sleep 1
    $gone.Kill()
    Wait-ServerIdle $idle
    Invoke-UdpTest 2 '-t 1 -P 2'
}

# Datagrams that belong to no stream change nothing, neither while the streams are
# being set up nor during the test.
function case_udp_stray {
    Start-Server '-B 127.0.0.1'
    # One stream is accepted in another way than two, in which the sender of the first
    # datagram becomes the client. Forward and with -R.
    foreach ($test in @(2, ''), @(1, ''), @(1, '"reverse":true,')) {
        $streams, $more = $test
        $idle = Get-Listens
        $before = Measure-Lines $serverLog ' connected to '
        $half = Connect-HalfClient $streams $streams { Send-Strays } $more
        Close-Abruptly $half.Sockets
        if ($half.States -ne '9 10 1 2') { Fail "$streams streams ${more}: the server sent the states $($half.States)" }
        Wait-ServerIdle $idle
        if ((Measure-Lines $serverLog ' connected to ') -ne $before + $streams) {
            Fail "$streams streams $more, during setup: $(Read-Text $serverLog)"
        }
    }

    # A busy computer can send them after the test, which would show nothing.
    foreach ($try in 1..3) {
        $script:streamsBefore = Measure-Lines $serverLog ' connected to '
        Invoke-UdpTest 2 '-t 6 -P 2' -During {
            Wait-ServerLines ($streamsBefore + 2) ' connected to '
            Send-Strays 50
            $script:straysSent = [datetime]::UtcNow
        }
        # One that was counted would look like millions of lost datagrams.
        foreach ($stream in Get-StreamReports receiver) {
            if ($stream.Line -cmatch '/(\d+) +\(' -and [long]$Matches[1] -gt 100000) {
                Fail "a stream counts $($Matches[1]) datagrams"
            }
        }
        if ($straysSent -lt $programEnded) { return }
    }
    Fail 'the datagrams were never sent before the test ended'
}
