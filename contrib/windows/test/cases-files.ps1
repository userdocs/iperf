# Cases of test.ps1: logins, files, text in any language, and test.ps1's own limits.

# Keys, and a file of users: one line ends as on Windows, the other as on Linux
function New-Credentials {
    $key = [Security.Cryptography.RSA]::Create(2048)
    [IO.File]::WriteAllText("$dir\private.pem", $key.ExportPkcs8PrivateKeyPem() + "`n")
    [IO.File]::WriteAllText("$dir\public.pem", $key.ExportSubjectPublicKeyInfoPem() + "`n")
    $users = foreach ($user in @('mario', 'luigi', "`r`n"), @('jürgen', 'päßΩ', "`n")) {
        $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("{$($user[0])}$($user[1])"))
        "$($user[0]),$([Convert]::ToHexString($hash).ToLowerInvariant())$($user[2])"
    }
    [IO.File]::WriteAllText("$dir\users.csv", -join $users)
}

function Assert-Authentication { if (!(Test-Authentication)) { Skip 'built without OpenSSL' } }

# A client that logs in as this user
function Invoke-Login([string]$User, [string]$Password) {
    $env:IPERF3_PASSWORD = $Password
    Invoke-Client 20 @('-t', '1', "--username=$User", "--rsa-public-key-path=$dir\public.pem")
    $env:IPERF3_PASSWORD = $null
}

function case_auth {
    Assert-Authentication
    New-Credentials
    # --debug=1 makes the server say why it refuses a login.
    Start-Server @("--rsa-private-key-path=$dir\private.pem", "--authorized-users-path=$dir\users.csv", '--debug=1')
    Invoke-Login mario luigi
    Assert-Client 'the right password was refused'
    Assert-Received
    Invoke-Login mario wrong
    if ($code -eq 0) { Fail 'a wrong password was accepted' }
    # Return code 3: the user or the password is wrong.
    Wait-ServerLines 1 "Authentication failed with return code 3 for user 'mario'"
    Invoke-Client 20 '-t 1'
    if ($code -eq 0) { Fail 'a client without a password was accepted' }
    # The server only hangs up on it, so make sure that the client got that far.
    if ("$($result.error)" -cnotmatch 'control socket has closed|unable to receive control message') {
        Fail "without a password: $(Get-ClientError)"
    }
    # The file of users has UTF-8, like the ones made on Linux.
    Invoke-Login jürgen päßΩ
    Assert-Client 'a password with accents was refused'
}

# Without a console there is no way to ask for a password; it must not wait.
function case_auth_no_console {
    Assert-Authentication
    New-Credentials
    $client = Start-Program $exe @('-c', '127.0.0.1', '-p', '9', '--username=mario',
        "--rsa-public-key-path=$dir\public.pem") "$dir\out" -Flags ([Iperf3Test.Program]::Detached)
    $ended = Wait-Program $client 45 "$dir\out"
    if ($ended -eq 0 -or (Read-Text "$dir\out") -cnotmatch 'password') {
        Fail "exit code ${ended}: $(Get-End "$dir\out")"
    }
}

# OpenSSL must not read a configuration file, because its default place is a folder that
# other users may be able to create. This one turns off all ciphers.
function case_openssl_config {
    Assert-Authentication
    New-Credentials
    [IO.File]::WriteAllText("$dir\openssl.cnf",
        "openssl_conf = a`n[a]`nproviders = b`n[b]`nnull = c`n[c]`nactivate = 1`n")
    $env:OPENSSL_CONF = "$dir\openssl.cnf"
    Start-Server @("--rsa-private-key-path=$dir\private.pem", "--authorized-users-path=$dir\users.csv")
    Invoke-Login mario luigi
    Assert-Client 'the configuration file was used'
}

# The size of a file over 2 GiB must not be lost, or only 10 s of it is sent.
function case_big_file {
    $file = [IO.File]::Create("$dir\big")
    $file.SetLength(3GB)
    $file.Dispose()
    Start-Server
    $client = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '--json-stream', '--forceflush', '-b', '100M',
        '-F', "$dir\big") "$dir\json"
    Wait-Text 45 '"test_start"' "$dir\json" $client
    $client.Kill()
    [IO.File]::Delete("$dir\big")
    if (!(Read-Text "$dir\json").Contains('"bytes":3221225472')) {
        Fail "wrong size: $(Find-Lines "$dir\json" '"test_start"')"
    }
}

