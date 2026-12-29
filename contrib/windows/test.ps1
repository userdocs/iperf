#Requires -Version 7.4
# Loopback tests for a native Windows iperf3.exe. They need nothing of MSYS2, except that
# three cases look into the exe with its tools.
#
#   test.ps1 [options] [path-to-exe] [case ...]
#
#   -Msys2Root DIR    where MSYS2 is (default C:\msys64), for those tools
#   -Processor NAME   x86_64 or aarch64: what the exe is for (default: this computer's)
#   -OldClient EXE    another iperf3 as the client of the cases with several UDP streams, to
#                     show that older clients work with this server
#   -Breaker EXE      the helper for Ctrl+C, after build.sh --build-dir DIR:
#                     DIR\src\t_win32_break.exe
#   -CaseLimit N      stop a case that has not ended after N seconds, as failed (180)
#   -NoSkips          a case that is skipped fails, unless the exe lacks OpenSSL
#
# With IPERF3_ZIG set, as for build.sh, the exe and the helper are those of the build with
# Zig, which is also the compiler of the case that needs one.
#
# Without case names every case runs, but planted_dll only where CI is set. Every case
# starts its own server and prints PASS, FAIL or SKIP. The exit code is 1 if any case
# failed. Limits are generous so that a busy computer does not fail a case; they are there
# to catch hangs.
#
# Each case runs in a PowerShell of its own, in a job of Windows that ends whatever the
# case leaves running. The cases are in the folder test.
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Msys2Root = 'C:\msys64',
    [ValidateSet('x86_64', 'aarch64')][string]$Processor =
        ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture -eq 'Arm64' ? 'aarch64' : 'x86_64'),
    [string]$OldClient,
    [string]$Breaker,
    [int]$CaseLimit = 180,
    [switch]$NoSkips,
    # For test.ps1 itself: run this case here, in this folder.
    [string]$RunCase,
    [string]$Folder,
    [Parameter(Position = 0, ValueFromRemainingArguments)][string[]]$Names
)
Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$testScript = $PSCommandPath
$pwsh = [Environment]::ProcessPath
$root = Split-Path (Split-Path $PSScriptRoot)
$native = "$PSScriptRoot\test\Native.cs"
$caseFiles = 'data', 'setup', 'options', 'break', 'package', 'files', 'daemon' |
    ForEach-Object { "$PSScriptRoot\test\cases-$_.ps1" }

# --------------------------------------------------------------- one case

if ($RunCase) {
    # The console is this process's own, and hidden.
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $PSStyle.OutputRendering = 'PlainText'
    Add-Type -Path "$Folder\..\native.dll"
    . "$PSScriptRoot\test\helpers.ps1"
    foreach ($file in $caseFiles) { . $file }
    $settings = [IO.File]::ReadAllText("$Folder\..\settings.json") | ConvertFrom-Json
    foreach ($setting in $settings.PSObject.Properties) { Set-Variable $setting.Name $setting.Value }
    $dir = $Folder
    $port = $code = $programRanMs = 0
    $server = $daemon = $result = $programEnded = $serverLog = $null
    $why = ''
    $ends = 0
    try { $null = & "case_$RunCase" }
    catch {
        $fault = $_
        $why = $fault.Exception.Message
        switch ($fault.Exception.GetType().Name) {
            'SkipException' { $ends = 77 }
            'FailException' { $ends = 1 }
            default {
                # A fault of the case itself
                $why = "$($fault.Exception.GetType().Name): $why`n$($fault.InvocationInfo.PositionMessage)`n" +
                    $fault.ScriptStackTrace
                $ends = 1
            }
        }
    }
    [Console]::Out.Write($why)
    [Console]::Out.Flush()
    exit $ends
}

# ------------------------------------------------------------- what to test

# Relative paths are the caller's.
function Get-CallersPath([string]$Path) { [IO.Path]::GetFullPath($Path, $PWD.ProviderPath) }

function Stop-Usage([string]$Why) {
    [Console]::Error.WriteLine("test.ps1: $Why")
    exit 1
}

