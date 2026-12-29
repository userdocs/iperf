# Cases of test.ps1: options that Windows treats in its own way, and what iperf3 says
# when it cannot do what it is asked.

# Windows may ignore the value, or refuse it, but the test must run.
function case_tos {
    Start-Server
    foreach ($options in '-S 0x10', '-6 -c ::1 -S 0x10', '-6 -c ::1 -R --dscp cs1', '-u -S 0x10',
        '-6 -c ::1 -u -S 0x10', '-S 1', '-6 -c ::1 -u -S 1') {
        Invoke-GoodClient 15 "-t 1 $options"
        # Some versions of Windows refuse a value with ECN bits, and then iperf3 says so;
        # test_tos_warning compares the words with what Windows does.
        $said = $options.EndsWith('-S 1') ? '(refused|may ignore)' : 'may ignore'
        if (!(Measure-Lines "$dir\error" "Windows $said the requested TOS/DSCP value")) {
            Fail "'$options': $(Read-Text "$dir\error")"
        }
    }
}

# The client's connect to 192.0.2.1 did not wait, since there is no route to it, or
# something here refuses it.
function Test-NoWait([string]$Log) {
    (Read-Text $Log) -match 'unable to connect.*(unreachable|no route|refused)'
}

# 192.0.2.1 is reserved for documentation, so nothing answers there, and Windows would
# wait 21 s. The client opens its log just before it connects and writes to it when the
# connect has failed, so the file's own times say how long that took, however busy the
# computer is.
function case_connect_timeout {
    $log = "$dir\log"
    $ended = Invoke-Program 60 $exe @('-c', '192.0.2.1', '-t', '1', '-J', '--connect-timeout', '1000', '--logfile', $log) "$dir\error"
    if ($ended -eq 0) { Fail 'it connected to 192.0.2.1' }
    if (Test-NoWait $log) { Skip "this network answers for 192.0.2.1: $(Read-Text $log)" }
    if ((Read-Text $log) -cnotmatch 'unable to connect.*timed out') {
        Fail "unclear error: $(Read-Text "$dir\error") $(Read-Text $log)"
    }
    $file = [IO.FileInfo]::new($log)
    $took = ($file.LastWriteTimeUtc - $file.CreationTimeUtc).TotalSeconds
    if ($took -lt 0.9 -or $took -ge 8) { Fail "gave up after $took s, not 1 s" }
    # And it ends then.
    $took = ($programEnded - $file.CreationTimeUtc).TotalSeconds
    if ($took -ge 8) { Fail "ended $took s after it began to connect" }
}

function case_json_stream {
    Start-Server '-1'
    $ended = Invoke-Program 45 $exe @('-c', '127.0.0.1', '-p', "$port", '-t', '2', '--json-stream') "$dir\json"
    if ($ended -ne 0) { Fail "exit code ${ended}: $(Get-End "$dir\json")" }
    $events = @(Read-Lines "$dir\json" | ForEach-Object { ($_ | ConvertFrom-Json).event })
    if (@($events -eq 'interval').Count -lt 2) { Fail "too few intervals: $events" }
    if ($events -notcontains 'end') { Fail "no end event: $events" }
}

# The client itself must refuse, naming the option.
function Assert-Refused([string]$Name, [string]$Options) {
    $arguments = @('-c', '127.0.0.1', '-p', "$port") + (Split-Options $Options)
    $ended = Invoke-Program 45 $exe $arguments "$dir\out"
    if ($ended -eq 0) { Fail "'$Options' was accepted" }
    if (!(Read-Text "$dir\out").Contains("$Name is not available on Windows")) {
        Fail "'$Options': $(Get-End "$dir\out")"
    }
}

# The server must refuse, and the client must show why.
function Assert-ServerRefuses([string]$Text, [string]$Options, [string]$File = $exe) {
    $idle = Get-Listens
    Invoke-TextClient 15 "-t 1 $Options" -File $File
    $said = Read-Text "$dir\out"
    if ($code -eq 0) { Fail "'$Options' was accepted" }
    if (!$said.Contains("SERVER ERROR - $Text")) { Fail "'$Options': $said" }
    if ($said.Contains('errno')) { Fail "'$Options', a stray errno: $said" }
    Wait-ServerIdle $idle
}

