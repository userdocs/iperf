#!/bin/bash
# Builds a native Windows iperf3.exe in the MSYS2 UCRT64 shell (x86_64) or
# CLANGARM64 shell (ARM64). toolchain.sh says what differs between them.
# With IPERF3_ZIG set to the full path of a zig.exe, Zig compiles and links in
# either shell: toolchain.sh says what changes then.
#
# The source is copied to a build folder and configured there, because
# autoreconf rewrites tracked files that must not be committed.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
# From this script's own folder: --help must work for a copy of the scripts
# that is not inside a source tree.
. "$(dirname "$0")/toolchain.sh"
# In another shell --help still works, so the refusal comes after the options.
windows_toolchain && supported=yes || supported=no

usage() {
    echo "Usage: contrib/windows/build.sh [--clean] [--no-openssl] [--check] [--debug]"
    echo "           [--target NAME] [--build-dir DIR] [--dist-dir DIR]"
    echo "  --clean          start from an empty build folder"
    echo "  --no-openssl     build without authentication support"
    echo "  --check          run the unit tests after building"
    echo "  --debug          build for a debugger: CFLAGS='-g -O0'"
    echo "  --target NAME    build only this make target in src/; not with --check or --dist-dir"
    echo "  --build-dir DIR  build here instead of build-windows${tc_suffix-}/; no spaces or # \$ & ' \` ( ) ;"
    echo "  --dist-dir DIR   put the result here instead of dist/windows-${tc_arch:-<processor>}${tc_suffix-}/"
    echo "IPERF3_ZIG=FILE in the environment compiles with that zig.exe."
    echo "From PowerShell, contrib\\windows\\build.ps1 takes the same options."
}

# needs WHAT OPTION [VALUE]: an option must not take the next one as its value
needs() {
    case ${3-} in
        ''|-*) echo "build.sh: $2 needs $1" >&2; exit 2 ;;
    esac
}

clean=no check=no debug=no target= build= dist=
options=(--enable-static-bin --disable-shared)
while [ $# -gt 0 ]; do
    case "$1" in
        --clean) clean=yes ;;
        --no-openssl) options+=(--without-openssl) ;;
        --check) check=yes ;;
        --debug) debug=yes ;;
        --target) needs "a name" "$@"; target=$2; shift ;;
        --build-dir) needs "a folder" "$@"; build=$2; shift ;;
        --dist-dir) needs "a folder" "$@"; dist=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "build.sh: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done
if [ -n "$target" ] && { [ $check = yes ] || [ -n "$dist" ]; }; then
    echo "build.sh: --target does not go with --check or --dist-dir" >&2
    usage >&2
    exit 2
fi

if [ $supported = no ]; then
    echo "build.sh: run this in the MSYS2 $tc_shells shell (this one is '${MSYSTEM:-not MSYS2}')." >&2
    exit 1
fi