# A file to send: $Start, then $Size random bytes, then $End
function New-FileToSend([string]$Start, [int]$Size, [string]$End) {
    $random = [byte[]]::new($Size)
    [Random]::Shared.NextBytes($random)
    $file = [IO.File]::Create("$dir\sent")
    foreach ($part in [Text.Encoding]::Latin1.GetBytes($Start), $random, [Text.Encoding]::Latin1.GetBytes($End)) {
        $file.Write($part, 0, $part.Length)
    }
    $file.Dispose()
}

function Test-FileArrived { (Get-FileHash -LiteralPath "$dir\sent").Hash -eq (Get-FileHash -LiteralPath "$dir\got").Hash }
function Get-Size([string]$Path) { [IO.FileInfo]::new($Path).Length }

# Windows text mode would change line endings and stop at the 0x1A byte.
function case_file {
    New-FileToSend "one`ntwo`r`nthree`u{1a}four`n" 3MB "`u{1a}`r`n`nend`n"
    Start-Server @('-1', '-F', "$dir\got")
    Invoke-GoodClient 40 @('-F', "$dir\sent")
    Wait-ServerEnd
    # Without -n, iperf3 stops at the end of the file.
    if (!(Test-FileArrived)) {
        Fail "the files differ: sent $(Get-Size "$dir\sent") bytes, got $(Get-Size "$dir\got"); $(Get-Sums)"
    }
}

# The same many times over, beside a test that keeps every processor busy: how often the
# server's file lacks its end. It measures a race, so it is only run by name.
# REPEAT in the environment says how often, 50 times without it.
function case_file_end {
    New-FileToSend '' 384KB "the end of the file, 28 b`n`n`n"
    Start-Server -Output "$dir\busy"
    $busy = Start-Program $exe @('-c', '127.0.0.1', '-p', "$port", '-P', '4', '--bidir', '-t', '140')
    $most = $env:REPEAT ? [int]$env:REPEAT : 50
    $lacks = @()
    for ($sent = 0; $sent -lt $most -and !$busy.HasExited; $sent++) {
        Remove-Item -LiteralPath "$dir\got" -ErrorAction Ignore
        Start-Server @('-1', '-F', "$dir\got")
        Invoke-GoodClient 40 @('-F', "$dir\sent")
        Wait-ServerEnd
        if (!(Test-FileArrived)) { $lacks += (Get-Size "$dir\sent") - (Get-Size "$dir\got") }
    }
    if ($sent -eq 0) { Fail 'the test that keeps the processors busy ended before any file was sent' }
    if ($lacks.Count) { Fail "$($lacks.Count) of $sent files differ; bytes missing: $lacks" }
    Note "none of $sent files differs"
}

# The process ID in a file of -I, or '' if there is no such file
function Get-PidIn([string]$Path) { (Read-Text $Path).Trim("`0`r`n ".ToCharArray()) }

# A second server with the same -I file must say so and end.
function Assert-SecondInstance([string]$File, [int]$OnPort, [string]$PidFile) {
    $ended = Invoke-Program 45 $File @('-s', '-1', '-B', '127.0.0.1', '-p', "$OnPort", '-I', $PidFile) "$dir\second"
    if ($ended -eq 0 -or !(Measure-Lines "$dir\second" 'Another instance')) {
        Fail "$(Split-Path -Leaf $File) with the PID file of another: exit code ${ended}: $(Read-Text "$dir\second")"
    }
}