function Assert-Accepted([string]$Options) {
    $idle = Get-Listens
    Invoke-TextClient 15 "-t 1 $Options"
    if ($code -ne 0) { Fail "'$Options': exit code ${code}: $(Get-End "$dir\out")" }
    Wait-ServerIdle $idle
}

# These print and end, whatever follows.
function Assert-Informs([string]$Pattern, [string]$Options) {
    $ended = Invoke-Program 45 $exe (Split-Options $Options) "$dir\out"
    if ($ended -ne 0) { Fail "'$Options': exit code ${ended}: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\out" $Pattern)) { Fail "'$Options': $(Get-End "$dir\out")" }
}

function case_unsupported {
    foreach ($options in '--help --sctp', '-h -m', '--he --sctp', '-Vh --nstreams 2', '-hm') {
        Assert-Informs '^Usage: iperf3' $options
    }
    foreach ($options in '--version --sctp', '-v -L 5', '--version -L 5', '-vm') {
        Assert-Informs '^iperf ' $options
    }

    Start-Server
    $refused = [ordered]@{
        # The other way round, the option is refused.
        '--sctp'                = '--sctp --help', '--sctp', '--sct'
        '-m (--mptcp)'          = '-mv', '-m', '--mptcp', '-Vm', '-t1 -m'
        '-L (--flowlabel)'      = '-L 5 --version', '-L 5', '-L5', '--flowlabel 5'
        '-X (--xbind)'          = '-X lo', '--xbind=lo'
        '--nstreams'            = , '--nstreams 2'
        '--fq-rate'             = '--fq-rate 1M', '--fq-rate=1M', '--bidir --fq-rate 1M'
        '--no-fq-socket-pacing' = , '--no-fq-socket-pacing'
        '-Z (--zerocopy)'       = '-Z', '-4Z', '--zero', '--bidir -Z'
        '--skip-rx-copy'        = '-R --skip-rx-copy', '--skip-rx-copy --bidir'
    }
    foreach ($name in $refused.Keys) {
        foreach ($options in $refused[$name]) { Assert-Refused $name $options }
    }

    # What the server would have to do is for the server to refuse, or, as a Windows
    # server does with pacing, to warn about.
    Assert-ServerRefuses 'this OS does not support sendfile' '-R -Z'
    Assert-ServerRefuses 'this OS does not support --skip-rx-copy' '--skip-rx-copy'
    foreach ($options in '-R --fq-rate 1M', '--fq-rate=1M -R', '-u -R --fq-rate 1M') {
        $from = @(Read-Lines $serverLog).Count
        Assert-Accepted $options
        $log = (@(Read-Lines $serverLog) | Select-Object -Skip $from) -join "`n"
        if (!$log.Contains('warning: --fq-rate is not available on Windows; this server sends without it')) {
            Fail "'$options': the server did not get it: $log"
        }
    }
    # Zero asks for no pacing.
    Assert-Accepted '--fq-rate 0'
    # An older client shows the refusal too.
    if ($oldClient -ne $exe) {
        Assert-ServerRefuses 'this OS does not support sendfile' '-R -Z' $oldClient
    }

    # A value that looks like an option is a value.
    foreach ($options in '-T -Z', '-T --sctp', '--title=-m', '--extra-data -L', '-T-Z', '-- --sctp') {
        Assert-Accepted $options
    }

    Assert-Informs '^Usage: iperf3' '--help'
    $help = @(Read-Lines "$dir\out")
    foreach ($option in '--zerocopy', '--fq-rate') {
        $lines = @($help -cmatch $option)
        if (!($lines -cmatch 'remote-end only')) { Fail "help: $lines" }
    }
    # Here -n and -k do not go on until the end of the interval.
    foreach ($option in '--bytes', '--blockcount') {
        # The line that names the option, and the next one
        $lines = (Select-String -InputObject ($help -join "`n") -Pattern "$option.*\n.*").Matches.Value
        if ("$lines" -cnotmatch 'transmit until the client has sent or received' -or
            "$lines" -cmatch 'end of the interval') {
            Fail "help: $lines"
        }
    }
}

