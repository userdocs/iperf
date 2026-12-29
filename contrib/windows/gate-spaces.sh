#!/bin/bash
# Builds a copy of the source that has no .git folder, in a folder whose path
# has spaces and a non-ASCII letter, and checks that build.sh never deletes
# anything it did not make, and configures again only when it has to.
#
# Run it in the MSYS2 UCRT64 shell. It is for that shell only: it also checks
# the CLANGARM64 row of toolchain.sh, with stand-ins, and the upgrade of each of
# UCRT64's packages. It builds from nothing, which takes some minutes, and
# longer the first time.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
# This gate checks the compiler of the shell. Where it checks the choice of Zig,
# it sets IPERF3_ZIG itself.
unset IPERF3_ZIG
. "$root/contrib/windows/gate-common.sh"
tmp=$(mktemp -d)
src="$tmp/with space ü/iperf"
# Where build.sh puts the build folder for a path with spaces.
build=$(default_build_dir "$src")
trap '[ $? = 0 ] || rm -f "${cache-}"; rm -rf "$tmp" "$build" ${elsewhere:+"$elsewhere"}' EXIT

die() { echo "FAIL  $*"; exit 1; }

# refused WANTED [command]: the command must fail and print WANTED
refused() {
    local wanted=$1 out; shift
    out=$("$@" 2>&1) && die "succeeded, expected '$wanted': $*"
    [[ $out == *"$wanted"* ]] || die "expected '$wanted', got: $out"
}

# Windows takes a path in either letter case, so both must give one build folder.
[ "$(default_build_dir "/c/Git/My iperf")" = "$(default_build_dir "/c/git/my iperf")" ] ||
    die "the letter case of the path changes the build folder"
[ "$(default_build_dir "/c/git/my iperf")" != "$(default_build_dir "/c/git/my iperf2")" ] ||
    die "two folders share a build folder"
