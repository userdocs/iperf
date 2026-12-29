#!/bin/bash
# Checks the build without OpenSSL: it builds, its unit tests pass, and the exe
# is standalone, has no authentication and runs tests.
#
# Run it in the MSYS2 UCRT64 shell. It keeps its build folder, so that build.sh
# compiles only what changed. With IPERF3_ZIG set, as for build.sh, it checks
# the build with Zig, in folders of its own.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
. "$root/contrib/windows/gate-common.sh"
cd "$root"

die() { echo "FAIL  $*"; exit 1; }

# Build under the folder that build.sh uses, which is not build-windows/ if the
# path has spaces. build.sh refuses that folder if it has something in it but not
# its marker, so leave the marker if it is new or empty.
base=$(default_build_dir "$root")$tc_suffix
mkdir -p "$base"
[ -n "$(ls -A "$base")" ] || : >"$base/.iperf3-build"

build=$base/no-openssl
exe=dist/no-openssl$tc_suffix/iperf3.exe
contrib/windows/build.sh --no-openssl --check --build-dir "$build" --dist-dir "${exe%/*}"

version=$("$exe" --version)
[[ $version != *authentication* ]] || die "the exe has authentication: $version"

loopback "$root" -Breaker "$(cygpath -w "$build/src/t_win32_break.exe")" "$exe" \
    unsupported imports machine standalone tcp udp_multi

echo "PASS  no-openssl"
