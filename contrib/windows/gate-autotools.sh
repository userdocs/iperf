#!/bin/bash
# Checks the ways to build without build.sh's help: plain autotools gives a
# standalone exe, and the archive from "make dist" has the Windows files, no
# compiled ones, and builds by itself.
#
# Run it in the MSYS2 UCRT64 shell, in a Git clone. It builds twice from
# nothing, which takes some minutes, and longer the first time.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
# Plain autotools takes the compiler of the shell, so this gate checks that one.
unset IPERF3_ZIG
. "$root/contrib/windows/gate-common.sh"
tmp=$(mktemp -d)
trap '[ $? = 0 ] || rm -f "${cache-}"; rm -rf "$tmp"' EXIT

die() { echo "FAIL  $*"; exit 1; }
# took NAME: how long the part that just ended ran
took() { echo "$1 took $((SECONDS - since)) s"; since=$SECONDS; }
since=$SECONDS

# What a clone would hold, with the changes not yet committed.
mkdir "$tmp/src"
git -C "$root" ls-files -z -co --exclude-standard |
    (cd "$root" && while IFS= read -r -d '' file; do
        [ ! -f "$file" ] || printf '%s\0' "$file"
    done | tar -cf - --null -T -) | tar -xf - -C "$tmp/src"

# 1. Plain autotools.
cd "$tmp/src"
autoreconf -fi
configure_cache . autotools-plain
./configure
make
make install DESTDIR="$tmp/src/out"
exe=$(find "$tmp/src/out" -name iperf3.exe)
[ -x "$exe" ] || die "make install put no iperf3.exe under out/"
cases="imports machine standalone properties"
# planted_dll writes false DLLs, which security software may object to, so run it
# for this exe only on GitHub, as test.ps1 does by itself.
if [ -n "${CI-}" ]; then cases+=" planted_dll"; else echo "SKIP  planted_dll: left out, it runs here only on GitHub"; fi
loopback "$root" "$(cygpath -w "$exe")" $cases ||
    die "the installed exe fails"
grep -q '^build_libtool_libs=no' libtool || die "libtool would build a shared library"
took "plain autotools"

# 2. The source archive, made where there are compiled files to leave out.
make dist
archive=$(echo "$tmp"/src/iperf-*.tar.gz)
[ -f "$archive" ] || die "make dist made no archive"
# Without the top folder, whose name has the version.
tar -tzf "$archive" | sed 's,^[^/]*/,,' >"$tmp/list"
compiled=$(grep -E '\.(o|lo|la|exe)$|(^|/)\.(deps|libs)(/|$)' "$tmp/list") &&
    die "the archive has compiled files:" $compiled
# Every tracked Windows file, so that nothing needs a second list.
windows=$(git -C "$root" ls-files src/win32 contrib/windows)
[ -n "$windows" ] || die "git lists no Windows files"
for file in $windows contrib/windows/build.sh contrib/windows/toolchain.sh src/win32/win32_socket.c src/win32/include/sys/socket.h; do
    grep -qxF "$file" "$tmp/list" || die "the archive lacks $file"
done
took "make dist"

# 3. The archive builds by itself.
mkdir "$tmp/unpacked"
tar -xzf "$archive" -C "$tmp/unpacked"
unpacked=$(echo "$tmp"/unpacked/*)
configure_cache "$unpacked" autotools-archive
"$unpacked/contrib/windows/build.sh" --check || {
    # The temporary folder goes, so show which unit test failed and why.
    # It holds the whole log of each program that failed.
    cat "$unpacked/build-windows/src/test-suite.log" 2>/dev/null || true
    die "the archive does not build, or its unit tests fail"
}
"$unpacked/dist/windows-$tc_arch/iperf3.exe" --version
loopback "$unpacked" standalone || die "the exe built from the archive fails"
took "building from the archive"

echo "PASS  autotools"