# What the shell must have beside the autotools. With Zig that is no compiler,
# but the tools that look at the exe, and the two packages whose licence texts go
# with it.
wanted="$tc_prefix-{$tc_compiler_package,pkgconf,openssl}"
if [ -n "${IPERF3_ZIG-}" ]; then
    if [[ $IPERF3_ZIG != /* && $IPERF3_ZIG != ?:/* ]] || [ ! -f "$IPERF3_ZIG" ]; then
        echo "build.sh: IPERF3_ZIG must be the full path of zig.exe, and is: $IPERF3_ZIG" >&2
        exit 1
    fi
    wanted="$tc_prefix-{$tc_compiler_package,crt,winpthreads,openssl}"
    # configure takes these from the environment: the tools that are Zig's.
    export "${tc_env[@]}"
fi

missing=
# With the two that split the symbols off at the end, so that a missing one does
# not show only after minutes of building.
for tool in autoreconf make libtoolize "$tc_cc" "$tc_objcopy" "$tc_strip"; do
    command -v "$tool" >/dev/null || missing+=" $tool"
done
if [ -n "$missing" ]; then
    echo "build.sh: not found:$missing" >&2
    echo "build.sh: install the tools in the MSYS2 $MSYSTEM shell with:" >&2
    echo "    pacman -S --needed git make autoconf automake libtool $wanted" >&2
    exit 1
fi

# The exe holds parts of these, so their licences go with it: the MinGW-w64
# runtime, the thread library, what else toolchain.sh lists for this shell (the
# compiler's runtime for clang), and OpenSSL if it is used. Look for them now,
# not after minutes of building. gate-spaces.sh sets IPERF3_LICENSE_ROOT to
# stand in for a system that lacks one.
license_root=${IPERF3_LICENSE_ROOT:-$tc_root/share/licenses}
packages=("${tc_licences[@]}")
[[ " ${options[*]} " == *" --without-openssl "* ]] || packages+=(openssl)
# --target copies no exe, so it needs none.
if [ -z "$target" ]; then
    for package in "${packages[@]}"; do
        [ -d "$license_root/$package" ] && continue
        echo "build.sh: no licence folder $license_root/$package" >&2
        echo "build.sh: install it in the MSYS2 $MSYSTEM shell with:" >&2
        echo "    pacman -S --needed $tc_prefix-$package" >&2
        exit 1
    done
    # Zig's own parts in the exe, its C library and compiler runtime among
    # them, have their licences in files of Zig's folder.
    for file in "${tc_zig_licences[@]}"; do
        [ -f "$tc_zig_dir/$file" ] && continue
        echo "build.sh: no licence file $tc_zig_dir/$file" >&2
        exit 1
    done
fi

. "$root/contrib/windows/build-dir.sh"

# full DIR: the absolute path of a folder given as a Windows or MSYS2 path
full() { realpath -m "$(cygpath -u "$1")"; }

default=no
if [ -n "$build" ]; then
    build=$(full "$build")
else
    default=yes
    build=$(default_build_dir "$root")$tc_suffix
fi
case $build in
    *[[:space:]]*) echo "build.sh: the path of the build folder must not contain spaces: $build" >&2; exit 1 ;;
esac
unsafe=$(unsafe_character "$build")
if [ -n "$unsafe" ]; then
    echo "build.sh: the path of the build folder must not contain the character $unsafe: $build" >&2
    exit 1
fi
# Zig has no OpenSSL, and configure must not look for it in the shell's own
# include and lib folders: those also have the shell's MinGW-w64, which would
# take the place of Zig's. So it gets a folder with OpenSSL alone, made below.
zig_openssl=
if [ -n "${IPERF3_ZIG-}" ] && [[ " ${options[*]} " != *" --without-openssl "* ]]; then
    zig_openssl=$build/openssl
    options+=("--with-openssl=$zig_openssl")
fi
if [ -n "$dist" ]; then dist=$(full "$dist"); else dist=$root/dist/windows-$tc_arch$tc_suffix; fi

# filled DIR: it exists and is not an empty folder
filled() { [ -e "$1" ] && { [ ! -d "$1" ] || [ -n "$(ls -A "$1")" ]; }; }

# --clean empties the build folder and files in the licenses folder are
# replaced, so refuse folders that hold something this script did not put there.
# An earlier build.sh left no marker in build-windows.
marker=$build/.iperf3-build
if [ ! -f "$marker" ] && filled "$build" &&
    ! { [ $default = yes ] && [ -f "$build/.setup" ] && [ -f "$build/configure.ac" ]; }; then
    echo "build.sh: $build is not empty and was not made by build.sh." >&2
    exit 1
fi
if [ ! -f "$dist/licenses/iperf3.txt" ] && filled "$dist/licenses"; then
    echo "build.sh: $dist/licenses was not made by build.sh." >&2
    exit 1
fi

mkdir -p "$build"
: >"$marker"
[ "$clean" = no ] || find -H "$build" -mindepth 1 -maxdepth 1 ! -name .iperf3-build -exec rm -rf {} +
cd "$root"

# The source files, each ended by a NUL. A downloaded archive has no Git, so
# there leave out the folders of builds.
list_source() {
    if [ -e .git ]; then
        git ls-files -z -co --exclude-standard
    else
        find . \( -path ./build-windows -o -path ./build-windows-zig -o -path ./dist -o -path ./autom4te.cache \) -prune \
            -o -type f -printf '%P\0'
    fi
}

# A build folder inside the source must not be copied into itself.
inside=$(realpath -m --relative-base="$root" "$build")

# The files to copy. What autoreconf generates stays out, so that a rebuild does
# not put the committed versions back. So does what configure and make leave
# behind: an old exe must not pass for a new one. Deleted files are skipped, and
# so are other build folders.
list_wanted() {
    list_source | while IFS= read -r -d '' file; do
        case "$file" in
            configure|aclocal.m4|*Makefile.in|src/iperf_config.h.in) continue ;;
            config/*.m4) ;;
            config/*) continue ;;
            *.o|*.lo|*.a|*.la|*.exe|*.dll|.deps/*|*/.deps/*|.libs/*|*/.libs/*|*.dirstamp) continue ;;
            Makefile|src/Makefile|examples/Makefile|config.status|config.log|libtool) continue ;;
            iperf3.spec|src/iperf_config.h|src/version.h|src/stamp-h1|*.log|*.trs) continue ;;
            "$inside"/*) continue ;;
        esac
        top=${file%%/*}
        [ "$top" = "$file" ] || [ ! -f "$top/.iperf3-build" ] || continue
        [ ! -f "$file" ] || printf '%s\0' "$file"
    done
}

# make compares times only, and a file can change and have an older time than
# what was built from it. So copy the files whose content changed, and give them
# the time of the copy. .copied holds a checksum of each file as it was copied.
# The build folder itself cannot tell, because autoreconf rewrites files in it.
copied=$build/.copied
copying=$build/.copying
[ -f "$copied" ] || : >"$copied"
# .copying is left over if a copy was stopped. Then only the files can tell.
stopped=no
[ ! -f "$copying" ] || { stopped=yes; cat "$copying" >>"$copied"; }
list_wanted | xargs -0 -r sha256sum -z -- >"$copying"
declare -A sum
while IFS= read -r -d '' line; do
    file=${line:66}
    # A damaged record must not stop the build or reach outside it.
    [[ -n $file && /$file/ != */../* ]] || continue
    sum[$file]=${line:0:64}
    # What was copied and is gone from the source goes.
    [ -f "$file" ] || rm -f "$build/$file"
done <"$copied"
while IFS= read -r -d '' line; do
    file=${line:66}
    if [ $stopped = yes ]; then
        ! cmp -s "$file" "$build/$file" || continue
    else
        [ "${sum[$file]-}" != "${line:0:64}" ] || [ ! -f "$build/$file" ] || continue
    fi
    printf '%s\0' "$file"
done <"$copying" | tar -cf - --null -T - | tar -xmf - -C "$build"
mv "$copying" "$copied"

cd "$build"
# Configuring takes minutes, so do it only when something it depends on changed.
# That includes the compiler and its tools, the packages whose code or headers go
# into the exe (MinGW-w64, the thread library and OpenSSL), which make does not
# see change, and the src/win32 headers, which configure compiles with.
# toolchain.sh lists those packages for each shell. With Zig all but OpenSSL are
# Zig's own, so its version stands for them.
# Otherwise the path of the build folder, which has no spaces, is kept out of the
# exe and its symbols.
if [ $debug = yes ]; then
    CFLAGS='-g -O0'
else
    CFLAGS="${CFLAGS--g -O2} -ffile-prefix-map=$(cygpath -m "$build")=."
fi
# The flags that toolchain.sh has for this shell come first, so that a flag in
# the caller's own CFLAGS has the last word. They are part of what is compared
# below, so a build folder from before such a flag is configured again.
export CFLAGS="${tc_cflags:+$tc_cflags }$CFLAGS"
echo "build.sh: CFLAGS=$CFLAGS"
# The versions of those packages are the names of pacman's records of them.
# pacman is not asked: it starts copies of itself, and such a start has hung for
# good. gate-spaces.sh sets IPERF3_PACKAGE_DB to stand in for an upgrade.
package_db=${IPERF3_PACKAGE_DB:-/var/lib/pacman/local}
[ -d "$package_db" ] ||
    echo "build.sh: no folder $package_db, so an upgrade of a package will not be seen; after one, use --clean." >&2
package_versions() {
    local name record found
    for name in "${tc_versioned[@]}"; do
        found=
        for record in "$package_db/$tc_prefix-$name"-*; do
            # NAME-VERSION-RELEASE, and neither of the last two has a "-": this
            # leaves out a package whose name only starts with NAME.
            [[ ${record##*/} =~ ^$tc_prefix-$name-[^-]+-[^-]+$ ]] || continue
            echo "${record##*/}"
            found=yes
        done
        [ -n "$found" ] || echo "no record of $tc_prefix-$name"
    done
}
# The source is hashed, not the copy, where autoreconf may replace a macro file.
setup=$( (cd "$root" && configure_inputs) | sha256sum; echo "${options[*]}"
    # Unset and empty differ: configure then adds no flags of its own.
    printf '%s\n' "debug=$debug" "CC${CC+=$CC}" "CFLAGS${CFLAGS+=$CFLAGS}" "LDFLAGS${LDFLAGS+=$LDFLAGS}"
    package_versions
    # Zig is no package, so it is asked for its version. The scripts that call
    # it hold flags, and make does not see one of them change.
    [ -z "${IPERF3_ZIG-}" ] || { "$IPERF3_ZIG" version; cat "$tc_zig_scripts"/iperf3-zig-*; })
