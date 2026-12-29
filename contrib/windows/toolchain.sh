# Sourced by build.sh and the gates: what differs between the MSYS2
# shells that iperf3 is built in. Nothing happens until windows_toolchain is
# called, and it starts no program.

# windows_toolchain [MSYSTEM]: set the tc_* variables for that shell, which is
# this one if none is given. Returns 1 for a shell that is not in the table, and
# then sets only tc_shells, for the message that refuses it.
#   tc_arch              the processor, as in dist/windows-ARCH/
#   tc_machine           the machine in the header of an exe for it, in hex
#   tc_cc                the compiler
#   tc_prefix            what the names of the shell's packages start with
#   tc_root              the shell's folder in MSYS2
#   tc_compiler_package  the package of the compiler, without the prefix
#   tc_licences          the packages with a part in every exe, whose licences go with it
#   tc_versioned         the packages whose upgrade means configuring again
#   tc_cflags            the compiler flags that build.sh adds in this shell
#   tc_shells            the shells in the table, for a message
#   tc_objcopy, tc_strip, tc_objdump, tc_nm, tc_addr2line
#                        those tools: LLVM's, where the shell has no binutils
# If IPERF3_ZIG is set, Zig is the compiler in either shell: see windows_zig,
# which changes some of the above and sets these. Without it they are empty.
#   tc_suffix            what the names of the build and result folders end with
#   tc_env               NAME=VALUE for configure: the tools that are Zig's
#   tc_zig_dir           Zig's folder
#   tc_zig_scripts       the folder of the scripts that call zig
#   tc_zig_licences      the files in Zig's folder with the licences of its
#                        parts in every exe
windows_toolchain() {
    local tool
    tc_shells="UCRT64 or CLANGARM64"
    case ${1-${MSYSTEM-}} in
        UCRT64)
            tc_arch=x86_64
            tc_machine=8664
            tc_cc=x86_64-w64-mingw32-gcc
            tc_prefix=mingw-w64-ucrt-x86_64
            tc_root=/ucrt64
            tc_compiler_package=gcc
            tc_licences=(crt winpthreads)
            tc_versioned=(gcc binutils crt headers winpthreads openssl)
            tc_cflags=
            ;;
        CLANGARM64)
            tc_arch=aarch64
            tc_machine=aa64
            tc_cc=aarch64-w64-mingw32-clang
            tc_prefix=mingw-w64-clang-aarch64
            tc_root=/clangarm64
            tc_compiler_package=clang
            tc_licences=(crt winpthreads compiler-rt)
            tc_versioned=(clang lld llvm-tools compiler-rt crt headers winpthreads openssl)
            # Microsoft's rules for ARM64 ask every function to keep the
            # frame pointer, for the fast stack walks of ETW and other
            # services. clang keeps none for this target unless told to
            # (measured: the code of one function without and with the flag,
            # in run 52393481326 on GitHub).
            tc_cflags=-fno-omit-frame-pointer
            ;;
        *) return 1 ;;
    esac
    for tool in objcopy strip objdump nm addr2line; do
        if command -v "$tool" >/dev/null; then
            printf -v "tc_$tool" %s "$tool"
        else
            printf -v "tc_$tool" %s "llvm-$tool"
        fi
    done
    tc_suffix= tc_env=() tc_zig_dir= tc_zig_scripts= tc_zig_licences=()
    [ -z "${IPERF3_ZIG-}" ] || windows_zig
}

# windows_zig: change the row of the shell to compile with the Zig whose zig.exe
# IPERF3_ZIG names, by its full path. Zig is a compiler for every processor and
# brings the linker, the MinGW-w64 runtime and the thread library, so the shell
# only says which processor to build for. It still gives the tools that look at
# the exe, and the licence texts of that runtime and library, which Zig's
# folder lacks: those of the shell's own packages are the same texts.
# Zig has no OpenSSL, so that is the shell's: build.sh links its static
# libraries, which the shell's own compiler made.
windows_zig() {
    # As Windows writes a path, it has \, which a shell takes for an escape.
    IPERF3_ZIG=${IPERF3_ZIG//\\//}
    tc_zig_dir=${IPERF3_ZIG%/*}
    # cd and pwd start no program, and give a path that PATH can hold: this
    # file may have been named as Windows writes a path, with a colon.
    local here=${BASH_SOURCE[0]}
    [[ $here == */* ]] || here=./$here
    tc_zig_scripts=$(cd "${here%/*}/zig" && pwd) || return
    tc_suffix=-zig
    # zig takes its subcommand as a second word, and build.sh, configure and
    # the gates take a compiler to be one word, so scripts stand for them.
    tc_cc=iperf3-zig-cc
    tc_compiler_package=llvm-tools
    tc_licences=(crt winpthreads)
    tc_zig_licences=(LICENSE lib/libc/mingw/COPYING)
    # Zig is no package of MSYS2: build.sh asks zig for its version. Of those
    # that are, only OpenSSL gives code to the exe.
    tc_versioned=(openssl)
    # LLVM's tools, as Zig's linker is LLVM's, also where the shell has binutils:
    # only these are tested on what Zig links.
    local tool
    for tool in objcopy strip objdump nm addr2line; do
        printf -v "tc_$tool" %s "llvm-$tool"
    done
    # NM too: libtool looks for nm, and the shell may only have llvm-nm.
    tc_env=(CC=$tc_cc AR=iperf3-zig-ar RANLIB=iperf3-zig-ranlib LD=iperf3-zig-ld
        WINDRES=iperf3-zig-windres NM=$tc_nm)
    export IPERF3_ZIG IPERF3_ZIG_TARGET=$tc_arch-windows-gnu
    [[ :$PATH: == *":$tc_zig_scripts:"* ]] || PATH=$tc_zig_scripts:$PATH
}