function case_pidfile {
    [IO.File]::WriteAllText("$dir\pid", '9999996')          # no such process: must be replaced
    Start-Server @('-1', '-I', "$dir\pid")
    if ((Get-PidIn "$dir\pid") -ne "$($server.Id)") { Fail 'an old PID file was not replaced' }
    Assert-SecondInstance $exe ($port + 1) "$dir\pid"
    Invoke-GoodClient 15 '-t 1'
    Wait-ServerEnd
    if ([IO.File]::Exists("$dir\pid")) { Fail 'the PID file was not removed' }

    # Windows soon gives a PID to another program. A copy of iperf3 under another name
    # stands for that one.
    Copy-Item -LiteralPath $exe "$dir\another-program.exe"
    Start-Server '-B 127.0.0.1' -File "$dir\another-program.exe" -Output "$dir\another"
    $other = $server
    [IO.File]::WriteAllText("$dir\pid", "$($other.Id)")
    Start-Server @('-1', '-I', "$dir\pid")
    if ((Get-PidIn "$dir\pid") -ne "$($server.Id)") { Fail 'the PID file of another program was not replaced' }
    $other.Kill()
    Invoke-GoodClient 15 '-t 1'
    Wait-ServerEnd

    # A PID file is never written through a link: here a junction, which needs no right
    # that others lack.
    [IO.File]::WriteAllText("$dir\victim", 'precious')
    $ended = Invoke-Program 45 "$env:SystemRoot\System32\cmd.exe" @('/c', 'mklink', '/J', "$dir\link", "$dir\victim") "$dir\mklink"
    if ($ended -ne 0) { Fail "cannot make a junction: $(Read-Text "$dir\mklink")" }
    $ended = Invoke-Program 45 $exe @('-s', '-1', '-B', '127.0.0.1', '-p', "$port", '-I', "$dir\link") "$dir\link_out"
    if ($ended -eq 0 -or !(Measure-Lines "$dir\link_out" 'PID file.*symbolic link')) {
        Fail "a link as PID file: exit code ${ended}: $(Read-Text "$dir\link_out")"
    }
    if ((Read-Text "$dir\victim") -cne 'precious') { Fail 'a link as PID file: what it points to was changed' }

    # A copy whose name starts with iperf3 is iperf3 too, whichever of the two runs first.
    $copies = "$dir\iperf3.exe", "$dir\iperf3-old.exe"
    foreach ($copy in $copies) { Copy-Item -LiteralPath $exe $copy }
    foreach ($first in $copies) {
        Start-Server @('-B', '127.0.0.1', '-I', "$dir\kept") -File $first
        $second = $copies | Where-Object { $_ -ne $first }
        Assert-SecondInstance $second $port "$dir\kept"
        if ((Get-PidIn "$dir\kept") -ne "$($server.Id)") { Fail "the PID file of $first was lost" }
        Stop-Server
        [IO.File]::Delete("$dir\kept")
    }
}

function case_json {
    Invoke-Simple 15 '-t 1'
    if (!$result) { Fail "not JSON: $(Get-End "$dir\json")" }
    if (!"$($result.start.system_info)".StartsWith('Windows ')) { Fail "system_info: $($result.start.system_info)" }
    if ($null -ne $result.error) { Fail "an error: $($result.error)" }
    $cpu = $result.end.cpu_utilization_percent
    if (!($cpu.host_total -gt 0 -and $cpu.remote_total -gt 0)) { Fail "the CPU use: $cpu" }
}

function case_logfile {
    Start-Server
    Invoke-TextClient 15 @('-t', '1', '--logfile', "$dir\log", '--timestamps')
    if ($code -ne 0) { Fail "exit code ${code}: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\log" 'iperf Done')) { Fail "incomplete log: $(Get-End "$dir\log")" }
    Invoke-TextClient 15 '-t 1 --get-server-output'
    if ($code -ne 0) { Fail "--get-server-output: exit code ${code}: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\out" 'Server output:')) { Fail 'no server output' }
}

# The time in the results is UTC, and must be labelled so.
function case_time_label {
    Start-Server
    $env:TZ = 'EST5EDT'
    Invoke-GoodClient 15 '-t 1'
    if (!(Measure-Lines "$dir\json" '"time":.* GMT"')) {
        Fail "wrong time zone: $(Find-Lines "$dir\json" '"time":' | Select-Object -First 1)"
    }
}

# Text and file names in any language, and valid UTF-8 in the results
function case_unicode {
    Start-Server
    $name = "$dir\é–Ω.bin"
    [IO.File]::WriteAllText($name, 'data')
    Invoke-GoodClient 15 @('-T', 'é–Ω', '-F', $name)
    if (!(Measure-Lines "$dir\json" '"title":.*"é–Ω"')) { Fail "the title changed: $(Find-Lines "$dir\json" '"title"')" }
    if (!(Measure-Lines "$dir\json" 'filename.*é–Ω\.bin')) {
        Fail "the file name changed: $(Find-Lines "$dir\json" 'filename')"
    }
}

# Formats that the C library of Windows does not know
function case_timestamps {
    Start-Server
    Invoke-TextClient 15 @('-t', '1', '--timestamps=%s %k|%T.%N|')
    if ($code -ne 0) { Fail "exit code ${code}: $(Get-End "$dir\out")" }
    if (!(Measure-Lines "$dir\out" '^[0-9]{10} [ 12][0-9]\|[0-9:]{8}\.%N\|iperf Done')) {
        Fail "wrong prefix: $(Get-End "$dir\out")"
    }
}

