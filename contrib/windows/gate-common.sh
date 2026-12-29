# Sourced by the gates that build: what they share. The caller sets $root.
. "$root/contrib/windows/build-dir.sh"
# What differs between the MSYS2 shells: the tc_* variables.
. "$root/contrib/windows/toolchain.sh"
windows_toolchain || {
    echo "${0##*/}: run this in the MSYS2 $tc_shells shell (this one is '${MSYSTEM:-not MSYS2}')." >&2
    exit 1
}

# Up to four gates run at once, so each takes a quarter of the CPUs for make.
[[ " ${MAKEFLAGS-}" == *" -j"* ]] ||
    export MAKEFLAGS="${MAKEFLAGS-} -j$(( ($(nproc) + 3) / 4 ))"

# loopback SOURCE [argument ...]: run that source's test.ps1 on results of this
# shell. It runs on Windows itself, in PowerShell 7, which a shell of MSYS2 need
# not have in its PATH.
loopback() {
    local source=$1 pwsh; shift
    pwsh=$(command -v pwsh) || pwsh=$(cygpath -u "$PROGRAMFILES")/PowerShell/7/pwsh.exe
    "$pwsh" -NoProfile -File "$(cygpath -w "$source/contrib/windows/test.ps1")" \
        -Msys2Root "$(cygpath -w /)" -Processor "${processor-$tc_arch}" "$@"
}

# configure_cache SOURCE NAME: let the configure runs that follow keep what they
# find out about the compiler and the system, which takes most of their time.
# The cache is under .gate-cache/, which Git ignores, and a new one is started
# when configure_inputs, build.sh or toolchain.sh in SOURCE, a flag or any MSYS2
# package changes.
# Every build still starts from nothing. This sets $cache, which a gate that
# fails must delete.
# The configured folders are not kept, although the gates are slow: they check a build from a fresh unpack.
configure_cache() {
    # configure splits CONFIG_SITE at spaces, which would also lose /etc/config.site,
    # so in a folder with spaces go without a cache.
    [[ $root != *[[:space:]]* ]] || return 0
    local dir=$root/.gate-cache key
    # build.sh adds flags of its own, and toolchain.sh names the compiler, so they
    # are part of the key too. The names of
    # pacman's records hold the packages' versions; pacman itself can hang.
    key=$({ (cd "$1" && configure_inputs && sha256sum contrib/windows/build.sh contrib/windows/toolchain.sh) && ls /var/lib/pacman/local &&
        printf '%s\n' "CC${CC+=$CC}" "CPPFLAGS${CPPFLAGS+=$CPPFLAGS}" \
            "CFLAGS${CFLAGS+=$CFLAGS}" "LDFLAGS${LDFLAGS+=$LDFLAGS}"; } |
        sha256sum | cut -c1-12)
    cache=$dir/$2-$key.cache
    mkdir -p "$dir"
    find "$dir" -name "$2-*" ! -name "$2-$key.*" -delete
    # configure refuses a cache from a run with other CFLAGS, and those of
    # build.sh name the build folder, which is another one each time. The key
    # holds what they come from, so the site file drops configure's record of
    # them. Its check of the other variables stays.
    {
        echo '. /etc/config.site'
        printf 'cache_file=%q\n' "$cache"
        echo '[ ! -f "$cache_file" ] || sed -i /^ac_cv_env_CFLAGS_/d "$cache_file"'
    } >"${cache%.cache}.site"
    export CONFIG_SITE=${cache%.cache}.site
}
