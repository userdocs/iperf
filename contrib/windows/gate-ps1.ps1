#Requires -Version 7
# Checks build.ps1 with Windows PowerShell 5.1 and with PowerShell 7. It builds
# nothing: every call ends in an option or folder check.
#
#   gate-ps1.ps1 [-Msys2Root DIR]
#
# Give -Msys2Root if MSYS2 is not in C:\msys64, as on a CI runner.
param([string]$Msys2Root)
$ErrorActionPreference = 'Stop'
# An empty value, from a variable that is not set, must not mean C:\msys64.
if ($PSBoundParameters.ContainsKey('Msys2Root') -and -not $Msys2Root) {
    Write-Host 'FAIL  -Msys2Root is empty; give the MSYS2 folder, or leave the option out'
    exit 1
}
# What every call of build.ps1 that does not test -Msys2Root itself is given.
$msys2 = @(); if ($Msys2Root) { $msys2 = '-Msys2Root', $Msys2Root }
$given = $Msys2Root ? $Msys2Root : 'C:\msys64'
$script = Join-Path $PSScriptRoot 'build.ps1'
$env:MSYSTEM = $null
$env:CHERE_INVOKING = $null
$tmp = Join-Path ([IO.Path]::GetTempPath()) "iperf3-ps1-$PID"
$own = Join-Path $tmp 'own folder'
New-Item -ItemType Directory -Force $own | Out-Null
Set-Content (Join-Path $own 'keep') 'keep'
# No space here, so that only the missing marker can protect this folder.
$mine = Join-Path $tmp 'mine'
New-Item -ItemType Directory -Force $mine | Out-Null
Set-Content (Join-Path $mine 'keep') 'keep'
# A copy of the scripts in a folder with a space and a non-ASCII letter.
$copy = Join-Path $tmp "with space $([char]0xFC)"
New-Item -ItemType Directory -Force $copy | Out-Null
Copy-Item (Join-Path $PSScriptRoot '*') $copy
$script:failed = 0

function Test-Call($Name, $Shell, $Arguments, $Code, $Wanted) {
    $out = (& $Shell -NoProfile -ExecutionPolicy Bypass @Arguments 2>&1 | Out-String)
    if ($LASTEXITCODE -eq $Code -and $out.Contains($Wanted)) { Write-Host "ok    $Shell $Name"; return }
    Write-Host "FAIL  $Shell ${Name}: exit $LASTEXITCODE (expected $Code), expected '$Wanted' in:"
    Write-Host $out
    $script:failed++
}

try {
    foreach ($shell in 'powershell', 'pwsh') {
        $bare = @('-File', $script)
        $file = $bare + $msys2
        Test-Call 'help' $shell ($file + '--help') 0 'Usage: contrib/windows/build.sh'
        Test-Call 'unknown option' $shell ($file + '--wrong') 2 'Usage:'
        Test-Call 'missing MSYS2' $shell ($bare + '-Msys2Root', 'C:\none') 1 'C:\none'
        Test-Call 'missing MSYS2, spaces' $shell ($bare + '-Msys2Root', 'C:\no such') 1 'C:\no such'
        Test-Call 'no MSYS2 folder' $shell ($bare + '-Msys2Root') 2 '-Msys2Root needs'
        Test-Call 'given MSYS2' $shell ($bare + '-Msys2Root', $given, '--help') 0 'Usage:'
        # Each argument must reach build.sh whole and unchanged.
        Test-Call 'quotes and wildcard' $shell ($file + '--wrong "x" *') 2 'unknown option: --wrong "x" *'
        Test-Call 'double backslash' $shell ($file + '--wrong\\srv\a\\') 2 'unknown option: --wrong\\srv\a\\'
        Test-Call 'trailing backslash' $shell ($file + '--clean', '--build-dir', "$own\") 1 '/own folder'
        # The variables are for the build only.
        $option = if ($Msys2Root) { "-Msys2Root '$Msys2Root'" }
        $command = "& '$script' $option --help | Out-Null; 'left=[' + `$env:MSYSTEM + `$env:CHERE_INVOKING + ']'"
        Test-Call 'environment' $shell ('-Command', $command) 0 'left=[]'
        Test-Call 'not made by build.sh' $shell ($file + '--clean', '--build-dir', $mine) 1 'was not made by build.sh'
        Push-Location $copy
        $copied = @('-File', (Join-Path $copy 'build.ps1')) + $msys2
        Test-Call 'space and non-ASCII folder' $shell ($copied + '--help') 0 'Usage:'
        Pop-Location
        # An option is not the value of the one before it.
        Test-Call 'target without name' $shell ($file + '--target', '--check') 2 '--target needs a name'
        Test-Call 'build folder without name' $shell ($file + '--build-dir', '--clean') 2 '--build-dir needs a folder'
        Test-Call 'dist folder without name' $shell ($file + '--dist-dir') 2 '--dist-dir needs a folder'
        # --target stops after make, so these would be left out without a word.
        # $mine stops the call if build.sh takes them, so that nothing is built.
        $target = $file + '--build-dir', $mine, '--target', 'x'
        Test-Call 'target with check' $shell ($target + '--check') 2 '--target does not go with'
        Test-Call 'target with dist folder' $shell ($target + '--dist-dir', $own) 2 '--target does not go with'
    }
    # build.sh configures again, and the gates start a new cache, when what
    # configure_inputs hashes changes. Any edit of a src/win32 header counts.
    $root = Join-Path $PSScriptRoot '..\..'
    $inputs = Join-Path $tmp 'inputs'
    New-Item -ItemType Directory -Force "$inputs\config" | Out-Null
    Copy-Item "$root\configure.ac" $inputs
    Copy-Item "$root\config\*.m4" "$inputs\config"
    $levels = 'src\win32\*.h', 'src\win32\include\*.h', 'src\win32\include\*\*.h'
    foreach ($header in $levels | ForEach-Object { Get-Item "$root\$_" }) {
        $copied = Join-Path $inputs ([IO.Path]::GetRelativePath($root, $header.FullName))
        New-Item -ItemType Directory -Force (Split-Path $copied) | Out-Null
        Copy-Item $header $copied
    }
    function Get-ConfigureInputs {
        $command = 'PATH=/usr/bin; . "$1" && cd "$2" && configure_inputs'
        $out = (& "$given\usr\bin\bash.exe" -c $command bash (Join-Path $PSScriptRoot 'build-dir.sh') $inputs 2>&1 | Out-String)
        if ($LASTEXITCODE) { Write-Host "FAIL  configure inputs: $out"; $script:failed++ }
        $out
    }
    $before = Get-ConfigureInputs
    if ((Get-ConfigureInputs) -cne $before) { Write-Host 'FAIL  an unchanged tree would configure again'; $script:failed++ }
    foreach ($level in $levels) {
        $before = Get-ConfigureInputs
        Add-Content @(Get-Item "$inputs\$level")[0] '/* a comment */'
        if ((Get-ConfigureInputs) -ceq $before) { Write-Host "FAIL  an edit in $level would not configure again"; $script:failed++ }
    }
    if ((Get-ChildItem -Force $mine).Name -ne 'keep') { Write-Host 'FAIL  --clean changed a folder it did not make'; $script:failed++ }
} finally {
    Remove-Item -Recurse -Force $tmp
}
if ($script:failed) { exit 1 }
Write-Host 'PASS  ps1'
# Without this, the exit code of the last call above would be the gate's.
exit 0