# Connections that stay open must not hold up the end of a test. A busy computer can be
# late as well, so one good try out of three is enough.
function case_held_connections {
    foreach ($try in 1..3) {
        # A new server each time: it may have taken one of the last try's connections for a
        # client.
        Start-Server
        $held = [Collections.Generic.List[object]]::new()
        $script:heldSince = [datetime]::MaxValue
        Invoke-Client 30 '-t 5 -b 100M' -During {
            # Not before the client has its stream: a held connection would be taken for
            # the client, or stall its setup.
            Wait-Text 30 ' connected to ' $serverLog $args[0]
            for ($i = 0; $i -lt 150 -and !$args[0].Wait(50); $i++) {
                try {
                    $held.Add((Connect-Tcp))
                    if ($held.Count -eq 1) { $script:heldSince = [datetime]::UtcNow }
                }
                catch { Step "no connection to hold: $($_.Exception.Message)" }
            }
        }
        # The client writes its JSON when the test ends; it can take long to exit after
        # that.
        $finished = [IO.File]::GetLastWriteTimeUtc("$dir\json")
        Close-Abruptly $held
        Assert-Client 'with held connections'
        Stop-Server
        $ms = Get-TestMs
        # A busy computer can start to hold only as the test ends, which would show nothing.
        if ($heldSince -gt $finished.AddSeconds(-1)) { $why = 'no connection was held during the test' }
        elseif ($ms -lt 5300) { return }
        else { $why = "the server says that a 5 s test took $ms ms" }
        Start-Sleep 1
    }
    Fail $why
}

# ------------------------------------------------------- test.ps1's own limits

# What a case says when its program does not end: a server never does.
function case_time_limit {
    foreach ($try in 1..5) {            # another port if this one is taken
        $onPort = Get-Random -Minimum 20000 -Maximum 45000
        $said = Get-Failure {
            Invoke-Program 10 $exe @('-s', '-B', '127.0.0.1', '-p', "$onPort", '--forceflush') "$dir\out"
        }
        if ($said) { break }
        if (Measure-Lines "$dir\out" 'Server listening') { Fail 'no failure for a server that never ends' }
    }
    foreach ($part in 'still running after 10 s', 's of CPU time', '(?m)^thread \d+: Wait ', 'Server listening',
        "(?m)^modules:.*$([regex]::Escape((Split-Path -Leaf $exe)))") {
        if ($said -notmatch $part) { Fail "no '$part' in: $said" }
    }
}

# A case that never ends, to try the limit of a case with. Only run by name.
function case_never_ends {
    $program = Start-Program "$env:SystemRoot\System32\ping.exe" @('-n', '300', '127.0.0.1') "$dir\ping"
    if ($env:NEVER_ENDS_PID) { [IO.File]::WriteAllText($env:NEVER_ENDS_PID, "$($program.Id)") }
    [IO.File]::WriteAllText("$dir\log", "a line in a file of the case`n")
    [Console]::Out.WriteLine('waiting for ever')
    [Console]::Out.Flush()
    while ($true) { Start-Sleep 60 }
}

# A case that does not end is stopped with what it started and named, the other cases still
# run, and the run fails.
function case_case_limit {
    $env:NEVER_ENDS_PID = "$dir\pid"
    # 45 s: the case beside it must end within the same limit on a busy computer.
    $ended = Invoke-Program 150 $pwsh @('-NoProfile', '-File', $testScript, '-CaseLimit', '45', $exe, 'never_ends',
        'version') "$dir\out"
    $said = Read-Text "$dir\out"
    if ($ended -ne 1) { Fail "exit code ${ended}: $said" }
    foreach ($part in 'FAIL  never_ends: did not end within 45 s; it had written: waiting for ever',
        'a line in a file of the case', 'PASS  version') {
        if (!$said.Contains($part)) { Fail "no '$part' in: $said" }
    }
    if ($said -notmatch 'process \d+ ping') { Fail "its programs are not listed: $said" }
    $id = Get-PidIn "$dir\pid"
    if (!$id) { Fail "the case did not get as far as its program: $said" }
    $left = Get-Process -Id $id -ErrorAction Ignore
    if ($left.Name -eq 'ping') { Fail "the program of the stopped case still runs: $said" }
}
