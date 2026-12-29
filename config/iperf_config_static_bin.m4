# Also link binaries as static. Native Windows does so unless told otherwise,
# to give one exe that needs no other files. Needs AC_CANONICAL_HOST before it.
AC_ARG_ENABLE([static-bin],
    AS_HELP_STRING([--enable-static-bin], [link iperf3 binary statically (default on MinGW)]),
    [AS_IF([test "x$enableval" = xno],
        [enable_static_bin=no],
        [enable_static_bin=yes])],
    [case $host_os in
       mingw*) enable_static_bin=yes ;;
     esac])
AM_CONDITIONAL([ENABLE_STATIC_BIN], [test x$enable_static_bin = xno])

AS_IF([test "x$enable_static_bin" = xyes],
 [enable_static=yes
  enable_shared=no
  LDFLAGS="$LDFLAGS --static"])
