# Cases of test.ps1: -D, a server in the background. It is in the job of its case like every
# other program, so it ends with the case.

# Run iperf3 -s -D with its output in a pipe, as a program that reads it does. That ends
# only when nothing holds the pipe: the server must not. Gives the exit code and the text.
function Invoke-Daemon([string[]]$Options) {
    Step "start iperf3 -s -D $Options"
    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    foreach ($option in @('-s', '-D', '-B', '127.0.0.1') + $Options) { $start.ArgumentList.Add($option) }
    $start.WorkingDirectory = $PWD.ProviderPath
    $start.RedirectStandardOutput = $start.RedirectStandardError = $start.RedirectStandardInput = $true
    $process = [Diagnostics.Process]::Start($start)
    $process.StandardInput.Close()
    $output, $errors = $process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()
    if (!$process.WaitForExit(45000)) { Fail "-D did not return within 45 s: $((Get-ProgramState $process.Id) -join "`n")" }
    if (![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($output, $errors), 5000)) {
        Fail 'the background server holds the output of -D'
    }
    [pscustomobject]@{ Code = $process.ExitCode; Said = $output.Result + $errors.Result }
}

# Start a background server on a free port: sets $daemon to its process. That is opened
# at once, so its ID is not given to another.
function Start-Daemon([string]$PidFile, [string]$Log, [string[]]$Options = @()) {
    foreach ($try in 1..5) {
        $script:port = Get-Random -Minimum 20000 -Maximum 45000
        $start = Invoke-Daemon (@('-p', "$port", '-I', $PidFile, '--logfile', $Log) + $Options)
        if ($start.Code -eq 0) {
            $id = Get-PidIn ([IO.Path]::GetFullPath($PidFile, $PWD.ProviderPath))
            if (!$id) { Fail "no PID in $PidFile" }
            try {
                $script:daemon = [Diagnostics.Process]::GetProcessById([int]$id)
                $null = $daemon.SafeHandle
            }
            catch { Fail "the background server, process $id, has ended: $($_.Exception.Message)" }
            return
        }
        if ($start.Said -notmatch 'in use') { break }
    }
    Fail "-D: exit code $($start.Code): $($start.Said)"
}

# Close it as Windows would: taskkill without /F.
function Close-Daemon {
    $ended = Invoke-Program 45 "$env:SystemRoot\System32\taskkill.exe" @('/PID', "$($daemon.Id)") "$dir\kill"
    if ($ended -ne 0) { Fail "taskkill: $(Read-Text "$dir\kill")" }
}

# It has ended cleanly.
function Assert-DaemonEnded([string]$PidFile, [string]$Log) {
    if (!$daemon.WaitForExit(5000)) { Fail "process $($daemon.Id) still runs after 5 s" }
    if ([IO.File]::Exists($PidFile)) { Fail 'the PID file was not removed' }
    if (!(Measure-Lines $Log 'interrupt - the server has terminated')) { Fail "the log: $(Get-End $Log)" }
}

# Start a client whose test takes 20 s, and wait until it runs.
function Start-LongTest {
    $client = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '-t', '20', '--forceflush') "$dir\out"
    Wait-Text 45 ' sec ' "$dir\out" $client
    $client
}

# It was told that the server has ended, and stopped within 5 s of now.
function Assert-Told($Client) {
    if (!$Client.Wait(5000)) { Fail "the client did not stop within 5 s: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\out" 'the server has terminated')) { Fail "the client was not told: $(Get-End "$dir\out")" }
}

function case_daemon {
    Start-Daemon "$dir\pid" "$dir\log"
    Invoke-GoodClient 15 '-t 1'
    Assert-Received
    if ($daemon.HasExited) { Fail 'the server has ended' }
    Close-Daemon
    Assert-DaemonEnded "$dir\pid" "$dir\log"
}

function case_daemon_during_test {
    Start-Daemon "$dir\pid" "$dir\log"
    $client = Start-LongTest
    if (!(Measure-Lines "$dir\out" ' sec ')) { Fail "the test did not start: $(Get-End "$dir\out")" }
    Close-Daemon
    Assert-Told $client
    Assert-DaemonEnded "$dir\pid" "$dir\log"
}

# With -J the log of -D is JSON: of a test that ends, and of one that taskkill ends.
function case_daemon_json {
    Start-Daemon "$dir\pid" "$dir\log" '-J'
    Invoke-GoodClient 15 '-t 1'
    # The server may still be busy with that test, and says so.
    foreach ($try in 1..3) {
        $client = Start-LongTest
        if (Measure-Lines "$dir\out" ' sec ') { break }
        if ($try -eq 3) { Fail "the test did not start: $(Get-End "$dir\out")" }
        $null = Wait-Program $client 45 "$dir\out"
        Start-Sleep 1
    }
    Close-Daemon
    $null = Wait-Program $client 45 "$dir\out"
    Assert-DaemonEnded "$dir\pid" "$dir\log"
    # One text of JSON for each test, one after the other
    $tests = @((Read-Text "$dir\log") -csplit '(?m)^(?=\{)' -ne '' | ForEach-Object {
            try { $_ | ConvertFrom-Json } catch { Fail "the log is not JSON: $_" }
        })
    if ($tests.Count -lt 2) { Fail "the log has $($tests.Count) tests: $(Get-End "$dir\log")" }
    if ($null -ne $tests[0].error -or !($tests[0].end.sum_received.bytes -gt 0)) {
        Fail "the test that ended: error '$($tests[0].error)', $($tests[0].end.sum_received.bytes) bytes"
    }
    if ("$($tests[-1].error)" -cnotmatch 'the server has terminated') {
        Fail "the test that was ended: error '$($tests[-1].error)'"
    }
}

# The same when the user signs out, which taskkill cannot do. t_win32 sends the message to
# the window of the server that this case started.
function case_daemon_end_session {
    Assert-Breaker
    Start-Daemon "$dir\pid" "$dir\log"
    $client = Start-LongTest
    if (!(Measure-Lines "$dir\out" ' sec ')) { Fail "the test did not start: $(Get-End "$dir\out")" }
    $ended = Invoke-Program 45 ($breaker -replace '_break\.exe$', '.exe') @('end-session', "$($daemon.Id)") "$dir\kill"
    if ($ended -ne 0) { Fail "end-session: $(Read-Text "$dir\kill")" }
    Assert-Told $client
    Assert-DaemonEnded "$dir\pid" "$dir\log"
}

# A second -D must say why it cannot start, and exit with 1.
function Assert-DaemonFails([string]$Reason, [string[]]$Options) {
    $second = Invoke-Daemon $Options
    if ($second.Code -ne 1 -or $second.Said -notmatch $Reason) {
        Fail "'$Options': exit code $($second.Code): $($second.Said)"
    }
}

function case_daemon_twice {
    Start-Daemon "$dir\pid" "$dir\log"
    $first = "$($daemon.Id)"
    $next = "$($port + 1)"
    Assert-DaemonFails 'Another instance' @('-p', $next, '-I', "$dir\pid", '--logfile', "$dir\log2")
    Assert-DaemonFails 'Another instance' @('-p', $next, '-I', "$dir\pid")
    foreach ($options in @(), @('--logfile', "$dir\log2"), @('-J', '--logfile', "$dir\log3"), @('-J')) {
        Assert-DaemonFails 'in use' (@('-p', "$port", '-I', "$dir\other") + $options)
        if ([IO.File]::Exists("$dir\other")) { Fail "'$options': the failed server left its PID file" }
        if ((Get-PidIn "$dir\pid") -ne $first) { Fail "'$options': the first server's PID file changed" }
    }
    if ((Read-Text "$dir\log2") -notmatch 'in use') { Fail "the reason is not in the log: $(Read-Text "$dir\log2")" }
    Invoke-Client 15 '-t 1'
    Assert-Client 'the first server does not answer'
    Close-Daemon
    Assert-DaemonEnded "$dir\pid" "$dir\log"
}

# Relative names, spaces, and -1: a server that ends by itself leaves no process.
function case_daemon_relative {
    $folder = "$dir\a folder"
    $null = New-Item -ItemType Directory $folder
    Push-Location -LiteralPath $folder
    Start-Daemon 'the pid' 'the log' '-1'
    Pop-Location
    if (![IO.File]::Exists("$folder\the log")) { Fail "the log is elsewhere: $(Get-ChildItem $folder)" }
    Invoke-GoodClient 15 '-t 1'
    if (!$daemon.WaitForExit(10000)) { Fail "process $($daemon.Id) still runs after 10 s" }
    if ([IO.File]::Exists("$folder\the pid")) { Fail 'the PID file was not removed' }
}

function case_daemon_bad_log {
    $onPort = Get-Random -Minimum 20000 -Maximum 45000
    Assert-DaemonFails 'log file' @('-p', "$onPort", '-I', "$dir\pid", '--logfile', "$dir\no folder\log")
    if ([IO.File]::Exists("$dir\pid")) { Fail 'the failed server left its PID file' }
}

# Ctrl+C while -D waits. t_win32 stands in for a server that never gets ready. The first
# process prints nothing until it ends, so the event is sent once the background process is
# there: the first one has its handler by then. A copy of t_win32 tells the two processes of
# this case from all others.
function case_daemon_break {
    Assert-Breaker
    $copy = "$dir\t_win32.exe"
    Copy-Item -LiteralPath ($breaker -replace '_break\.exe$', '.exe') $copy
    $count = { @(Get-Process -Name t_win32 -ErrorAction Ignore | Where-Object Path -EQ $copy).Count }
    $program = Start-Breaker 500 $copy @('daemon-never-ready') "$dir\out" "$dir\go"
    $started = 0
    for ($i = 0; $i -lt 300 -and $started -lt 2; $i++) {
        $started = & $count
        if ($program.Wait(100)) { break }
    }
    Set-Go
    $ended = Wait-Program $program 60 "$dir\out"
    $said = Read-Text "$dir\out"
    if ((& $count) -gt 0) { Fail "the background process still runs: $said" }
    if ($started -ne 2) { Fail "no background process (exit code $ended): $said" }
    if ($ended -ne 1) { Fail "exit code ${ended}: $said" }
    if (!$said.Contains('the background server was stopped')) { Fail "no message: $said" }
    Assert-StoppedWithin 1500 "$dir\out"
}
