AUTOMAKE_OPTIONS        = subdir-objects

lib_LTLIBRARIES         = libiperf.la                                   # Build and install an iperf library
bin_PROGRAMS            = iperf3                                        # Build and install an iperf binary
if ENABLE_PROFILING
noinst_PROGRAMS         = t_timer t_units t_uuid t_api t_auth iperf3_profile   # Build, but don't install the test programs and a profiled version of iperf3
else
noinst_PROGRAMS         = t_timer t_units t_uuid t_api t_auth                  # Build, but don't install the test programs
endif
if WINDOWS
noinst_PROGRAMS        += t_win32 t_win32_break                         # Tests for the native Windows layer
endif
include_HEADERS         = iperf_api.h                                   # Defines the headers that get installed with the program


# Specify the source files and flags for the iperf library
libiperf_la_SOURCES     = \
                        cjson.c \
                        cjson.h \
                        flowlabel.h \
                        iperf.h \
                        iperf_api.c \
                        iperf_api.h \
                        iperf_error.c \
                        iperf_auth.h \
                        iperf_auth.c \
                        iperf_client_api.c \
                        iperf_locale.c \
                        iperf_locale.h \
                        iperf_server_api.c \
                        iperf_tcp.c \
                        iperf_tcp.h \
                        iperf_udp.c \
                        iperf_udp.h \
                        iperf_sctp.c \
                        iperf_sctp.h \
                        iperf_util.c \
                        iperf_util.h \
                        iperf_time.c \
                        iperf_time.h \
                        iperf_pthread.c \
                        iperf_pthread.h \
			dscp.c \
                        net.c \
                        net.h \
                        portable_endian.h \
                        queue.h \
                        tcp_info.c \
                        timer.c \
                        timer.h \
                        units.c \
                        units.h \
                        version.h

# The native Windows layer
WIN32_SOURCES           = \
                        win32/win32_compat.h \
                        win32/win32_congestion.c \
                        win32/win32_daemon.c \
                        win32/win32_errno.c \
                        win32/win32_interface.c \
                        win32/win32_options.c \
                        win32/win32_perf.c \
                        win32/win32_signal.c \
                        win32/win32_socket.c \
                        win32/win32_system.c \
                        win32/win32_system.h \
                        win32/win32_tcpinfo.c \
                        win32/win32_udp.c
if WINDOWS
libiperf_la_SOURCES    += $(WIN32_SOURCES)
endif
# t_auth reads its test keys from the current folder: without them "make check"
# fails in an unpacked archive.
EXTRA_DIST              = win32 public.pem private.pem
# make copies the whole folder, so leave out what a build put there.
dist-hook:
	rm -rf $(distdir)/win32/.deps $(distdir)/win32/.libs
	rm -f $(distdir)/win32/*.o $(distdir)/win32/*.lo $(distdir)/win32/.dirstamp

# Specify the sources and various flags for the iperf binary
iperf3_SOURCES          = main.c
iperf3_CFLAGS           = -g
iperf3_LDADD            = libiperf.la
iperf3_LDFLAGS          = -g
if WINDOWS
# DLLs come from System32 only
iperf3_SOURCES         += win32/win32_loadconfig.c
# The manifest makes Windows pass arguments and file names as UTF-8. The same
# file has the version details, for which version.h is in the build folder.
iperf3_LDADD           += win32/iperf3-resource.o
win32/iperf3-resource.o: win32/iperf3.rc win32/iperf3.manifest version.h
	$(WINDRES) -I$(srcdir)/win32 -I. -DIPERF_VERSION_NUMBERS=$(WIN32_VERSION_NUMBERS) -o $@ $(srcdir)/win32/iperf3.rc
endif

if ENABLE_PROFILING
# If the iperf-profiled-binary is enabled
# Specify the sources and various flags for the profiled iperf binary. This
# binary recompiles all the source files to make sure they are all profiled.
iperf3_profile_SOURCES  = main.c \
                          $(libiperf_la_SOURCES)

iperf3_profile_CFLAGS   = -pg -g
iperf3_profile_LDADD    = libiperf.la
iperf3_profile_LDFLAGS  = -pg -g
endif

# Specify the sources and various flags for the test cases
t_timer_SOURCES         = t_timer.c
t_timer_CFLAGS          = -g
t_timer_LDFLAGS         =
t_timer_LDADD           = libiperf.la

t_units_SOURCES         = t_units.c
t_units_CFLAGS          = -g
t_units_LDFLAGS         =
t_units_LDADD           = libiperf.la

t_uuid_SOURCES          = t_uuid.c
t_uuid_CFLAGS           = -g
t_uuid_LDFLAGS          =
t_uuid_LDADD            = libiperf.la

t_api_SOURCES           = t_api.c
t_api_CFLAGS            = -g
t_api_LDFLAGS           =
t_api_LDADD             = libiperf.la

t_auth_SOURCES           = t_auth.c
t_auth_CFLAGS            = -g
t_auth_LDFLAGS           =
t_auth_LDADD             = libiperf.la

if WINDOWS
t_win32_SOURCES          = t_win32.c
t_win32_CFLAGS           = -g
t_win32_LDFLAGS          =
t_win32_LDADD            = libiperf.la

t_win32_break_SOURCES    = t_win32_break.c
t_win32_break_CFLAGS     = -g
t_win32_break_LDFLAGS    =
endif


# Specify which tests to run during a "make check"
TESTS                   = \
                        t_timer \
                        t_units \
                        t_uuid  \
                        t_api \
			t_auth
if WINDOWS
TESTS                  += t_win32
endif

dist_man_MANS          = iperf3.1 libiperf.3

install-exec-hook:
	if test -n "$(LDCONFIG)"; then $(LDCONFIG) || true; fi