# configure refuses to work in a folder with one of these in its path, or (, ) and
# ; would break the compile commands, so such a source is built under /tmp too.
for c in '\' '"' '#' '$' '&' "'" '`' '(' ')' ';'; do
    [[ $(default_build_dir "/c/git/a${c}b/iperf") == /tmp/iperf3-build-* ]] ||
        die "a source path with $c builds inside the source"
done

# A missing licence folder stops the build before it starts, and the message
# names the package. A stand-in for the licence root has no openssl.
mkdir -p "$tmp/licences/crt" "$tmp/licences/winpthreads" "$tmp/stub"
# A stand-in for autoreconf, the first step of configuring, so that the checks
# that use it take seconds.
printf '#!/bin/sh\necho "configuring again"\nexit 1\n' >"$tmp/stub/autoreconf"
chmod +x "$tmp/stub/autoreconf"
licence_check() {
    local licences=$1; shift
    env "PATH=$tmp/stub:$PATH" "IPERF3_LICENSE_ROOT=$licences" "$root/contrib/windows/build.sh" \
        --build-dir "$tmp/licence-build" --dist-dir "$tmp/licence-dist" "$@"
}
refused "pacman -S --needed $tc_prefix-openssl" licence_check "$tmp/licences"
refused "pacman -S --needed $tc_prefix-crt" licence_check "$tmp/none" --no-openssl
[ ! -e "$tmp/licence-build" ] || die "made a build folder before the licence check"
# Without OpenSSL its licence is not needed, so the build goes on to configure.
refused "configuring again" licence_check "$tmp/licences" --no-openssl

# A shell that is not supported is refused, and the message names those that are.
# So is one that names no shell, as outside MSYS2. MSYSTEM is empty for that, not
# taken out: when a program is started without it, MSYS2's runtime puts it back
# from the Windows environment of the program that starts it (build_env() in
# winsup/cygwin/environ.cc), so "env -u MSYSTEM" changes nothing. Neither call
# gets as far as making a build folder.
refused "UCRT64 or CLANGARM64" env MSYSTEM=MINGW64 "$root/contrib/windows/build.sh" --build-dir "$tmp/unsupported"
[ ! -e "$tmp/unsupported" ] || die "made a build folder in a shell that is not supported"
refused "UCRT64 or CLANGARM64 shell (this one is 'not MSYS2')" \
    env MSYSTEM= "$root/contrib/windows/build.sh" --build-dir "$tmp/unsupported"
[ ! -e "$tmp/unsupported" ] || die "made a build folder in a shell that names no MSYS2 shell"
# --help works there too.
out=$(env MSYSTEM=MINGW64 "$root/contrib/windows/build.sh" --help 2>&1) ||
    die "--help fails in a shell that is not supported: $out"
[[ $out == *"Usage: contrib/windows/build.sh"* ]] || die "--help in a shell that is not supported says: $out"
# The ARM64 row of the table, with stand-ins: its compiler, its packages, its
# licences. /usr/bin has the autotools but not the compiler. The stand-in for the
# compiler only has to be found; the one for the licence root has no compiler-rt.
printf '#!/bin/sh\nexit 1\n' >"$tmp/stub/aarch64-w64-mingw32-clang"
chmod +x "$tmp/stub/aarch64-w64-mingw32-clang"
mkdir -p "$tmp/arm-licences/crt" "$tmp/arm-licences/winpthreads" "$tmp/arm-licences/openssl"
refused "aarch64-w64-mingw32-clang" env MSYSTEM=CLANGARM64 PATH=/usr/bin "$root/contrib/windows/build.sh"
refused "mingw-w64-clang-aarch64-{clang,pkgconf,openssl}" env MSYSTEM=CLANGARM64 PATH=/usr/bin "$root/contrib/windows/build.sh"
arm_licence_check() { MSYSTEM=CLANGARM64 licence_check "$@"; }
refused "pacman -S --needed mingw-w64-clang-aarch64-compiler-rt" arm_licence_check "$tmp/arm-licences"
mkdir "$tmp/arm-licences/compiler-rt"
# With every licence the build goes on to configure, in the folder made above.
refused "configuring again" arm_licence_check "$tmp/arm-licences"
# The same shell with Zig as its compiler, which IPERF3_ZIG selects, with
# stand-ins: a zig that only has to be found, and Zig's folder without its
# licences. The result has a folder of its own, OpenSSL is MSYS2's, and the
# compiler is then no package of MSYS2 but LLVM's tools still are.
mkdir "$tmp/zig"
printf '#!/bin/sh\necho 0.0.0\n' >"$tmp/zig/zig.exe"
chmod +x "$tmp/zig/zig.exe"
out=$(env "IPERF3_ZIG=$tmp/zig/zig.exe" "$root/contrib/windows/build.sh" --help 2>&1) ||
    die "--help fails with IPERF3_ZIG: $out"
[[ $out == *"dist/windows-$tc_arch-zig/"* ]] || die "--help with IPERF3_ZIG names another folder: $out"
# LLVM's tools split what Zig links, also where the shell has binutils, as here.
[ "$(IPERF3_ZIG=$tmp/zig/zig.exe; windows_toolchain; echo "$tc_objcopy $tc_strip $tc_nm")" = \
    "llvm-objcopy llvm-strip llvm-nm" ] || die "with IPERF3_ZIG the tools are not LLVM's"
# Of MSYS2's packages only OpenSSL gives code to the exe, so its upgrade must
# configure again, as is checked below for each package of UCRT64's list.
[ "$(IPERF3_ZIG=$tmp/zig/zig.exe; windows_toolchain; echo "${tc_versioned[*]}")" = openssl ] ||
    die "with IPERF3_ZIG an upgrade of OpenSSL would not configure again"
mkdir "$tmp/zig-tools"
for tool in llvm-objcopy llvm-strip; do
    printf '#!/bin/sh\nexit 1\n' >"$tmp/zig-tools/$tool"
    chmod +x "$tmp/zig-tools/$tool"
done
zig_check() { PATH=$tmp/zig-tools:$PATH IPERF3_ZIG=$tmp/zig/zig.exe licence_check "$tmp/licences" "$@"; }
refused "IPERF3_ZIG must be the full path of zig.exe" \
    env "IPERF3_ZIG=$tmp/zig/none.exe" "$root/contrib/windows/build.sh" --no-openssl
refused "IPERF3_ZIG must be the full path of zig.exe" \
    env IPERF3_ZIG=zig "$root/contrib/windows/build.sh" --no-openssl
refused "pacman -S --needed $tc_prefix-openssl" zig_check
# A folder with only a stand-in for dirname, which build.sh needs to get that
# far, has none of the tools. The compiler is not among the missing: it is the
# script beside toolchain.sh.
mkdir "$tmp/zig-bare"
printf '#!/bin/sh\nexec /usr/bin/dirname "$@"\n' >"$tmp/zig-bare/dirname"
chmod +x "$tmp/zig-bare/dirname"
zig_bare() { env "IPERF3_ZIG=$tmp/zig/zig.exe" "PATH=$tmp/zig-bare" "$root/contrib/windows/build.sh" --no-openssl; }
refused "$tc_prefix-{llvm-tools,crt,winpthreads,openssl}" zig_bare
refused "llvm-objcopy" zig_bare
out=$(zig_bare 2>&1) || true
[[ $out != *iperf3-zig-cc* ]] || die "the script that calls zig cc is not found: $out"
refused "no licence file $tmp/zig/LICENSE" zig_check --no-openssl
echo stand-in >"$tmp/zig/LICENSE"
refused "no licence file $tmp/zig/lib/libc/mingw/COPYING" zig_check --no-openssl
mkdir -p "$tmp/zig/lib/libc/mingw"
echo stand-in >"$tmp/zig/lib/libc/mingw/COPYING"
# With them the build goes on to configure, in the folder made above.
refused "configuring again" zig_check --no-openssl
[ ! -e "$tmp/licence-build/openssl" ] || die "with --no-openssl the build folder has OpenSSL"
# With OpenSSL configure gets it from the build folder, which has nothing else
# of the shell's include and lib folders: the C library there is not Zig's.
mkdir -p "$tmp/zig-licences"/{crt,winpthreads,openssl}
zig_openssl() { PATH=$tmp/zig-tools:$PATH IPERF3_ZIG=$tmp/zig/zig.exe licence_check "$tmp/zig-licences"; }
refused "configuring again" zig_openssl
[ -f "$tmp/licence-build/openssl/include/openssl/ssl.h" ] || die "the build folder has no header of OpenSSL"
others=$(cd "$tmp/licence-build/openssl" && find . -type f ! -path './include/openssl/*' | sort | tr '\n' ' ')
[ "$others" = "./lib/libcrypto.a ./lib/libssl.a " ] || die "beside OpenSSL's headers there is: $others"
# That folder is the one configure is told, and if configure fails, the message
# names the way out. This autoreconf makes a configure that says what it was given.
mkdir "$tmp/zig-configure"
cat >"$tmp/zig-configure/autoreconf" <<'END'
#!/bin/sh
printf '#!/bin/sh\necho "given: $*"\nexit 1\n' >configure
chmod +x configure
END
chmod +x "$tmp/zig-configure/autoreconf"
zig_configure() {
    env "PATH=$tmp/zig-configure:$tmp/zig-tools:$PATH" "IPERF3_ZIG=$tmp/zig/zig.exe" \
        "IPERF3_LICENSE_ROOT=$tmp/zig-licences" "$root/contrib/windows/build.sh" \
        --build-dir "$tmp/licence-build" --dist-dir "$tmp/licence-dist"
}
refused "--with-openssl=$tmp/licence-build/openssl" zig_configure
refused "--no-openssl builds without it" zig_configure
# test.ps1 asks a result of Zig for Zig's licences, which no other result has.
# This is checked below, where there is an exe.

mkdir -p "$src"
tar -C "$root" --exclude=./.git --exclude=./build-windows --exclude=./build-windows-zig --exclude=./dist \
    --exclude=./.worktrees --exclude=./.gate-cache --exclude=./.claude/worktrees \
    -cf - . | tar -xf - -C "$src"
# What a folder that was built in before can hold. None of it may be copied: a
# stale object or Makefile would break the build.
mkdir -p "$src/build-windows" "$src/dist"
echo stale >"$src/build-windows/stale.txt"
echo stale >"$src/dist/stale.txt"
echo stale >"$src/src/iperf_api.o"
echo stale >"$src/src/Makefile"
# Nor what plain autotools leaves in a clone: an old exe there could be delivered
# as the standalone exe. Checked below, where the copy has a .git folder.
made=(src/iperf3.exe src/.libs/iperf3.exe examples/.deps/mic.Plo src/iperf_api.lo src/libiperf.la
    src/t_api.log src/t_api.trs src/win32/.dirstamp iperf3.spec)
for file in "${made[@]}"; do
    mkdir -p "$(dirname "$src/$file")"
    echo stale >"$src/$file"
done

# A changed header, flag or build.sh starts a new cache, and a folder with spaces
# has none, so that configure keeps the site file it had.
cache_name() { (root=$tmp/keys; configure_cache "$src" key; basename "$cache"); }
header=$src/src/win32/win32_compat.h
cp "$header" "$tmp/header"
key=$(cache_name)
[ "$(cache_name)" = "$key" ] || die "a new configure cache although nothing changed"
echo '/* changed */' >>"$header"
[ "$(cache_name)" != "$key" ] || die "a changed header keeps the configure cache"
cp "$tmp/header" "$header"
# configure no longer sees that CFLAGS changed, so the name of the cache must.
for name in CC CPPFLAGS CFLAGS LDFLAGS; do
    [ "$(export "$name=-DGATE"; cache_name)" != "$key" ] || die "another $name keeps the configure cache"
done
cp "$src/contrib/windows/build.sh" "$tmp/build.sh"
echo '# changed' >>"$src/contrib/windows/build.sh"
[ "$(cache_name)" != "$key" ] || die "a changed build.sh keeps the configure cache"
cp "$tmp/build.sh" "$src/contrib/windows/build.sh"
# The site file drops configure's record of CFLAGS, which name the build folder,
# so that configure still checks the other variables itself.
(root=$tmp/keys; configure_cache "$src" key
    printf 'ac_cv_env_%s_value=x\n' CFLAGS LIBS >"$cache"
    set +u; . "$CONFIG_SITE" >/dev/null 5>&1
    [ "$(cat "$cache")" = ac_cv_env_LIBS_value=x ]) ||
    die "the configure cache forgets more or less than the CFLAGS"
(root="$tmp/a b"; CONFIG_SITE=before; configure_cache "$src" key; [ "$CONFIG_SITE" = before ]) ||
    die "a folder with spaces changes CONFIG_SITE"

configure_cache "$root" spaces
"$src/contrib/windows/build.sh" --check

exe=$src/dist/windows-$tc_arch/iperf3.exe
[ -x "$exe" ] || die "no exe in the copied folder: $exe"
"$exe" --version
[ -f "$build/.iperf3-build" ] || die "no marker in $build"
[ ! -e "$build/build-windows" ] && [ ! -e "$build/dist" ] || die "build-windows or dist was copied"

# env_loopback NAME=VALUE [argument ...]: loopback with that variable
env_loopback() { (export "$1"; shift; loopback "$src" "$@"); }
# The tests run from such a folder too. The helper for Ctrl+C is under /tmp.
loopback "$src" -Breaker "$(cygpath -w "$build/src/t_win32_break.exe")" break_recv

# The case machine fails for an exe of another processor.
win_exe=$(cygpath -w "$exe")
refused "the exe is for machine 8664, not aa64" env_loopback processor=aarch64 "$win_exe" machine
# The case standalone fails for a result that lacks a licence folder, and names
# the licence.
cp -r "$src/dist/windows-$tc_arch" "$tmp/no-licence"
rm -r "$tmp/no-licence/licenses/winpthreads"
refused "no winpthreads licence" loopback "$src" "$(cygpath -w "$tmp/no-licence/iperf3.exe")" standalone
# So it does for the licence that only a result for ARM64 needs, which no result
# of this shell has. The case does not look at the processor of
# the exe.
refused "no compiler-rt licence" env_loopback processor=aarch64 "$win_exe" standalone
# And for Zig's own, which a result built with Zig has.
refused "no zig licence" env_loopback "IPERF3_ZIG=$(cygpath -m "$tmp/zig/zig.exe")" "$win_exe" standalone

# With the stand-in for autoreconf, the checks below take seconds.
stubbed=(env "PATH=$tmp/stub:$PATH" "$src/contrib/windows/build.sh")

# Nothing changed, so nothing is configured. Another program's licence in the
# same folder stays.
licenses=$src/dist/windows-$tc_arch/licenses
echo keep >"$licenses/other.txt"
out=$("${stubbed[@]}" 2>&1) || die "the second build failed: $out"
[[ $out != *"configuring again"* ]] || die "configured again although nothing changed"
[ -f "$licenses/other.txt" ] || die "deleted a licence that build.sh did not put there"
[ -f "$licenses/iperf3.txt" ] && [ -d "$licenses/winpthreads" ] || die "licences are missing"

# A changed file is compiled although its time is older than its object, as the
# times of the files of an unpacked archive can be. So is one that changes back.
cp "$src/src/main.c" "$tmp/main.c"
# old_time FILE: give main.c the content of FILE and a time long ago
old_time() { cp "$1" "$src/src/main.c"; touch -d 2000-01-01 "$src/src/main.c"; }
{ cat "$tmp/main.c"; echo 'const char gate_mark[] = "gate: changed";'; } >"$tmp/marked.c"
old_time "$tmp/marked.c"
out=$("${stubbed[@]}" 2>&1) || die "the build of a changed file failed: $out"
grep -qa 'gate: changed' "$exe" || die "a changed file with an old time is not in the exe"
old_time "$tmp/main.c"
out=$("${stubbed[@]}" 2>&1) || die "the build of a file changed back failed: $out"
! grep -qa 'gate: changed' "$exe" || die "a file changed back with an old time is not in the exe"

# Nor is anything compiled where only the time of a file changed.
touch "$tmp/before" "$src/src/main.c"
out=$("${stubbed[@]}" 2>&1) || die "the build after a touch failed: $out"
[ -z "$(find "$build" -name '*.o' -newer "$tmp/before")" ] || die "compiled although no file changed"

# An upgrade of a package whose code is in the exe configures again, which
# compiles everything. A stand-in for pacman's records gives one package another
# version. Nothing has changed since the last build, so the control run, which
# upgrades no package, has nothing to build. Each refusal loses the record of the
# last configure, so put it back.
# build.sh reads the records itself. It must not start pacman, which starts
# copies of itself, and such a start has hung for good: a stand-in, which does
# nothing else, shows a start.
cp "$build/.setup" "$tmp/setup"
mkdir "$tmp/pacman"
printf '#!/bin/sh\ntouch "$PACMAN_RAN"\n' >"$tmp/pacman/pacman"
chmod +x "$tmp/pacman/pacman"
upgraded() {
    local record records=()
    for record in /var/lib/pacman/local/$tc_prefix-*; do
        record=${record##*/}
        [[ ! $record =~ ^$tc_prefix-$1-[^-]+-[^-]+$ ]] || record=$tc_prefix-$1-999-1
        records+=("$tmp/packages/$record")
    done
    # A second argument is the record of one more package.
    records+=(${2:+"$tmp/packages/$2"})
    rm -rf "$tmp/packages"
    mkdir -p "${records[@]}"
    env "PATH=$tmp/pacman:$tmp/stub:$PATH" "PACMAN_RAN=$tmp/pacman-ran" "IPERF3_PACKAGE_DB=$tmp/packages" \
        "$src/contrib/windows/build.sh"
}
out=$(upgraded none 2>&1) && status=0 || status=$?
[ ! -e "$tmp/pacman-ran" ] || die "build.sh starts pacman"
[ $status = 0 ] || die "the build with the stand-in for pacman's records failed: $out"
[[ $out != *"configuring again"* ]] || die "the stand-in for pacman's records configures again by itself"
# Only a package of exactly that name counts, not one whose name starts like it.
out=$(upgraded none "$tc_prefix-$tc_compiler_package-libs-999-1" 2>&1) || die "the build with one more package failed: $out"
[[ $out != *"configuring again"* ]] || die "a package whose name only starts like that of the compiler configures again"
for package in "${tc_versioned[@]}"; do
    refused "configuring again" upgraded $package
    cp "$tmp/setup" "$build/.setup"
done
# Without the records build.sh cannot see an upgrade, and says so.
refused "an upgrade of a package will not be seen" \
    env "PATH=$tmp/stub:$PATH" "IPERF3_PACKAGE_DB=$tmp/none" "$src/contrib/windows/build.sh"
cp "$tmp/setup" "$build/.setup"

# A build that is stopped while it copies leaves the next one to copy again, also
# if the source is by then as it was before. A stand-in for tar stops it.
mkdir "$tmp/stop"
printf '#!/bin/sh\n/usr/bin/tar "$@" || exit\ncase $1 in -x*) exit 1 ;; esac\n' >"$tmp/stop/tar"
chmod +x "$tmp/stop/tar"
old_time "$tmp/marked.c"
env "PATH=$tmp/stop:$PATH" "$src/contrib/windows/build.sh" >/dev/null 2>&1 && die "the stand-in for tar stops nothing"
grep -q gate_mark "$build/src/main.c" || die "the stopped build copied nothing"
old_time "$tmp/main.c"
out=$("${stubbed[@]}" 2>&1) || die "the build after a stopped one failed: $out"
! grep -q gate_mark "$build/src/main.c" && ! grep -qa 'gate: changed' "$exe" ||
    die "a stopped build leaves a file in the build folder that the source does not have"

# A file that is gone from the source leaves the build folder.
echo 'int gate_gone;' >"$src/src/gate_gone.c"
out=$("${stubbed[@]}" 2>&1) || die "the build with a new file failed: $out"
[ -f "$build/src/gate_gone.c" ] || die "a new file was not copied"
rm "$src/src/gate_gone.c"
out=$("${stubbed[@]}" 2>&1) || die "the build without the new file failed: $out"
[ ! -e "$build/src/gate_gone.c" ] || die "a file that is gone from the source stays in the build folder"

# A header that the source no longer has must leave the build folder, or a build
# passes that fails from a fresh clone. Only what build.sh copied there goes.
cp "$src/src/main.c" "$tmp/main.c"
echo '/* gone soon */' >"$src/src/gate_gone.h"
echo '#include "gate_gone.h"' >>"$src/src/main.c"
out=$("${stubbed[@]}" 2>&1) || die "a new header does not build: $out"
rm "$src/src/gate_gone.h"
echo keep >"$build/examples/keep.h"
refused "gate_gone.h: No such file" "${stubbed[@]}"
[ -f "$build/examples/keep.h" ] || die "deleted a file that build.sh did not copy"
cp "$tmp/main.c" "$src/src/main.c"

# A changed header is configured again. Put the header and the record of the last
# configure back, so that the next check does not pass because of this one.
cp "$build/.setup" "$tmp/setup"
echo '/* changed */' >>"$header"
refused "configuring again" "${stubbed[@]}"
cp "$tmp/header" "$header"
cp "$tmp/setup" "$build/.setup"

refused "configuring again" env CFLAGS='-O1 -DGATE' "${stubbed[@]}"

# In a clone too, what make leaves behind stays out of the copy.
git init -q "$src"
refused "configuring again" "${stubbed[@]}" --build-dir "$tmp/clone-build"
[ -f "$tmp/clone-build/src/main.c" ] || die "nothing was copied from the clone"
for file in "${made[@]}"; do
    [ ! -e "$tmp/clone-build/$file" ] || die "copied from a clone: $file"
done
rm -rf "$src/.git"

# A source in a folder that configure refuses is built under /tmp: the build
# folder is there and the source is copied into it. The stand-in ends the run
# before configure.
unsafe="$tmp/R&D's-C#-\$1-\`x/iperf"
mkdir -p "$(dirname "$unsafe")"
cp -r "$src" "$unsafe"
rm -rf "$unsafe/build-windows" "$unsafe/dist"
elsewhere=$(default_build_dir "$unsafe")
refused "configuring again" env "PATH=$tmp/stub:$PATH" "$unsafe/contrib/windows/build.sh"
[ -f "$elsewhere/src/main.c" ] && [ ! -e "$unsafe/build-windows" ] ||
    die "a source in $unsafe was not copied to $elsewhere"

# --clean empties a folder that the script made. If that folder is a junction,
# it empties the target, and removes a junction inside it without following it.
mkdir "$tmp/outside"
echo keep >"$tmp/outside/keep"
echo stray >"$build/stray"
mv "$build" "$tmp/real"
junction() { "$(cygpath -S)/cmd.exe" //c mklink //J "$(cygpath -w "$1")" "$(cygpath -w "$2")" >/dev/null; }
junction "$build" "$tmp/real"
junction "$tmp/real/inner" "$tmp/outside"
refused "configuring again" "${stubbed[@]}" --clean
[ -L "$build" ] && [ -f "$tmp/real/.iperf3-build" ] || die "the junction or the marker is gone"
[ ! -e "$tmp/real/stray" ] && [ ! -L "$tmp/real/inner" ] || die "--clean left files behind a junction"
[ -f "$tmp/outside/keep" ] || die "--clean followed a junction inside the build folder"

# A build folder of someone else's stays as it is.
mine=$tmp/mine
mkdir "$mine"
echo keep >"$mine/keep"
refused "was not made by build.sh" "$src/contrib/windows/build.sh" --build-dir "$mine"
refused "was not made by build.sh" "$src/contrib/windows/build.sh" --clean --build-dir "$mine"
[ "$(ls -A "$mine")" = keep ] || die "changed a folder that build.sh did not make"
refused "must not contain spaces" "$src/contrib/windows/build.sh" --clean --build-dir "$tmp/a b"
[ ! -e "$tmp/a b" ] || die "made a build folder with a space"
# Nor may it have the others. Windows allows no \ or " in a name.
for c in '#' '$' '&' "'" '`' '(' ')' ';'; do
    refused "must not contain the character $c:" "${stubbed[@]}" --build-dir "$tmp/a${c}b"
    [ ! -e "$tmp/a${c}b" ] || die "made a build folder with $c in its name"
done

# So does a licenses folder of someone else's.
mkdir -p "$tmp/out/licenses"
echo keep >"$tmp/out/licenses/keep"
refused "was not made by build.sh" "$src/contrib/windows/build.sh" --dist-dir "$tmp/out"
[ -f "$tmp/out/licenses/keep" ] || die "deleted a licenses folder that build.sh did not make"

# /usr/bin has the autotools but not the compiler.
refused "pacman -S --needed" env PATH=/usr/bin "$src/contrib/windows/build.sh"
refused "$tc_cc" env PATH=/usr/bin "$src/contrib/windows/build.sh"
# The tools that split the symbols off at the end are looked for with the others,
# not after minutes of building. /usr/bin has them where MSYS2's own binutils is
# installed, so this folder has only a stand-in for dirname, which build.sh needs
# to get that far.
mkdir "$tmp/bare"
printf '#!/bin/sh\nexec /usr/bin/dirname "$@"\n' >"$tmp/bare/dirname"
chmod +x "$tmp/bare/dirname"
refused "objcopy" env "PATH=$tmp/bare" "$src/contrib/windows/build.sh"
refused "strip" env "PATH=$tmp/bare" "$src/contrib/windows/build.sh"

echo "PASS  spaces"