makefiles=$(cat Makefile.am */Makefile.am | sha256sum)
if [ ! -f Makefile ] || [ "$(cat .setup 2>/dev/null)" != "$setup" ]; then
    rm -f .setup
    # Copied again each time, as an upgrade of OpenSSL is one reason to be here.
    rm -rf openssl
    if [ -n "$zig_openssl" ]; then
        mkdir -p openssl/include openssl/lib
        cp -r "$tc_root/include/openssl" openssl/include/
        cp "$tc_root"/lib/lib{ssl,crypto}.a openssl/lib/
    fi
    autoreconf -fi
    ./configure "${options[@]}" || {
        # Told where OpenSSL is, configure stops if it cannot use it.
        [ -z "$zig_openssl" ] ||
            echo "build.sh: if that was OpenSSL, see $build/config.log; --no-openssl builds without it." >&2
        exit 1
    }
    make clean >/dev/null
    printf '%s\n' "$setup" > .setup
    printf '%s\n' "$makefiles" > .makefiles
elif [ "$(cat .makefiles 2>/dev/null)" != "$makefiles" ]; then
    automake
    ./config.status
    printf '%s\n' "$makefiles" > .makefiles
fi

# configure goes on without OpenSSL if it cannot use it.
if [[ " ${options[*]} " != *" --without-openssl "* ]] && ! grep -q '^#define HAVE_SSL 1' src/iperf_config.h; then
    rm -f .setup
    echo "build.sh: configure could not use OpenSSL; see $build/config.log." >&2
    echo "build.sh: to build without authentication, use --no-openssl." >&2
    exit 1
