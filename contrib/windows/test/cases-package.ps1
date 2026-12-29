# Cases of test.ps1: the exe as a file that is passed on, and what it loads.

# Only DLLs that are part of Windows may be needed.
function case_imports {
    $names = @([Iperf3Test.PeFile]::new($exe).Imports.Keys)
    if (!$names) { Fail 'the exe imports nothing' }
    $extra = $names -notmatch ('^(kernel32|ws2_32|crypt32|bcrypt|iphlpapi|advapi32|user32|gdi32|winmm|' +
        'api-ms-win-crt-.*)\.dll$')
    if ($extra) { Fail "needs $extra" }
}

# The exe is for the processor asked for: an ARM64 computer also runs an x86_64 exe.
function case_machine {
    $found = [Iperf3Test.PeFile]::new($exe).Machine
    if ($found -ne $machine) { Fail "the exe is for machine $found, not $machine" }
}

function case_standalone {
    Copy-Item -LiteralPath $exe "$dir\copy.exe"
    $start = [Diagnostics.ProcessStartInfo]::new("$dir\copy.exe", '--version')
    $start.WorkingDirectory = $dir
    $start.RedirectStandardOutput = $true
    $start.Environment.Clear()
    $start.Environment['SYSTEMROOT'] = $env:SystemRoot
    $start.Environment['PATH'] = "$env:SystemRoot\System32"
    $process = [Diagnostics.Process]::Start($start)
    $said = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    if ($process.ExitCode -ne 0 -or $said -cnotmatch '(?m)^iperf 3') {
        Fail "exit code $($process.ExitCode): $said"
    }
    # Whoever passes the exe on must include the licences, that of the MinGW-w64 runtime
    # among them. An exe from "make install" has no licenses folder.
    $licences = Join-Path (Split-Path $exe) licenses
    if (![IO.Directory]::Exists($licences) -and $exe -ne $defaultExe) { return }
    if (![IO.File]::Exists("$licences\crt\COPYING.MinGW-w64-runtime.txt")) {
        Fail "no MinGW-w64 runtime licence in $licences"
    }
    # And those of whatever else the compiler puts into every exe, and of OpenSSL, which
    # is in the exe with authentication.
    foreach ($name in $licencesNeeded + ($said.Contains('authentication') ? @('openssl') : @())) {
        if (!(Get-ChildItem -LiteralPath "$licences\$name" -ErrorAction Ignore)) { Fail "no $name licence in $licences" }
    }
    # And Zig's own, for what Zig puts into an exe that it builds.
    foreach ($name in $zigLicences) {
        if (![IO.File]::Exists("$licences\zig\$name")) { Fail "no zig licence $name in $licences" }
    }
}

# What Windows shows as the properties of the file
function case_properties {
    $version = ((Get-Version) -split '\s+')[1]
    $found = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe)
    $said = "name '$($found.ProductName)', file '$($found.FileVersion)', " +
        "number $($found.FileMajorPart).$($found.FileMinorPart), legal '$($found.LegalCopyright)'"
    if ($found.ProductName -cne 'iperf3') { Fail "wrong name: $said" }
    if (!"$($found.FileVersion)".StartsWith($version) -or
        "$version" -cnotmatch "^$($found.FileMajorPart)\.$($found.FileMinorPart)(\D|$)") {
        Fail "not version ${version}: $said"
    }
    if ("$($found.LegalCopyright)" -cnotmatch 'Copyright') { Fail "no copyright: $said" }
}

# --version names what the exe was built from.
function case_version {
    $said = Get-Version
    if ($said.Contains('authentication') -and $said -cnotmatch '(?m)^OpenSSL \d+\.') {
        Fail "no OpenSSL version: $said"
    }
    # Only build.sh knows the commit, and only in a clone.
    if (!(Test-Path "$root\.git") -or $exe -ne $defaultExe) { return }
    $commit = & git -C $root describe --always
    if ($LASTEXITCODE -ne 0) { Fail 'git describe failed' }
    if ($said -cnotmatch "(?m)^Git commit: $([regex]::Escape($commit))(-dirty)?\r?$") {
        Fail "not commit $commit, run contrib/windows/build.sh again: $said"
    }
}

