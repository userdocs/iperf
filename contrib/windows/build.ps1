# Builds iperf3 from PowerShell: runs contrib\windows\build.sh in the MSYS2
# shell for the processor of Windows, CLANGARM64 on ARM64 and UCRT64 otherwise,
# and returns its exit code. Works with Windows PowerShell 5.1 and later.
#
#   build.ps1 [-Msys2Root DIR] [options of build.sh]
#
# There is no param block, so that PowerShell does not try to read the options
# of build.sh as its own.

# The caller may have set 'Stop', which would end the script at the first line
# that build.sh writes to stderr.
$ErrorActionPreference = 'Continue'

$msys2 = 'C:\msys64'
$options = @()
for ($i = 0; $i -lt $args.Count; $i++) {
    if ([string]$args[$i] -match '^-Msys2Root:?$') {
        if ($i + 1 -ge $args.Count) {
            [Console]::Error.WriteLine('build.ps1: -Msys2Root needs a folder')
            exit 2
        }
        $msys2 = [string]$args[++$i]
    } else {
        $options += [string]$args[$i]
    }
}

if (-not (Test-Path -PathType Leaf "$msys2\usr\bin\bash.exe")) {
    [Console]::Error.WriteLine("build.ps1: no MSYS2 in $msys2. Install it from https://www.msys2.org/ or use -Msys2Root DIR.")
    exit 1
}
$bash = (Resolve-Path "$msys2\usr\bin\bash.exe").ProviderPath

# PowerShell 5.1 does not quote arguments correctly, so quote them here and hand
# the command line over unchanged with --%. MSYS2 reads it: between quotes, \\
# is one backslash and \" is a quote.
function ConvertTo-Argument([string]$Value) {
    '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"'
}
$script = $PSScriptRoot.Replace('\', '/') + '/build.sh'
$line = (@('-l', $script) + $options | ForEach-Object { ConvertTo-Argument $_ }) -join ' '

# PowerShell 7.3 and later would quote that line again.
$PSNativeCommandArgumentPassing = 'Legacy'

# The shell for the processor of Windows. Not $env:PROCESSOR_ARCHITECTURE, which
# is that of this PowerShell: one for x86_64 says AMD64 on ARM64 Windows too.
$processor = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
$msystem = if ($processor -eq 'ARM64') { 'CLANGARM64' } else { 'UCRT64' }

$saved = $env:MSYSTEM, $env:CHERE_INVOKING, $env:IPERF3_BUILD_ARGUMENTS
try {
    $env:MSYSTEM = $msystem
    # Stay in the current folder, so that relative folders mean what they say.
    $env:CHERE_INVOKING = '1'
    $env:IPERF3_BUILD_ARGUMENTS = $line
    & $bash --% %IPERF3_BUILD_ARGUMENTS%
    $code = $LASTEXITCODE
} finally {
    $env:MSYSTEM, $env:CHERE_INVOKING, $env:IPERF3_BUILD_ARGUMENTS = $saved
}
exit $code
