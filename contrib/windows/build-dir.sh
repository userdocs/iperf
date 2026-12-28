# Sourced by build.sh, test.sh and the gates that build, so that they agree on
# the build folder and on what configure depends on.

# configure_inputs: the source that configure's result depends on, in the current
# folder, for build.sh and the gates to hash. configure's checks compile with the
# src/win32 headers and look at their names and structures, so any edit of one
# counts.
configure_inputs() {
    sha256sum configure.ac config/a*.m4 config/iperf*.m4 src/win32/*.h \
        src/win32/include/*.h src/win32/include/*/*.h
}

# unsafe_character PATH: the first of \ " # $ & ' ( ) ; and the backquote in PATH,
# if it has one. configure refuses to work in a folder with one of \ " # $ & ' or
# the backquote in its path. ( ) and ; pass that check, but build.sh puts the build
# folder into CFLAGS (-ffile-prefix-map), and make pastes CFLAGS into commands that
# /bin/sh parses. \ and " are not in a path that gets here: no Windows name has
# one, and cygpath has turned a \ between folders into /.
unsafe_character() {
    local found=${1//[^\\\"\#\$\&\'\`\(\)\;]/}
    printf %s "${found:0:1}"
}

# default_build_dir ROOT: the build folder for the source in ROOT. make cannot
# work in a folder with spaces in its path, nor can the build in one with the
# characters above, so such a source is built under /tmp.
# Windows takes a path in either letter case, so ASCII letters are folded first.
default_build_dir() {
    if [[ $1 == *[[:space:]]* || -n $(unsafe_character "$1") ]]; then
        echo "/tmp/iperf3-build-$(printf '%s' "$1" | LC_ALL=C tr 'A-Z' 'a-z' | sha256sum | cut -c1-12)"
    else
        echo "$1/build-windows"
    fi
}