# A relative path to the exe, to -OldClient or to -Breaker is taken from the folder that
# test.ps1 is run in, not from the root of the source. break_recv needs the helper and
# the unit test program beside it, and nothing from the network.
function case_relative_paths {
    Assert-Breaker
    $null = New-Item -ItemType Directory "$dir\sub"
    Copy-Item -LiteralPath $exe "$dir\sub\copy.exe"
    Copy-Item -LiteralPath $breaker "$dir\sub\t_win32_break.exe"
    Copy-Item -LiteralPath ($breaker -replace '_break\.exe$', '.exe') "$dir\sub\t_win32.exe"
    Push-Location -LiteralPath $dir
    $ended = Invoke-Program 120 $pwsh @('-NoProfile', '-File', $testScript, '-OldClient', 'sub\copy.exe',
        '-Breaker', 'sub\t_win32_break.exe', 'sub\copy.exe', 'version', 'break_recv') "$dir\out"
    Pop-Location
    $said = Read-Text "$dir\out"
    if ($ended -ne 0 -or $said -cnotmatch '(?m)^PASS  version' -or $said -cnotmatch '(?m)^PASS  break_recv') {
        Fail "exit code ${ended}: $said"
    }
    # The stop of the break_recv in there, which runs beside busier cases than the one out
    # here.
    foreach ($line in Find-Lines "$dir\out" '^ *limit ') {
        [IO.File]::AppendAllText("$dir\times", "in there, $($line.Trim())`n")
    }
}

# A file name longer than the 260 characters that Windows allowed for long
function case_long_path {
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem'
    if ((Get-ItemProperty $key).LongPathsEnabled -ne 1) { Skip 'LongPathsEnabled is 0' }
    $name = '0' * 100
    $null = [IO.Directory]::CreateDirectory("$dir\$name\$name")
    $long = "$dir\$name\$name\$name"
    Start-Server
    Invoke-TextClient 15 @('-t', '1', '--logfile', $long)
    if ($code -ne 0) { Fail "exit code ${code}: $(Get-End "$dir\out")" }
    if (!(Read-Text $long).Contains('iperf Done')) { Fail "incomplete log: $(Get-End $long)" }
}

# The file with the symbols that build.sh makes beside the exe
function Get-SymbolFile {
    if (![IO.File]::Exists("$exe.debug")) {
        if ($exe -ne $defaultExe) { Skip 'not built by build.sh' }
        Fail 'no iperf3.exe.debug beside the exe'
    }
    "$exe.debug"
}

# The address of a function of the exe, in hex
function Get-Address([string]$Name) {
    $line = (Get-ToolOutput nm (Get-SymbolFile)) -cmatch "^[0-9a-f]+ \w $Name$" | Select-Object -First 1
    if (!$line) { Fail "no $Name in iperf3.exe.debug" }
    ($line -split ' ')[0]
}

# The exe and its symbols must not tell where it was built.
function case_no_local_paths {
    $symbols = Get-SymbolFile
    $build = Split-Path (Split-Path $breaker)
    # Without the build folder there is no path to look for.
    if (![IO.Directory]::Exists($build)) { Skip "no build folder $build; name its t_win32_break.exe with -Breaker" }
    if ((Read-Lines "$build\.setup") -ccontains 'debug=yes') {
        Skip 'built with --debug, which keeps the paths for the debugger'
    }
    # As Windows writes it, with the other slash, and as MSYS2 writes it
    $slashes = $build.Replace('\', '/')
    $paths = $build, $slashes, ($slashes -replace '^([a-z]):', '/$1')
    foreach ($file in $exe, $symbols) {
        $bytes = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($file))
        foreach ($path in $paths) {
            $path = [Text.Encoding]::Latin1.GetString([Text.Encoding]::UTF8.GetBytes($path))
            if ($bytes.Contains($path, [StringComparison]::OrdinalIgnoreCase)) {
                Fail "$(Split-Path -Leaf $file) names the build folder, as $path"
            }
        }
    }
    $sections = [Iperf3Test.PeFile]::new($exe).Sections
    if ($sections -cnotcontains '.gnu_debuglink') { Fail "no debug link in the exe: $sections" }
    if ($sections -cmatch 'debug_info') { Fail "the exe still has its symbols: $sections" }
    $line = Get-ToolOutput addr2line @('-e', $symbols, "0x$(Get-Address main)")
    if ("$line" -cnotmatch 'main\.c:\d+') { Fail "no source line: $line" }
}

