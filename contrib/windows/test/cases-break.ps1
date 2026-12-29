# Cases of test.ps1: Ctrl+C. $breaker, t_win32_break.exe, starts a program, sends it the
# event after a delay and says how long it took to stop.

function Assert-Breaker {
    if (![IO.File]::Exists($breaker)) {
        Fail "'$breaker' not found; run build.sh --check first, or name it with -Breaker"
    }
}

# Start a program under $breaker, which counts the delay from when the file $After is
# there.
function Start-Breaker([int]$DelayMs, [string]$File, [string[]]$Arguments, [string]$Output, [string]$After) {
    $env:BREAK_AFTER = $After
    try { Start-Program $breaker (@("$DelayMs", $File) + $Arguments) $Output }
    finally { $env:BREAK_AFTER = $null }
}

# Let $breaker start its delay.
function Set-Go { [IO.File]::WriteAllText("$dir\go", '') }

# Let it once the log has more than $Count connections.
function Set-GoWhenConnected([string]$Log, [int]$Count, $Program) {
    $until = [Environment]::TickCount64 + 30000
    while ((Measure-Lines $Log 'Accepted connection') -le $Count -and [Environment]::TickCount64 -lt $until) {
        if ($Program.Wait(50)) { break }
    }
    Set-Go
}

# Run a server under $breaker and wait until it listens. Another program can have the
# port, or Windows can keep it for itself: then try another one.
function Start-BreakServer([int]$DelayMs) {
    $script:serverLog = "$dir\out"
    foreach ($try in 1..5) {
        $script:port = Get-Random -Minimum 20000 -Maximum 45000
        Remove-Item -LiteralPath "$dir\go" -ErrorAction Ignore
        $program = Start-Breaker $DelayMs $exe @('-s', '-p', "$port", '--forceflush') "$dir\out" "$dir\go"
        Wait-Text 30 'Server listening' "$dir\out" $program
        if ((Read-Text "$dir\out").Contains('Server listening')) { return $program }
        $program.Kill()
    }
    Fail "server did not start: $(Get-End "$dir\out")"
}

# How long the program took to stop, from the output of $breaker. Every stop is shown
# with the result of its case, also one in time: how near the limit a run came, and what
# the programs say about where the time went.
function Assert-StoppedWithin([int]$Ms, [string]$Path) {
    $lines = Find-Lines $Path 'stopped after|^signal'
    [IO.File]::AppendAllText("$dir\times", "limit $Ms ms: $($lines -join ' ')`n")
    $took = "$lines" -cmatch 'stopped after (\d+) ms' ? [long]$Matches[1] : $null
    if ($null -eq $took -or $took -gt $Ms) {
        Fail "took $($took ?? 'too many') ms to stop: $(Get-End $Path) $(Get-End "$dir\log")"
    }
}

function case_break_idle_server {
    Assert-Breaker
    $program = Start-BreakServer 500
    Set-Go
    $ended = Wait-Program $program 60 "$dir\out"
    if ($ended -ne 0) { Fail "exit code ${ended}: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\out" 'interrupt - the server has terminated')) { Fail "no message: $(Get-End "$dir\out")" }
    Assert-StoppedWithin 1500 "$dir\out"
}

function case_break_client {
    Assert-Breaker
    Start-Server
    $told = 0
    foreach ($options in '', '-R', '-P 4 --bidir', '-u -b 10M') {
        $connected = Measure-Lines $serverLog 'Accepted connection'
        Remove-Item -LiteralPath "$dir\go" -ErrorAction Ignore
        $program = Start-Breaker 1500 $exe (@('-c', '127.0.0.1', '-p', "$port", '-t', '50') +
            (Split-Options $options)) "$dir\out" "$dir\go"
        Set-GoWhenConnected $serverLog $connected $program
        $ended = Wait-Program $program 60 "$dir\out"
        if ($ended -ne 0) { Fail "'$options': exit code ${ended}: $(Get-End "$dir\out")" }
        $said = Read-Text "$dir\out"
        if (!$said.Contains('interrupt - the client has terminated')) { Fail "'$options': no message: $said" }
        if ($said -cnotmatch 'receiver|sender') { Fail "'$options': no final statistics: $said" }
        Assert-StoppedWithin 1500 "$dir\out"
        Start-Sleep 1
        $now = Measure-Lines $serverLog 'the client has terminated'
        if ($now -le $told) { Fail "'$options': the server was not told" }
        $told = $now
        Invoke-Client 15 '-t 1'
        Assert-Client "'$options': the server does not accept another test"
    }
}

function case_break_server {
    Assert-Breaker
    $program = Start-BreakServer 1500
    $client = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '-J', '-t', '50') "$dir\json" "$dir\error"
    Set-GoWhenConnected "$dir\out" 0 $program
    $ended = Wait-Program $program 60 "$dir\out"
    $noticed = Wait-Program $client 60 "$dir\json"
    if ($ended -ne 0) { Fail "server exit code ${ended}: $(Get-End "$dir\out")" }
    if ($noticed -eq 0) { Fail 'the client did not notice' }
    if (!(Measure-Lines "$dir\json" 'the server has terminated')) {
        Fail "unclear error: $(Find-Lines "$dir\json" '"error"')"
    }
    Assert-StoppedWithin 1500 "$dir\out"
}

# 192.0.2.1 is reserved for documentation, so nothing answers there. The client opens its
# log file when it has its handler, just before it connects. A busy computer can take
# seconds to get that far.
function case_break_connecting {
    Assert-Breaker
    $program = Start-Breaker 1500 $exe @('-c', '192.0.2.1', '-t', '1', '--logfile', "$dir\log") "$dir\out" "$dir\log"
    if ((Wait-Program $program 60 "$dir\out") -eq 98) { Fail (Read-Text "$dir\out") }
    if (Measure-Lines "$dir\out" 'ended before') {
        if (Test-NoWait "$dir\log") { Skip "no connect to wait in: $(Read-Text "$dir\log")" }
        Fail "the client ended by itself: $(Get-End "$dir\out") $(Get-End "$dir\log")"
    }
    Assert-StoppedWithin 1500 "$dir\out"
    if (!(Measure-Lines "$dir\log" 'interrupt')) { Fail "no message: $(Get-End "$dir\out") $(Get-End "$dir\log")" }
}

# A UDP client whose packets are blocked waits up to 30 s for the first answer. The event
# comes only once the program says that it is about to wait: until then it has no handler,
# and the event would just end it.
function case_break_recv {
    Assert-Breaker
    $program = Start-Breaker 1000 ($breaker -replace '_break\.exe$', '.exe') @('wait-in-recv') "$dir\out" "$dir\go"
    Wait-Text 30 'waiting in recv' "$dir\out" $program
    Set-Go
    $ended = Wait-Program $program 60 "$dir\out"
    if ($ended -ne 0) { Fail "exit code ${ended}: $(Read-Text "$dir\out")" }
    if (Measure-Lines "$dir\out" 'ended before') { Fail "it did not wait: $(Read-Text "$dir\out")" }
    Assert-StoppedWithin 1500 "$dir\out"
}