# --bind-dev and host%device. Interface 1 is the loopback interface.
function case_bind_dev {
    foreach ($options in '', '-u -b 50M', '-4', '-4 -u -b 50M', '-6', '-6 -u -b 50M') {
        $address = $options.StartsWith('-6') ? '::1' : '127.0.0.1'
        Start-Server "-1 -B $address"
        Invoke-GoodClient 15 "-c $address $options --bind-dev 1 -t 1"
        Assert-Received
        Wait-ServerEnd
    }
    Start-Server '-1 -B 127.0.0.1'
    Invoke-GoodClient 15 '-c 127.0.0.1%1 -t 1'
    Assert-Received
    Wait-ServerEnd

    $script:port = 9
    Invoke-Client 15 '--bind-dev nothing -t 1'
    $said = (Read-Text "$dir\json") + (Read-Text "$dir\error")
    if ($code -eq 0) { Fail 'an unknown interface was accepted' }
    if ($said -cnotmatch 'nothing') { Fail "the error does not name it: $said" }
    if ($said -cmatch 'permissions') { Fail "the error blames permissions: $said" }
    # A refused connection and a lookup that fails, here of an IPv4 address as IPv6, are
    # not the interface's fault.
    foreach ($options in '-c 127.0.0.1', '-6 -c 127.0.0.1') {
        Invoke-Client 20 "$options --bind-dev 1 -t 1"
        if ($code -eq 0) { Fail "'$options' connected to port $port" }
        if (Measure-Lines "$dir\error" 'may be down') {
            Fail "'$options' blames the interface: $(Read-Text "$dir\error")"
        }
    }
    # A link-local address keeps its %scope, which names no --bind-dev interface.
    Invoke-Client 15 '-c fe80::1%99999 -t 1 --connect-timeout 2000'
    $said = (Read-Text "$dir\json") + (Read-Text "$dir\error")
    if ($code -eq 0) { Fail 'fe80::1%99999 connected' }
    if ($said.Contains('no network interface')) {
        Fail "the scope of a link-local address was taken as an interface: $said"
    }
    foreach ($options in '--bind-dev 1', '-B 127.0.0.1%1') {
        $ended = Invoke-Program 45 $exe (@('-s', '-p', '9') + (Split-Options $options)) "$dir\out"
        $said = Read-Text "$dir\out"
        if ($ended -eq 0) { Fail "a server with $options was accepted" }
        if (!$said.Contains('use -B') -or !$said.Contains('client only')) { Fail "server with ${options}: $said" }
    }

    # The loopback runs above work without the option too. Another interface cannot reach
    # a loopback address.
    $other = foreach ($interface in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($interface.Supports([Net.NetworkInformation.NetworkInterfaceComponent]::IPv4)) {
            $interface.GetIPProperties().GetIPv4Properties().Index
        }
    }
    $other = @(@($other) -ne 1)[0]
    if (!$other) { Skip 'only the loopback interface: cannot show that --bind-dev is applied' }
    Start-Server '-B 127.0.0.1'
    foreach ($options in "--bind-dev $other", "-u --bind-dev $other") {
        Invoke-Client 15 "$options -t 1 --connect-timeout 3000"
        if ($code -eq 0) { Fail "'$options' reached a loopback address" }
        if ("$($result.error)" -cnotmatch 'address not available') { Fail "'$options': $(Get-ClientError)" }
        if (!(Read-Text "$dir\error").Contains("network interface `"$other`" may be down or have no address")) {
            Fail "'$options': no line about the interface: $(Read-Text "$dir\error")"
        }
    }
}

# A server for one test that writes JSON, which does not say when it listens
function Start-JsonServer {
    $script:serverLog = "$dir\server"
    $script:server = Start-Program $exe @('-s', '-1', '-J', '-B', '127.0.0.1', '-p', "$port") $serverLog
}

# What that server wrote, which must be JSON
function Get-ServerJson([string]$What) {
    $text = Read-Text $serverLog
    try { $text | ConvertFrom-Json } catch { Fail "-J, ${What}: not JSON: $text" }
}

# What a Windows server cannot apply when it sends, it says, and goes on. This client
# refuses the options, so the parameters are sent from here. It says so where its other
# messages go, and what it refuses it names there too.
function case_server_warns {
    Start-Server @('-B', '127.0.0.1', '--logfile', "$dir\log") -Log "$dir\log"
    foreach ($test in @('fqrate', '--fq-rate'), @('flowlabel', '-L (--flowlabel)')) {
        $key, $option = $test
        foreach ($way in 'reverse', 'bidirectional') {
            $idle = Get-Listens
            $client = Connect-Client ('{"tcp":true,"' + $way + '":true,"time":1,"parallel":1,"len":1000,"' + $key + '":5}')
            $client.Control.Dispose()
            if ($client.States -ne '9 10') { Fail "$key, ${way}: the server sent the states $($client.States)" }
            Wait-ServerIdle $idle
            if (!(Read-Text $serverLog).Contains("warning: $option is not available on Windows; this server sends without it")) {
                Fail "$key, ${way}: no warning in the log: $(Read-Text $serverLog) $(Read-Text "$dir\server")"
            }
        }
    }
    # A server that only receives has nothing to apply, and zero asks for nothing.
    $warnings = Measure-Lines $serverLog 'warning:'
    foreach ($parameters in '"fqrate":5,"flowlabel":5', '"reverse":true,"fqrate":0,"flowlabel":0') {
        $idle = Get-Listens
        $client = Connect-Client ('{"tcp":true,"time":1,"parallel":1,"len":1000,' + $parameters + '}')
        $client.Control.Dispose()
        Wait-ServerIdle $idle
        if ((Measure-Lines $serverLog 'warning:') -ne $warnings -or (Measure-Lines "$dir\server" 'warning:')) {
            Fail "${parameters}: the server warned"
        }
    }
    foreach ($test in @('sendfile', '-R -Z', '-Z (--zerocopy)'),
        @('--skip-rx-copy', '--skip-rx-copy', '--skip-rx-copy')) {
        $what, $options, $name = $test
        Assert-ServerRefuses "this OS does not support $what" $options
        if (!(Read-Text $serverLog).Contains("$name is not available on Windows")) {
            Fail "${name}: the server's log: $(Get-End $serverLog)"
        }
    }
    Stop-Server

    # With -J they are part of the server's JSON output, which stays JSON.
    Start-JsonServer
    $client = Connect-Client '{"tcp":true,"reverse":true,"time":1,"parallel":1,"len":1000,"fqrate":5,"flowlabel":5}'
    $client.Control.Dispose()
    Wait-ServerEnd
    $warnings = @((Get-ServerJson 'two warnings').start.warnings)
    if ($warnings.Count -ne 2 -or !($warnings -cmatch 'warning: --fq-rate is not') -or
        !($warnings -cmatch 'warning: -L \(--flowlabel\) is not')) {
        Fail "-J: the warnings are: $($warnings -join '; ')"
    }

    # So is why a test is refused.
    foreach ($test in @('"reverse":true,"zerocopy":1', '-Z (--zerocopy)'),
        @('"skip_rx_copy":1', '--skip-rx-copy')) {
        $parameters, $name = $test
        Start-JsonServer
        $client = Connect-Client ('{"tcp":true,"time":1,"parallel":1,"len":1000,' + $parameters + '}')
        # After the state come two error numbers. The server waits until its client has
        # closed, and unread bytes would reset the connection.
        foreach ($i in 1..8) { $null = Read-Byte $client.Control }
        $client.Control.Dispose()
        Wait-ServerEnd
        if ($client.States -ne '9 254') { Fail "-J, ${name}: the server sent the states $($client.States)" }
        $warnings = @((Get-ServerJson $name).start.warnings)
        if ($warnings -cnotcontains "$name is not available on Windows; the test is refused") {
            Fail "-J, ${name}: not in start.warnings: $($warnings -join '; ')"
        }
    }
}

function case_refused {
    $script:port = 9
    Invoke-Client 20 '-t 1'
    if ($code -eq 0) { Fail 'connected to a closed port' }
    if ("$($result.error)" -notmatch 'refused') { Fail "unclear error: $(Get-ClientError)" }
}