$zig = [bool]$env:IPERF3_ZIG
$suffix = $zig ? '-zig' : ''
$arm = $Processor -eq 'aarch64'
$defaultExe = "$root\dist\windows-$Processor$suffix\iperf3.exe"
$exe = $defaultExe
$Names = @($Names | Where-Object { $_ })
if ($Names -and $Names[0] -like '*.exe') {
    $exe = Get-CallersPath $Names[0]
    $Names = @($Names | Select-Object -Skip 1)
}
if (![IO.File]::Exists($exe)) { Stop-Usage "$exe not found; run contrib/windows/build.sh first" }
$OldClient = $OldClient ? (Get-CallersPath $OldClient) : $exe
if (![IO.File]::Exists($OldClient)) { Stop-Usage "-OldClient $OldClient not found" }
# build.sh puts the helper in its build folder. For a source whose path make cannot work
# with, that is under MSYS2's /tmp, and -Breaker must name it.
$Breaker = $Breaker ? (Get-CallersPath $Breaker) : "$root\build-windows$suffix\src\t_win32_break.exe"
$toolFolder = "$(Get-CallersPath $Msys2Root)\$($arm ? 'clangarm64' : 'ucrt64')\bin"
# As in toolchain.sh: the compiler, and the licences of what it puts into every exe.
$compiler = $zig ? $env:IPERF3_ZIG.Replace('/', '\') :
    "$toolFolder\$($arm ? 'aarch64-w64-mingw32-clang' : 'x86_64-w64-mingw32-gcc').exe"
$settings = @{
    exe            = $exe
    defaultExe     = $defaultExe
    oldClient      = $OldClient
    breaker        = $Breaker
    Processor      = $Processor
    machine        = $arm ? 'aa64' : '8664'
    toolFolder     = $toolFolder
    compiler       = $compiler
    licencesNeeded = @('crt', 'winpthreads') + @($arm -and !$zig ? 'compiler-rt' : @())
    zigLicences    = @($zig ? @('LICENSE', 'COPYING') : @())
}

# --------------------------------------------------------------- which cases

$together = -split '
    tcp tcp6 tcp_reverse tcp_bidir tcp_options tcp_stats congestion snd_timeout udp udp6 udp_reverse udp_multi
    udp_buffer udp_one_after_many udp_after_failure udp_stray udp_timeout setup_timeout gsro
    slow_rate bytes limit_ends blocks affinity repeat port_in_use unsupported server_warns refused busy
    busy_at_end held_connections tos connect_timeout
    json_stream break_recv openssl_config big_file mss bind_dev time_label unicode timestamps
    break_idle_server break_client break_server break_connecting
    imports machine standalone planted_dll properties version relative_paths long_path no_local_paths
    auth auth_no_console time_limit file pidfile json logfile case_limit
    daemon daemon_json daemon_during_test daemon_end_session daemon_twice daemon_relative daemon_bad_log
    daemon_break'
if ($arm) { $together += 'frame_pointers' }
# These measure time or rate, so nothing runs beside them.
$alone = -split 'tcp_128 udp_128 bidir_64 bytes_paced rate ends_on_time intervals'
$byNameOnly = -split 'file_end never_ends'

$known = Select-String -Path $caseFiles -Pattern '^function case_(\w+)' | ForEach-Object { $_.Matches[0].Groups[1].Value }
$unlisted = $known | Where-Object { $_ -notin $together + $alone + $byNameOnly + 'frame_pointers' }
if ($unlisted) { Stop-Usage "no list here has the case $unlisted" }
if ($Names) {
    $unknown = $Names | Where-Object { $_ -notin $known }
    if ($unknown) { Stop-Usage "no such case: $unknown" }
    $alone = @($Names | Where-Object { $_ -in $alone })
    $together = @($Names | Where-Object { $_ -notin $alone })
}
elseif (!$env:CI) {
    # planted_dll writes false DLLs, which security software may object to.
    $together = $together -ne 'planted_dll'
    'SKIP  planted_dll: it writes false DLLs, which security software may object to; to run it: test.ps1 planted_dll'
}

# ------------------------------------------------------------------ runner

# The end of a file of a case, indented
function Get-Tail([string]$Path, [int]$Count, [string]$Indent, [int]$Width = 300) {
    try {
        $stream = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        try {
            $null = $stream.Seek([math]::Max(0, $stream.Length - 20000), [IO.SeekOrigin]::Begin)
            $text = [IO.StreamReader]::new($stream).ReadToEnd()
        }
        finally { $stream.Dispose() }
    }
    catch { return }
    $text.TrimEnd() -split '\r?\n' -ne '' | Select-Object -Last $Count |
        ForEach-Object { $Indent + $_.Substring(0, [math]::Min($Width, $_.Length)) }
}

# A case that has not ended: say what it was doing.
function Show-StoppedCase($Case) {
    "      its last steps, each with the time it began:"
    Get-Tail "$($Case.Folder)\steps" 25 '        '
    foreach ($file in [IO.Directory]::GetFiles($Case.Folder)) {
        if ([IO.Path]::GetFileName($file) -in 'why', 'steps', 'note', 'times') { continue }
        $tail = @(Get-Tail $file 5 '        ')
        if ($tail) { "      the end of $([IO.Path]::GetFileName($file)):"; $tail }
    }
    '      its programs then:'
    foreach ($id in $Case.Job.Pids()) {
        try {
            $process = [Diagnostics.Process]::GetProcessById($id)
            $states = $process.Threads | ForEach-Object { $_.ThreadState -eq 'Wait' ? "$($_.WaitReason)" : "$($_.ThreadState)" } |
                Group-Object -NoElement | ForEach-Object { "$($_.Count) $($_.Name)" }
            "        process $id $($process.ProcessName): $($process.TotalProcessorTime.TotalSeconds) s of CPU time, " +
            "threads: $($states -join ', ')"
        }
        catch { "        process ${id}: $($_.Exception.Message)" }
    }
}

function Start-Case([string]$Name) {
    $folder = "$tmp\$Name"
    $null = [IO.Directory]::CreateDirectory($folder)
    $job = [Iperf3Test.Job]::new()
    $none = [NullString]::Value
    [pscustomobject]@{
        Name    = $Name
        Folder  = $folder
        Job     = $job
        Clock   = [Diagnostics.Stopwatch]::StartNew()
        Program = [Iperf3Test.Program]::Start($pwsh,
            @('-NoProfile', '-NonInteractive', '-File', $testScript, '-RunCase', $Name, '-Folder', $folder),
            $root, "$folder\why", $none, $none, [Iperf3Test.Program]::NoWindow, $job)
    }
}

# Print the result of a case that has ended, or end it. Sets $failed.
function Complete-Case($Case) {
    $name = $Case.Name
    $took = $Case.Clock.Elapsed.TotalSeconds.ToString('F1', [cultureinfo]::InvariantCulture) + ' s'
    $ended = $Case.Program.HasExited
    $why = (Get-Tail "$($Case.Folder)\why" 1000 '' 4000) -join "`n"
    if (!$ended) {
        $script:failed = $true
        "FAIL  ${name}: did not end within $CaseLimit s; it had written: $why"
        Show-StoppedCase $Case
    }
    elseif ($Case.Program.ExitCode -eq 0) { "PASS  $name  ($took)" }
    elseif ($Case.Program.ExitCode -eq 77) {
        "SKIP  ${name}: $why"
        if ($NoSkips -and $why -ne 'built without OpenSSL') {
            $script:failed = $true
            "FAIL  ${name}: skipped, and -NoSkips is given"
        }
    }
    else {
        $script:failed = $true
        "FAIL  ${name}: $(if ($why) { $why } else { "its PowerShell ended with code $($Case.Program.ExitCode)" })"
        "      after $took; its last steps, each with the time it began:"
        Get-Tail "$($Case.Folder)\steps" 15 '        '
    }
    Get-Tail "$($Case.Folder)\times" 100 '      '
    Get-Tail "$($Case.Folder)\note" 100 '      '
    # Whatever it left running, such as its server, ends here.
    $Case.Job.End()
    $null = $Case.Program.Wait(10000)
    $Case.Program.Dispose()
    $Case.Job.Dispose()
}

# Run these cases, so many at once.
function Invoke-Cases([string[]]$Cases, [int]$AtOnce) {
    $waiting = [Collections.Generic.Queue[string]]::new()
    foreach ($case in $Cases) { $waiting.Enqueue($case) }
    while ($waiting.Count -or $running.Count) {
        while ($waiting.Count -and $running.Count -lt $AtOnce) { $running.Add((Start-Case $waiting.Dequeue())) }
        Start-Sleep -Milliseconds 50
        foreach ($case in @($running)) {
            if ($case.Program.HasExited -or $case.Clock.Elapsed.TotalSeconds -ge $CaseLimit) {
                Complete-Case $case
                $null = $running.Remove($case)
            }
        }
    }
}

$failed = $false
$running = [Collections.Generic.List[object]]::new()
# GetFullPath also gives the long form of a folder like RUNNER~1, as programs see it.
$tmp = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) "iperf3-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"))
$null = [IO.Directory]::CreateDirectory($tmp)
$tmp = [IO.Path]::GetFullPath($tmp)
try {
    # Once as a file for the cases, and once in memory for this process, which could not
    # remove a file that it has loaded.
    Add-Type -Path $native -OutputAssembly "$tmp\native.dll"
    Add-Type -Path $native
    [IO.File]::WriteAllText("$tmp\settings.json", ($settings | ConvertTo-Json))

    # What the run has to work with, to compare one run with another
    # Get-ItemProperty reads every value of the key, and fails on one of them on GitHub's
    # x86_64 computers.
    $cpu = [Microsoft.Win32.Registry]::GetValue(
        'HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\CentralProcessor\0', 'ProcessorNameString', '')
    "test.ps1: $([Environment]::ProcessorCount) processors, $("$cpu".Trim()), PowerShell $($PSVersionTable.PSVersion)"

    Invoke-Cases $together 4
    Invoke-Cases $alone 1
}
finally {
    foreach ($case in $running) { $case.Job.Dispose() }
    # Windows may need a moment until the files of a program that was ended are free.
    foreach ($try in 1..20) {
        try { [IO.Directory]::Delete($tmp, $true); break }
        catch { Start-Sleep -Milliseconds 250 }
    }
}
exit ($failed ? 1 : 0)