# On ARM64 build.sh keeps the frame pointers, and then the exe's own functions do keep
# them: each of these two points x29 at its frame in its first instructions. Without the
# flag clang's code for ARM64 leaves x29 alone: an exe built that way failed this case in
# run 52409509363 on GitHub. The names are in iperf3.exe.debug, and the code is in the exe.
function case_frame_pointers {
    if ($Processor -ne 'aarch64') { Skip 'only for ARM64' }
    foreach ($name in 'main', 'iperf_new_test') {
        $address = [Convert]::ToUInt64((Get-Address $name), 16)
        # Its first 16 instructions, of 4 bytes each
        $code = (Get-ToolOutput objdump @('-d', "--start-address=0x$($address.ToString('x'))",
                "--stop-address=0x$(($address + 64).ToString('x'))", $exe)) -cmatch '^\s*[0-9a-f]+:'
        if (!$code) { Fail "objdump shows no code at 0x$($address.ToString('x')), where $name is" }
        if (!($code -cmatch '(mov|add)\s+x29, sp')) { Fail "$name keeps no frame pointer; it starts with: $code" }
    }
}

# ------------------------------------------------- false DLLs beside the exe

# Whether iperf3 asked for one load of the false DLL $Self, from its stack: the module of
# each frame from the DLL outwards, "?" for code that belongs to no module, "cut" if the
# stack did not fit. The load is passed over only if
#   - a module outside the Windows folder and $Folder is on the stack;
#   - no module in $Folder is, $Self excepted, and none of the Windows folder but ntdll,
#     kernelbase and kernel32;
#   - the frame nearest to these loader functions belongs to a module;
#   - the stack is whole.
# Anything else, or anything in doubt, counts against iperf3. Module is that of $Folder or
# of Windows that asked, or else the first from elsewhere.
function Resolve-Load([string[]]$Stack, [string]$Windows, [string]$Folder, [string]$Self) {
    $loader = @($Self) + ('ntdll', 'kernelbase', 'kernel32' | ForEach-Object { "$Windows\system32\$_.dll" })
    $ignore = [StringComparison]::OrdinalIgnoreCase
    $nearest = $asked = $outside = $null
    $doubt = $false
    foreach ($frame in $Stack) {
        if ($loader -contains $frame) { continue }
        $nearest ??= $frame
        if ($frame.StartsWith("$Windows\", $ignore) -or $frame.StartsWith("$Folder\", $ignore)) { $asked ??= $frame }
        elseif ($frame -match '^[a-z]:\\') { $outside ??= $frame }
        elseif ($frame -ne '?') { $doubt = $true }
    }
    [pscustomobject]@{
        Passed = $outside -and !$asked -and !$doubt -and $nearest -ne '?'
        Module = $asked ?? $outside
    }
}

# That rule on stacks written down, so that it is tried whether or not this computer has
# software that hooks the loader
function Test-WrittenStacks {
    $self = 'C:\t\planted\dpapi.dll'; $control = 'C:\t\planted\control.exe'
    $ntdll = 'C:\WINDOWS\SYSTEM32\ntdll.dll'; $kernelbase = 'C:\WINDOWS\System32\KERNELBASE.dll'
    $kernel32 = 'C:\WINDOWS\System32\KERNEL32.DLL'; $ws2 = 'C:\WINDOWS\System32\WS2_32.dll'
    $hook = 'C:\Program Files\Security\hook64.dll'; $hook2 = 'C:\Program Files\Security\other64.dll'
    $stacks = @(
        # Seen on a computer with such software, names changed and repeats left out. It
        # ends in the code of the hook, which belongs to no module.
        @('injected code', $true, $hook,
            @($self, $self, $ntdll, $ntdll, $kernelbase, $hook, $hook, $hook2, '?')),
        @('a load on a thread of injected code', $true, $hook,
            @($self, $ntdll, $kernelbase, $hook, $kernel32, $ntdll)),
        @('a hook between the exe and the loader', $false, $control,
            @($self, $ntdll, $kernelbase, $hook, $control, $control, $kernel32, $ntdll)),
        @('a hook between ws2_32 and the loader, on a thread of Windows', $false, $ws2,
            @($self, $ntdll, $kernelbase, $hook, $ws2, $ntdll, $kernel32, $ntdll)),
        @('cut at the limit', $false, $hook, @($self, $ntdll, $kernelbase, $hook, $hook, 'cut')),
        @('no known module nearest to the loader', $false, $hook,
            @($self, $ntdll, $kernelbase, '?', $hook, $kernel32, $ntdll)),
        @('loaded as the exe starts', $false, $null, @($self, $ntdll, $ntdll)))
    foreach ($test in $stacks) {
        $name, $passed, $module, $stack = $test
        $load = Resolve-Load $stack 'C:\WINDOWS' 'C:\t\planted' 'C:\t\planted\DPAPI.DLL'
        if ($load.Passed -ne $passed -or $load.Module -ne $module) {
            Fail "the stack '$name': passed over is $($load.Passed), asked by '$($load.Module)'"
        }
    }
}

# Each false DLL leaves a file with the stack of each load. Software such as some antivirus
# products puts its own code into every program, and that code may load a DLL by name
# before iperf3 runs. Such a load is noted and passed over. All others count against iperf3.
function Assert-NoPlantedDll([string]$When) {
    $found = foreach ($file in [IO.Directory]::GetFiles("$dir\planted", '*.loaded')) {
        $name = [IO.Path]::GetFileNameWithoutExtension($file)
        $lines = @(Read-Lines $file)
        # An empty file is a load whose stack could not be written.
        if (!$lines) { $name }
        $stack = @()
        foreach ($line in $lines) {
            if ($line -cne 'end') { $stack += $line; continue }
            $load = Resolve-Load $stack $env:SystemRoot "$dir\planted" "$dir\planted\$name"
            if ($load.Passed) {
                $note = "$name was loaded by $($load.Module), not by iperf3"
                if ($stack -contains '?') { $note += '; caller may be hidden' }
                if ((Read-Lines "$dir\note") -cnotcontains $note) { Note $note }
            }
            else { "$name (by $($load.Module ?? 'an unknown caller')) [stack: $($stack -join ' | ') | end]" }
            $stack = @()
        }
        if ($stack) { "$name (stack not written whole) [stack: $($stack -join ' | ')]" }
        [IO.File]::Delete($file)
    }
    if ($found) { Fail "${When}: loaded from beside the exe: $($found -join ', ')" }
}

# Whether outsider.dll is on a stack of a .loaded file, or a stack ends in "?": a hook may
# hide the caller there. A load of cryptbase.dll by the hook alone says nothing about
# outsider.dll's.
function Test-FromOutsider([string]$Stacks) { $Stacks -match '(?m)\\outsider\.dll$|^\?\nend$' }

# What these two make of files written down here
function Test-WrittenFiles {
    $hook = 'C:\Program Files\Security\hook64.dll'
    $null = New-Item -ItemType Directory "$dir\planted"
    $self = "$dir\planted\cryptbase.dll"
    $tests = @(
        @('a cut-off stack', $self, 'cryptbase.dll (stack not written whole)', ''),
        @('a cut-off second stack', "$self`n$hook`nend`n$self", 'cryptbase.dll (stack not written whole)',
            "cryptbase.dll was loaded by $hook, not by iperf3"),
        @('a load by the exe', "$self`n$dir\planted\control.exe`nend`n",
            "cryptbase.dll (by $dir\planted\control.exe) [stack: $self | $dir\planted\control.exe | end]", ''),
        @('a load by a hook', "$self`n$hook`nend`n", '', "cryptbase.dll was loaded by $hook, not by iperf3"),
        @('a hidden caller', "$self`n$hook`n?`nend`n", '',
            "cryptbase.dll was loaded by $hook, not by iperf3; caller may be hidden"))
    foreach ($test in $tests) {
        $name, $text, $failure, $note = $test
        [IO.File]::WriteAllText("$self.loaded", $text)
        $said = Get-Failure { Assert-NoPlantedDll written }
        if (!$said.Contains($failure) -or !$said -ne !$failure) { Fail "${name}: '$said', not '$failure'" }
        $noted = (Read-Text "$dir\note").TrimEnd()
        if ($noted -cne $note) { Fail "${name}: the note is '$noted', not '$note'" }
        Remove-Item -LiteralPath "$dir\note" -ErrorAction Ignore
    }
    [IO.Directory]::Delete("$dir\planted")
    if (!(Test-FromOutsider "$self`nC:\t\outsider.dll`nend`n")) { Fail 'outsider.dll on the stack was not seen' }
    if (!(Test-FromOutsider "$self`n$hook`n?`nend`n")) { Fail 'a hidden caller was not allowed for' }
    if (Test-FromOutsider "$self`n$hook`nend`n") { Fail "a load by a hook alone was taken for outsider.dll's" }
}

# The DLLs that a server and a client have loaded while a TCP and then a UDP test run, with
# authentication if the exe has it. The client resolves a name, so that the DLLs for that
# are loaded as well.
function Get-LoadedDlls([string[]]$ServerLogin, [string[]]$ClientLogin) {
    foreach ($options in @(), @('-u')) {
        Start-Server (@('-1', '-B', '127.0.0.1') + $ServerLogin)
        $client = Start-Program $exe (@('-c', 'localhost', '-4', '-p', "$port", '-t', '60', '--forceflush') +
            $options + $ClientLogin) "$dir\client"
        Wait-Text 45 'connected to' "$dir\client" $client
        if (!(Measure-Lines "$dir\client" 'connected to')) { Fail "no test: $(Get-End "$dir\client")" }
        # Look at both before either is ended: the other one then ends too.
        foreach ($program in $client, $server) {
            [Diagnostics.Process]::GetProcessById($program.Id).Modules.ModuleName
        }
        $client.Kill()
        $server.Kill()
    }
}

# Start the compiler in the folder of the case, with short names: the linker cannot open a
# path with an accented letter. So it keeps its own temporary files there too.
function Start-Compiler([string[]]$Arguments, [string]$Output) {
    $path = $env:PATH
    $env:PATH = "$toolFolder;$path"
    $env:TMPDIR = '.'
    Push-Location -LiteralPath $dir
    try {
        if ($env:IPERF3_ZIG) {
            $Arguments = @('cc', '-target', "$Processor-windows-gnu", '-gdwarf32', '-fno-sanitize=undefined') + $Arguments
        }
        Start-Program $compiler $Arguments $Output
    }
    finally {
        Pop-Location
        $env:PATH = $path
        $env:TMPDIR = $null
    }
}

# A DLL beside the exe must not be loaded, whether the exe imports it or it is looked for
# by name while the exe runs. Windows itself takes the KnownDLLs from System32, so the
# false ones have the names of all the others.
function case_planted_dll {
    Test-WrittenStacks
    Test-WrittenFiles
    if (![IO.File]::Exists($compiler)) { Skip "no compiler to build the false DLLs: $compiler" }
    $key = Get-Item 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\KnownDLLs'
    $known = $key.GetValueNames() | ForEach-Object { "$($key.GetValue($_))".ToLowerInvariant() }
    if ($known -notcontains 'kernel32.dll') { Fail 'cannot read the KnownDLLs list' }
    $serverLogin = $clientLogin = @()
    if (Test-Authentication) {
        New-Credentials
        $serverLogin = "--rsa-private-key-path=$dir\private.pem", "--authorized-users-path=$dir\users.csv"
        $clientLogin = '--username=mario', "--rsa-public-key-path=$dir\public.pem"
        $env:IPERF3_PASSWORD = 'luigi'
    }

    # One false DLL under all the names. It has every function that the exe imports from
    # them, or Windows would give up before running DllMain, and SystemFunction036, which
    # the random numbers need from cryptbase.
    $imports = [Iperf3Test.PeFile]::new($exe).Imports
    $functions = @('SystemFunction036') + @(foreach ($name in $imports.Keys) {
            if ($known -notcontains $name -and !$name.StartsWith('api-ms-')) { $imports[$name] }
        })
    [IO.File]::WriteAllText("$dir\planted.def",
        "EXPORTS`n" + (($functions | Sort-Object -Unique -CaseSensitive | ForEach-Object { "$_=planted_stub`n" }) -join ''))
    $null = New-Item -ItemType Directory "$dir\planted"
    Copy-Item "$PSScriptRoot\planted.c", "$PSScriptRoot\control.c", "$PSScriptRoot\outsider.c" $dir
    # That these DLLs do get loaded by a program that does nothing against it, and that
    # such a load counts, also with a module from elsewhere between the program and the
    # loader, is shown with control.exe. It stands for iperf3.exe, so it gets the flags
    # that build.sh adds. outsider.dll gets none of them: code from elsewhere may keep no
    # frame pointers, and the stack that the false DLL writes must show the program behind
    # such code too.
    $flags = $Processor -eq 'aarch64' ? @('-fno-omit-frame-pointer') : @()
    $builds = @(
        (Start-Compiler @('-shared', '-o', 'planted.dll', 'planted.c', 'planted.def') "$dir\build-planted"),
        (Start-Compiler ($flags + @('-o', 'planted/control.exe', 'control.c')) "$dir\build-control"),
        (Start-Compiler @('-shared', '-o', 'outsider.dll', 'outsider.c') "$dir\build-outsider"))

    $modules = @(Get-LoadedDlls $serverLogin $clientLogin)
    if ($modules -notcontains 'mswsock.dll') { Fail "incomplete list of loaded DLLs: $modules" }
    foreach ($build in $builds) {
        if ((Wait-Program $build 120) -ne 0) {
            Fail "cannot build the false DLLs: $('planted', 'control', 'outsider' | ForEach-Object { Get-End "$dir\build-$_" 10 })"
        }
    }
    # cryptbase (for random numbers) and zlib1 (for OpenSSL) are looked for by name; they
    # are listed here so that they are tried on every computer.
    $names = ($modules + @('cryptbase.dll', 'zlib1.dll') + @($imports.Keys)).ToLowerInvariant() | Sort-Object -Unique |
        Where-Object { $_.EndsWith('.dll') -and !$_.StartsWith('api-ms-') -and $known -notcontains $_ }
    foreach ($name in $names) { Copy-Item -LiteralPath "$dir\planted.dll" "$dir\planted\$name" }

    Push-Location -LiteralPath $dir
    $loaded = "$dir\planted\cryptbase.dll.loaded"
    foreach ($option in '', 'call', 'own', 'thread') {
        $ended = Invoke-Program 30 "$dir\planted\control.exe" (Split-Options $option) "$dir\control"
        $stack = Read-Text $loaded
        if (!$stack) { Fail "control.exe '$option' did not load the false DLL: exit code $ended" }
        $said = Get-Failure { Assert-NoPlantedDll control }
        $noted = Read-Text "$dir\note"
        if ($option -ne 'thread') {
            if (!$said) { Fail "a load by the program itself was passed over ($option): ${noted}; stack: $stack" }
            if (!$said.ToLower().Contains("cryptbase.dll (by $dir\planted\control.exe)".ToLower())) {
                Fail "control.exe was not named as the caller ($option): ${said}; stack: $stack"
            }
        }
        elseif ($said) { Fail "a load by a module from elsewhere: ${said}; stack: $stack" }
        elseif ($noted -cnotmatch '(?m)^cryptbase\.dll was loaded by .*, not by iperf3(; caller may be hidden)?$') {
            Fail "the outside module was not named: $noted"
        }
        elseif (!(Test-FromOutsider $stack)) {
            Fail "the load passed over was not outsider.dll's: ${noted}; stack: $stack"
        }
        Get-ChildItem "$dir\planted\*.loaded", "$dir\note" -ErrorAction Ignore | Remove-Item
    }
    Pop-Location

    Copy-Item -LiteralPath $exe "$dir\planted\copy.exe"
    $script:exe = "$dir\planted\copy.exe"
    $null = Get-Version
    Assert-NoPlantedDll '--version'
    foreach ($options in @(), @('-u')) {
        Start-Server (@('-1', '-B', '127.0.0.1') + $serverLogin)
        Invoke-Client 20 (@('-c', 'localhost', '-4', '-t', '1') + $options + $clientLogin)
        Assert-NoPlantedDll "a test with '$options'"
        Assert-Client "a test with '$options'"
        Assert-Received
        Wait-ServerEnd
        Assert-NoPlantedDll "a test with '$options'"
    }
}