fi

# The commit, for --version. Only a clone of this project knows it: an archive
# unpacked inside another repository must not take that one's commit.
commit=
[ ! -e "$root/.git" ] || commit=$(git -C "$root" describe --always --dirty) || commit=
header=${commit:+"#define IPERF_WIN32_COMMIT \"$commit\""}
# Written only when it changes, so that nothing is compiled again without need.
[ -f src/win32_commit.h ] && [ "$(cat src/win32_commit.h)" = "$header" ] ||
    printf '%s\n' "$header" >src/win32_commit.h

# A -j in MAKEFLAGS wins over the default of one job for each CPU.
jobs=(-j"$(nproc)")
[[ " ${MAKEFLAGS-}" != *" -j"* ]] || jobs=()
if [ -n "$target" ]; then
    exec make -C src "${jobs[@]}" "$target"
fi
make "${jobs[@]}"
# One test program at a time, whatever MAKEFLAGS says: t_win32 checks times.
[ "$check" = no ] || make -j1 check

mkdir -p "$dist/licenses"
# The symbols go into a file of their own, which a debugger finds by the link in
# the exe. This happens here, not in $dist, whose path binutils may not take.
# split_debug: move the symbols of iperf3.exe to iperf3.exe.debug. LLVM's objcopy
# may not do that for an ARM64 exe; then the file with the symbols is the exe as
# it was. For x86_64 a failure stays one.
split_debug() {
    if ! "$tc_objcopy" --only-keep-debug iperf3.exe iperf3.exe.debug; then
        [ "$tc_arch" = aarch64 ] || return 1
        cp iperf3.exe iperf3.exe.debug
        echo "build.sh: this objcopy cannot split the symbols; iperf3.exe.debug is the whole exe" >&2
    fi
    "$tc_strip" iperf3.exe
    "$tc_objcopy" --add-gnu-debuglink=iperf3.exe.debug iperf3.exe
}
cp src/iperf3.exe iperf3.exe
split_debug
cp iperf3.exe iperf3.exe.debug "$dist/"
# Whoever passes the exe on must include these. Replace only what this script
# puts there: other programs may keep their licences in the same folder.
rm -rf "${dist:?}"/licenses/{crt,openssl,winpthreads,compiler-rt,zig}
cp "$root/LICENSE" "$dist/licenses/iperf3.txt"
for package in "${packages[@]}"; do
    cp -r "$license_root/$package" "$dist/licenses/$package"
done
if [ ${#tc_zig_licences[@]} -gt 0 ]; then
    mkdir "$dist/licenses/zig"
    for file in "${tc_zig_licences[@]}"; do
        cp "$tc_zig_dir/$file" "$dist/licenses/zig/"
    done
fi
echo "Built ${dist#"$root"/}/iperf3.exe"
