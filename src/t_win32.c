/*
 * Unit tests for the native Windows compatibility layer (src/win32).
 * Built and run only on Windows.
 */
#include "iperf_config.h"

#undef NDEBUG
#include <assert.h>
#include <getopt.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define IPERF_WIN32_NO_REDIRECT     /* test the wrappers by name, against raw Winsock */
#include "win32_compat.h"
#if defined(HAVE_SSL)
#include "iperf_auth.h"         /* includes headers of OpenSSL */
#endif /* HAVE_SSL */
#include "iperf.h"
#include "iperf_api.h"
#include "iperf_tcp.h"
#include "iperf_udp.h"
#include "net.h"

#include <iphlpapi.h>
#include <mswsock.h>
#include <process.h>
#include <tlhelp32.h>
#include <winioctl.h>

#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif

static void
test_errno_mapping(void)
{
    assert(iperf_win32_errno_from_wsa(WSAEWOULDBLOCK) == EWOULDBLOCK);
    assert(iperf_win32_errno_from_wsa(WSAECONNREFUSED) == ECONNREFUSED);
    assert(iperf_win32_errno_from_wsa(WSAENOTSOCK) == EBADF); /* is_closed() needs this */
    assert(iperf_win32_errno_from_wsa(WSAENOBUFS) == ENOBUFS);
    assert(iperf_win32_errno_from_wsa(WSAEADDRINUSE) == EADDRINUSE);
    assert(iperf_win32_errno_from_wsa(99999) == EIO);
}

static void
test_errno_wire(void)
{
    assert(iperf_win32_errno_to_wire(ECONNREFUSED) == 111);
    assert(iperf_win32_errno_to_wire(ETIMEDOUT) == 110);
    assert(iperf_win32_errno_from_wire(104) == ECONNRESET);
    assert(iperf_win32_errno_to_wire(0) == 0);
    assert(iperf_win32_errno_to_wire(ENOENT) == ENOENT); /* same on both */
    /* From 35 on the C library's numbers are not those of Linux either. */
    assert(iperf_win32_errno_to_wire(EDEADLK) == 35);
    assert(iperf_win32_errno_to_wire(ENAMETOOLONG) == 36);
    assert(iperf_win32_errno_from_wire(36) == ENAMETOOLONG);
    assert(iperf_win32_errno_from_wire(38) == ENOSYS);
    assert(iperf_win32_errno_to_wire(ELOOP) == 40);
}

/* A stopped thread should end within 100 ms; allow for a busy computer. */
#define STOP_LIMIT_MS 1000

/* Every error that can reach a peer must survive the trip both ways. */
static void
test_errno_round_trip(void)
{
    static const int errors[] = {
        EWOULDBLOCK, ENOTSOCK, EDESTADDRREQ, EMSGSIZE, EPROTOTYPE, ENOPROTOOPT,
        EPROTONOSUPPORT, EOPNOTSUPP, EAFNOSUPPORT, EADDRINUSE, EADDRNOTAVAIL,
        ENETDOWN, ENETUNREACH, ENETRESET, ECONNABORTED, ECONNRESET, ENOBUFS,
        EISCONN, ENOTCONN, ETIMEDOUT, ECONNREFUSED, EHOSTUNREACH, EALREADY,
        EINPROGRESS, ECANCELED, EPIPE, EBADF, EINTR, EINVAL, ENOMEM,
        EDEADLK, ENAMETOOLONG, ENOLCK, ENOSYS, ENOTEMPTY, ELOOP, 0
    };
    size_t i;

    for (i = 0; i < sizeof(errors) / sizeof(errors[0]); i++)
        assert(iperf_win32_errno_from_wire(iperf_win32_errno_to_wire(errors[i])) == errors[i]);
}

/* ---------------------------------------------------------------- helpers */

static int
make_socket(int type)
{
    int s = iperf_win32_socket(AF_INET, type, 0);

    assert(s >= 0);
    return s;
}

static struct sockaddr_in
loopback(unsigned short port)
{
    struct sockaddr_in a = {0};

    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = port;
    return a;
}

static unsigned short
port_of(int s)
{
    struct sockaddr_storage a;
    socklen_t len = sizeof(a);

    assert(iperf_win32_getsockname(s, (struct sockaddr *) &a, &len) == 0);
    return SS_PORT(&a);
}

/* Bind to a loopback port the way iperf3 does. Port 0 picks a free one. */
static int
bind_reuse(int s, unsigned short port)
{
    struct sockaddr_in a = loopback(port);
    int on = 1;

    assert(iperf_win32_setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on)) == 0);
    return iperf_win32_bind(s, (struct sockaddr *) &a, sizeof(a));
}

static void
connect_to(int s, unsigned short port)
{
    struct sockaddr_in a = loopback(port);

    assert(iperf_win32_connect(s, (struct sockaddr *) &a, sizeof(a)) == 0);
}

static void
tcp_pair(int pair[2])
{
    int l = make_socket(SOCK_STREAM);

    assert(bind_reuse(l, 0) == 0);
    assert(iperf_win32_listen(l, 1) == 0);
    pair[0] = make_socket(SOCK_STREAM);
    connect_to(pair[0], port_of(l));
    pair[1] = iperf_win32_accept(l, NULL, NULL);
    assert(pair[1] >= 0);
    iperf_win32_close(l);
}

static void
udp_pair(int pair[2])
{
    pair[0] = make_socket(SOCK_DGRAM);
    pair[1] = make_socket(SOCK_DGRAM);
    assert(bind_reuse(pair[0], 0) == 0);
    assert(bind_reuse(pair[1], 0) == 0);
    connect_to(pair[0], port_of(pair[1]));
    connect_to(pair[1], port_of(pair[0]));
}

static void
close_pair(int pair[2])
{
    iperf_win32_close(pair[0]);
    iperf_win32_close(pair[1]);
}

static double
now_ms(void)
{
    LARGE_INTEGER t, f;

    QueryPerformanceCounter(&t);
    QueryPerformanceFrequency(&f);
    return t.QuadPart * 1000.0 / f.QuadPart;
}

/* ---------------------------------------------------------- socket wrappers */

static void
test_socket_failure_is_minus_one(void)
{
    errno = 0;
    assert(iperf_win32_socket(12345, SOCK_STREAM, 0) == -1);
    assert(errno == EAFNOSUPPORT);
}

/* POSIX tells the family of a socket that has no address yet. */
static void
test_getsockname_unbound(void)
{
    struct sockaddr_storage sa;
    socklen_t len = sizeof(sa);
    int s = iperf_win32_socket(AF_INET6, SOCK_STREAM, 0);

    assert(s >= 0);
    memset(&sa, 0xff, sizeof(sa));
    assert(iperf_win32_getsockname(s, (struct sockaddr *) &sa, &len) == 0);
    assert(sa.ss_family == AF_INET6);
    assert(len == sizeof(struct sockaddr_in6));
    assert(SS_PORT(&sa) == 0);
    iperf_win32_close(s);
}

/* TCP_MAXSEG must limit the segments of a client, and of what a server accepts. The
 * server listens on [::] for both families, and sets the size before it says so. */
static void
check_mss(int family, int size)
{
    struct sockaddr_storage a;
    struct sockaddr_in *a4 = (struct sockaddr_in *) &a;
    struct sockaddr_in6 *a6 = (struct sockaddr_in6 *) &a;
    int l = iperf_win32_socket(AF_INET6, SOCK_STREAM, 0), c = iperf_win32_socket(family, SOCK_STREAM, 0);
    int s, got, off = 0;
    socklen_t len = sizeof(got);

    assert(iperf_win32_setsockopt(l, IPPROTO_TCP, TCP_MAXSEG, &size, sizeof(size)) == 0);
    assert(iperf_win32_setsockopt(l, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) == 0);
    memset(&a, 0, sizeof(a));
    a.ss_family = AF_INET6;
    assert(iperf_win32_bind(l, (struct sockaddr *) &a, sizeof(*a6)) == 0);
    a.ss_family = family;
    SS_PORT(&a) = port_of(l);
    if (family == AF_INET)
        a4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else
        a6->sin6_addr.s6_addr[15] = 1;
    assert(iperf_win32_setsockopt(c, IPPROTO_TCP, TCP_MAXSEG, &size, sizeof(size)) == 0);
    assert(iperf_win32_listen(l, 1) == 0);
    assert(iperf_win32_connect(c, (struct sockaddr *) &a, family == AF_INET ? sizeof(*a4) : sizeof(*a6)) == 0);
    s = iperf_win32_accept(l, NULL, NULL);
    assert(s >= 0);
    assert(iperf_win32_getsockopt(c, IPPROTO_TCP, TCP_MAXSEG, &got, &len) == 0);
    assert(got == size);
    assert(iperf_win32_getsockopt(s, IPPROTO_TCP, TCP_MAXSEG, &got, &len) == 0);
    assert(got == size);
    iperf_win32_close(s);
    iperf_win32_close(c);
    iperf_win32_close(l);
}

static void
test_mss(void)
{
    check_mss(AF_INET, 1000);
    check_mss(AF_INET6, 1300);
}

/* A connection of `family` to a listener on [::] that takes both, as a server's
 * control connection is: p[0] is the server's end of it. */
static void
pair_to_both(int family, int p[2])
{
    struct sockaddr_storage a;
    struct sockaddr_in *a4 = (struct sockaddr_in *) &a;
    struct sockaddr_in6 *a6 = (struct sockaddr_in6 *) &a;
    int l = iperf_win32_socket(AF_INET6, SOCK_STREAM, 0), off = 0;

    assert(l >= 0);
    assert(iperf_win32_setsockopt(l, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) == 0);
    memset(&a, 0, sizeof(a));
    a.ss_family = AF_INET6;
    assert(iperf_win32_bind(l, (struct sockaddr *) &a, sizeof(*a6)) == 0);
    assert(iperf_win32_listen(l, 1) == 0);
    a.ss_family = family;
    SS_PORT(&a) = port_of(l);
    if (family == AF_INET)
        a4->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else
        a6->sin6_addr.s6_addr[15] = 1;
    p[1] = iperf_win32_socket(family, SOCK_STREAM, 0);
    assert(p[1] >= 0);
    assert(iperf_win32_connect(p[1], (struct sockaddr *) &a, family == AF_INET ? sizeof(*a4) : sizeof(*a6)) == 0);
    p[0] = iperf_win32_accept(l, NULL, NULL);
    assert(p[0] >= 0);
    iperf_win32_close(l);
}

/*
 * Over IPv6 Windows cannot limit segments to less than 1220 bytes, and a
 * server's listener for both families takes such a size without a word. A
 * server that would send must refuse the test, as a Windows client does.
 */
static void
test_mss_server(void)
{
    static const char asked[] = "{\"tcp\":true,\"time\":1,\"parallel\":1,\"len\":131072,"
                                "\"MSS\":1000,\"reverse\":true}";
    uint32_t size = htonl((uint32_t) strlen(asked));
    struct iperf_test *test;
    int p[2];

    pair_to_both(AF_INET, p);
    assert(!iperf_win32_mss_too_small(p[0], 1000));     /* IPv4 on a socket for both */
    close_pair(p);

    pair_to_both(AF_INET6, p);
    assert(iperf_win32_mss_too_small(p[0], 1000));
    assert(iperf_win32_mss_too_small(p[0], 1219));
    assert(!iperf_win32_mss_too_small(p[0], 1220));
    assert(!iperf_win32_mss_too_small(p[0], 0));        /* no -M */

    /* What a client with -M 1000 -R sends to a server. */
    test = iperf_new_test();
    assert(test != NULL && iperf_defaults(test) == 0);
    test->role = 's';
    test->ctrl_sck = p[0];
    assert(iperf_win32_send(p[1], &size, sizeof(size), 0) == (ssize_t) sizeof(size));
    assert(iperf_win32_send(p[1], asked, strlen(asked), 0) == (ssize_t) strlen(asked));
    i_errno = 0;
    assert(iperf_exchange_parameters(test) == -1);
    assert(i_errno == IESETMSS);
    iperf_free_test(test);
    close_pair(p);
}

/*
 * The length of a wait is the difference of two counter values, rounded down
 * once. Rounding each value first made a wait up to a microsecond too short.
 */
static void
test_ms_between(void)
{
    /* At 10 MHz 9 ticks are 0.9 us, so this is 49.9991 ms. */
    assert(iperf_win32_ms_between(9, 500000, 10000000) == 49);
    assert(iperf_win32_ms_between(9, 500009, 10000000) == 50);
    assert(iperf_win32_ms_between(0, 499999, 10000000) == 49);
    assert(iperf_win32_ms_between(0, 500000, 10000000) == 50);
    /* A frequency that divides neither a second nor a millisecond. */
    assert(iperf_win32_ms_between(0, 3579544, 3579545) == 999);
    assert(iperf_win32_ms_between(0, 3579545, 3579545) == 1000);
    assert(iperf_win32_ms_between(1, 3580, 3579545) == 0);
    assert(iperf_win32_ms_between(1, 3581, 3579545) == 1);
    /* 30 days, with a counter that has run for years. */
    assert(iperf_win32_ms_between(3000000000000000LL, 3000000000000000LL + 25920000000000LL,
                                  10000000) == 2592000000LL);
}

/* The time from A to B, in ms, which must not be under LIMIT. */
static void
waited_at_least(LARGE_INTEGER a, LARGE_INTEGER b, LARGE_INTEGER f, double limit)
{
    double ms = (b.QuadPart - a.QuadPart) * 1000.0 / f.QuadPart;

    if (ms < limit) {
        fprintf(stderr, "a wait of %g ms ended after %.6f ms\n", limit, ms);
        assert(!"a wait ended early");
    }
}

/* A wait that ends early makes iperf3 start the whole wait again. */
static void
test_select_not_early(void)
{
    int s = make_socket(SOCK_DGRAM), i;
    LARGE_INTEGER f, a, b;

    assert(bind_reuse(s, 0) == 0);
    QueryPerformanceFrequency(&f);
    for (i = 0; i < 40; i++) {
        struct timeval tv = { 0, 50000 };
        fd_set r;

        FD_ZERO(&r);
        FD_SET(s, &r);
        QueryPerformanceCounter(&a);
        assert(iperf_win32_select(s + 1, &r, NULL, NULL, &tv) == 0);
        QueryPerformanceCounter(&b);
        waited_at_least(a, b, f, 50);
    }
    /* Windows often wakes just before 31 ms. Start at every point within one. */
    for (i = 0; i < 100; i++) {
        struct timeval tv = { 0, 31000 };
        fd_set r;

        FD_ZERO(&r);
        FD_SET(s, &r);
        do
            QueryPerformanceCounter(&a);
        while (a.QuadPart * 1000 % f.QuadPart * 20 / f.QuadPart != i % 20);
        assert(iperf_win32_select(s + 1, &r, NULL, NULL, &tv) == 0);
        QueryPerformanceCounter(&b);
        waited_at_least(a, b, f, 31);
    }
    iperf_win32_close(s);
}

/* The algorithm that the socket reports. */
static void
expect_congestion(int s, const char *expected)
{
    char name[TCP_CA_NAME_MAX + 1];
    socklen_t len = TCP_CA_NAME_MAX;

    assert(iperf_win32_getsockopt(s, IPPROTO_TCP, TCP_CONGESTION, name, &len) == 0);
    assert(strcmp(name, expected) == 0);
}

static int
set_congestion(int s, const char *name)
{
    return iperf_win32_setsockopt(s, IPPROTO_TCP, TCP_CONGESTION, name, (socklen_t) strlen(name));
}

static void
test_congestion_names(void)
{
    static const char *names[] = { "reno", "ctcp", "dctcp", "ledbat", "cubic", "bbr2" };
    int i;

    for (i = 0; i < 6; i++) {
        assert(iperf_win32_congestion_number(names[i]) == i + 1);
        assert(strcmp(iperf_win32_congestion_name(i + 1), names[i]) == 0);
    }
    assert(iperf_win32_congestion_number("newreno") == 1);
    assert(iperf_win32_congestion_number("bbr") == 6);
    assert(iperf_win32_congestion_number("nonsense") == -1);
    assert(strcmp(iperf_win32_congestion_name(0), "unknown") == 0);
    assert(strcmp(iperf_win32_congestion_name(99), "unknown") == 0);
    assert(strcmp(iperf_win32_congestion_wire_name("newreno"), "reno") == 0);
    assert(strcmp(iperf_win32_congestion_wire_name("bbr2"), "bbr") == 0);
    assert(strcmp(iperf_win32_congestion_wire_name("cubic"), "cubic") == 0);
    assert(strcmp(iperf_win32_congestion_wire_name("nonsense"), "nonsense") == 0);
}

/* A listener and a client that is not connected yet. */
static void
listen_and_socket(int *listener, int *client, struct sockaddr_in *a)
{
    socklen_t len = sizeof(*a);

    *listener = make_socket(SOCK_STREAM);
    assert(bind_reuse(*listener, 0) == 0);
    assert(iperf_win32_listen(*listener, 1) == 0);
    assert(iperf_win32_getsockname(*listener, (struct sockaddr *) a, &len) == 0);
    a->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    *client = make_socket(SOCK_STREAM);
}

/* Windows changes the algorithm only before connecting. */
static void
test_congestion_socket(void)
{
    struct sockaddr_in a;
    int listener, client, accepted;

    listen_and_socket(&listener, &client, &a);
    if (!iperf_win32_has_tcp_option(client, TCP_CONGESTION)) {
        printf("no TCP_CONGESTION_ALGORITHM on this Windows, skipped: ");
        iperf_win32_close(client);
        iperf_win32_close(listener);
        return;
    }
    assert(set_congestion(listener, "reno") == 0);      /* already listening */
    assert(set_congestion(client, "newreno") == 0);
    expect_congestion(client, "reno");
    assert(iperf_win32_connect(client, (struct sockaddr *) &a, sizeof(a)) == 0);
    assert((accepted = iperf_win32_accept(listener, NULL, NULL)) >= 0);
    expect_congestion(accepted, "reno");                /* from the listener */
    assert(set_congestion(client, "reno") == 0);
    errno = 0;
    assert(set_congestion(client, "cubic") == -1 && errno == ENOENT);
    expect_congestion(client, "reno");
    errno = 0;
    assert(set_congestion(client, "nonsense") == -1 && errno == ENOENT);
    iperf_win32_close(accepted);
    iperf_win32_close(client);
    iperf_win32_close(listener);
}

/* A Windows version without the option. */
static void
test_congestion_unsupported(void)
{
    int s = make_socket(SOCK_STREAM);

    iperf_win32_refuse_tcp_options(1);
    expect_congestion(s, "unknown");
    errno = 0;
    assert(set_congestion(s, "reno") == -1 && errno == ENOENT);
    iperf_win32_refuse_tcp_options(0);
    iperf_win32_close(s);
}

static void
test_snd_timeout(void)
{
    int s = make_socket(SOCK_STREAM), ms = 1500;
    DWORD value = 0;
    socklen_t len = sizeof(value);

    if (iperf_win32_has_tcp_option(s, TCP_MAXRTMS)) {
        assert(iperf_win32_setsockopt(s, IPPROTO_TCP, TCP_USER_TIMEOUT, &ms, sizeof(ms)) == 0);
        assert(iperf_win32_getsockopt(s, IPPROTO_TCP, TCP_MAXRTMS, &value, &len) == 0);
        assert(value == 1500);
    } else {
        printf("no TCP_MAXRTMS on this Windows, that part skipped: ");
    }
    iperf_win32_close(s);

    s = make_socket(SOCK_STREAM);       /* only whole seconds: rounded up */
    iperf_win32_refuse_tcp_options(1);
    assert(iperf_win32_setsockopt(s, IPPROTO_TCP, TCP_USER_TIMEOUT, &ms, sizeof(ms)) == 0);
    iperf_win32_refuse_tcp_options(0);
    value = 0;
    len = sizeof(value);
    assert(iperf_win32_getsockopt(s, IPPROTO_TCP, TCP_MAXRT, &value, &len) == 0);
    assert(value == 2);
    iperf_win32_close(s);
}

/* What strftime does on Linux, also for what Windows lacks. */
static void
test_strftime(void)
{
    struct tm tm = { .tm_year = 126, .tm_mon = 11, .tm_mday = 5, .tm_hour = 15, .tm_min = 4, .tm_sec = 9, .tm_isdst = -1 };
    struct tm copy = tm;
    char out[64], want[64];

#define SAME(format, text) \
    do { \
        assert(iperf_win32_strftime(out, sizeof(out), format, &tm) == strlen(text)); \
        assert(strcmp(out, text) == 0); \
    } while (0)
    snprintf(want, sizeof(want), "%lld", (long long) mktime(&copy));
    SAME("%s", want);
    SAME("%F %T ", "2026-12-05 15:04:09 ");
    SAME("%k|%l|%P", "15| 3|pm");
    SAME("%-d %-H %d", "5 15 05");
    SAME("100%% %N%", "100% %N%");
    SAME("%T.%3N", "15:04:09.%3N");
    SAME("", "");
    assert(iperf_win32_strftime(out, 5, "%F", &tm) == 0);
#undef SAME
}

static void
test_tcp_port_is_exclusive(void)
{
    int a = make_socket(SOCK_STREAM), b = make_socket(SOCK_STREAM);

    assert(bind_reuse(a, 0) == 0);
    assert(iperf_win32_listen(a, 1) == 0);
    errno = 0;
    assert(bind_reuse(b, port_of(a)) == -1);
    assert(errno == EADDRINUSE);
    iperf_win32_close(a);
    iperf_win32_close(b);
}

/* iperf3 recreates its listener while the control connection stays open. */
static void
test_tcp_port_rebinds(void)
{
    int l = make_socket(SOCK_STREAM), c = make_socket(SOCK_STREAM), s, l2;
    unsigned short port;

    assert(bind_reuse(l, 0) == 0);
    assert(iperf_win32_listen(l, 1) == 0);
    port = port_of(l);
    connect_to(c, port);
    s = iperf_win32_accept(l, NULL, NULL);
    assert(s >= 0);
    iperf_win32_close(l);
    l2 = make_socket(SOCK_STREAM);
    assert(bind_reuse(l2, port) == 0);
    assert(iperf_win32_listen(l2, 1) == 0);
    iperf_win32_close(l2);
    iperf_win32_close(s);
    iperf_win32_close(c);
}

/*
 * iperf3's UDP server connects the socket that got the client's first datagram,
 * then binds a new listener to the same port. Windows gives every datagram to
 * the first socket bound to a port, so this works for one stream but not more.
 */
static void
test_udp_one_stream_with_new_listener(void)
{
    int server = make_socket(SOCK_DGRAM), client = make_socket(SOCK_DGRAM), next, i;
    struct sockaddr_in from;
    socklen_t len = sizeof(from);
    struct timeval zero = {0, 0};
    fd_set set;
    char buf[8];

    assert(bind_reuse(server, 0) == 0);
    connect_to(client, port_of(server));
    assert(iperf_win32_send(client, "hi", 2, 0) == 2);
    assert(iperf_win32_recvfrom(server, buf, sizeof(buf), 0, (struct sockaddr *) &from, &len) == 2);
    assert(iperf_win32_connect(server, (struct sockaddr *) &from, len) == 0);
    next = make_socket(SOCK_DGRAM);
    assert(bind_reuse(next, port_of(server)) == 0);
    for (i = 0; i < 50; i++) {
        assert(iperf_win32_send(client, "data", 4, 0) == 4);
        assert(iperf_win32_recv(server, buf, sizeof(buf), 0) == 4);
    }
    FD_ZERO(&set);
    FD_SET(next, &set);
    assert(iperf_win32_select(next + 1, &set, NULL, NULL, &zero) == 0);
    iperf_win32_close(next);
    iperf_win32_close(client);
    iperf_win32_close(server);
}

static void
test_udp_truncation(void)
{
    int p[2];
    char big[100] = {0}, small[10];

    udp_pair(p);
    assert(iperf_win32_send(p[0], big, sizeof(big), 0) == sizeof(big));
    assert(iperf_win32_recv(p[1], small, sizeof(small), 0) == sizeof(small));
    close_pair(p);
}

/* Linux gives ECONNREFUSED on a connected UDP socket whose peer has gone. */
static void
test_udp_peer_gone(void)
{
    int p[2];
    char buf[4];

    udp_pair(p);
    iperf_win32_close(p[1]);
    assert(iperf_win32_send(p[0], "x", 1, 0) == 1);
    errno = 0;
    assert(iperf_win32_recv(p[0], buf, sizeof(buf), 0) == -1);
    assert(errno == ECONNREFUSED);
    iperf_win32_close(p[0]);
}

/* Unlike a UDP socket's ICMP reports, a TCP reset ends the connection. */
static void
test_tcp_reset_is_an_error(void)
{
    struct linger reset = { 1, 0 };
    int p[2];
    char c;

    tcp_pair(p);
    assert(iperf_win32_setsockopt(p[1], SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) == 0);
    iperf_win32_close(p[1]);
    errno = 0;
    assert(iperf_win32_recv(p[0], &c, 1, 0) == -1);
    assert(errno == ECONNRESET);
    iperf_win32_close(p[0]);
}

static void note_signal(int sig);

/* A receive that runs into its time limit says "try again", as on POSIX:
 * without the Ctrl+C handler, where Winsock keeps the limit, and with it, as
 * iperf3.exe has it, where the wrapper does. */
static void
test_rcvtimeo_timeval(void)
{
    int handler, udp;

    for (handler = 0; handler < 2; handler++) {
        if (handler)
            iperf_win32_catch_sigend(note_signal);
        for (udp = 0; udp < 2; udp++) {
            int p[2], r, err;
            struct timeval tv = {0, 300000};
            char buf[4];
            double start, took;

            if (udp)
                udp_pair(p);
            else
                tcp_pair(p);
            assert(iperf_win32_setsockopt(p[0], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) == 0);
            errno = 0;
            start = now_ms();
            r = (int) iperf_win32_recv(p[0], buf, sizeof(buf), 0);
            err = errno;
            took = now_ms() - start;
            if (r != -1 || err != EAGAIN)
                fprintf(stderr, "rcvtimeo, %s %s the handler: recv returned %d, errno %d (%s)\n",
                        udp ? "UDP" : "TCP", handler ? "with" : "without", r, err, strerror(err));
            assert(r == -1);
            assert(took >= 250 && took <= 2500);  /* Winsock may add up to 500 ms */
            assert(err == EAGAIN);
            close_pair(p);
        }
    }
    iperf_win32_catch_sigend(SIG_DFL);
}

static void
test_select_empty(void)
{
    struct timeval tv = {0, 100000};
    fd_set none;
    double start = now_ms(), took;

    FD_ZERO(&none);
    assert(iperf_win32_select(0, &none, NULL, NULL, &tv) == 0);
    took = now_ms() - start;
    assert(took >= 80 && took <= 2000);
}

static DWORD WINAPI
note_later(LPVOID note)
{
    Sleep(300);
    iperf_win32_note_send_error(note, ENETUNREACH);
    iperf_win32_note_send_error(note, EBADF);       /* the first one counts */
    return 0;
}

/* A main loop may wait for long, or for ever, when a stream thread fails. */
static void
test_select_send_error(void)
{
    struct timeval brief = {0, 100000}, again = {0, 500000}, long_wait = {10, 0};
    int s = make_socket(SOCK_DGRAM);
    volatile long note = 0;
    HANDLE thread;
    double start, took;
    fd_set set;

    assert(bind_reuse(s, 0) == 0);
    FD_ZERO(&set);
    FD_SET(s, &set);
    iperf_win32_select_also_ends(&note);    /* without an error it waits as asked */
    start = now_ms();
    assert(iperf_win32_select(s + 1, &set, NULL, NULL, &brief) == 0);
    assert(now_ms() - start >= 100);

    FD_SET(s, &set);
    start = now_ms();           /* before the thread, which then notes 300 ms later or more */
    assert((thread = CreateThread(NULL, 0, note_later, (LPVOID) &note, 0, NULL)) != NULL);
    iperf_win32_select_also_ends(&note);
    /* A long wait, not for ever: a broken early return must not hang the tests. */
    assert(iperf_win32_select(s + 1, &set, NULL, NULL, &long_wait) == 0);
    took = now_ms() - start;
    assert(took >= 250 && took < 5000);
    assert(set.fd_count == 0);              /* nothing is ready */
    assert(iperf_win32_send_error(&note) == ENETUNREACH);

    /* Only that one call: others wait for what they read, such as Nread(). */
    FD_SET(s, &set);
    start = now_ms();
    assert(iperf_win32_select(s + 1, &set, NULL, NULL, &again) == 0);
    assert(now_ms() - start >= 500);

    assert(WaitForSingleObject(thread, 5000) == WAIT_OBJECT_0);
    CloseHandle(thread);
    iperf_win32_close(s);
}

static void
test_select_closed(void)
{
    int s = make_socket(SOCK_STREAM);
    struct timeval zero = {0, 0};
    fd_set set;

    FD_ZERO(&set);
    FD_SET(s, &set);
    iperf_win32_close(s);
    errno = 0;
    assert(iperf_win32_select(s + 1, &set, NULL, NULL, &zero) == -1);
    assert(errno == EBADF);
}

/* ------------------------------------------------------- stopping a worker */

struct worker {
    int s;
    int sending;
    volatile int stream_done, test_done;
    ssize_t result;
    int err;
};

static void *
worker_run(void *arg)
{
    struct worker *w = arg;
    static const char data[65536];
    char buf[64];

    assert(iperf_win32_worker_begin(w->s, &w->stream_done, &w->test_done) == 0);
    do {
        w->result = w->sending ? iperf_win32_send(w->s, data, sizeof(data), 0)
                               : iperf_win32_recv(w->s, buf, sizeof(buf), 0);
    } while (w->result > 0);
    w->err = errno;
    return NULL;
}

static void
check_worker_stops(int s, int sending, int whole_test)
{
    struct worker w = {0};
    pthread_t thread;
    double start;

    w.s = s;
    w.sending = sending;
    assert(pthread_create(&thread, NULL, worker_run, &w) == 0);
    Sleep(300);                         /* long enough to be blocked */
    start = now_ms();
    if (whole_test)
        w.test_done = 1;
    else
        w.stream_done = 1;
    assert(pthread_join(thread, NULL) == 0);
    assert(now_ms() - start < STOP_LIMIT_MS);
    assert(w.result == -1);
    assert(w.err == EINTR);
}

static void
test_worker_recv_stops(void)
{
    int p[2];

    tcp_pair(p);
    check_worker_stops(p[0], 0, 0);
    close_pair(p);
    udp_pair(p);
    check_worker_stops(p[0], 0, 1);
    close_pair(p);
}

static void
test_worker_send_stops(void)
{
    int p[2];

    tcp_pair(p);
    check_worker_stops(p[0], 1, 0);
    close_pair(p);
}

/* A thread that was stopped while it waited must not read what has arrived
 * since. At the end of a test the server has closed the socket by then, and
 * Windows may have given its number to a new caller's. */
static void
test_worker_stopped_reads_nothing(void)
{
    struct worker w = {0};
    WSAPOLLFD unread = { .events = POLLRDNORM };
    pthread_t thread;
    char buf[8];
    int p[2];

    tcp_pair(p);
    w.s = unread.fd = p[0];
    assert(pthread_create(&thread, NULL, worker_run, &w) == 0);
    Sleep(300);                         /* long enough to be waiting */
    w.stream_done = 1;
    assert(iperf_win32_send(p[1], "late", 4, 0) == 4);
    assert(pthread_join(thread, NULL) == 0);
    assert(w.result == -1);
    assert(w.err == EINTR);
    /* The thread has left it there. */
    assert(WSAPoll(&unread, 1, STOP_LIMIT_MS) == 1);
    assert(iperf_win32_recv(p[0], buf, sizeof(buf), 0) == 4);
    close_pair(p);
}

/* A worker still has blocking semantics: recv waits for data that comes late. */
static void *
late_sender(void *arg)
{
    Sleep(250);
    assert(iperf_win32_send(*(int *) arg, "late", 4, 0) == 4);
    return NULL;
}

static void *
patient_worker(void *arg)
{
    int *p = arg, never = 0;
    char buf[8];

    assert(iperf_win32_worker_begin(p[0], &never, &never) == 0);
    assert(iperf_win32_recv(p[0], buf, sizeof(buf), 0) == 4);
    return NULL;
}

static void
test_worker_waits_for_data(void)
{
    int p[2];
    pthread_t a, b;

    tcp_pair(p);
    assert(pthread_create(&a, NULL, patient_worker, p) == 0);
    assert(pthread_create(&b, NULL, late_sender, &p[1]) == 0);
    pthread_join(a, NULL);
    pthread_join(b, NULL);
    close_pair(p);
}

/* --------------------------------------------------------- system services */

static void
test_entropy(void)
{
    static unsigned char a[1 << 20], b[1 << 20];
    size_t i, zeros = 0;

    assert(iperf_win32_entropy(a, sizeof(a)) == 0);
    assert(iperf_win32_entropy(b, sizeof(b)) == 0);
    assert(memcmp(a, b, sizeof(a)) != 0);
    for (i = 0; i < sizeof(a); i++)
        zeros += a[i] == 0;
    assert(zeros > 3000 && zeros < 5200);   /* 4096 expected: the end is filled too */
}

static void
test_memory(void)
{
    char *p = mmap(NULL, 200000, PROT_READ | PROT_WRITE, MAP_SHARED, -1, 0);

    assert(p != MAP_FAILED);
    p[0] = p[199999] = 'x';
    /* iperf3 frees with a smaller size than it asked for when GSO is on. */
    assert(munmap(p, 1000) == 0);
}

/* Windows clock() counts elapsed time, which would show every test at 100% CPU. */
static void
test_cpu_clock(void)
{
    struct rusage u1, u2;
    clock_t start = iperf_win32_clock(), end;
    ULONG64 cycles, now;

    Sleep(500);
    assert((iperf_win32_clock() - start) * 1000.0 / CLOCKS_PER_SEC < 100);

    assert(getrusage(RUSAGE_SELF, &u1) == 0);
    start = iperf_win32_clock();
    /* Work for a fixed amount of CPU time, however long a busy computer takes. */
    QueryThreadCycleTime(GetCurrentThread(), &cycles);
    do
        QueryThreadCycleTime(GetCurrentThread(), &now);
    while (now - cycles < 3000000000ULL);
    end = iperf_win32_clock();
    assert(getrusage(RUSAGE_SELF, &u2) == 0);
    assert((end - start) * 1000.0 / CLOCKS_PER_SEC > 200);
    assert(timercmp(&u2.ru_utime, &u1.ru_utime, >));
}

static void *
sleepy_worker(void *arg)
{
    struct worker *w = arg;
    struct timespec ten = {10, 0};

    assert(iperf_win32_worker_begin(w->s, &w->stream_done, &w->test_done) == 0);
    w->result = iperf_win32_nanosleep(&ten, NULL);
    w->err = errno;
    return NULL;
}

static void
test_worker_sleep_stops(void)
{
    struct worker w = {0};
    pthread_t thread;
    double start;

    w.s = make_socket(SOCK_DGRAM);
    assert(pthread_create(&thread, NULL, sleepy_worker, &w) == 0);
    Sleep(200);
    start = now_ms();
    w.stream_done = 1;
    pthread_join(thread, NULL);
    assert(now_ms() - start < STOP_LIMIT_MS);
    assert(w.result == -1 && w.err == EINTR);
    iperf_win32_close(w.s);
}

/* A stream thread that sleeps while another one is stopped, or itself is. */
struct sleeper {
    int s;
    struct timespec length;
    volatile int stream_done, test_done, sleeping;
    int result, err;
    double took, cpu;                   /* ms */
};

static double
thread_cpu_ms(void)
{
    FILETIME created, exited, kernel, user;

    assert(GetThreadTimes(GetCurrentThread(), &created, &exited, &kernel, &user));
    return (((ULONGLONG) kernel.dwHighDateTime << 32 | kernel.dwLowDateTime) +
            ((ULONGLONG) user.dwHighDateTime << 32 | user.dwLowDateTime)) / 10000.0;
}

static void *
sleeper_run(void *arg)
{
    struct sleeper *w = arg;
    double start, cpu;

    assert(iperf_win32_worker_begin(w->s, &w->stream_done, &w->test_done) == 0);
    cpu = thread_cpu_ms();
    start = now_ms();
    w->sleeping = 1;
    w->result = iperf_win32_nanosleep(&w->length, NULL);
    w->err = errno;
    w->took = now_ms() - start;
    w->cpu = thread_cpu_ms() - cpu;
    return NULL;
}

/* Ending a test must not wait for a paced stream thread to finish its sleep. */
static void
test_worker_sleep_wakes(void)
{
    double best = 1e9, start, took;
    int s = make_socket(SOCK_DGRAM), run;

    for (run = 0; run < 3; run++) {
        struct sleeper stopped = { .s = s, .length = {5, 0} };
        struct sleeper other = { .s = s, .length = {0, 200000000} };
        pthread_t a, b;

        iperf_win32_wake_workers();     /* as left by the test before */
        iperf_win32_fine_timer(0);      /* which has ended */
        assert(pthread_create(&a, NULL, sleeper_run, &stopped) == 0);
        assert(pthread_create(&b, NULL, sleeper_run, &other) == 0);
        while (!stopped.sleeping || !other.sleeping)
            Sleep(1);
        Sleep(30);
        start = now_ms();
        stopped.stream_done = 1;
        iperf_win32_wake_workers();
        assert(pthread_join(a, NULL) == 0);
        took = now_ms() - start;
        assert(stopped.result == -1 && stopped.err == EINTR);
        assert(pthread_join(b, NULL) == 0);
        assert(other.result == 0);      /* it went on sleeping */
        assert(other.took >= 199);
        assert(other.cpu < 50);         /* and did not spin */
        if (took < best)
            best = took;
    }
    assert(best < 20);
    iperf_win32_fine_timer(0);
    iperf_win32_close(s);
}

/* How long a Sleep(1) takes, the middle one of 21: about 1 ms with a timer period
 * of 1 ms, and 15.6 ms without. */
static double
sleep_1_ms(void)
{
    double took[21], start, t;
    int i, j;

    for (i = 0; i < 21; i++) {
        start = now_ms();
        Sleep(1);
        t = now_ms() - start;
        for (j = i; j > 0 && took[j - 1] > t; j--)
            took[j] = took[j - 1];
        took[j] = t;
    }
    return took[10];
}

static void
test_fine_timer(void)
{
    double before, fine, after;
    int try, run;

    /* Older Windows shares the period with every process that asks for one, so
     * another program can spoil a try. */
    for (try = 0; try < 3; try++) {
        iperf_win32_fine_timer(0);
        before = sleep_1_ms();
        iperf_win32_fine_timer(1);
        iperf_win32_fine_timer(1);      /* safe to repeat */
        fine = 1e9;
        for (run = 0; run < 3 && fine >= 8; run++)
            fine = sleep_1_ms();
        iperf_win32_fine_timer(0);      /* one call ends it */
        after = sleep_1_ms();
        iperf_win32_fine_timer(0);
        if (fine < 8 && (before <= 8 || after > 8))
            break;
    }
    assert(try < 3);
}

/*
 * Pacing needs better than the default 15.6 ms timer, with which the second of two
 * sleeps in a row takes a whole tick. A busy computer delays most runs, so look for one
 * that shows what the timer can do.
 */
static void
test_short_sleeps(void)
{
    struct timespec ms = {0, 1000000};
    double best = 1e9, took;
    int run, i;

    for (run = 0; run < 1000 && best >= 10; run++) {
        took = now_ms();
        for (i = 0; i < 2; i++)
            assert(iperf_win32_nanosleep(&ms, NULL) == 0);
        took = now_ms() - took;
        assert(took >= 1.9);
        if (took < best)
            best = took;
    }
    assert(best < 10);
}

/* Start a copy of this program that only waits. If locked, no one else may open
 * it, as with a process of another user. */
static PROCESS_INFORMATION
start_waiting(const char *program, int locked)
{
    STARTUPINFOA si = { .cb = sizeof(si) };
    SECURITY_ATTRIBUTES attributes = { .nLength = sizeof(attributes) };
    SECURITY_DESCRIPTOR descriptor;
    ACL nobody;                         /* a list that allows nothing */
    PROCESS_INFORMATION pi;
    char command[3 * MAX_PATH + 16];

    assert(InitializeAcl(&nobody, sizeof(nobody), ACL_REVISION));
    assert(InitializeSecurityDescriptor(&descriptor, SECURITY_DESCRIPTOR_REVISION));
    assert(SetSecurityDescriptorDacl(&descriptor, TRUE, &nobody, FALSE));
    attributes.lpSecurityDescriptor = &descriptor;
    snprintf(command, sizeof(command), "\"%s\" wait", program);
    assert(CreateProcessA(NULL, command, locked ? &attributes : NULL, NULL, FALSE,
                          0, NULL, NULL, &si, &pi));
    CloseHandle(pi.hThread);
    return pi;
}

static void
stop_waiting(PROCESS_INFORMATION pi)
{
    TerminateProcess(pi.hProcess, 0);
    assert(WaitForSingleObject(pi.hProcess, 20000) == WAIT_OBJECT_0);
    CloseHandle(pi.hProcess);
}

/* What kill() says of a copy of this program that runs under this name: 0 if it
 * counts as running, else errno. The copies go in a folder beside this program.
 * A scanner can hold one for a while, so the folder may still be there, and no
 * two calls use the same name. */
static int
kill_says(const char *name, int locked)
{
    char own[MAX_PATH], folder[MAX_PATH + 40], copy[3 * MAX_PATH];
    PROCESS_INFORMATION pi;
    int says;

    assert(GetModuleFileNameA(NULL, own, sizeof(own)) > 0);
    snprintf(folder, sizeof(folder), "%.*s\\pid-%lu", (int) (strrchr(own, '\\') - own), own,
             GetCurrentProcessId());
    snprintf(copy, sizeof(copy), "%s\\%s", folder, name != NULL ? name : strrchr(own, '\\') + 1);
    assert(CreateDirectoryA(folder, NULL) || GetLastError() == ERROR_ALREADY_EXISTS);
    assert(CopyFileA(own, copy, FALSE));
    pi = start_waiting(copy, locked);
    errno = 0;
    says = kill(pi.dwProcessId, 0) == 0 ? 0 : errno;
    stop_waiting(pi);
    /* The file of a program that has just ended can stay locked a little. */
    for (int i = 0; i < 100 && !DeleteFileA(copy); i++)
        Sleep(50);
    RemoveDirectoryA(folder);
    return says;
}

/* Only another iperf3 counts: Windows soon gives the number in an old PID file
 * to some other program, which must not block a server. iperf3 knows another by
 * its file name: the same as its own, or one that starts with "iperf3". */
static void
test_process_other_program(void)
{
    assert(kill_says(NULL, 0) == 0);                    /* its own name */
    assert(kill_says("another-program.exe", 0) == ESRCH);
    assert(kill_says("an-iperf3.exe", 0) == ESRCH);
    assert(kill_says("IPERF3-new.exe", 0) == 0);
}

/* A process that may not be opened, such as another user's, has a name too. */
static void
test_process_not_opened(void)
{
    assert(kill_says("iperf3-old.exe", 1) == 0);
}

/* A process that gives no name of its own, as an elevated server gets none for
 * System or Registry, is named by the list of all processes. */
static void
test_process_name(void)
{
    wchar_t own[MAX_PATH];
    const wchar_t *name;
    HANDLE process;

    name = iperf_win32_process_name(4, NULL);
    assert(name != NULL && _wcsicmp(name, L"System") == 0);
    assert(GetModuleFileNameW(NULL, own, MAX_PATH) > 0);
    /* This right does not let the process be asked for its name. */
    process = OpenProcess(SYNCHRONIZE, FALSE, GetCurrentProcessId());
    assert(process != NULL);
    name = iperf_win32_process_name(GetCurrentProcessId(), process);
    assert(name != NULL && _wcsicmp(name, wcsrchr(own, L'\\') + 1) == 0);
    CloseHandle(process);
    /* PID 4 cannot be opened and has another name, so it is not taken for iperf3. */
    errno = 0;
    assert(kill(4, 0) == -1 && errno == ESRCH);
}

/* The same with a real one of Windows or of another user. */
static void
test_process_of_system(void)
{
    PROCESSENTRY32W entry = { .dwSize = sizeof(entry) };
    HANDLE list = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0), process;
    DWORD pid = 0;
    BOOL more;

    assert(list != INVALID_HANDLE_VALUE);
    for (more = Process32FirstW(list, &entry); more && pid == 0; more = Process32NextW(list, &entry)) {
        if (entry.th32ProcessID == 0 || _wcsnicmp(entry.szExeFile, L"iperf3", 6) == 0)
            continue;
        process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ProcessID);
        if (process != NULL)
            CloseHandle(process);
        else if (GetLastError() == ERROR_ACCESS_DENIED)
            pid = entry.th32ProcessID;
    }
    CloseHandle(list);
    if (pid == 0) {
        printf("SKIP, this user can open every process: ");
        return;
    }
    errno = 0;
    assert(kill(pid, 0) == -1 && errno == ESRCH);
}

static void
test_process_exists(void)
{
    STARTUPINFOA si = { .cb = sizeof(si) };
    PROCESS_INFORMATION pi;
    char cmd[] = "cmd.exe /c exit 0";

    /* An old PID file can hold the number that the new server got: that is no
     * other instance. */
    assert(kill(getpid(), 0) == -1 && errno == ESRCH);
    assert(CreateProcessA(NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi));
    assert(WaitForSingleObject(pi.hProcess, 20000) == WAIT_OBJECT_0);
    /* The open handle keeps the PID from being reused while this looks. */
    assert(kill(pi.dwProcessId, 0) == -1 && errno == ESRCH);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
}

static void
put_file(const char *path, const char *text)
{
    FILE *f = fopen(path, "wb");

    assert(f != NULL && fputs(text, f) >= 0 && fclose(f) == 0);
}

static int
file_is(const char *path, const char *text)
{
    char got[64] = "";
    FILE *f = fopen(path, "rb");

    if (f == NULL)
        return 0;
    got[fread(got, 1, sizeof(got) - 1, f)] = '\0';
    fclose(f);
    return strcmp(got, text) == 0;
}

/* What iperf_create_pidfile() makes of this -I path: 0, or errno. */
static int
pidfile_says(const char *path)
{
    struct iperf_test *test = iperf_new_test();
    int says;

    assert(test != NULL && iperf_defaults(test) == 0);
    test->pidfile = strdup(path);
    errno = 0;
    says = iperf_create_pidfile(test) == 0 ? 0 : errno;
    /* A refused path must not be removed on the way out either. */
    assert(says == 0 || test->pidfile == NULL);
    iperf_free_test(test);
    return says;
}

/* Make the file a reparse point of a kind that no driver handles. Any user may
 * do that to a file of their own. */
static void
tag_file(const char *path)
{
    REPARSE_GUID_DATA_BUFFER tag = { .ReparseTag = 0x1234, .ReparseDataLength = 1,
                                     .ReparseGuid = { 0x69706572, 0x6633, 0, { 1 } } };
    HANDLE file = CreateFileA(path, GENERIC_WRITE, 0, NULL, OPEN_EXISTING,
                              FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    DWORD n;

    assert(file != INVALID_HANDLE_VALUE);
    assert(DeviceIoControl(file, FSCTL_SET_REPARSE_POINT, &tag,
                           REPARSE_GUID_DATA_BUFFER_HEADER_SIZE + tag.ReparseDataLength,
                           NULL, 0, &n, NULL));
    CloseHandle(file);
}

/* As with O_NOFOLLOW elsewhere, a PID file is never written through a link or
 * another reparse point: a server with more rights than whoever put it there
 * would overwrite what it points to. */
static void
test_pidfile_link(void)
{
    char own[MAX_PATH], folder[MAX_PATH + 40], file[2 * MAX_PATH], link[2 * MAX_PATH],
        other[2 * MAX_PATH], command[5 * MAX_PATH], pid[16];
    int says;

    assert(GetModuleFileNameA(NULL, own, sizeof(own)) > 0);
    snprintf(folder, sizeof(folder), "%.*s\\link-%lu", (int) (strrchr(own, '\\') - own), own,
             GetCurrentProcessId());
    assert(CreateDirectoryA(folder, NULL));
    snprintf(file, sizeof(file), "%s\\file", folder);
    snprintf(link, sizeof(link), "%s\\link", folder);
    snprintf(other, sizeof(other), "%s\\other", folder);
    snprintf(pid, sizeof(pid), "%d", getpid());

    /* A new file, and an old one with more in it than a PID. */
    assert(pidfile_says(file) == 0 && file_is(file, pid));
    put_file(file, "0 and much more than a PID");
    assert(pidfile_says(file) == 0 && file_is(file, pid));

    /* A junction needs no right that others lack. */
    put_file(file, "precious");
    snprintf(command, sizeof(command), "mklink /J \"%s\" \"%s\" >NUL", link, file);
    assert(system(command) == 0);
    assert(pidfile_says(link) == ELOOP && file_is(file, "precious"));
    assert(RemoveDirectoryA(link));
    assert(CreateDirectoryA(other, NULL));
    snprintf(command, sizeof(command), "mklink /J \"%s\" \"%s\" >NUL", link, other);
    assert(system(command) == 0);
    assert(pidfile_says(link) == ELOOP);
    assert(RemoveDirectoryA(link) && RemoveDirectoryA(other));
    /* A file can be a reparse point of another kind. Remove it before any
     * assert: rm cannot, so it would stop build.sh --clean. */
    put_file(link, "");
    tag_file(link);
    says = pidfile_says(link);
    assert(DeleteFileA(link));
    assert(says == ELOOP);

    /* A symbolic link needs Developer Mode or an administrator. */
    if (CreateSymbolicLinkA(link, file, SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE)) {
        assert(pidfile_says(link) == ELOOP && file_is(file, "precious"));
        assert(DeleteFileA(link));
        assert(CreateSymbolicLinkA(link, other, SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE));
        assert(pidfile_says(link) == ELOOP && GetFileAttributesA(other) == INVALID_FILE_ATTRIBUTES);
        assert(DeleteFileA(link));
    } else
        printf("junctions only, this user may not make a symbolic link: ");
    assert(DeleteFileA(file));
    assert(RemoveDirectoryA(folder));
}

static void
test_system_names(void)
{
    struct utsname u;

    assert(uname(&u) == 0);
    assert(strcmp(u.sysname, "Windows") == 0);
    assert(strncmp(u.release, "10.0.", 5) == 0);
    assert(u.nodename[0] != '\0');
    /* The computer's processor. The tests run where the exe is native. */
#ifdef __aarch64__
    assert(strcmp(u.machine, "aarch64") == 0);
#else
    assert(strcmp(u.machine, "x86_64") == 0);
#endif
    assert(strcmp(strsignal(SIGINT), "Interrupt") == 0);
    assert(strcmp(strsignal(SIGTERM), "Terminated") == 0);
}

/* Whether something accepts or refuses a connect to this address, by Winsock
 * alone. Windows takes some seconds to report a refusal. */
static int
address_answers(const struct sockaddr_in *a)
{
    SOCKET s = socket(AF_INET, SOCK_STREAM, 0);
    struct timeval limit = {5, 0};
    fd_set done, failed;
    u_long on = 1;
    int err = 0, len = sizeof(err), answered = 0;

    assert(s != INVALID_SOCKET && ioctlsocket(s, FIONBIO, &on) == 0);
    if (connect(s, (const struct sockaddr *) a, sizeof(*a)) == 0)
        answered = 1;
    else if (WSAGetLastError() == WSAEWOULDBLOCK) {
        FD_ZERO(&done);
        FD_SET(s, &done);
        failed = done;
        if (select(0, NULL, &done, &failed, &limit) > 0)
            answered = FD_ISSET(s, &done) ||
                       (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *) &err, &len) == 0 &&
                        err == WSAECONNREFUSED);
    }
    closesocket(s);
    return answered;
}

static void
test_timeout_connect(void)
{
    int l = make_socket(SOCK_STREAM), c = make_socket(SOCK_STREAM), r, err;
    struct sockaddr_in a;
    double start, took;

    assert(bind_reuse(l, 0) == 0);
    a = loopback(port_of(l));
    /* Bound but not listening: refused. */
    assert(iperf_win32_timeout_connect(c, (struct sockaddr *) &a, sizeof(a), 10000) == -1);
    assert(errno == ECONNREFUSED);
    iperf_win32_close(c);

    assert(iperf_win32_listen(l, 1) == 0);
    c = make_socket(SOCK_STREAM);
    errno = 0;
    assert(iperf_win32_timeout_connect(c, (struct sockaddr *) &a, sizeof(a), -1) == 0);
    assert(errno == 0);                 /* iperf3 adds errno to later messages */
    iperf_win32_close(c);
    iperf_win32_close(l);

    /* TEST-NET-1 has no hosts, so nothing answers. */
    c = make_socket(SOCK_STREAM);
    a.sin_addr.s_addr = inet_addr("192.0.2.1");
    start = now_ms();
    r = iperf_win32_timeout_connect(c, (struct sockaddr *) &a, sizeof(a), 500);
    err = errno;
    took = now_ms() - start;
    iperf_win32_close(c);
    /* Unless a proxy, a VPN or a firewall of this network answers for them.
     * Winsock must say so too: the product's word alone would excuse one that
     * reports success for a connect that only reached its limit. */
    if (r == 0 || err == ECONNREFUSED) {
        assert(address_answers(&a));
        printf("SKIP, something answers for 192.0.2.1: ");
        return;
    }
    assert(r == -1);
    assert(took < 1500);
    /* Or this network or computer ends the connect first, as with no route or
     * no permission to connect. A connect that lasted until the limit has no
     * such excuse. */
    if (err != ETIMEDOUT && took < 450) {
        printf("SKIP, the connect failed with error %d (%s), so the limit was not tested: ",
               err, strerror(err));
        return;
    }
    /* Only the limit gives this, and not before its time. */
    assert(err == ETIMEDOUT);
    assert(took >= 450);
}

static int
set_throttling(ULONG control, ULONG state)
{
    PROCESS_POWER_THROTTLING_STATE t = { PROCESS_POWER_THROTTLING_CURRENT_VERSION, control, state };

    return SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, &t, sizeof(t));
}

static PROCESS_POWER_THROTTLING_STATE
throttling(void)
{
    PROCESS_POWER_THROTTLING_STATE t = { .Version = PROCESS_POWER_THROTTLING_CURRENT_VERSION };

    assert(GetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, &t, sizeof(t)));
    return t;
}

/* Windows slows the processes of a minimized window, unless they opt out. */
static void
test_full_speed(void)
{
    ULONG both = PROCESS_POWER_THROTTLING_EXECUTION_SPEED |
                 PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION;

    /* iperf_win32_init has opted out already. */
    assert(throttling().ControlMask & PROCESS_POWER_THROTTLING_EXECUTION_SPEED);
    assert(throttling().StateMask == 0);

    /* Turn both limits on. Windows 10 does not know the one for the timer. */
    if (!set_throttling(both, both)) {
        both = PROCESS_POWER_THROTTLING_EXECUTION_SPEED;
        assert(set_throttling(both, both));
    }
    assert(throttling().StateMask == both);
    iperf_win32_full_speed();
    assert(throttling().StateMask == 0);
    assert(throttling().ControlMask == both);   /* not left to Windows again */
}

/* ---------------------------------------------------------- TCP statistics */

static void
test_count_retransmits(void)
{
    struct iperf_win32_tcpinfo info = {0};

    iperf_win32_count_retransmits(&info, 1448, 1448);
    assert(info.retransmits == 1);
    iperf_win32_count_retransmits(&info, 1449, 1448);   /* 1 byte is a segment */
    assert(info.retransmits == 2);
    iperf_win32_count_retransmits(&info, 1449, 1448);
    assert(info.retransmits == 2);
    iperf_win32_count_retransmits(&info, 1449, 100);    /* a smaller MSS */
    assert(info.retransmits == 2);

    info.bytes_retrans = 0xFFFFFF00;                    /* the counter wraps */
    iperf_win32_count_retransmits(&info, 0x100, 512);
    assert(info.retransmits == 3);
    iperf_win32_count_retransmits(&info, 0x1000, 0);
    assert(info.retransmits == 3);
}

/* Connect to a listener on [::1] or 127.0.0.1. A dual-stack client reaches the
 * latter as ::ffff:127.0.0.1, so that the test need not listen on [::]. */
static void
family_pair(int pair[2], int family, int mapped)
{
    struct sockaddr_storage a;
    struct sockaddr_in6 *a6 = (struct sockaddr_in6 *) &a;
    int l = iperf_win32_socket(family, SOCK_STREAM, 0), off = 0;
    socklen_t len = sizeof(a);

    assert(l >= 0);
    memset(&a, 0, sizeof(a));
    a.ss_family = family;
    if (family == AF_INET)
        ((struct sockaddr_in *) &a)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else
        a6->sin6_addr.s6_addr[15] = 1;
    assert(iperf_win32_bind(l, (struct sockaddr *) &a,
                            family == AF_INET ? sizeof(struct sockaddr_in) : sizeof(*a6)) == 0);
    assert(iperf_win32_listen(l, 1) == 0);
    assert(iperf_win32_getsockname(l, (struct sockaddr *) &a, &len) == 0);
    pair[0] = iperf_win32_socket(mapped ? AF_INET6 : family, SOCK_STREAM, 0);
    assert(pair[0] >= 0);
    if (mapped) {
        unsigned short port = SS_PORT(&a);

        assert(iperf_win32_setsockopt(pair[0], IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) == 0);
        memset(&a, 0, sizeof(a));
        a6->sin6_family = AF_INET6;
        a6->sin6_port = port;
        assert(inet_pton(AF_INET6, "::ffff:127.0.0.1", &a6->sin6_addr) == 1);
        len = sizeof(*a6);
    }
    assert(iperf_win32_connect(pair[0], (struct sockaddr *) &a, len) == 0);
    pair[1] = iperf_win32_accept(l, NULL, NULL);
    assert(pair[1] >= 0);
    iperf_win32_close(l);
}

static void
send_megabyte(int pair[2])
{
    static char buf[16384];
    int i, got, n;

    for (i = 0; i < 64; i++) {
        assert(iperf_win32_send(pair[0], buf, sizeof(buf), 0) == sizeof(buf));
        for (got = 0; got < (int) sizeof(buf); got += n) {
            n = iperf_win32_recv(pair[1], buf, sizeof(buf) - got, 0);
            assert(n > 0);
        }
    }
}

static void
test_read_tcpinfo(void)
{
    static const struct { int family, mapped; } kinds[] = {
        { AF_INET, 0 }, { AF_INET6, 0 }, { AF_INET, 1 }
    };
    struct iperf_win32_tcpinfo info, before;
    int p[2], udp;
    size_t i;
    char c;

    for (i = 0; i < sizeof(kinds) / sizeof(kinds[0]); i++) {
        family_pair(p, kinds[i].family, kinds[i].mapped);
        send_megabyte(p);
        memset(&info, 0, sizeof(info));
        assert(iperf_win32_read_tcpinfo(p[0], &info) == 0);
        assert(info.snd_cwnd > 0);
        assert(info.snd_wnd > 0);
        assert(info.rtt > 0);
        assert(info.pmtu >= 1280);
        close_pair(p);
    }

    tcp_pair(p);                /* once the peer closed: statistics, but no path MTU */
    iperf_win32_close(p[1]);
    assert(iperf_win32_recv(p[0], &c, 1, 0) == 0);
    memset(&info, 0, sizeof(info));
    assert(iperf_win32_read_tcpinfo(p[0], &info) == 0);
    assert(info.pmtu == -1);
    info.pmtu = 1500;           /* one read earlier is kept */
    assert(iperf_win32_read_tcpinfo(p[0], &info) == 0);
    assert(info.pmtu == 1500);
    iperf_win32_close(p[0]);

    udp = make_socket(SOCK_DGRAM);
    memset(&info, 0x5a, sizeof(info));
    before = info;
    assert(iperf_win32_read_tcpinfo(udp, &info) == -1);
    assert(memcmp(&info, &before, sizeof(info)) == 0);
    iperf_win32_close(udp);
}

/* What save_tcpinfo() prints. */
static void
capture_stdout(struct iperf_stream *sp, struct iperf_interval_results *ir, char *out, int size)
{
    FILE *f = tmpfile();
    int saved, n;

    assert(f != NULL);
    fflush(stdout);
    saved = _dup(1);
    assert(saved >= 0 && _dup2(_fileno(f), 1) == 0);
    save_tcpinfo(sp, ir);
    fflush(stdout);
    assert(_dup2(saved, 1) == 0);
    _close(saved);
    rewind(f);
    n = (int) fread(out, 1, size - 1, f);
    out[n] = '\0';
    fclose(f);
}

/* A long, which has 4 bytes on Windows, overflows within a long test. */
_Static_assert(sizeof(((struct iperf_stream_result *) 0)->stream_sum_rtt) == 8,
               "stream_sum_rtt must have 8 bytes");

/* The running total lives in the stream, so it survives the end of the omit
 * period and a reading that fails. */
static void
test_save_tcpinfo(void)
{
    static struct protocol tcp = { .id = Ptcp };
    static struct iperf_test test;
    static struct iperf_stream sp;
    static struct iperf_stream_result result;
    struct iperf_interval_results ir;
    int p[2];
    long rtt;
    char said[256];

    family_pair(p, AF_INET, 0);
    send_megabyte(p);
    SLIST_INIT(&test.streams);
    SLIST_INSERT_HEAD(&test.streams, &sp, streams);
    test.sender_has_retransmits = 1;
    sp.test = &test;
    sp.result = &result;
    sp.socket = p[0];
    test.protocol = &tcp;
    TAILQ_INIT(&result.interval_results);
    result.win32_tcpinfo.retransmits = 5;       /* of the omit period */
    result.stream_retrans = 5;

    iperf_reset_stats(&test);
    assert(result.stream_prev_total_retrans == 5);
    assert(result.stream_retrans == 0);

    iperf_stats_callback(&test);                /* the omit period is not counted */
    assert(result.stream_retrans == 0);
    result.win32_tcpinfo.retransmits += 2;
    iperf_stats_callback(&test);
    assert(result.stream_retrans == 2);

    save_tcpinfo(&sp, &ir);
    assert(get_total_retransmits(&ir) == 7);
    assert(get_snd_cwnd(&ir) > 0);
    assert(get_snd_wnd(&ir) > 0);
    assert(get_pmtu(&ir) >= 1280);
    assert(get_rttvar(&ir) == -1);
    assert(get_reorder(&ir) == -1);
    rtt = get_rtt(&ir);
    assert(rtt > 0);

    close_pair(p);
    memset(&ir, 0, sizeof(ir));
    test.debug = 1;
    capture_stdout(&sp, &ir, said, sizeof(said));    /* fails: the old values again */
    test.debug = 0;
    assert(strstr(said, "SIO_TCP_INFO failed: 10038"));      /* WSAENOTSOCK */
    assert(get_rtt(&ir) == rtt);
    assert(get_total_retransmits(&ir) == 7);
}

/* ------------------------------------------------------- UDP buffer sizes */

static int
buffer_of(int s, int name)
{
    int size = 0;
    socklen_t len = sizeof(size);

    assert(iperf_win32_getsockopt(s, SOL_SOCKET, name, &size, &len) == 0);
    return size;
}

static void *
reply_to_connect(void *arg)
{
    int s = *(int *) arg;
    unsigned int msg, reply = UDP_CONNECT_REPLY;
    struct sockaddr_in from;
    socklen_t len = sizeof(from);

    assert(iperf_win32_recvfrom(s, &msg, sizeof(msg), 0, (struct sockaddr *) &from, &len) == sizeof(msg));
    assert(iperf_win32_sendto(s, &reply, sizeof(reply), 0, (struct sockaddr *) &from, len) == sizeof(reply));
    return NULL;
}

/* A block larger than Windows' send buffer makes iperf3 raise the buffers. That
 * must not shrink a receiver's larger buffer, for this stream or the next. */
static void
test_udp_raised_send_buffer(void)
{
    struct iperf_test *test = iperf_new_test();
    int client = make_socket(SOCK_DGRAM), server, s, i, blksize;
    unsigned int msg = UDP_CONNECT_MSG;
    pthread_t thread;

    assert(test != NULL && iperf_defaults(test) == 0);
    blksize = buffer_of(client, SO_SNDBUF) + 1000;
    test->mode = RECEIVER;
    test->settings->domain = AF_INET;
    test->settings->blksize = blksize;
    test->bind_address = strdup("127.0.0.1");
    test->server_hostname = strdup("127.0.0.1");

    /* The server's side. */
    server = make_socket(SOCK_DGRAM);
    assert(bind_reuse(server, 0) == 0);
    test->server_port = ntohs(port_of(server));
    test->prot_listener = server;
    for (i = 0; i < 2; i++) {           /* a second stream */
        connect_to(client, port_of(test->prot_listener));
        assert(iperf_win32_send(client, &msg, sizeof(msg), 0) == sizeof(msg));
        s = iperf_udp_accept(test);
        assert(s >= 0);
        assert(buffer_of(s, SO_RCVBUF) == IPERF_WIN32_UDP_RCVBUF);
        assert(buffer_of(s, SO_SNDBUF) >= blksize);
        assert(test->settings->socket_bufsize == 0);
        iperf_win32_close(s);
        iperf_win32_close(client);
        client = make_socket(SOCK_DGRAM);
    }
    iperf_win32_close(test->prot_listener);
    iperf_win32_close(client);

    /* The client's side, as with -R. */
    server = make_socket(SOCK_DGRAM);
    assert(bind_reuse(server, 0) == 0);
    test->server_port = ntohs(port_of(server));
    assert(pthread_create(&thread, NULL, reply_to_connect, &server) == 0);
    s = iperf_udp_connect(test);
    assert(s >= 0);
    assert(pthread_join(thread, NULL) == 0);
    assert(buffer_of(s, SO_RCVBUF) == IPERF_WIN32_UDP_RCVBUF);
    assert(buffer_of(s, SO_SNDBUF) >= blksize);
    assert(test->settings->socket_bufsize == 0);
    iperf_win32_close(s);
    iperf_win32_close(server);
    iperf_free_test(test);
}

/* ----------------------------------------- one UDP socket for several streams */

/* The server's family and the clients'. The last is a server for both families,
 * which sees an IPv4 client as ::ffff:127.0.0.1. */
static const struct udp_kind { int server, client; } udp_kinds[] = {
    { AF_INET, AF_INET }, { AF_INET6, AF_INET6 }, { AF_INET6, AF_INET }
};
#define UDP_KINDS (int) (sizeof(udp_kinds) / sizeof(udp_kinds[0]))

/* A datagram of a test, and what a stream has had of them. */
struct udp_data { int stream, seq; };
struct udp_stream { int client, placeholder, next; };

static int
udp_server(const struct udp_kind *kind)
{
    struct sockaddr_storage a = {0};
    int s = iperf_win32_socket(kind->server, SOCK_DGRAM, 0), off = 0, size = 4 << 20;
    socklen_t len = sizeof(struct sockaddr_in);

    assert(s >= 0);
    a.ss_family = kind->server;
    if (kind->server == AF_INET)
        ((struct sockaddr_in *) &a)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else {
        struct in6_addr *address = &((struct sockaddr_in6 *) &a)->sin6_addr;

        len = sizeof(struct sockaddr_in6);
        if (kind->client == AF_INET) {
            assert(iperf_win32_setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) == 0);
            assert(inet_pton(AF_INET6, "::ffff:127.0.0.1", address) == 1);
        } else
            address->s6_addr[15] = 1;
    }
    assert(iperf_win32_setsockopt(s, SOL_SOCKET, SO_RCVBUF, &size, sizeof(size)) == 0);
    assert(iperf_win32_bind(s, (struct sockaddr *) &a, len) == 0);
    return s;
}

/* A plain connected socket. It receives only from the server's port. */
static int
udp_client(const struct udp_kind *kind, unsigned short port)
{
    struct sockaddr_storage a = {0};
    int s = iperf_win32_socket(kind->client, SOCK_DGRAM, 0);

    assert(s >= 0);
    a.ss_family = kind->client;
    SS_PORT(&a) = port;
    if (kind->client == AF_INET)
        ((struct sockaddr_in *) &a)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else
        ((struct sockaddr_in6 *) &a)->sin6_addr.s6_addr[15] = 1;
    assert(iperf_win32_connect(s, (struct sockaddr *) &a,
                               kind->client == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6)) == 0);
    return s;
}

static int
readable(int s, int ms)
{
    WSAPOLLFD pfd = { .fd = s, .events = POLLRDNORM };

    return WSAPoll(&pfd, 1, ms) == 1;
}

/* Send a datagram and let the server's setup code read it. */
static int
udp_offer(int server, int client, const void *message, size_t len)
{
    assert(iperf_win32_send(client, message, len, 0) == (ssize_t) len);
    assert(readable(server, 2000));
    return iperf_win32_udp_accept(server);
}

static void
udp_expect_reply(int client)
{
    unsigned int reply = 0;

    assert(readable(client, 2000));
    assert(iperf_win32_recv(client, &reply, sizeof(reply), 0) == sizeof(reply));
    assert(reply == UDP_CONNECT_REPLY);
}

static void
udp_open_stream(const struct udp_kind *kind, int server, struct udp_stream *st)
{
    unsigned int msg = UDP_CONNECT_MSG;

    st->next = 0;
    st->client = udp_client(kind, port_of(server));
    st->placeholder = udp_offer(server, st->client, &msg, sizeof(msg));
    assert(st->placeholder >= 0 && st->placeholder != server);
    udp_expect_reply(st->client);
    assert(iperf_win32_udp_set_stream(st->placeholder, st) == 0);
}

static void
udp_send_data(const struct udp_stream *st, int stream, int seq)
{
    struct udp_data d = { stream, seq };

    assert(iperf_win32_send(st->client, &d, sizeof(d), 0) == sizeof(d));
}

/* The next datagram of the test, which must be the next one of its stream. */
static void
udp_receive_one(struct udp_stream *streams)
{
    struct udp_data d;
    void *owner = NULL;
    double start = now_ms();
    int r;

    while ((r = iperf_win32_udp_recv(&d, sizeof(d), &owner)) == 0 && now_ms() - start < 5000)
        ;
    assert(r == sizeof(d));
    assert(owner == &streams[d.stream]);
    assert(d.seq == streams[d.stream].next);
    streams[d.stream].next++;
}

static void
udp_expect_nothing(void)
{
    struct udp_data d;
    void *owner = &d;

    assert(iperf_win32_udp_recv(&d, sizeof(d), &owner) == 0);
    assert(owner == NULL);
}

static void
udp_close_streams(struct udp_stream *streams, int count)
{
    int i;

    for (i = 0; i < count; i++)
        iperf_win32_close(streams[i].client);
    iperf_win32_udp_end();
}

static void
test_udp_two_streams(void)
{
    int k, i, n, try;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[2];
        int server = udp_server(&udp_kinds[k]);
        double took = 1e9;

        assert(!iperf_win32_udp_active() && iperf_win32_udp_socket() == -1);
        for (i = 0; i < 2; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        assert(st[0].placeholder != st[1].placeholder);
        assert(iperf_win32_udp_active() && iperf_win32_udp_socket() == server);
        for (n = 0; n < 100; n++)
            for (i = 0; i < 2; i++)
                udp_send_data(&st[i], i, n);
        for (n = 0; n < 200; n++)
            udp_receive_one(st);
        assert(st[0].next == 100 && st[1].next == 100);
        {
            /* A datagram longer than the buffer fills it and is still its
             * stream's: one stray must not end the test. */
            char longer[sizeof(struct udp_data) + 8] = {0};
            struct udp_data d = { 1, 100 };

            memcpy(longer, &d, sizeof(d));
            assert(iperf_win32_send(st[1].client, longer, sizeof(longer), 0) == sizeof(longer));
            udp_receive_one(st);
        }
        /* With no data, a call ends soon, but not at once. */
        for (try = 0; try < 3 && took >= 200; try++) {
            double start = now_ms();

            udp_expect_nothing();
            took = now_ms() - start;
            assert(took >= 50);
        }
        assert(took < 200);
        udp_close_streams(st, 2);
    }
}

static void
test_udp_legacy_connect(void)
{
    const unsigned int messages[] = {
        UDP_CONNECT_MSG, __builtin_bswap32(UDP_CONNECT_MSG), 123456789, __builtin_bswap32(123456789)
    };
    int k, i;

    for (k = 0; k < UDP_KINDS; k++) {
        int server = udp_server(&udp_kinds[k]);
        int client[4], placeholder;

        for (i = 0; i < 4; i++) {
            client[i] = udp_client(&udp_kinds[k], port_of(server));
            placeholder = udp_offer(server, client[i], &messages[i], sizeof(messages[i]));
            assert(placeholder >= 0);
            udp_expect_reply(client[i]);
        }
        for (i = 0; i < 4; i++)
            iperf_win32_close(client[i]);
        iperf_win32_udp_end();
    }
}

static void
test_udp_repeated_connect(void)
{
    unsigned int msg = UDP_CONNECT_MSG;
    int k;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st;
        int server = udp_server(&udp_kinds[k]);

        udp_open_stream(&udp_kinds[k], server, &st);
        assert(udp_offer(server, st.client, &msg, sizeof(msg)) == IPERF_WIN32_UDP_NOTHING);
        udp_expect_reply(st.client);
        udp_close_streams(&st, 1);
    }
}

static void
test_udp_unknown_sender(void)
{
    unsigned int msg = UDP_CONNECT_MSG, other = 0x12345678;
    char junk[100] = "678";
    int k;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st;
        struct udp_data wrong = { 0, 12345 };
        int server = udp_server(&udp_kinds[k]), stranger;

        stranger = udp_client(&udp_kinds[k], port_of(server));
        assert(udp_offer(server, stranger, junk, sizeof(junk)) == IPERF_WIN32_UDP_NOTHING);
        assert(udp_offer(server, stranger, junk, 3) == IPERF_WIN32_UDP_NOTHING);
        assert(udp_offer(server, stranger, &other, sizeof(other)) == IPERF_WIN32_UDP_NOTHING);
        assert(udp_offer(server, stranger, &wrong, sizeof(wrong)) == IPERF_WIN32_UDP_NOTHING);
        assert(!readable(stranger, 100));       /* none of them was answered */
        assert(iperf_win32_udp_accept(server) == IPERF_WIN32_UDP_NOTHING);  /* nothing to read */

        udp_open_stream(&udp_kinds[k], server, &st);
        assert(iperf_win32_send(stranger, &wrong, sizeof(wrong), 0) == sizeof(wrong));
        assert(iperf_win32_send(stranger, &msg, sizeof(msg), 0) == sizeof(msg));
        udp_send_data(&st, 0, 0);
        udp_receive_one(&st);
        assert(iperf_win32_send(stranger, &wrong, sizeof(wrong), 0) == sizeof(wrong));
        udp_expect_nothing();
        iperf_win32_close(stranger);
        udp_close_streams(&st, 1);
    }
}

struct udp_send_job {
    int placeholder;
    const char *text;
    int times;
};

/* What a stream thread of a server does that sends. */
static void *
udp_send_worker(void *arg)
{
    struct udp_send_job *job = arg;
    int never = 0, i;

    assert(iperf_win32_worker_begin(job->placeholder, &never, &never) == 0);
    for (i = 0; i < job->times; i++) {
        assert(iperf_win32_send(job->placeholder, job->text, 4, 0) == 4);
        assert(iperf_win32_write(job->placeholder, job->text, 4) == 4);
    }
    return NULL;
}

static void
udp_send_from_worker(int placeholder, const char *text, int times)
{
    struct udp_send_job job = { placeholder, text, times };
    pthread_t thread;

    assert(pthread_create(&thread, NULL, udp_send_worker, &job) == 0);
    assert(pthread_join(thread, NULL) == 0);
}

static void
test_udp_send_shared(void)
{
    static const char *const text[] = { "one", "two" };
    int k, i, n;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[2];
        int server = udp_server(&udp_kinds[k]);

        for (i = 0; i < 2; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        for (i = 0; i < 2; i++)
            udp_send_from_worker(st[i].placeholder, text[i], 1);
        for (i = 0; i < 2; i++) {
            /* A connected client gets nothing from another port. */
            for (n = 0; n < 2; n++) {
                char got[8] = "";

                assert(readable(st[i].client, 2000));
                assert(iperf_win32_recv(st[i].client, got, sizeof(got), 0) == 4);
                assert(strcmp(got, text[i]) == 0);
            }
            assert(!readable(st[i].client, 0));
        }
        udp_close_streams(st, 2);
    }
}

/* Set up a stream on `s` as a sending server does, and say whether the socket
 * that sends its datagrams has Don't Fragment. */
static void
init_dont_fragment(struct iperf_test *test, int s, int sends_on)
{
    struct iperf_stream sp = {0};
    DWORD df = 0, discover = 0;
    int len = sizeof(df);

    sp.test = test;
    sp.settings = test->settings;
    sp.socket = s;
    assert(iperf_init_stream(&sp, test) == 0);
    assert(getsockopt(sends_on, IPPROTO_IP, IP_DONTFRAGMENT, (char *) &df, &len) == 0);
    len = sizeof(discover);
    assert(getsockopt(sends_on, IPPROTO_IP, IP_MTU_DISCOVER, (char *) &discover, &len) == 0);
    if (!df || discover != IP_PMTUDISC_DO) {
        printf("socket %d, which sends: IP_DONTFRAGMENT %lu, IP_MTU_DISCOVER %lu\n", sends_on, df, discover);
        fflush(stdout);
    }
    assert(df && discover == IP_PMTUDISC_DO);
}

/* --dont-fragment goes to the socket that sends the datagrams: the shared one,
 * not the placeholder that stands for a stream of it. Only an IPv4 socket gets
 * it. */
static void
test_udp_dont_fragment(void)
{
    static const struct udp_kind ipv4 = { AF_INET, AF_INET };
    struct iperf_test *test = iperf_new_test();
    struct udp_stream st[2];
    int server = udp_server(&ipv4), pair[2], i;

    assert(test != NULL && iperf_defaults(test) == 0);
    assert(set_protocol(test, Pudp) == 0);
    test->settings->dont_fragment = 1;
    for (i = 0; i < 2; i++)
        udp_open_stream(&ipv4, server, &st[i]);
    assert(iperf_win32_udp_socket() == server);
    for (i = 0; i < 2; i++)
        init_dont_fragment(test, st[i].placeholder, server);
    udp_close_streams(st, 2);

    /* A stream with a socket of its own gets it there. */
    udp_pair(pair);
    init_dont_fragment(test, pair[0], pair[0]);
    close_pair(pair);
    iperf_free_test(test);
}

/* Stream threads that receive. The accounting in here is what iperf3 does after
 * each datagram, which no two threads may do at once. */
static struct udp_readers {
    struct udp_stream *streams;
    volatile LONG busy, received, last;
} udp_readers;

struct udp_reader {
    int number, placeholder, got;
    volatile int stream_done, test_done;
    pthread_t thread;
};

static void *
udp_reader_run(void *arg)
{
    struct udp_reader *me = arg;
    struct udp_data d;
    void *owner;
    int r;

    assert(iperf_win32_worker_begin(me->placeholder, &me->stream_done, &me->test_done) == 0);
    while (!me->stream_done && !me->test_done) {
        r = iperf_win32_udp_recv(&d, sizeof(d), &owner);
        assert(r == 0 || r == sizeof(d));
        if (r == 0)
            continue;
        assert(InterlockedIncrement(&udp_readers.busy) == 1);
        assert(owner == &udp_readers.streams[d.stream]);
        assert(d.seq == udp_readers.streams[d.stream].next);
        if (d.seq % 10 == 0)
            Sleep(1);                   /* time for another thread to get in */
        udp_readers.streams[d.stream].next++;
        me->got++;
        InterlockedExchange(&udp_readers.last, me->number);
        InterlockedDecrement(&udp_readers.busy);
        InterlockedIncrement(&udp_readers.received);
    }
    return NULL;
}

static void
udp_wait_received(int count)
{
    double start = now_ms();

    while (udp_readers.received < count) {
        assert(now_ms() - start < 5000);
        Sleep(1);
    }
}

/* Stop a reader, and tell whether it ended soon. */
static int
udp_stop_reader(struct udp_reader *reader, volatile int *flag)
{
    double start = now_ms();

    *flag = 1;
    assert(pthread_join(reader->thread, NULL) == 0);
    return now_ms() - start < 200;
}

/* One try: stop the thread that reads. Returns whether all were quick to stop, and
 * another thread then kept reading for as long as there was data. */
static int
udp_check_reader_role(const struct udp_kind *kind)
{
    struct udp_stream st[3];
    struct udp_reader reader[3] = {0};
    int server = udp_server(kind), i, holder, took_all = 0, quick;

    for (i = 0; i < 3; i++)
        udp_open_stream(kind, server, &st[i]);
    udp_readers = (struct udp_readers) { .streams = st };
    for (i = 0; i < 3; i++) {
        reader[i].number = i;
        reader[i].placeholder = st[i].placeholder;
        assert(pthread_create(&reader[i].thread, NULL, udp_reader_run, &reader[i]) == 0);
    }
    Sleep(150);                         /* all are waiting */
    udp_send_data(&st[0], 0, 0);
    udp_wait_received(1);
    holder = udp_readers.last;

    quick = udp_stop_reader(&reader[holder], &reader[holder].stream_done);
    assert(reader[holder].got == 1);

    for (i = 1; i <= 100; i++)
        udp_send_data(&st[0], 0, i);
    udp_wait_received(101);
    assert(st[0].next == 101);
    for (i = 0; i < 3; i++)
        if (i != holder) {
            quick &= udp_stop_reader(&reader[i], &reader[i].test_done);
            took_all |= reader[i].got == 100;
        }
    udp_close_streams(st, 3);
    return quick && took_all;
}

/* Stop the reader while datagrams keep coming. Every one must still be accounted,
 * once and in order, which udp_reader_run() checks. */
static int
udp_check_reader_hand_over(const struct udp_kind *kind)
{
    enum { DATAGRAMS = 1500, STOP_AT = 500 };
    struct udp_stream st[3];
    struct udp_reader reader[3] = {0};
    int server = udp_server(kind), i, holder = -1, seq[3] = {0}, quick = 1, others = 0;

    for (i = 0; i < 3; i++)
        udp_open_stream(kind, server, &st[i]);
    udp_readers = (struct udp_readers) { .streams = st };
    for (i = 0; i < 3; i++) {
        reader[i].number = i;
        reader[i].placeholder = st[i].placeholder;
        assert(pthread_create(&reader[i].thread, NULL, udp_reader_run, &reader[i]) == 0);
    }
    for (i = 0; i < DATAGRAMS; i++) {
        udp_send_data(&st[i % 3], i % 3, seq[i % 3]++);
        if (i % 5 == 4)
            Sleep(1);
        if (i == STOP_AT) {
            udp_wait_received(1);
            holder = udp_readers.last;
            reader[holder].stream_done = 1;
        }
    }
    udp_wait_received(DATAGRAMS);
    quick &= udp_stop_reader(&reader[holder], &reader[holder].stream_done);
    for (i = 0; i < 3; i++)
        if (i != holder) {
            quick &= udp_stop_reader(&reader[i], &reader[i].test_done);
            others += reader[i].got;
        }
    assert(udp_readers.received == DATAGRAMS);
    assert(reader[holder].got + others == DATAGRAMS);
    assert(others > 0);                 /* the role did move on */
    udp_close_streams(st, 3);
    return quick;
}

static void
test_udp_reader_role(void)
{
    int k, try;

    for (k = 0; k < UDP_KINDS; k++) {
        for (try = 0; try < 3 && !udp_check_reader_role(&udp_kinds[k]); try++)
            ;
        assert(try < 3);
        for (try = 0; try < 3 && !udp_check_reader_hand_over(&udp_kinds[k]); try++)
            ;
        assert(try < 3);
    }
}

/* A thread can stop, or its stream end, without another call: it still holds the
 * role then, and must give it up. */
static void *
udp_read_one_and_leave(void *arg)
{
    udp_receive_one(arg);
    return NULL;
}

static void
test_udp_reader_leaves(void)
{
    struct udp_stream st;
    int server = udp_server(&udp_kinds[0]), i;
    pthread_t thread;

    udp_open_stream(&udp_kinds[0], server, &st);
    for (i = 0; i < 3; i++) {
        udp_send_data(&st, 0, i);
        assert(pthread_create(&thread, NULL, udp_read_one_and_leave, &st) == 0);
        assert(pthread_join(thread, NULL) == 0);
    }
    udp_send_data(&st, 0, 3);
    udp_receive_one(&st);
    udp_close_streams(&st, 1);
}

static void
test_udp_gone_client(void)
{
    int k, i, n;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[2];
        int server = udp_server(&udp_kinds[k]);

        for (i = 0; i < 2; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        iperf_win32_close(st[0].client);
        for (n = 0; n < 3; n++) {
            udp_send_from_worker(st[0].placeholder, "gone", 5);
            Sleep(50);                  /* for the port unreachable to come */
            udp_send_data(&st[1], 1, n);
            udp_receive_one(st);
        }
        udp_expect_nothing();
        iperf_win32_close(st[1].client);
        iperf_win32_udp_end();
    }
}

/* Send to a client that has gone. Windows passes the ICMP message that answers on
 * by failing a later receive on the socket. */
static void
udp_send_to_gone(int server, const struct sockaddr_storage *to, socklen_t len)
{
    assert(iperf_win32_sendto(server, "gone", 4, 0, (const struct sockaddr *) to, len) == 4);
    Sleep(50);                          /* for the port unreachable to come */
}

/*
 * No ICMP message may make a receive on the shared socket fail. Loopback cannot
 * produce "time to live expired" (WSAENETRESET), so turn the report of "port
 * unreachable" (WSAECONNRESET), which is handled with it, on again.
 */
static void
test_udp_icmp_report(void)
{
    int k;

    assert(iperf_win32_udp_icmp_error(WSAENETRESET));
    assert(iperf_win32_udp_icmp_error(WSAECONNRESET));
    assert(!iperf_win32_udp_icmp_error(WSAEWOULDBLOCK));
    assert(!iperf_win32_udp_icmp_error(WSAEMSGSIZE));
    assert(!iperf_win32_udp_icmp_error(WSAENOTSOCK));

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[2];
        struct sockaddr_storage gone;
        socklen_t len = sizeof(gone);
        int server = udp_server(&udp_kinds[k]), i;
        BOOL report = TRUE;
        DWORD n;

        for (i = 0; i < 2; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        assert(WSAIoctl(server, SIO_UDP_CONNRESET, &report, sizeof(report), NULL, 0, &n, NULL, NULL) == 0);
        assert(iperf_win32_getpeername(st[0].placeholder, (struct sockaddr *) &gone, &len) == 0);
        iperf_win32_close(st[0].client);

        udp_send_to_gone(server, &gone, len);           /* during setup */
        assert(iperf_win32_udp_accept(server) == IPERF_WIN32_UDP_NOTHING);
        udp_send_to_gone(server, &gone, len);           /* during a test, alone */
        udp_expect_nothing();
        udp_send_to_gone(server, &gone, len);           /* and before data */
        udp_send_data(&st[1], 1, 0);
        udp_receive_one(st);
        iperf_win32_close(st[1].client);
        iperf_win32_udp_end();
    }
}

/* A thread that stays the reader until it is told to leave. */
struct udp_holder {
    struct udp_stream *streams;
    HANDLE holding, leave;
};

static void *
udp_hold_role(void *arg)
{
    struct udp_holder *holder = arg;

    udp_receive_one(holder->streams);
    SetEvent(holder->holding);
    WaitForSingleObject(holder->leave, INFINITE);
    return NULL;
}

/* A stream thread that calls once. */
struct udp_waiter {
    int placeholder, got;
    volatile int stream_done, test_done;
    double returned;
    pthread_t thread;
};

static void *
udp_wait_once(void *arg)
{
    struct udp_waiter *me = arg;
    struct udp_data d;
    void *owner;

    assert(iperf_win32_worker_begin(me->placeholder, &me->stream_done, &me->test_done) == 0);
    me->got = iperf_win32_udp_recv(&d, sizeof(d), &owner);
    me->returned = now_ms();
    return NULL;
}

/*
 * Freeing the role wakes one waiting thread. If that one is stopped, it must pass
 * the wake-up on, or the others sleep until their time is up.
 */
static int
udp_check_wake_up(void)
{
    struct udp_stream st;
    struct udp_holder holder = { &st, CreateEventW(NULL, FALSE, FALSE, NULL), CreateEventW(NULL, FALSE, FALSE, NULL) };
    struct udp_waiter waiter[2] = {0};
    int server = udp_server(&udp_kinds[0]), i;
    pthread_t thread;
    double freed;

    assert(holder.holding != NULL && holder.leave != NULL);
    udp_open_stream(&udp_kinds[0], server, &st);
    udp_send_data(&st, 0, 0);
    assert(pthread_create(&thread, NULL, udp_hold_role, &holder) == 0);
    assert(WaitForSingleObject(holder.holding, 5000) == WAIT_OBJECT_0);
    for (i = 0; i < 2; i++) {           /* the first to wait is the first woken */
        waiter[i].placeholder = st.placeholder;
        assert(pthread_create(&waiter[i].thread, NULL, udp_wait_once, &waiter[i]) == 0);
        Sleep(20);
    }
    waiter[0].stream_done = 1;
    udp_send_data(&st, 0, 1);
    freed = now_ms();
    SetEvent(holder.leave);
    assert(pthread_join(thread, NULL) == 0);
    for (i = 0; i < 2; i++)
        assert(pthread_join(waiter[i].thread, NULL) == 0);
    assert(waiter[0].got == 0);
    CloseHandle(holder.holding);
    CloseHandle(holder.leave);
    udp_close_streams(&st, 1);
    return waiter[1].got == sizeof(struct udp_data) && waiter[1].returned - freed < 40;
}

static void
test_udp_wake_up_passed_on(void)
{
    int try;

    for (try = 0; try < 3 && !udp_check_wake_up(); try++)
        ;
    assert(try < 3);
}

/* A client that sends its connect message again during a test sends no data. */
static void
test_udp_connect_during_test(void)
{
    const unsigned int messages[] = {
        UDP_CONNECT_MSG, __builtin_bswap32(UDP_CONNECT_MSG), 123456789, __builtin_bswap32(123456789)
    };
    int k, i;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st;
        int server = udp_server(&udp_kinds[k]);

        udp_open_stream(&udp_kinds[k], server, &st);
        for (i = 0; i < 4; i++) {
            assert(iperf_win32_send(st.client, &messages[i], sizeof(messages[i]), 0) == sizeof(messages[i]));
            udp_send_data(&st, 0, i);
            udp_receive_one(&st);
        }
        assert(iperf_win32_send(st.client, &messages[0], sizeof(messages[0]), 0) == sizeof(messages[0]));
        udp_expect_nothing();
        udp_close_streams(&st, 1);
    }
}

/* The module's caller must not close the shared socket. If it does, the number can
 * become another socket's, which the module must not touch. */
static void
test_udp_shared_closed(void)
{
    int k;

    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[2];
        struct sockaddr_storage a;
        socklen_t len = sizeof(a);
        struct udp_data d;
        void *owner;
        int server = udp_server(&udp_kinds[k]), i, others[64], n = 0;

        for (i = 0; i < 2; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        iperf_win32_close(server);
        do
            others[n] = make_socket(SOCK_DGRAM);
        while (others[n++] != server && n < 64);
        iperf_win32_udp_end();
        for (i = 0; i < 2; i++)         /* the streams are closed all the same */
            assert(iperf_win32_getsockname(st[i].placeholder, (struct sockaddr *) &a, &len) == -1);
        for (i = 0; i < n; i++)
            assert(iperf_win32_close(others[i]) == 0);

        /* And before _end(), there is no shared socket any more. */
        server = udp_server(&udp_kinds[k]);
        iperf_win32_close(st[0].client);
        udp_open_stream(&udp_kinds[k], server, &st[0]);
        iperf_win32_close(server);
        assert(!iperf_win32_udp_active() && iperf_win32_udp_socket() == -1);
        errno = 0;
        assert(iperf_win32_udp_recv(&d, sizeof(d), &owner) == -1 && errno == EBADF);
        iperf_win32_udp_end();
        for (i = 0; i < 2; i++)
            iperf_win32_close(st[i].client);
    }
}

/* Is the port free again? The first socket bound to it gets every datagram. */
static void
udp_expect_port_free(const struct udp_kind *kind, unsigned short port)
{
    struct sockaddr_storage a = {0};
    int s = iperf_win32_socket(kind->server, SOCK_DGRAM, 0), c, on = 1, off = 0;
    socklen_t len = sizeof(struct sockaddr_in);
    char got[8];

    assert(s >= 0);
    a.ss_family = kind->server;
    SS_PORT(&a) = port;
    if (kind->server == AF_INET)
        ((struct sockaddr_in *) &a)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else {
        struct in6_addr *address = &((struct sockaddr_in6 *) &a)->sin6_addr;

        len = sizeof(struct sockaddr_in6);
        if (kind->client == AF_INET) {
            assert(iperf_win32_setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &off, sizeof(off)) == 0);
            assert(inet_pton(AF_INET6, "::ffff:127.0.0.1", address) == 1);
        } else
            address->s6_addr[15] = 1;
    }
    assert(iperf_win32_setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on)) == 0);
    assert(iperf_win32_bind(s, (struct sockaddr *) &a, len) == 0);
    c = udp_client(kind, port);
    assert(iperf_win32_send(c, "new", 4, 0) == 4);
    assert(readable(s, 2000));
    assert(iperf_win32_recv(s, got, sizeof(got), 0) == 4);
    iperf_win32_close(c);
    iperf_win32_close(s);
}

static void
test_udp_end(void)
{
    struct udp_data d;
    void *owner;
    int k;

    iperf_win32_udp_end();              /* with nothing to close */
    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[3];
        int server = udp_server(&udp_kinds[k]), i, others[64], n = 0;
        unsigned short port = port_of(server);
        struct sockaddr_storage a;
        socklen_t len = sizeof(a);

        for (i = 0; i < 3; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        udp_send_data(&st[0], 0, 0);
        udp_receive_one(st);            /* leaves the role taken */

        /* As shared code does in a normal test: each stream's socket twice. A
         * new socket can get the same number, and must not be closed. */
        iperf_win32_close(st[0].placeholder);
        iperf_win32_close(st[0].placeholder);
        do
            others[n] = make_socket(SOCK_DGRAM);
        while (others[n++] != st[0].placeholder && n < 64);
        iperf_win32_close(st[1].placeholder);
        /* st[2] is left open, as when setting up a stream fails. */

        iperf_win32_udp_end();
        assert(!iperf_win32_udp_active() && iperf_win32_udp_socket() == -1);
        errno = 0;
        assert(iperf_win32_udp_recv(&d, sizeof(d), &owner) == -1 && errno == EBADF);
        assert(iperf_win32_getsockname(st[2].placeholder, (struct sockaddr *) &a, &len) == -1);
        for (i = 0; i < n; i++)
            assert(iperf_win32_close(others[i]) == 0);
        udp_expect_port_free(&udp_kinds[k], port);
        iperf_win32_udp_end();
        udp_expect_port_free(&udp_kinds[k], port);
        for (i = 0; i < 3; i++)
            iperf_win32_close(st[i].client);
    }
}

static void
test_udp_128_streams(void)
{
    enum { STREAMS = 128, EACH = 10 };
    static struct udp_stream st[STREAMS];
    int k, i, n;

    for (k = 0; k < UDP_KINDS; k++) {
        int server = udp_server(&udp_kinds[k]);

        for (i = 0; i < STREAMS; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        for (n = 0; n < EACH; n++)
            for (i = 0; i < STREAMS; i++)
                udp_send_data(&st[i], i, n);
        for (n = 0; n < STREAMS * EACH; n++)
            udp_receive_one(st);
        for (i = 0; i < STREAMS; i++)
            assert(st[i].next == EACH);
        udp_close_streams(st, STREAMS);
    }
}

/* --bidir with 128 streams makes twice as many, which fills the table. */
static void
test_udp_table_full(void)
{
    enum { STREAMS = 2 * MAX_STREAMS };
    static struct udp_stream st[STREAMS];
    unsigned int msg = UDP_CONNECT_MSG;
    int server = udp_server(&udp_kinds[0]), i, extra;

    for (i = 0; i < STREAMS; i++)
        udp_open_stream(&udp_kinds[0], server, &st[i]);
    extra = udp_client(&udp_kinds[0], port_of(server));
    errno = 0;
    assert(udp_offer(server, extra, &msg, sizeof(msg)) == -1 && errno == ENOBUFS);
    assert(iperf_win32_send(extra, &msg, sizeof(msg), 0) == sizeof(msg));
    udp_send_data(&st[STREAMS - 1], STREAMS - 1, 0);
    udp_receive_one(st);                /* the unknown sender was passed over */
    iperf_win32_close(extra);
    udp_close_streams(st, STREAMS);
}

/* ------------------------------------------- UDP segmentation offload (--gsro) */

int iperf_udp_gso(struct iperf_test *test, int s);

/* The number of datagrams that arrive, which must all be of this size. */
static int
count_datagrams(int s, int size)
{
    static char got[65536];
    int n = 0;

    while (readable(s, 300)) {
        assert(iperf_win32_recv(s, got, sizeof(got), 0) == size);
        n++;
    }
    return n;
}

static void
udp_pair_with_room(int pair[2])
{
    int size = 1 << 20;

    udp_pair(pair);
    assert(iperf_win32_setsockopt(pair[1], SOL_SOCKET, SO_RCVBUF, &size, sizeof(size)) == 0);
}

struct udp_large_job { int placeholder, len; };

static void *
udp_large_worker(void *arg)
{
    static char data[65536];
    struct udp_large_job *job = arg;
    int never = 0;

    assert(iperf_win32_worker_begin(job->placeholder, &never, &never) == 0);
    assert(iperf_win32_send(job->placeholder, data, job->len, 0) == job->len);
    return NULL;
}

static void
test_gso_splits(void)
{
    static char data[10000];
    int pair[2], k, i;

    udp_pair_with_room(pair);
    assert(iperf_win32_udp_segment(pair[0], pair[0], 1000) == 0);
    assert(iperf_win32_send(pair[0], data, sizeof(data), 0) == sizeof(data));
    assert(count_datagrams(pair[1], 1000) == 10);
    assert(iperf_win32_send(pair[0], data, 4, 0) == 4);
    assert(count_datagrams(pair[1], 4) == 1);
    assert(iperf_win32_udp_segment(pair[0], pair[0], 0) == 0);
    assert(iperf_win32_send(pair[0], data, sizeof(data), 0) == sizeof(data));
    assert(count_datagrams(pair[1], sizeof(data)) == 1);
    close_pair(pair);

    /* The socket that a server's streams share: connect replies are still whole,
     * and what a stream thread sends is split. */
    for (k = 0; k < UDP_KINDS; k++) {
        struct udp_stream st[2];
        int server = udp_server(&udp_kinds[k]);

        assert(iperf_win32_udp_segment(server, server, 1000) == 0);
        for (i = 0; i < 2; i++)
            udp_open_stream(&udp_kinds[k], server, &st[i]);
        for (i = 0; i < 2; i++) {
            struct udp_large_job job = { st[i].placeholder, 3000 };
            pthread_t thread;

            assert(pthread_create(&thread, NULL, udp_large_worker, &job) == 0);
            assert(pthread_join(thread, NULL) == 0);
            assert(count_datagrams(st[i].client, 1000) == 3);
        }
        udp_close_streams(st, 2);
    }
}

/* A test that sends with --gsro in datagrams of this size, and one of its streams. */
struct gso_stream {
    struct iperf_test *test;
    struct iperf_stream sp;
    struct iperf_stream_result result;
    char buffer[65536];
};

static void
gso_stream_init(struct gso_stream *g, int s, int size)
{
    memset(g, 0, sizeof(*g));
    g->test = iperf_new_test();
    assert(g->test != NULL && iperf_defaults(g->test) == 0);
    assert(set_protocol(g->test, Pudp) == 0);
    g->test->mode = SENDER;
    g->test->settings->gso = 1;
    g->test->settings->gso_dg_size = g->test->settings->blksize = size;
    g->test->settings->gso_bf_size = 10 * size;
    g->sp.test = g->test;
    g->sp.settings = g->test->settings;
    g->sp.result = &g->result;
    g->sp.buffer = g->buffer;
    g->sp.socket = s;
}

/* iperf_udp_gso(), and what it warns of. */
static int
gso_on(struct iperf_test *test, int s, char *said, int size)
{
    FILE *f = tmpfile();
    int saved, n, r;

    assert(f != NULL);
    fflush(stderr);
    saved = _dup(2);
    assert(saved >= 0 && _dup2(_fileno(f), 2) == 0);
    r = iperf_udp_gso(test, s);
    fflush(stderr);
    assert(_dup2(saved, 2) == 0);
    _close(saved);
    rewind(f);
    n = (int) fread(said, 1, size - 1, f);
    said[n] = '\0';
    fclose(f);
    return r;
}

/* Windows 10 before version 2004 does not know the option. */
static void
test_gso_refused(void)
{
    static struct gso_stream g;
    static char data[10000];
    char said[256];
    int pair[2];

    udp_pair_with_room(pair);
    gso_stream_init(&g, pair[0], 1000);
    assert(iperf_win32_udp_segment(pair[0], pair[0], 1000) == 0);

    iperf_win32_udp_segment_refused = 1;
    g.test->mode = RECEIVER;            /* nothing to turn on, or to warn of */
    assert(gso_on(g.test, pair[0], said, sizeof(said)) == 0);
    assert(g.test->settings->gso == 1 && said[0] == '\0');

    g.test->mode = SENDER;
    assert(gso_on(g.test, pair[0], said, sizeof(said)) == -1);
    iperf_win32_udp_segment_refused = 0;
    assert(g.test->settings->gso == 0);
    assert(strstr(said, "--gsro") != NULL);
    /* The socket no longer splits, and iperf3 sends one datagram at a time. */
    assert(iperf_win32_send(pair[0], data, sizeof(data), 0) == sizeof(data));
    assert(count_datagrams(pair[1], sizeof(data)) == 1);
    assert(iperf_udp_send(&g.sp) == 1000);
    assert(count_datagrams(pair[1], 1000) == 1);
    assert(g.sp.packet_count == 1);
    iperf_free_test(g.test);
    close_pair(pair);
}

/* A datagram must fit the path MTU less the IP and UDP headers. Loopback takes
 * any, so the MTU is given. */
static void
test_gso_path_mtu(void)
{
    static struct gso_stream g;
    static const struct { int kind, size, fits; } cases[] = {
        { 0, 1472, 1 }, { 0, 1473, 0 }, { 0, 60000, 0 },   /* IPv4: 28 bytes of headers */
        { 1, 1452, 1 }, { 1, 1453, 0 },                    /* IPv6: 48 */
        { 2, 1472, 1 }, { 2, 1473, 0 }                     /* IPv4 on an IPv6 socket */
    };
    char said[256];
    size_t i;

    iperf_win32_udp_segment_mtu = 1500;
    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        const struct udp_kind *kind = &udp_kinds[cases[i].kind];
        unsigned int msg = UDP_CONNECT_MSG;
        int server = udp_server(kind), c = udp_client(kind, port_of(server)), s;

        if (cases[i].kind != 2) {       /* a connected socket, as the client has */
            gso_stream_init(&g, c, cases[i].size);
            assert(gso_on(g.test, c, said, sizeof(said)) == (cases[i].fits ? 0 : -1));
            assert(g.test->settings->gso == cases[i].fits);
            assert((strstr(said, "path MTU") != NULL) == !cases[i].fits);
            iperf_free_test(g.test);
        }

        /* A server with several streams knows the path only when a client is there. */
        gso_stream_init(&g, server, cases[i].size);
        g.test->num_streams = 2;
        g.test->prot_listener = server;
        assert(iperf_win32_send(c, &msg, sizeof(msg), 0) == sizeof(msg));
        assert(readable(server, 2000));
        s = iperf_udp_accept(g.test);
        assert(s >= 0);
        assert(g.test->settings->gso == cases[i].fits);
        udp_expect_reply(c);
        iperf_win32_close(s);
        iperf_win32_close(c);
        iperf_win32_udp_end();
        iperf_free_test(g.test);
    }
    iperf_win32_udp_segment_mtu = 0;
}

/* A send that fails for now is made again with the same numbers, or the receiver
 * counts the datagrams as lost. A full TCP socket fails that way every time. */
static void
test_gso_soft_failure(void)
{
    static struct gso_stream g;
    static char junk[65536];
    int pair[2], full = 0, gso;

    tcp_pair(pair);
    assert(iperf_win32_setnonblocking(pair[0], 1) == 0);
    while (full < 5) {
        if (iperf_win32_send(pair[0], junk, sizeof(junk), 0) < 0) {
            assert(errno == EWOULDBLOCK);
            full++;
            Sleep(20);
        } else
            full = 0;
    }
    for (gso = 1; gso >= 0; gso--) {
        gso_stream_init(&g, pair[0], 1000);
        g.test->settings->gso = gso;
        g.sp.packet_count = 42;
        assert(iperf_udp_send(&g.sp) == NET_SOFTERROR);
        assert(g.sp.packet_count == 42);
        iperf_free_test(g.test);
    }
    close_pair(pair);
}

/* A stream thread at the end of a test: it has been told to stop, and its
 * send fails. */
static void *
gso_stopped_sender(void *arg)
{
    static volatile int done = 1;
    struct gso_stream *g = arg;

    iperf_win32_worker_begin(g->sp.socket, &done, &done);
    assert(iperf_send_mt(&g->sp) == 0);
    return NULL;
}

/* With the option on, a stream thread that cannot send leaves a note for the
 * main thread, which ends the test. Being stopped is not such an error. */
static void
test_gso_send_error(void)
{
    static struct gso_stream g;
    int gso;

    for (gso = 1; gso >= 0; gso--) {
        int s = make_socket(SOCK_DGRAM);

        iperf_win32_close(s);           /* so every send fails */
        gso_stream_init(&g, s, 1000);
        g.test->settings->gso = gso;
        g.sp.snd = iperf_udp_send;
        g.sp.green_light = 1;
        assert(iperf_send_mt(&g.sp) < 0);
        assert(g.test->win32_send_errno == (gso ? EBADF : 0));
        iperf_free_test(g.test);

        if (gso) {
            pthread_t thread;

            gso_stream_init(&g, s, 1000);
            g.sp.snd = iperf_udp_send;
            g.sp.green_light = 1;
            assert(pthread_create(&thread, NULL, gso_stopped_sender, &g) == 0);
            assert(pthread_join(thread, NULL) == 0);
            iperf_win32_fine_timer(0);
            assert(g.test->win32_send_errno == 0);
            iperf_free_test(g.test);
        }
    }
}

/* The client's TEST_END, waiting together with a send error, is not acted on:
 * the main loop ends the test with the error instead. */
static void
test_gso_error_before_test_end(void)
{
    struct iperf_test *test = iperf_new_test();
    signed char state = TEST_END;
    struct timeval zero = {0, 0};
    fd_set set;
    int p[2];

    tcp_pair(p);
    assert(test != NULL && iperf_defaults(test) == 0);
    test->role = 's';
    test->state = TEST_RUNNING;
    test->ctrl_sck = p[0];
    test->win32_send_errno = ENETUNREACH;
    assert(iperf_win32_send(p[1], &state, 1, 0) == 1);
    assert(iperf_win32_shutdown(p[1], SD_SEND) == 0);   /* a server that goes on does not wait */
    assert(iperf_handle_message_server(test) == 0);
    assert(test->state == TEST_END && !test->done);
    FD_ZERO(&set);
    FD_SET(p[1], &set);
    assert(iperf_win32_select(p[1] + 1, &set, NULL, NULL, &zero) == 0);  /* no answer */
    iperf_free_test(test);
    close_pair(p);
}

/* A stream thread that says only when it is stopped that it could not send. */
static void *
late_failing_sender(void *arg)
{
    struct iperf_stream *sp = arg;

    while (!sp->done)
        Sleep(1);
    sp->test->win32_send_errno = ENETUNREACH;
    return NULL;
}

static void
no_report(struct iperf_test *test)
{
    (void) test;
}

/* An error that a stream notes as TEST_END stops it is not lost either. */
static void
test_send_error_as_senders_stop(void)
{
    static struct iperf_stream sp;
    struct iperf_test *test = iperf_new_test();
    signed char state = TEST_END;
    struct timeval zero = {0, 0};
    fd_set set;
    int p[2];

    tcp_pair(p);
    assert(test != NULL && iperf_defaults(test) == 0);
    test->role = 's';
    test->state = TEST_RUNNING;
    test->ctrl_sck = p[0];
    test->stats_callback = test->reporter_callback = no_report;
    sp.test = test;
    sp.sender = 1;
    sp.socket = -1;
    assert(pthread_create(&sp.thr, NULL, late_failing_sender, &sp) == 0);
    sp.thread_created = 1;
    SLIST_INSERT_HEAD(&test->streams, &sp, streams);
    assert(iperf_win32_send(p[1], &state, 1, 0) == 1);
    assert(iperf_win32_shutdown(p[1], SD_SEND) == 0);   /* a server that goes on does not wait */
    assert(iperf_handle_message_server(test) == 0);
    assert(test->state == TEST_END && !test->done && sp.thread_created == 0);
    FD_ZERO(&set);
    FD_SET(p[1], &set);
    assert(iperf_win32_select(p[1] + 1, &set, NULL, NULL, &zero) == 0);  /* no answer */
    SLIST_REMOVE_HEAD(&test->streams, streams);
    iperf_free_test(test);
    close_pair(p);
}

/* A stream's thread that receives until it is stopped. Returns its errno. */
static void *
receive_until_stopped(void *arg)
{
    struct iperf_stream *sp = arg;
    int s = sp->socket;
    char buf[64];

    assert(iperf_win32_worker_begin(s, &sp->done, &sp->test->done) == 0);
    while (iperf_win32_recv(s, buf, sizeof(buf), 0) > 0)
        ;
    return (void *) (intptr_t) errno;
}

/* When the client terminates the test, the server closes the streams and forgets
 * their numbers, which soon are other sockets', and marks the test as done: its
 * duration timer can still be due, and would not get past such a stream. A
 * thread that receives is stopped by that, and has no error of its own. */
static void
test_client_terminate(void)
{
    static struct iperf_stream sp;
    struct iperf_test *test = iperf_new_test();
    signed char state = CLIENT_TERMINATE;
    int control[2], stream[2];
    pthread_t receiver;
    void *ended;
    char c;

    tcp_pair(control);
    tcp_pair(stream);
    assert(test != NULL && iperf_defaults(test) == 0);
    test->role = 's';
    test->state = TEST_RUNNING;
    test->ctrl_sck = control[0];
    test->stats_callback = test->reporter_callback = no_report;
    sp.test = test;
    sp.socket = stream[0];
    SLIST_INSERT_HEAD(&test->streams, &sp, streams);
    assert(pthread_create(&receiver, NULL, receive_until_stopped, &sp) == 0);
    Sleep(300);                         /* long enough to be waiting */
    assert(iperf_win32_send(control[1], &state, 1, 0) == 1);
    assert(iperf_handle_message_server(test) == 0);
    assert(test->state == IPERF_DONE);
    assert(pthread_join(receiver, &ended) == 0);
    assert((intptr_t) ended == EINTR);
    assert(iperf_win32_recv(stream[1], &c, 1, 0) == 0);     /* closed */
    assert(sp.socket == -1);
    assert(test->done);
    SLIST_REMOVE_HEAD(&test->streams, streams);
    iperf_free_test(test);
    iperf_win32_close(stream[1]);
    close_pair(control);
}

/* How long the sends of send_fails() work before they fail. */
static double gso_sends_ms;
/* Set once send_fails() has failed. */
static volatile int gso_send_failed;

/* The test ended before a send could fail: a loaded PC, so it tested nothing.
 * Not 3, which is also how abort() exits. */
#define GSO_TOO_LATE 4

/* As when the network refuses what is sent, for good. */
static int
send_fails(struct iperf_stream *sp)
{
    static double since;

    if (since == 0)
        since = now_ms();
    if (now_ms() - since < gso_sends_ms)
        return iperf_udp_send(sp);
    gso_send_failed = 1;
    errno = ENETUNREACH;
    return NET_HARDERROR;
}

static struct iperf_test *
test_from_options(int argc, char **argv, int fails)
{
    struct iperf_test *test = iperf_new_test();

    assert(test != NULL && iperf_defaults(test) == 0);
    optind = 0;                 /* getopt may have run before */
    assert(iperf_parse_arguments(test, argc, argv) == 0);
    if (fails)
        get_protocol(test, Pudp)->send = send_fails;
    return test;
}

/* A server in a process of its own. If it sends and that fails, it must say so
 * itself. Then it may serve a second test, in which its sends work. */
static int
gso_server(char *port, int server_sends, int sends_ms, int then_normal)
{
    char *argv[] = { "iperf3", "-s", "-B", "127.0.0.1", "--forceflush", "-i", "0",
                     "--idle-timeout", "10", "-p", port };
    struct iperf_test *test = test_from_options(11, argv, server_sends);
    int r;

    gso_sends_ms = sends_ms;
    r = iperf_run_server(test);
    if (server_sends && r == 0 && !gso_send_failed)
        return GSO_TOO_LATE;
    if (server_sends ? !(r == -1 && i_errno == IESTREAMWRITE) : r != 0)
        return 1;
    if (then_normal) {
        iperf_reset_test(test);
        get_protocol(test, Pudp)->send = iperf_udp_send;
        if (iperf_run_server(test) != 0)
            return 2;
    }
    return 0;
}

/* The server process of a test. The job ends it when this process ends, so that
 * a failing test leaves nothing behind. */
struct gso_process {
    HANDLE process, output, job;
    char said[16384];
    size_t len;
};

static void
gso_process_start(struct gso_process *s, const char *arguments)
{
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), NULL, TRUE };
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit = {0};
    STARTUPINFOA si = { .cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES };
    PROCESS_INFORMATION pi;
    char command[MAX_PATH + 64] = "\"";
    HANDLE write_end;

    memset(s, 0, sizeof(*s));
    assert(GetModuleFileNameA(NULL, command + 1, MAX_PATH) > 0);
    snprintf(command + strlen(command), sizeof(command) - strlen(command), "\" %s", arguments);
    /* Room for all it says, so that it need not wait for this process. */
    assert(CreatePipe(&s->output, &write_end, &inherit, 65536));
    assert(SetHandleInformation(s->output, HANDLE_FLAG_INHERIT, 0));
    si.hStdOutput = si.hStdError = write_end;
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    assert((s->job = CreateJobObjectW(NULL, NULL)) != NULL);
    assert(SetInformationJobObject(s->job, JobObjectExtendedLimitInformation, &limit, sizeof(limit)));
    assert(CreateProcessA(NULL, command, NULL, NULL, TRUE, CREATE_NO_WINDOW | CREATE_SUSPENDED,
                          NULL, NULL, &si, &pi));
    assert(AssignProcessToJobObject(s->job, pi.hProcess));
    ResumeThread(pi.hThread);
    CloseHandle(pi.hThread);
    CloseHandle(write_end);
    s->process = pi.hProcess;
}

static int
times_listening(const char *said)
{
    int n = 0;

    for (; (said = strstr(said, "Server listening")) != NULL; said++)
        n++;
    return n;
}

/* Read what the server says until it has said `times` times that it listens or,
 * with 0, until it has ended. */
static void
gso_process_read(struct gso_process *s, int times)
{
    double start = now_ms();

    for (;;) {
        int running = WaitForSingleObject(s->process, 0) == WAIT_TIMEOUT;
        DWORD ready = 0, got = 0;

        if (PeekNamedPipe(s->output, NULL, 0, NULL, &ready, NULL) && ready > 0) {
            assert(s->len < sizeof(s->said) - 1);
            assert(ReadFile(s->output, s->said + s->len,
                            (DWORD) (sizeof(s->said) - 1 - s->len), &got, NULL));
            s->len += got;
            continue;
        }
        if (times > 0 ? times_listening(s->said) >= times : !running)
            return;
        assert(running);
        assert(now_ms() - start < 15000);
        Sleep(10);
    }
}

static int
gso_process_end(struct gso_process *s)
{
    DWORD code = 99;

    gso_process_read(s, 0);
    GetExitCodeProcess(s->process, &code);
    CloseHandle(s->process);
    CloseHandle(s->output);
    CloseHandle(s->job);
    return (int) code;
}

/* End this process, and with it the server, if a client does not end. */
static VOID CALLBACK
gso_hung(PVOID name, BOOLEAN fired)
{
    (void) fired;
    fprintf(stderr, "gso error, %s: the client did not end within 30 s\n", (const char *) name);
    abort();
}

/* Whether a server could take this UDP port (in network order) now. A datagram
 * socket with SO_REUSEADDR would take a port that another process holds. */
static int
udp_port_free(unsigned short port)
{
    int udp = make_socket(SOCK_DGRAM), ok;
    struct sockaddr_in a = loopback(port);

    ok = iperf_win32_bind(udp, (struct sockaddr *) &a, sizeof(a)) == 0;
    iperf_win32_close(udp);
    return ok;
}

static void
test_udp_port_free(void)
{
    int held = make_socket(SOCK_DGRAM);
    unsigned short port;

    assert(bind_reuse(held, 0) == 0);       /* as another iperf3 holds it */
    port = port_of(held);
    assert(!udp_port_free(port));
    iperf_win32_close(held);
    assert(udp_port_free(port));
}

/* A port for a server, which listens with TCP and with UDP. Windows reserves
 * ranges of ports for each on its own, so a free TCP port need not do for UDP. */
static int
gso_port(void)
{
    int tries;

    for (tries = 0; tries < 2000; tries++) {
        int tcp = make_socket(SOCK_STREAM), both;
        unsigned short port;            /* in network order */

        assert(bind_reuse(tcp, 0) == 0);
        port = port_of(tcp);
        both = udp_port_free(port);
        iperf_win32_close(tcp);
        if (both)
            return ntohs(port);
    }
    assert(!"a port free for TCP and UDP");
    return 0;
}

/* A send with --gsro that fails for good ends the test on both sides, at once and
 * with the reason, whether the client or the server is the sender. Without
 * interval reports (-i 0) no timer wakes the main thread. */
static void
test_gso_hard_error(void)
{
    static const struct {
        const char *name;
        int server_sends;
        char *seconds, *streams;
        int sends_ms;           /* the sends work that long, then fail */
        int then_normal;        /* a second test on the server, which must work */
    } cases[] = {
        { "client sends",                0, "0",  "1", 0,    0 },  /* no time limit */
        { "server sends",                1, "10", "1", 0,    0 },
        { "last moment of -R",           1, "2",  "1", 1800, 0 },
        { "-P 4 -R, then a normal test", 1, "10", "4", 0,    1 },
    };
    int i, tries = 1, failures = 0;

    for (i = 0; i < (int) (sizeof(cases) / sizeof(cases[0])); ) {
        char port[8], arguments[64];
        char *argv[] = { "iperf3", "-c", "127.0.0.1", "-p", port, "-u", "--gsro", "-l", "1000",
                         "-b", "50M", "-i", "0", "--logfile", "NUL", "-t", cases[i].seconds,
                         "-P", cases[i].streams, "-R" };
        int argc = cases[i].server_sends ? 20 : 19;
        int r, ok, code, too_late = 0;
        static struct gso_process server;
        struct iperf_test *test;
        double start, took;
        HANDLE watchdog;

        snprintf(port, sizeof(port), "%d", gso_port());
        snprintf(arguments, sizeof(arguments), "gso-server %s %d %d %d", port,
                 cases[i].server_sends, cases[i].sends_ms, cases[i].then_normal);
        gso_process_start(&server, arguments);
        gso_process_read(&server, 1);

        test = test_from_options(argc, argv, !cases[i].server_sends);
        assert(CreateTimerQueueTimer(&watchdog, NULL, gso_hung, (PVOID) cases[i].name, 30000, 0,
                                     WT_EXECUTEONLYONCE));
        start = now_ms();
        r = iperf_run_client(test);
        took = now_ms() - start;
        DeleteTimerQueueTimer(NULL, watchdog, INVALID_HANDLE_VALUE);
        ok = r == -1 && i_errno == IESTREAMWRITE &&
             strstr(iperf_strerror(i_errno), strerror(ENETUNREACH)) != NULL && took < 5000;
        if (!ok)
            fprintf(stderr, "gso error, %s: client returned %d after %.0f ms: %s\n",
                    cases[i].name, r, took, r == 0 ? "no error" : iperf_strerror(i_errno));
        /* A client gives the 1 ms timer period back when its test has ended,
         * failed or not: a program may run many. */
        if (iperf_win32_fine_timer(0)) {
            fprintf(stderr, "gso error, %s: the failed test left the timer period on\n", cases[i].name);
            ok = 0;
        }
        iperf_free_test(test);

        if (ok && cases[i].then_normal) {
            gso_process_read(&server, 2);
            argv[16] = "1";             /* -t */
            test = test_from_options(argc, argv, 0);
            r = iperf_run_client(test);
            ok = r == 0 && test->bytes_received > 0;
            if (!ok)
                fprintf(stderr, "gso error, %s: the normal test returned %d: %s\n",
                        cases[i].name, r, iperf_strerror(i_errno));
            if (iperf_win32_fine_timer(0)) {
                fprintf(stderr, "gso error, %s: the normal test left the timer period on\n", cases[i].name);
                ok = 0;
            }
            iperf_free_test(test);
        }
        if (ok && (code = gso_process_end(&server)) != 0) {
            fprintf(stderr, "gso error, %s: the server exited with %d\n", cases[i].name, code);
            ok = 0;
        } else if (!ok) {
            /* After a normal result the server ends by itself and says why. */
            WaitForSingleObject(server.process, r == 0 ? 10000 : 0);
            TerminateProcess(server.process, 98);   /* if it has not ended */
            too_late = gso_process_end(&server) == GSO_TOO_LATE && r == 0;
        }
        if (too_late && tries < 3) {
            fprintf(stderr, "gso error, %s: the test ended before a send failed, again\n",
                    cases[i].name);
            tries++;
            continue;
        }
        failures += !ok;
        tries = 1;
        i++;
    }
    assert(failures == 0);
}

/* A server must not use the option for the next client, which may not say. */
static void
test_gso_reset(void)
{
    struct iperf_test *test = iperf_new_test();

    assert(test != NULL && iperf_defaults(test) == 0);
    test->settings->gso = test->settings->gro = 1;
    test->win32_send_errno = EBADF;
    iperf_reset_test(test);
    assert(test->settings->gso == 0 && test->settings->gro == 0);
    assert(test->win32_send_errno == 0);
    iperf_free_test(test);
}

/* ------------------------------------------- totals while streams send */

/* Sends that reach the network before a stream's sends start to wait. */
#define SENDS_BEFORE_STUCK 3

static int totals_client_ends, totals_checked, totals_wrong, totals_empty, totals_reports;
static void (*usual_report)(struct iperf_test *);

/* A TCP socket, pair[0], that takes no more: its peer does not read. */
static void
full_socket(int pair[2])
{
    static const char data[65536];
    int sent;

    tcp_pair(pair);
    assert(iperf_win32_setnonblocking(pair[0], 1) == 0);
    do {
        Sleep(50);              /* what is on its way makes room behind it */
        for (sent = 0; send(pair[0], data, sizeof(data), 0) > 0; sent++)
            ;
    } while (sent > 0);
}

/* iperf_udp_send(), which from the fourth block on waits in the middle, until
 * the thread is told to stop. */
static int
send_then_stuck(struct iperf_stream *sp)
{
    static __thread int sends, full[2];
    int s = sp->socket, r;

    if (sends < SENDS_BEFORE_STUCK) {
        r = iperf_udp_send(sp);
        sends += r > 0;
        return r;
    }
    if (full[0] == 0)
        full_socket(full);      /* open until the server's process ends */
    sp->socket = full[0];
    r = iperf_udp_send(sp);
    sp->socket = s;
    return r;
}

/* What the server's summary shows for the streams it sends on: a datagram
 * counted for every block of bytes and, at the end of a test (without interval
 * reports, so there is one interval, made then), the same in that interval. */
static void
check_totals(struct iperf_test *test)
{
    struct iperf_stream *sp;

    SLIST_FOREACH(sp, &test->streams, streams) {
        iperf_size_t bytes = sp->result->bytes_sent, in_intervals = 0, packets_in = 0;
        struct iperf_interval_results *irp;

        if (!sp->sender)
            continue;
        totals_checked++;
        TAILQ_FOREACH(irp, &sp->result->interval_results, irlistentries) {
            in_intervals += irp->bytes_transferred;
            packets_in += irp->interval_packet_count;
        }
        /* A slow PC: this stream has not sent yet, so there is nothing to
         * check. */
        if (bytes == 0 && sp->packet_count == 0 && in_intervals == 0) {
            totals_empty++;
            continue;
        }
        if ((iperf_size_t) sp->packet_count * test->settings->blksize != bytes ||
            (test->state == TEST_END &&
             (in_intervals != bytes || packets_in * test->settings->blksize != bytes))) {
            fprintf(stderr, "totals: %d datagrams of %d for %" PRIu64 " bytes; in the intervals %"
                    PRIu64 " datagrams, %" PRIu64 " bytes\n", (int) sp->packet_count,
                    test->settings->blksize, bytes, packets_in, in_intervals);
            totals_wrong++;
        }
    }
}

/* The server's reporter: check its summaries. */
static void
checking_report(struct iperf_test *test)
{
    if (test->state == TEST_END || test->state == DISPLAY_RESULTS)
        check_totals(test);
    usual_report(test);
}

/* The client's reporter: end the test in the middle if asked to. */
static void
terminating_report(struct iperf_test *test)
{
    signed char state = CLIENT_TERMINATE;

    if (totals_client_ends && test->state == TEST_RUNNING && ++totals_reports == 3)
        assert(iperf_win32_send(test->ctrl_sck, &state, 1, 0) == 1);
    usual_report(test);
}

static int
totals_server(char *port, char *interval)
{
    char *argv[] = { "iperf3", "-s", "-B", "127.0.0.1", "--forceflush", "--logfile", "NUL",
                     "--idle-timeout", "10", "-p", port, "-i", interval };
    struct iperf_test *test = test_from_options(13, argv, 0);

    printf("Server listening\n");       /* which gso_process_read() waits for */
    fflush(stdout);
    get_protocol(test, Pudp)->send = send_then_stuck;
    usual_report = test->reporter_callback;
    test->reporter_callback = checking_report;
    iperf_run_server(test);
    if (!totals_checked || totals_wrong)
        return 1;
    return totals_empty ? GSO_TOO_LATE : 0;
}

/*
 * A sending server adds up at the end of a test, and when the client terminates
 * it. Its streams send then, or wait in a send: its totals must be those of
 * stopped streams.
 */
static void
test_totals(void)
{
    static const struct {
        const char *name;
        int client_ends;
        char *direction, *interval, *server_interval;
    } cases[] = {
        { "end of -R",                0, "-R",      "0",   "0" },
        { "end of --bidir",           0, "--bidir", "0",   "0" },
        { "CLIENT_TERMINATE with -R", 1, "-R",      "0.3", "0.5" },
    };
    int i, tries = 1, failures = 0;

    for (i = 0; i < (int) (sizeof(cases) / sizeof(cases[0]));) {
        char port[8], arguments[64];
        char *argv[] = { "iperf3", "-c", "127.0.0.1", "-p", port, "-u", "--gsro", "-l", "1448",
                         "-b", "50M", "--logfile", "NUL", "-t", "2", "-P", "2",
                         "-i", cases[i].interval, cases[i].direction };
        static struct gso_process server;
        struct iperf_test *test;
        struct iperf_stream *sp;
        HANDLE watchdog;
        int r, code, ok = 1;

        snprintf(port, sizeof(port), "%d", gso_port());
        snprintf(arguments, sizeof(arguments), "totals-server %s %s", port,
                 cases[i].server_interval);
        gso_process_start(&server, arguments);
        gso_process_read(&server, 1);

        totals_client_ends = cases[i].client_ends;
        totals_reports = 0;
        test = test_from_options(20, argv, 0);
        usual_report = test->reporter_callback;
        test->reporter_callback = terminating_report;
        assert(CreateTimerQueueTimer(&watchdog, NULL, gso_hung, (PVOID) cases[i].name, 30000, 0,
                                     WT_EXECUTEONLYONCE));
        r = iperf_run_client(test);
        DeleteTimerQueueTimer(NULL, watchdog, INVALID_HANDLE_VALUE);

        /* What the server says it sent. */
        if (!cases[i].client_ends) {
            ok = r == 0;
            SLIST_FOREACH(sp, &test->streams, streams)
                if (!sp->sender &&
                    (iperf_size_t) sp->peer_packet_count * 1448 != sp->result->bytes_sent) {
                    fprintf(stderr, "totals, told: %d datagrams of 1448 for %" PRIu64 " bytes\n",
                            (int) sp->peer_packet_count, sp->result->bytes_sent);
                    ok = 0;
                }
        }
        iperf_free_test(test);
        code = gso_process_end(&server);
        if (ok && code == GSO_TOO_LATE && tries < 3) {
            fprintf(stderr, "totals, %s: a stream had sent nothing yet, again\n", cases[i].name);
            tries++;
            continue;
        }
        if (!ok || code != 0) {
            fprintf(stderr, "%stotals, %s: client returned %d, server exited with %d\n",
                    server.said, cases[i].name, r, code);
            failures++;
        }
        tries = 1;
        i++;
    }
    assert(failures == 0);
}

/* A server whose client goes silent: it ends the setup or the test after 3 s. */
static int
silent_server(char *port)
{
    char *argv[] = { "iperf3", "-s", "-1", "-B", "127.0.0.1", "--forceflush",
                     "--rcv-timeout", "3000", "-p", port };
    struct iperf_test *test = test_from_options(10, argv, 0);

    return iperf_run_server(test) == -1 && i_errno == IENOMSG ? 0 : 1;
}

/* Connect to the server and say who this is. */
static int
client_connection(int port, const char *cookie)
{
    int s = make_socket(SOCK_STREAM);

    connect_to(s, htons((u_short) port));
    assert(Nwrite(s, cookie, COOKIE_SIZE, Ptcp) == COOKIE_SIZE);
    return s;
}

static int
state_from(int s)
{
    signed char state = 0;

    assert(Nread(s, (char *) &state, 1, Ptcp) == 1);
    return state;
}

/*
 * A client is told why the server ends a test whose client has gone silent, with
 * no system error number: an earlier call can have left one behind. Callers that
 * come meanwhile leave one, a refused stream during a setup and one that resets
 * its connection during a test.
 */
static void
test_idle_timeout_errno(void)
{
    static const char cookie[COOKIE_SIZE] = "a-client-that-goes-silent";
    static const char other[COOKIE_SIZE] = "another-client";
    static const struct {
        const char *name;
        int running;
        const char *parameters;
    } cases[] = {
        { "during the setup", 0, "{\"tcp\":true,\"time\":30,\"parallel\":2,\"len\":1000}" },
        { "during the test",  1, "{\"tcp\":true,\"time\":30,\"parallel\":1,\"len\":1000}" },
    };
    int i, failures = 0;

    for (i = 0; i < (int) (sizeof(cases) / sizeof(cases[0])); i++) {
        static struct gso_process server;
        struct linger reset = { 1, 0 };
        char arguments[64], data[1000] = {0};
        int port = gso_port(), ctrl, stream, caller, k, code;
        uint32_t length = htonl((uint32_t) strlen(cases[i].parameters)), error[2] = { 0, 0 };

        snprintf(arguments, sizeof(arguments), "silent-server %d", port);
        gso_process_start(&server, arguments);
        gso_process_read(&server, 1);

        ctrl = client_connection(port, cookie);
        assert(state_from(ctrl) == PARAM_EXCHANGE);
        assert(Nwrite(ctrl, (char *) &length, sizeof(length), Ptcp) == sizeof(length));
        assert(Nwrite(ctrl, cases[i].parameters, strlen(cases[i].parameters), Ptcp) > 0);
        assert(state_from(ctrl) == CREATE_STREAMS);
        stream = client_connection(port, cookie);
        if (cases[i].running) {
            assert(state_from(ctrl) == TEST_START);
            assert(state_from(ctrl) == TEST_RUNNING);
            assert(Nwrite(stream, data, sizeof(data), Ptcp) == sizeof(data));
            /* Some are reset before the server has written that it is busy. Not
             * more than its queue holds, which is 200 on Windows 11: a caller
             * keeps its place there until the server takes it. */
            for (k = 0; k < 50; k++) {
                caller = make_socket(SOCK_STREAM);
                assert(iperf_win32_setsockopt(caller, SOL_SOCKET, SO_LINGER,
                                              &reset, sizeof(reset)) == 0);
                connect_to(caller, htons((u_short) port));
                iperf_win32_close(caller);
            }
        } else {
            caller = client_connection(port, other);
            assert(state_from(caller) == ACCESS_DENIED);
            iperf_win32_close(caller);
        }
        assert(state_from(ctrl) == SERVER_ERROR);
        assert(Nread(ctrl, (char *) error, sizeof(error), Ptcp) == sizeof(error));
        iperf_win32_close(stream);
        iperf_win32_close(ctrl);
        code = gso_process_end(&server);
        if (code != 0 || ntohl(error[0]) != IENOMSG || ntohl(error[1]) != 0) {
            fprintf(stderr, "%sidle timeout %s: the client was told error %d, errno %d; "
                    "server exited with %d\n", server.said, cases[i].name,
                    (int) ntohl(error[0]), (int) ntohl(error[1]), code);
            failures++;
        }
    }
    assert(failures == 0);
}

/* The end of a test waits for the streams that send, so a send that waits for
 * room must notice soon that it is stopped. */
static void
test_worker_send_stops_soon(void)
{
    double best = 1e9, start, took;
    int run;

    /* A busy computer can be late on its own: up to ten tries for one good one. */
    for (run = 0; run < 10 && best >= 40; run++) {
        struct worker w = {0};
        pthread_t thread;
        int pair[2];

        full_socket(pair);
        w.s = pair[0];
        w.sending = 1;
        assert(pthread_create(&thread, NULL, worker_run, &w) == 0);
        Sleep(130);                     /* 70 ms before the end of a slice of 100 */
        start = now_ms();
        w.stream_done = 1;
        assert(pthread_join(thread, NULL) == 0);
        took = now_ms() - start;
        assert(w.result == -1 && w.err == EINTR);
        close_pair(pair);
        if (took < best)
            best = took;
    }
    if (best >= 40)
        fprintf(stderr, "a waiting send took %.0f ms to stop\n", best);
    assert(best < 40);
}

/* A stream thread in a long pacing sleep. */
struct paced {
    struct iperf_test *test;
    struct iperf_stream sp;
    int s;
    volatile int sleeping;
};

static void *
paced_run(void *arg)
{
    struct paced *p = arg;
    struct timespec length = {5, 0};

    assert(iperf_win32_worker_begin(p->s, &p->sp.done, &p->test->done) == 0);
    p->sleeping = 1;
    iperf_win32_nanosleep(&length, NULL);
    return NULL;
}

/* The end of a test must not wait for the sleep of a paced sender, and leaves
 * the threads that receive to whoever joined them before. */
static void
test_stop_senders(void)
{
    double best = 1e9, start, took;
    int run, s = make_socket(SOCK_DGRAM);

    /* A busy computer can be late on its own: up to ten tries for one good one. */
    for (run = 0; run < 10 && best >= 40; run++) {
        struct paced sender = {0}, receiver = {0};
        struct iperf_test *test = iperf_new_test();

        assert(test != NULL && iperf_defaults(test) == 0);
        iperf_win32_fine_timer(0);      /* the next thread clears the wake-up */
        sender.test = receiver.test = test;
        sender.s = receiver.s = s;
        sender.sp.sender = 1;
        sender.sp.thread_created = receiver.sp.thread_created = 1;
        assert(pthread_create(&sender.sp.thr, NULL, paced_run, &sender) == 0);
        while (!sender.sleeping)
            Sleep(1);
        SLIST_INSERT_HEAD(&test->streams, &sender.sp, streams);
        SLIST_INSERT_HEAD(&test->streams, &receiver.sp, streams);
        Sleep(30);                      /* 70 ms before the end of a slice of 100 */
        start = now_ms();
        iperf_win32_stop_senders(test);
        took = now_ms() - start;
        if (took < best)
            best = took;
        assert(sender.sp.done && sender.sp.thread_created == 0);
        assert(!receiver.sp.done && receiver.sp.thread_created == 1 && !test->done);
        SLIST_INIT(&test->streams);     /* they are not the test's to free */
        iperf_free_test(test);
    }
    iperf_win32_fine_timer(0);
    iperf_win32_close(s);
    if (best >= 40)
        fprintf(stderr, "a paced sender took %.0f ms to stop\n", best);
    assert(best < 40);
}

/* A thread that reads what has arrived on a stream late, as on a busy computer. */
struct late_reader {
    struct iperf_stream sp;
    int wait_ms, want;
    volatile int got;
};

static void *
late_read(void *arg)
{
    struct late_reader *r = arg;
    char buf[8];
    int n;

    Sleep(r->wait_ms);
    while (r->got < r->want && (n = (int) iperf_win32_recv(r->sp.socket, buf, sizeof(buf), 0)) > 0)
        r->got += n;
    return NULL;
}

static int
unread_bytes(int s)
{
    u_long n = 0;

    assert(ioctlsocket(s, FIONREAD, &n) == 0);
    return (int) n;
}

/* At the end of a test the server closes the sockets of the streams, which
 * discards what has arrived and is not read yet. A test that writes a file
 * must wait for its threads to read that first, or the file lacks its end.
 * Other tests do not wait, and no test waits for long. */
static void
test_drain_receivers(void)
{
    static char name[] = "a file";
    struct late_reader reader = {0};
    struct iperf_stream sender = {0};
    struct iperf_test *test = iperf_new_test();
    double start, took = 1e9;
    int run, p[2];

    assert(test != NULL && iperf_defaults(test) == 0);
    tcp_pair(p);
    assert(iperf_win32_send(p[0], "the end", 7, 0) == 7);
    while (unread_bytes(p[1]) != 7)
        Sleep(1);
    reader.sp.socket = p[1];
    reader.sp.thread_created = 1;
    reader.want = 7;
    reader.wait_ms = 100;
    sender.sender = 1;
    sender.socket = p[0];
    sender.thread_created = 1;
    SLIST_INSERT_HEAD(&test->streams, &reader.sp, streams);
    SLIST_INSERT_HEAD(&test->streams, &sender, streams);

    /* Without -F nothing needs what is unread. Nobody reads yet, so a call
     * that waited would take its whole limit of 500 ms. A busy computer can
     * be late on its own: up to ten tries for one good one. */
    for (run = 0; run < 10 && took >= 400; run++) {
        start = now_ms();
        iperf_win32_drain_receivers(test);
        took = now_ms() - start;
    }
    assert(unread_bytes(p[1]) == 7 && took < 400);

    /* With -F it waits, but gives up if nobody reads. */
    test->diskfile_name = name;
    start = now_ms();
    iperf_win32_drain_receivers(test);
    took = now_ms() - start;
    assert(unread_bytes(p[1]) == 7 && took >= 400);

    /* The thread reads 100 ms from now: the call comes back when it has. Calls
     * that did not wait would all be over before that. */
    assert(pthread_create(&reader.sp.thr, NULL, late_read, &reader) == 0);
    for (run = 0; run < 10 && unread_bytes(p[1]) != 0; run++)
        iperf_win32_drain_receivers(test);
    assert(unread_bytes(p[1]) == 0);
    assert(pthread_join(reader.sp.thr, NULL) == 0 && reader.got == 7);

    SLIST_INIT(&test->streams);         /* they are not the test's to free */
    test->diskfile_name = NULL;
    iperf_free_test(test);
    close_pair(p);
}

/* Many tests wait for the product without a limit of their own. Should one never
 * come back, say which it was and end, rather than hang. The limit is for one
 * test: RUN starts it again, so that a slow computer does not reach it over the
 * whole run. */
#define RUN_LIMIT_MIN 5

static HANDLE run_timer;
static const char *volatile running;

static VOID CALLBACK
run_hung(PVOID unused, BOOLEAN fired)
{
    (void) unused; (void) fired;
    fprintf(stderr, "t_win32: %s did not end within %d minutes\n", running, RUN_LIMIT_MIN);
    abort();
}

#define RUN(test) do { \
        running = #test; \
        assert(ChangeTimerQueueTimer(NULL, run_timer, RUN_LIMIT_MIN * 60 * 1000, 0)); \
        test(); \
        printf("PASS  %s\n", #test); \
        fflush(stdout); \
    } while (0)

/* Callers use the line even if there was none to read. */
static void
test_getline_at_end(void)
{
    char *line = NULL;
    size_t size = 0;
    FILE *f = fopen("NUL", "r");

    assert(f != NULL);
    assert(getline(&line, &size, f) == -1);
    assert(line != NULL && line[0] == '\0');
    free(line);
    fclose(f);
}

/* The server turns clients away during a test, and must not wait for them. */
static void
test_flush_close_later(void)
{
    enum { CLIENTS = 100 };             /* more than there are threads for */
    int listener = make_socket(SOCK_STREAM), client[CLIENTS], i;
    struct sockaddr_in a;
    socklen_t len = sizeof(a);
    ULONGLONG start;
    char c;

    assert(bind_reuse(listener, 0) == 0);
    assert(iperf_win32_listen(listener, CLIENTS) == 0);
    assert(iperf_win32_getsockname(listener, (struct sockaddr *) &a, &len) == 0);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    for (i = 0; i < CLIENTS; i++) {
        int s;

        client[i] = make_socket(SOCK_STREAM);
        assert(iperf_win32_connect(client[i], (struct sockaddr *) &a, sizeof(a)) == 0);
        assert((s = iperf_win32_accept(listener, NULL, NULL)) >= 0);
        if (i == 0)
            assert(iperf_win32_send(client[i], "cookie", 6, 0) == 6);
        assert(iperf_win32_send(s, "x", 1, 0) == 1);
        start = GetTickCount64();
        iperf_win32_flush_close_later(s);
        assert(GetTickCount64() - start < 250);
    }
    Sleep(1000);
    assert(iperf_win32_recv(client[0], &c, 1, 0) == 1 && c == 'x');
    assert(iperf_win32_recv(client[0], &c, 1, 0) == 0);
    for (i = 0; i < CLIENTS; i++)
        iperf_win32_close(client[i]);
    iperf_win32_close(listener);
}

static unsigned __stdcall
flush_in_thread(void *s)
{
    iperf_win32_flush_close((int) (intptr_t) s);
    return 0;
}

/* The number of a closed socket soon is another socket's: what waits for a
 * connection to close must stop at once when its own is gone. That it then
 * closes nothing cannot be tested from here: if the number is taken again
 * between two of its looks, it cannot tell, and rightly goes on. So this makes
 * no socket until it has ended. */
static void
test_flush_close_gone(void)
{
    double best = 1e9, start, took;
    int p[2], run;

    /* Gone before it began. */
    tcp_pair(p);
    iperf_win32_close(p[0]);
    start = now_ms();
    iperf_win32_flush_close(p[0]);
    assert(now_ms() - start < 250);
    iperf_win32_close(p[1]);

    /* Gone while it waits. A busy computer can be late on its own: up to ten
     * tries for one good one. */
    for (run = 0; run < 10 && best >= 250; run++) {
        HANDLE thread;

        tcp_pair(p);
        thread = (HANDLE) _beginthreadex(NULL, 0, flush_in_thread,
                                         (void *) (intptr_t) p[0], 0, NULL);
        assert(thread != NULL);
        Sleep(100);
        start = now_ms();
        iperf_win32_close(p[0]);
        assert(WaitForSingleObject(thread, 30000) == WAIT_OBJECT_0);
        took = now_ms() - start;
        CloseHandle(thread);
        iperf_win32_close(p[1]);
        if (took < best)
            best = took;
    }
    if (best >= 250)
        fprintf(stderr, "waiting for a closed socket took %.0f ms to stop\n", best);
    assert(best < 250);
}

/* The same link-local address on another interface is another address. */
static void
test_port_scope(void)
{
    struct addrinfo hints = { .ai_family = AF_INET6, .ai_socktype = SOCK_STREAM }, *list, *r;
    char name[256];
    int first, second, tested = 0;

    assert(gethostname(name, sizeof(name)) == 0);
    if (getaddrinfo(name, NULL, &hints, &list) != 0)
        list = NULL;
    for (r = list; r != NULL && !tested; r = r->ai_next) {
        struct sockaddr_in6 a = *(struct sockaddr_in6 *) r->ai_addr;
        socklen_t len = sizeof(a);

        if (!IN6_IS_ADDR_LINKLOCAL(&a.sin6_addr) || a.sin6_scope_id == 0)
            continue;
        first = iperf_win32_socket(AF_INET6, SOCK_STREAM, 0);
        second = iperf_win32_socket(AF_INET6, SOCK_STREAM, 0);
        if (iperf_win32_bind(first, (struct sockaddr *) &a, sizeof(a)) == 0) {
            assert(iperf_win32_getsockname(first, (struct sockaddr *) &a, &len) == 0);
            assert(iperf_win32_listen(first, 1) == 0);
            assert(iperf_win32_bind(second, (struct sockaddr *) &a, sizeof(a)) == -1);
            assert(errno == EADDRINUSE);
            a.sin6_scope_id += 1000;    /* there is no such interface */
            assert(iperf_win32_bind(second, (struct sockaddr *) &a, sizeof(a)) == -1);
            assert(errno != EADDRINUSE);
            tested = 1;
        }
        iperf_win32_close(first);
        iperf_win32_close(second);
    }
    if (list != NULL)
        freeaddrinfo(list);
    if (!tested)
        printf("no link-local address: ");
}

/* The loopback interface's own name, which some systems translate, in UTF-8. */
static void
loopback_alias(char *name, int size)
{
    NET_LUID luid;
    wchar_t wide[IF_MAX_STRING_SIZE + 1];

    assert(ConvertInterfaceIndexToLuid(1, &luid) == NO_ERROR);
    assert(ConvertInterfaceLuidToAlias(&luid, wide, IF_MAX_STRING_SIZE + 1) == NO_ERROR);
    assert(WideCharToMultiByte(CP_UTF8, 0, wide, -1, name, size, NULL, NULL) > 0);
}

static void
test_interface(void)
{
    char name[4 * IF_MAX_STRING_SIZE + 1];

    loopback_alias(name, sizeof(name));
    assert(iperf_win32_interface(name) == 1);
    assert(iperf_win32_interface("1") == 1);
    errno = 0;
    assert(iperf_win32_interface("no such interface \xc3\xa4") == 0);
    assert(errno == ENODEV);
    assert(iperf_win32_interface("") == 0);
    assert(iperf_win32_interface("0") == 0);
    assert(iperf_win32_interface("999999") == 0);
    assert(iperf_win32_interface("99999999999999999999") == 0);
    assert(iperf_win32_interface("1x") == 0);
}

/*
 * IP_UNICAST_IF takes the index in network byte order, and Windows refuses any
 * other, but it reads back in host order, as IPV6_UNICAST_IF does both ways.
 */
static DWORD
unicast_if(SOCKET s, int level, int name)
{
    DWORD value = 0;
    int len = sizeof(value);

    assert(getsockopt(s, level, name, (char *) &value, &len) == 0);
    return value;
}

static void
test_bind_to_device(void)
{
    char name[4 * IF_MAX_STRING_SIZE + 1];
    int type, v6only;
    SOCKET s;

    loopback_alias(name, sizeof(name));
    for (type = SOCK_STREAM; type <= SOCK_DGRAM; type++) {
        s = socket(AF_INET, type, 0);
        assert(s != INVALID_SOCKET);
        assert(iperf_win32_bind_to_device((int) s, name) == 0);
        assert(unicast_if(s, IPPROTO_IP, IP_UNICAST_IF) == 1);
        closesocket(s);

        for (v6only = 0; v6only <= 1; v6only++) {
            s = socket(AF_INET6, type, 0);
            assert(s != INVALID_SOCKET);
            assert(setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *) &v6only, sizeof(v6only)) == 0);
            assert(iperf_win32_bind_to_device((int) s, "1") == 0);
            assert(unicast_if(s, IPPROTO_IPV6, IPV6_UNICAST_IF) == 1);
            if (!v6only)        /* it also sends IPv4 */
                assert(unicast_if(s, IPPROTO_IP, IP_UNICAST_IF) == 1);
            closesocket(s);
        }
    }

    s = socket(AF_INET, SOCK_STREAM, 0);
    errno = 0;
    assert(iperf_win32_bind_to_device((int) s, "nothing") == -1);
    assert(errno == ENODEV);
    closesocket(s);
    assert(iperf_win32_bind_to_device((int) s, "1") == -1);     /* closed */
    assert(errno == EBADF);
}

/* An adapter without IPv4 or IPv6 is refused as one that has no such address. */
static void
no_family(int family, const char *which)
{
    MIB_IPINTERFACE_ROW row;
    NET_LUID luid;
    char number[16];
    DWORD index;
    SOCKET s;
    int r;

    for (index = 2; index < 200; index++) {
        InitializeIpInterfaceEntry(&row);
        row.Family = family;
        row.InterfaceIndex = index;
        if (ConvertInterfaceIndexToLuid(index, &luid) == NO_ERROR &&
            GetIpInterfaceEntry(&row) != NO_ERROR)
            break;
    }
    if (index == 200) {
        printf("SKIP, every interface has %s: ", which);
        return;
    }
    snprintf(number, sizeof(number), "%lu", index);
    s = socket(family, SOCK_STREAM, 0);
    assert(s != INVALID_SOCKET);
    errno = 0;
    r = iperf_win32_bind_to_device((int) s, number);
    if (r != -1 || errno != EADDRNOTAVAIL)
        fprintf(stderr, "interface %lu without %s: %d, errno %d\n", index, which, r, errno);
    assert(r == -1 && errno == EADDRNOTAVAIL);
    closesocket(s);
}

static void
test_bind_no_family(void)
{
    no_family(AF_INET6, "IPv6");
    no_family(AF_INET, "IPv4");
}

/* Answers the first datagram of a UDP stream, as a server does. */
static void *
accept_udp_stream(void *arg)
{
    SOCKET s = *(SOCKET *) arg;
    struct sockaddr_in from;
    int len = sizeof(from);
    unsigned int buf;

    assert(recvfrom(s, (char *) &buf, sizeof(buf), 0, (struct sockaddr *) &from, &len) == sizeof(buf));
    buf = UDP_CONNECT_REPLY;
    assert(sendto(s, (char *) &buf, sizeof(buf), 0, (struct sockaddr *) &from, len) == sizeof(buf));
    return NULL;
}

/* A client's TCP and UDP stream sockets get the option, not only the control one. */
static void
test_bind_dev_streams(void)
{
    struct iperf_test *test = iperf_new_test();
    SOCKET peer;
    pthread_t t;
    int l, s;

    assert(test != NULL && iperf_defaults(test) == 0);
    test->server_hostname = strdup("127.0.0.1");
    iperf_set_test_bind_dev(test, "1");

    l = make_socket(SOCK_STREAM);
    assert(bind_reuse(l, 0) == 0);
    assert(iperf_win32_listen(l, 1) == 0);
    test->server_port = ntohs(port_of(l));
    s = iperf_tcp_connect(test);
    assert(s >= 0);
    assert(unicast_if(s, IPPROTO_IP, IP_UNICAST_IF) == 1);
    iperf_win32_close(s);
    iperf_win32_close(l);

    peer = make_socket(SOCK_DGRAM);
    assert(bind_reuse((int) peer, 0) == 0);
    test->server_port = ntohs(port_of((int) peer));
    test->settings->blksize = 1460;
    assert(pthread_create(&t, NULL, accept_udp_stream, &peer) == 0);
    s = iperf_udp_connect(test);
    assert(s >= 0);
    pthread_join(t, NULL);
    assert(unicast_if(s, IPPROTO_IP, IP_UNICAST_IF) == 1);
    iperf_win32_close(s);
    iperf_win32_close((int) peer);
    iperf_free_test(test);
}

/* A dual-stack listener gets the option for both families. */
static void
test_bind_dev_listener(void)
{
    /* Binding to ::1 copies the IPv6 option to IPv4, and a wildcard could make
     * the firewall ask. The mapped IPv4 loopback does neither, but the IPv6 option
     * cannot be read on a socket bound to it. */
    int s = netannounce(AF_UNSPEC, SOCK_STREAM, "::ffff:127.0.0.1", "1", 0);

    assert(s >= 0);
    assert(unicast_if(s, IPPROTO_IP, IP_UNICAST_IF) == 1);
    iperf_win32_close(s);
}

static int caught;

static void
note_signal(int sig)
{
    caught = sig;
}

/* A service gets the logoff event when any user signs out, and must go on. A
 * second Ctrl+C ends the program, but only once 2 s have passed since the
 * first: a stop that it began may be about to print its report. The handler
 * does not wait for that itself, which would keep a program that is ending.
 * Here the stop is over before the 2 s are: nothing ends this program. What a
 * second Ctrl+C does to a program that goes on is tested with "say stuck". */
static void
test_console_events(void)
{
    double start;

    caught = 0;
    iperf_win32_catch_sigend(note_signal);
    assert(iperf_win32_on_console_event(CTRL_LOGOFF_EVENT));
    iperf_win32_check_signal();
    assert(caught == 0);
    start = now_ms();
    assert(iperf_win32_on_console_event(CTRL_C_EVENT));
    assert(iperf_win32_on_console_event(CTRL_C_EVENT));     /* again */
    assert(iperf_win32_on_console_event(CTRL_C_EVENT));     /* and once more */
    assert(now_ms() - start < STOP_LIMIT_MS);
    iperf_win32_check_signal();         /* the handler returns: the stop is over */
    assert(caught == SIGINT);
    Sleep(2000 + 300);
    iperf_win32_catch_sigend(SIG_DFL);
}

/* The thread that handles Ctrl+C must see it while it waits to send: a control
 * connection whose peer no longer reads would keep it for good otherwise. The
 * handler of iperf3 then sends on that connection itself, to tell the peer, and
 * does not return: that send must give up, or no report would follow. */
static int full_end = -1, unread_end = -1;
static ssize_t sent_in_handler;
static int errno_in_handler;
static double ms_in_handler;

static void
note_signal_send_and_close(int sig)
{
    double start = now_ms();
    char state = 0;

    caught = sig;
    sent_in_handler = iperf_win32_send(full_end, &state, 1, 0);
    errno_in_handler = errno;
    ms_in_handler = now_ms() - start;
    iperf_win32_close(unread_end);      /* ends the wait: this handler returns */
}

static void *
press_later(void *arg)
{
    (void) arg;
    Sleep(300);                         /* long enough to be waiting */
    iperf_win32_on_console_event(CTRL_C_EVENT);
    return NULL;
}

/*
 * A TCP socket, pair[0], that takes no more and stays so. One that was filled
 * with blocks of 64 KiB took a block again within a second, on some computers
 * and not on others, also with SO_SNDBUF set, which turns off Windows' own
 * growing of the send buffer. Windows takes a block whole while less than
 * SO_SNDBUF waits, so here one block of 8 MiB waits, of which a peer that does
 * not read and has 64 KiB to receive in takes a small part: what else gets
 * through in a second does not make room for more.
 */
static void
socket_stays_full(int pair[2])
{
    static char block[8 << 20];
    int size = 65536, quiet;

    tcp_pair(pair);
    assert(iperf_win32_setsockopt(pair[1], SOL_SOCKET, SO_RCVBUF, &size, sizeof(size)) == 0);
    assert(iperf_win32_setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &size, sizeof(size)) == 0);
    assert(iperf_win32_setnonblocking(pair[0], 1) == 0);
    for (quiet = 0; quiet < 3; quiet++) {       /* nothing went in for 0.3 s */
        while (send(pair[0], block, sizeof(block), 0) > 0)
            quiet = -1;
        Sleep(100);
    }
}

/* Returns 0 if the socket took data after all, so that nothing was tested. */
static int
send_sees_signal(void)
{
    static const char data[65536];
    pthread_t thread;
    double start, took;
    ssize_t sent;
    int p[2];

    socket_stays_full(p);
    assert(iperf_win32_setnonblocking(p[0], 0) == 0);   /* as a control connection */
    full_end = p[0];
    unread_end = p[1];
    caught = 0;
    sent_in_handler = 0;
    iperf_win32_catch_sigend(note_signal_send_and_close);
    assert(pthread_create(&thread, NULL, press_later, NULL) == 0);
    start = now_ms();
    sent = iperf_win32_send(p[0], data, sizeof(data), 0);
    took = now_ms() - start;
    assert(pthread_join(thread, NULL) == 0);
    iperf_win32_catch_sigend(SIG_DFL);
    iperf_win32_close(p[0]);
    if (sent > 0) {                     /* before the Ctrl+C */
        fprintf(stderr, "send: the full socket took %d bytes after %.0f ms\n", (int) sent, took);
        if (caught == 0)
            iperf_win32_close(p[1]);
        return 0;
    }
    if (took >= 300 + 2 * STOP_LIMIT_MS || caught != SIGINT)
        fprintf(stderr, "send: returned after %.0f ms, signal %d\n", took, caught);
    assert(took < 300 + 2 * STOP_LIMIT_MS);
    assert(caught == SIGINT);
    if (sent_in_handler > 0) {
        fprintf(stderr, "send: the full socket took %d bytes in the handler, after %.0f ms there\n",
                (int) sent_in_handler, ms_in_handler);
        return 0;
    }
    if (sent_in_handler != -1 || errno_in_handler != EAGAIN || ms_in_handler >= STOP_LIMIT_MS)
        fprintf(stderr, "send in the handler: returned %d with errno %d after %.0f ms\n",
                (int) sent_in_handler, errno_in_handler, ms_in_handler);
    assert(sent_in_handler == -1 && errno_in_handler == EAGAIN);
    assert(ms_in_handler < STOP_LIMIT_MS);
    return 1;
}

/* A socket that does not stay full is Windows' doing, and tests nothing here:
 * that is said, and is no failure. */
static void
test_send_sees_signal(void)
{
    int tries;

    for (tries = 0; tries < 3; tries++)
        if (send_sees_signal())
            return;
    fprintf(stderr, "send: not tested: three sockets that were full took data again\n");
}

/* The program that t_win32_break runs must go with it, should the helper itself
 * be stopped: it is in a group of its own, which no Ctrl+C of the caller
 * reaches. */
static void
test_break_helper_takes_its_program(void)
{
    STARTUPINFOA si = { .cb = sizeof(si) };
    PROCESS_INFORMATION helper;
    PROCESSENTRY32 p = { .dwSize = sizeof(p) };
    char self[MAX_PATH], command[3 * MAX_PATH], event[64], *name;
    HANDLE program = NULL, either[2], all;
    BOOL more;
    int ended;

    assert(GetModuleFileNameA(NULL, self, MAX_PATH) > 0);
    assert((name = strrchr(self, '\\')) != NULL);
    name++;
    snprintf(event, sizeof(event), "t_win32-runs-%lu", GetCurrentProcessId());
    either[0] = CreateEventA(NULL, TRUE, FALSE, event);
    assert(either[0] != NULL);
    snprintf(command, sizeof(command), "\"%.*st_win32_break.exe\" 60000 \"%s\" wait %s",
             (int) (name - self), self, self, event);
    assert(CreateProcessA(NULL, command, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &helper));
    /* The program sets the event, so it runs: the helper lets it do that only
     * after it has put it in its job. */
    either[1] = helper.hProcess;
    assert(WaitForMultipleObjects(2, either, FALSE, 10000) == WAIT_OBJECT_0);
    CloseHandle(either[0]);
    all = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    assert(all != INVALID_HANDLE_VALUE);
    /* By name too: the helper's console host is its child as well. */
    for (more = Process32First(all, &p); more; more = Process32Next(all, &p))
        if (p.th32ParentProcessID == helper.dwProcessId && _stricmp(p.szExeFile, name) == 0)
            program = OpenProcess(SYNCHRONIZE | PROCESS_TERMINATE, FALSE, p.th32ProcessID);
    CloseHandle(all);
    assert(program != NULL);
    assert(TerminateProcess(helper.hProcess, 1));
    ended = WaitForSingleObject(program, 5000) == WAIT_OBJECT_0;
    if (!ended)
        TerminateProcess(program, 1);
    CloseHandle(program);
    CloseHandle(helper.hThread);
    CloseHandle(helper.hProcess);
    assert(ended);
}

/*
 * Typing. This runs in a second process with a hidden console of its own, where
 * a thread presses the keys once the program waits for them.
 */
struct typist {
    HANDLE in;
    const wchar_t *text;
    int echo;
};

static void *
type_text(void *arg)
{
    struct typist *t = arg;
    const wchar_t *c;
    DWORD mode, n;

    /* A password prompt turns echo off, and discards what was typed before. */
    while (GetConsoleMode(t->in, &mode) && !(mode & ENABLE_ECHO_INPUT) != !t->echo)
        Sleep(10);
    Sleep(200);
    for (c = t->text; *c != 0; c++) {
        INPUT_RECORD key = { .EventType = KEY_EVENT };

        key.Event.KeyEvent.bKeyDown = TRUE;
        key.Event.KeyEvent.wRepeatCount = 1;
        key.Event.KeyEvent.wVirtualKeyCode = *c == L'\r' ? VK_RETURN : 0;
        key.Event.KeyEvent.uChar.UnicodeChar = *c;
        WriteConsoleInputW(t->in, &key, 1, &n);
        key.Event.KeyEvent.bKeyDown = FALSE;
        WriteConsoleInputW(t->in, &key, 1, &n);
    }
    return NULL;
}

static int
on_screen(HANDLE out, const wchar_t *text)
{
    wchar_t screen[2000 + 1];
    DWORD n = 0;
    COORD start = { 0, 0 };

    assert(ReadConsoleOutputCharacterW(out, screen, 2000, start, &n));
    screen[n] = 0;
    return wcsstr(screen, text) != NULL;
}

#define LONG_LINE 700               /* more than getline() reads at once */
#define CONSOLE_CUT 510             /* see type_line() */
#define TYPING_CUT 19               /* typing() passed, but a line was cut */

/*
 * Type a line of count characters, the one at index other not ASCII, and read it
 * with getline(). Returns 0 if all of it arrived, and 1 if the console cut it to
 * its first 510 characters: a console host from before Microsoft rewrote its
 * line input takes no more for a read of 512. Returns -1 for anything else.
 */
static int
type_line(HANDLE in, FILE *f, int count, int other)
{
    wchar_t keys[LONG_LINE + 2];
    struct typist t = { in, keys, 1 };
    char want[LONG_LINE + 4], *line = NULL;
    size_t size = 0, len = 0, cut = 0;
    ssize_t got;
    pthread_t thread;
    int i, result = -1;

    assert(count <= LONG_LINE);
    for (i = 0; i < count; i++) {
        if (i == CONSOLE_CUT)
            cut = len;
        keys[i] = i == other ? L'\x03a9' : L'a' + i % 26;
        if (i == other) {
            want[len++] = '\xce';
            want[len++] = '\xa9';
        } else
            want[len++] = (char) keys[i];
    }
    keys[count] = L'\r';
    keys[count + 1] = 0;
    pthread_create(&thread, NULL, type_text, &t);
    got = getline(&line, &size, f);
    pthread_join(thread, NULL);
    if (got >= 2 && size > (size_t) got && strcmp(line + got - 2, "\r\n") == 0) {
        if ((size_t) got == len + 2 && memcmp(line, want, len) == 0)
            result = 0;
        else if (cut > 0 && (size_t) got == cut + 2 && memcmp(line, want, cut) == 0)
            result = 1;
    }
    free(line);
    return result;
}

static int
typing(void)
{
    HANDLE in = CreateFileA("CONIN$", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    HANDLE out = CreateFileA("CONOUT$", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    struct typist shown = { in, L"seen\x03a9\r", 1 }, hidden = { in, L"p\x00e4\x00df \x03a9!\r", 0 };
    char *line = NULL;
    size_t size = 0;
    int longest;
    pthread_t t;
    DWORD mode;
    FILE *f;

    if (in == INVALID_HANDLE_VALUE || out == INVALID_HANDLE_VALUE)
        return 10;
    iperf_win32_utf8_console();         /* as main() of iperf3 does */
    f = _fdopen(_open_osfhandle((intptr_t) in, 0), "r");
    freopen("CONOUT$", "w", stdout);

    /* What the screen shows can be read back, so that the next check counts. */
    pthread_create(&t, NULL, type_text, &shown);
    if (getline(&line, &size, f) < 5 || strncmp(line, "seen\xce\xa9", 6) != 0)
        return 11;
    pthread_join(t, NULL);
    if (!on_screen(out, L"seen\x03a9"))
        return 12;
#if defined(HAVE_SSL)
    pthread_create(&t, NULL, type_text, &hidden);
    if (iperf_getpass(&line, &size, f) < 0 || strcmp(line, "p\xc3\xa4\xc3\x9f \xce\xa9!") != 0)
        return 13;
    pthread_join(t, NULL);
    if (!on_screen(out, L"Password:"))
        return 14;
    if (on_screen(out, L"\x00e4") || on_screen(out, L"\x03a9!"))
        return 15;
    if (!GetConsoleMode(in, &mode) || !(mode & ENABLE_ECHO_INPUT))
        return 16;
#else
    (void) hidden; (void) mode;
#endif
    /* A line longer than the 128 bytes getline() starts with, then one longer
     * than the 512 characters it reads at once. Last, because they may scroll
     * the screen. */
    if (type_line(in, f, 300, 200) != 0)
        return 17;
    longest = type_line(in, f, LONG_LINE, 600);
    if (longest < 0)
        return 18;
    return longest == 0 ? 0 : TYPING_CUT;
}

static void
test_typing(void)
{
    STARTUPINFOA si = { .cb = sizeof(si) };
    PROCESS_INFORMATION pi;
    char command[MAX_PATH + 16] = "\"";
    DWORD code = 99;

    GetModuleFileNameA(NULL, command + 1, MAX_PATH);
    strcat(command, "\" typing");
    assert(CreateProcessA(NULL, command, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi));
    if (WaitForSingleObject(pi.hProcess, 30000) != WAIT_OBJECT_0)
        TerminateProcess(pi.hProcess, 98);
    WaitForSingleObject(pi.hProcess, 5000);
    GetExitCodeProcess(pi.hProcess, &code);
    if (code == TYPING_CUT) {
        printf("SKIP, this console cuts a typed line at 510 characters, so a second read was not tested: ");
        return;
    }
    if (code != 0)
        fprintf(stderr, "typing: failed at check %lu\n", code);
    assert(code == 0);
}

static void
exit_on_signal(int sig)
{
    printf("signal %d\n", sig);
    exit(sig == SIGINT ? 0 : 1);
}

/* A stop that takes a while, as one that tells its peer and prints a report. */
static void
exit_slowly_on_signal(int sig)
{
    Sleep(1000);
    exit_on_signal(sig);
}

/* When the thread that Windows makes for a console event first ran here. */
static volatile ULONGLONG event_tick;

/* Windows calls the handler that was added last first. This one only looks at
 * the clock and leaves the event to the handler of iperf3. */
static volatile LONG events;

static BOOL WINAPI
note_event(DWORD type)
{
    LONG n = InterlockedIncrement(&events);
    char line[80];
    DWORD done;

    if (event_tick == 0)
        event_tick = GetTickCount64();
    if (n > 1) {                        /* one was sent: say so at once, the program is ending */
        snprintf(line, sizeof(line), "signal: event %ld of type %lu came at tick %llu\n",
                 (long) n, (unsigned long) type, (unsigned long long) GetTickCount64());
        WriteFile(GetStdHandle(STD_ERROR_HANDLE), line, (DWORD) strlen(line), &done, NULL);
    }
    return FALSE;
}

/* As exit_on_signal, and says when the event came and when the main thread saw
 * it. With the ticks that t_win32_break prints, a slow stop shows which of its
 * three steps was slow: the event's thread, the main thread, or the exit. */
static void
exit_on_signal_with_ticks(int sig)
{
    printf("signal %d: the event's thread ran at tick %llu, the main thread saw it at tick %llu, events: %ld\n",
           sig, (unsigned long long) event_tick, (unsigned long long) GetTickCount64(), (long) events);
    exit(sig == SIGINT ? 0 : 1);
}

/* For contrib/windows/test.ps1: block in recv as a UDP client does, until the
 * console event that t_win32_break sends. */
static int
wait_in_recv(void)
{
    struct timeval tv = {30, 0};
    int p[2];
    char buf[4];

    udp_pair(p);
    iperf_win32_catch_sigend(exit_on_signal_with_ticks);
    assert(SetConsoleCtrlHandler(note_event, TRUE));
    assert(iperf_win32_setsockopt(p[0], SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) == 0);
    fprintf(stderr, "waiting in recv\n");
    iperf_win32_recv(p[0], buf, sizeof(buf), 0);
    return 2;
}

/* For contrib/windows/test.ps1: a -D server that never says it is ready, so that
 * the first process still waits when t_win32_break sends its event. The first
 * process prints what this one wrote. */
static int
daemon_never_ready(void)
{
    if (daemon(1, 0) != 0)
        return 2;
    fprintf(stderr, "background process %d\n", _getpid());
    Sleep(30000);
    return 0;
}

/* For contrib/windows/test.ps1: what Windows sends a program when the user's
 * session ends, sent to the hidden window of this -D server and to no other. */
static DWORD session_of;
static int sessions_ended;

static BOOL CALLBACK
end_session(HWND window, LPARAM unused)
{
    wchar_t name[16];
    DWORD pid = 0;

    (void) unused;
    GetWindowThreadProcessId(window, &pid);
    if (pid == session_of && GetClassNameW(window, name, 16) > 0 && wcscmp(name, L"iperf3") == 0 &&
        SendNotifyMessageW(window, WM_ENDSESSION, TRUE, 0))
        sessions_ended++;
    return TRUE;
}

static int
end_session_of(const char *pid)
{
    session_of = strtoul(pid, NULL, 10);
    EnumWindows(end_session, 0);
    if (sessions_ended != 1)
        fprintf(stderr, "end-session: %d windows of process %lu\n", sessions_ended, session_of);
    return sessions_ended != 1;
}

/*
 * Console text. A second process makes a hidden console of its own, sets an old
 * code page in it, and runs programs there, so that no console of the person who
 * runs the tests is changed.
 */
#define SAID L"Z\x00fcrich-\x03a9"
#define SAID_UTF8 "Z\xc3\xbcrich-\xce\xa9"
#define OLD_CODE_PAGE 850

/* The program in the console: it prints, and then ends as `how` says. */
static int
say(const char *how)
{
    int i;

    if (strcmp(how, "library") == 0) {  /* a program that only uses libiperf */
        struct iperf_test *test = iperf_new_test();

        if (test == NULL)
            return 2;
        iperf_free_test(test);
        if (GetConsoleOutputCP() != OLD_CODE_PAGE)
            return 3;
        iperf_win32_restore_console();  /* nothing to put back */
        return GetConsoleOutputCP() == OLD_CODE_PAGE ? 0 : 5;
    }
    iperf_win32_utf8_console();         /* as main() of iperf3 does */
    if (strcmp(how, "stale") == 0) {    /* -D in a shell that has the variable of -D set */
        SetEnvironmentVariableW(L"IPERF3_WIN32_DAEMON", L"1");
        daemon(1, 0);                   /* it ends the program */
        return 2;
    }
    if (strcmp(how, "daemon") == 0) {   /* -D: the first process ends in daemon() */
        DWORD page = GetConsoleOutputCP();     /* 0 without a console */

        if (page != 0 && page != CP_UTF8)
            return 4;
        if (daemon(1, 0) != 0)
            return 2;
        iperf_win32_daemon_ready();
        return 0;
    }
    if (strcmp(how, "catch") == 0 || strcmp(how, "stuck") == 0)
        iperf_win32_catch_sigend(exit_on_signal);
    if (strcmp(how, "slow") == 0)
        iperf_win32_catch_sigend(exit_slowly_on_signal);
    if (strcmp(how, "ask") == 0) {      /* as iperf_getpass() while a password is typed */
        struct termios hidden;

        if (tcgetattr(_fileno(stdin), &hidden) != 0)
            return 6;
        hidden.c_lflag &= ~ECHO;
        if (tcsetattr(_fileno(stdin), TCSAFLUSH, &hidden) != 0)
            return 7;
    }
    printf("say %s " SAID_UTF8 " %u %u\n", how, GetConsoleOutputCP(), GetConsoleCP());
    fflush(stdout);
    if (strcmp(how, "exit") == 0)
        return 0;
    if (strcmp(how, "error") == 0)
        iperf_errexit(NULL, "error " SAID_UTF8);
    if (strcmp(how, "close") == 0) {    /* the console's window is closed */
        iperf_win32_on_console_event(CTRL_CLOSE_EVENT);
        _exit(0);                       /* as Windows ends it: no atexit() */
    }
    for (i = 0; i < 1000; i++) {        /* not for ever, if no Ctrl+Break comes */
        Sleep(20);
        /* "stuck" never looks, and "plain" and "ask" do not catch. */
        if (strcmp(how, "catch") == 0 || strcmp(how, "slow") == 0)
            iperf_win32_check_signal();
    }
    return 2;
}

static HANDLE
open_console(const char *name)
{
    SECURITY_ATTRIBUTES inherit = { .nLength = sizeof(inherit), .bInheritHandle = TRUE };

    return CreateFileA(name, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit, OPEN_EXISTING, 0, NULL);
}

static HANDLE
start_say(const char *how, HANDLE out, HANDLE err, DWORD *pid)
{
    STARTUPINFOA si = { .cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES };
    PROCESS_INFORMATION pi;
    char command[MAX_PATH + 32] = "\"";

    GetModuleFileNameA(NULL, command + 1, MAX_PATH);
    strcat(command, "\" say ");
    strcat(command, how);
    si.hStdInput = open_console("CONIN$");
    si.hStdOutput = out;
    si.hStdError = err;
    /* A group of its own, so that Ctrl+Break reaches only this program. */
    if (!CreateProcessA(NULL, command, NULL, NULL, TRUE, CREATE_NEW_PROCESS_GROUP, NULL, NULL, &si, &pi))
        exit(20);
    CloseHandle(pi.hThread);
    CloseHandle(si.hStdInput);
    *pid = pi.dwProcessId;
    return pi.hProcess;
}

static DWORD
end_of(HANDLE process)
{
    DWORD code = 99;

    if (WaitForSingleObject(process, 10000) != WAIT_OBJECT_0)
        TerminateProcess(process, 98);
    WaitForSingleObject(process, 5000);
    GetExitCodeProcess(process, &code);
    CloseHandle(process);
    return code;
}

static void
clear_screen(HANDLE out)
{
    COORD start = { 0, 0 };
    DWORD n;

    FillConsoleOutputCharacterW(out, L' ', 4000, start, &n);
    SetConsoleCursorPosition(out, start);
}

/* Wait until the program has printed its line, in the new code page or not. */
static void
wait_for_say(HANDLE out, const char *how)
{
    wchar_t tag[32];
    char screen[1024];
    wchar_t wide[200 + 1];
    COORD start = { 0, 0 };
    DWORD n = 0;
    int i;

    swprintf(tag, 32, L"say %hs ", how);
    for (i = 0; i < 500 && !on_screen(out, tag); i++)
        Sleep(10);
    Sleep(50);                          /* the rest of the line */
    swprintf(tag, 32, L"say %hs " SAID L" %u %u", how, CP_UTF8, OLD_CODE_PAGE);
    if (!on_screen(out, tag)) {
        ReadConsoleOutputCharacterW(out, wide, 200, start, &n);
        wide[n] = 0;
        WideCharToMultiByte(CP_UTF8, 0, wide, -1, screen, sizeof(screen), NULL, NULL);
        fprintf(stderr, "console: the screen shows: %s\n", screen);
        exit(21);
    }
}

static void
expect_old_code_page(const char *how)
{
    if (GetConsoleOutputCP() != OLD_CODE_PAGE || GetConsoleCP() != OLD_CODE_PAGE) {
        fprintf(stderr, "console: after %s the code pages are %u and %u\n",
                how, GetConsoleOutputCP(), GetConsoleCP());
        exit(22);
    }
}

static void
console_utf8(HANDLE out)
{
    static const struct {
        const char *how;
        int breaks;
        DWORD code;
    } ends[] = {
        { "exit", 0, 0 },
        { "library", 0, 0 },
        { "daemon", 0, 0 },
        { "stale", 0, 1 },
        { "error", 0, 1 },
        { "close", 0, 0 },
        { "catch", 1, 0 },                              /* the first Ctrl+C */
        { "slow", 2, 0 },                               /* a second one during the stop */
        { "stuck", 2, (DWORD) STATUS_CONTROL_C_EXIT },  /* and one that no stop follows */
        { "plain", 1, (DWORD) STATUS_CONTROL_C_EXIT },  /* one while nothing catches it */
    };
    HANDLE process, other;
    DWORD pid, other_pid, code;
    ULONGLONG first, sent;
    int i, n;

    for (i = 0; i < (int) (sizeof(ends) / sizeof(ends[0])); i++) {
        clear_screen(out);
        process = start_say(ends[i].how, out, out, &pid);
        if (strcmp(ends[i].how, "library") != 0 && strcmp(ends[i].how, "daemon") != 0 &&
            strcmp(ends[i].how, "stale") != 0)
            wait_for_say(out, ends[i].how);
        first = GetTickCount64();
        for (n = 0; n < ends[i].breaks; n++) {
            GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid);
            Sleep(200);
        }
        sent = GetTickCount64();
        if ((code = end_of(process)) != ends[i].code) {
            fprintf(stderr, "console: %s ended with %lu\n", ends[i].how, code);
            exit(23);
        }
        /* The second Ctrl+C ends a program that goes on, but not at once: 2 s
         * after the first. And a stop that takes 1 s, of which 0.4 s were over
         * when both were sent, is not kept until then. */
        if ((strcmp(ends[i].how, "stuck") == 0 && GetTickCount64() - first < 1800) ||
            (strcmp(ends[i].how, "slow") == 0 && GetTickCount64() - sent >= 1400)) {
            fprintf(stderr, "console: %s ended %llu ms after the first Ctrl+Break, %llu ms after the last\n",
                    ends[i].how, GetTickCount64() - first, GetTickCount64() - sent);
            exit(35);
        }
        if (strcmp(ends[i].how, "error") == 0 && !on_screen(out, L"iperf3: error " SAID))
            exit(24);
        expect_old_code_page(ends[i].how);
    }

    /* Two programs in one console. The second finds UTF-8 there, and must not
     * put that back after the first has restored the old code page. */
    clear_screen(out);
    process = start_say("catch", out, out, &pid);
    wait_for_say(out, "catch");
    clear_screen(out);
    other = start_say("catch", out, out, &other_pid);
    wait_for_say(out, "catch");
    GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid);
    end_of(process);
    expect_old_code_page("the first of two");
    GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, other_pid);
    end_of(other);
    expect_old_code_page("the second of two");
}

/*
 * A password prompt turns the console's echo off, and the console keeps that
 * after the program. A program that Ctrl+Break ends at the prompt, where iperf3
 * does not catch it yet, must turn echo on again: in a console that it changed
 * to UTF-8, and in one that had UTF-8 already, where it has nothing else to put
 * back.
 */
static void
console_password(HANDLE out)
{
    HANDLE in = open_console("CONIN$"), process;
    DWORD pid, mode, code;
    int utf8;

    if (in == INVALID_HANDLE_VALUE || !GetConsoleMode(in, &mode) || !(mode & ENABLE_ECHO_INPUT))
        exit(30);
    for (utf8 = 0; utf8 < 2; utf8++) {
        if (utf8 && !SetConsoleOutputCP(CP_UTF8))
            exit(31);
        clear_screen(out);
        process = start_say("ask", out, out, &pid);
        wait_for_say(out, "ask");
        if (!GetConsoleMode(in, &mode) || (mode & ENABLE_ECHO_INPUT))
            exit(32);                   /* echo is still on: nothing to test */
        GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pid);
        if ((code = end_of(process)) != (DWORD) STATUS_CONTROL_C_EXIT) {
            fprintf(stderr, "console: ask ended with %lu\n", code);
            exit(33);
        }
        if (!GetConsoleMode(in, &mode) || !(mode & ENABLE_ECHO_INPUT)) {
            fprintf(stderr, "console: echo stayed off after a prompt, in a console %s UTF-8\n",
                    utf8 ? "that had" : "without");
            exit(34);
        }
    }
    SetConsoleOutputCP(OLD_CODE_PAGE);
    CloseHandle(in);
}

/* What a program in this console printed to a file. */
static void
say_to_file(HANDLE err_console, unsigned during)
{
    SECURITY_ATTRIBUTES inherit = { .nLength = sizeof(inherit), .bInheritHandle = TRUE };
    char folder[MAX_PATH], path[MAX_PATH], got[200] = "", want[100];
    HANDLE file;
    DWORD pid, n = 0;

    GetTempPathA(sizeof(folder), folder);
    GetTempFileNameA(folder, "t13", 0, path);
    file = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
                       CREATE_ALWAYS, FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (file == INVALID_HANDLE_VALUE)
        exit(25);
    if (end_of(start_say("exit", file, err_console != NULL ? err_console : file, &pid)) != 0)
        exit(26);
    SetFilePointer(file, 0, NULL, FILE_BEGIN);
    ReadFile(file, got, sizeof(got) - 1, &n, NULL);
    CloseHandle(file);
    snprintf(want, sizeof(want), "say exit " SAID_UTF8 " %u %u", during, OLD_CODE_PAGE);
    if (strncmp(got, want, strlen(want)) != 0) {
        fprintf(stderr, "console: to a file, wanted '%s', got '%s'\n", want, got);
        exit(27);
    }
}

/* Its output still goes to the console, so that needs UTF-8. */
static void
say_errors_to_file(HANDLE out)
{
    SECURITY_ATTRIBUTES inherit = { .nLength = sizeof(inherit), .bInheritHandle = TRUE };
    char folder[MAX_PATH], path[MAX_PATH];
    HANDLE file;
    DWORD pid;

    GetTempPathA(sizeof(folder), folder);
    GetTempFileNameA(folder, "t13", 0, path);
    file = CreateFileA(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &inherit,
                       CREATE_ALWAYS, FILE_ATTRIBUTE_TEMPORARY | FILE_FLAG_DELETE_ON_CLOSE, NULL);
    if (file == INVALID_HANDLE_VALUE)
        exit(28);
    clear_screen(out);
    if (end_of(start_say("exit", out, file, &pid)) != 0)
        exit(29);
    CloseHandle(file);
    wait_for_say(out, "exit");
}

static int
console_host(const char *test)
{
    HANDLE out = open_console("CONOUT$");

    if (out == INVALID_HANDLE_VALUE || !SetConsoleOutputCP(OLD_CODE_PAGE) || !SetConsoleCP(OLD_CODE_PAGE))
        return 10;
    if (strcmp(test, "utf8") == 0)
        console_utf8(out);
    else if (strcmp(test, "password") == 0)
        console_password(out);
    else {
        say_to_file(NULL, OLD_CODE_PAGE);           /* not touched at all */
        expect_old_code_page("output to a file");
        say_to_file(out, CP_UTF8);                  /* errors still go to the console */
        expect_old_code_page("errors to the console");
        say_errors_to_file(out);                    /* output still does */
        expect_old_code_page("errors to a file");
    }
    return 0;
}

static void
run_console_host(const char *test)
{
    STARTUPINFOA si = { .cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES };
    PROCESS_INFORMATION pi;
    char command[MAX_PATH + 32] = "\"";
    DWORD code;

    GetModuleFileNameA(NULL, command + 1, MAX_PATH);
    strcat(command, "\" console ");
    strcat(command, test);
    /* What fails is told to our own stderr, if that is a file or a pipe. */
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    assert(CreateProcessA(NULL, command, NULL, NULL, TRUE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi));
    CloseHandle(pi.hThread);
    if (WaitForSingleObject(pi.hProcess, 90000) != WAIT_OBJECT_0)
        TerminateProcess(pi.hProcess, 98);
    WaitForSingleObject(pi.hProcess, 5000);
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    if (code != 0)
        fprintf(stderr, "console: failed at check %lu\n", code);
    assert(code == 0);
}

static void
test_console_utf8(void)
{
    run_console_host("utf8");
}

static void
test_console_redirected(void)
{
    run_console_host("redirected");
}

static void
test_console_password(void)
{
    run_console_host("password");
}

/* Whether Windows itself keeps this TOS or traffic class on a socket. Should a
 * version refuse it, or drop it, the product goes on all the same. */
static int
tos_kept(int family, int level, int name, int tos)
{
    SOCKET s = socket(family, SOCK_DGRAM, 0);
    int got = -1, size = sizeof(got), kept;

    assert(s != INVALID_SOCKET);
    kept = setsockopt(s, level, name, (const char *) &tos, sizeof(tos)) == 0 &&
           getsockopt(s, level, name, (char *) &got, &size) == 0 && got == tos;
    closesocket(s);
    return kept;
}

/*
 * The TOS or traffic class that a datagram arrives with over loopback, sent from a
 * socket with this one set; -1 if Windows does not say.
 */
static int
tos_received(int family, int tos)
{
    struct sockaddr_storage a = {0};
    socklen_t len = family == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6);
    int level = family == AF_INET ? IPPROTO_IP : IPPROTO_IPV6;
    int server = iperf_win32_socket(family, SOCK_DGRAM, 0), client = iperf_win32_socket(family, SOCK_DGRAM, 0);
    int on = 1, got = -1;
    GUID id = WSAID_WSARECVMSG;
    LPFN_WSARECVMSG receive = NULL;
    char data[8], control[256];
    WSABUF buffer = { sizeof(data), data };
    WSAMSG message = { 0 };
    WSACMSGHDR *c;
    DWORD n = 0;
    int name = family == AF_INET ? IP_TOS : IPV6_TCLASS, set = -1, size = sizeof(set);

    assert(server >= 0 && client >= 0);
    /* What -S and --dscp ask for must reach the socket wherever Windows keeps
     * it, whatever Windows then puts on the packet. */
    assert(iperf_win32_setsockopt(client, level, name, &tos, sizeof(tos)) == 0);
    if (tos_kept(family, level, name, tos)) {
        assert(getsockopt(client, level, name, (char *) &set, &size) == 0);
        assert(set == tos);
    } else
        printf("SKIP, Windows does not keep this TOS on an IPv%d socket: ", family == AF_INET ? 4 : 6);
    a.ss_family = family;
    if (family == AF_INET)
        ((struct sockaddr_in *) &a)->sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    else
        ((struct sockaddr_in6 *) &a)->sin6_addr.s6_addr[15] = 1;
    assert(iperf_win32_bind(server, (struct sockaddr *) &a, len) == 0);
    assert(iperf_win32_getsockname(server, (struct sockaddr *) &a, &len) == 0);
    assert(WSAIoctl(server, SIO_GET_EXTENSION_FUNCTION_POINTER, &id, sizeof(id),
                    &receive, sizeof(receive), &n, NULL, NULL) == 0);
    if (setsockopt(server, level, family == AF_INET ? IP_RECVTOS : IPV6_RECVTCLASS,
                   (const char *) &on, sizeof(on)) == 0) {
        assert(iperf_win32_sendto(client, "mark", 4, 0, (struct sockaddr *) &a, len) == 4);
        assert(readable(server, 2000));
        message.lpBuffers = &buffer;
        message.dwBufferCount = 1;
        message.Control.buf = control;
        message.Control.len = sizeof(control);
        assert(receive(server, &message, &n, NULL, NULL) == 0 && n == 4);
        for (c = WSA_CMSG_FIRSTHDR(&message); c != NULL; c = WSA_CMSG_NXTHDR(&message, c))
            if (c->cmsg_level == level &&
                (c->cmsg_type == (family == AF_INET ? IP_TOS : IPV6_TCLASS) ||
                 c->cmsg_type == (family == AF_INET ? IP_RECVTOS : IPV6_RECVTCLASS)))
                got = *(INT *) WSA_CMSG_DATA(c);
    }
    iperf_win32_close(client);
    iperf_win32_close(server);
    return got;
}

static void
test_tos_warning(void)
{
    static const int values[] = { 0x10, 0xb8, 0x01, 0xc0 };
    int i;

    for (i = 0; i < 4; i++) {
        SOCKET s = socket(AF_INET, SOCK_DGRAM, 0);
        int refused;

        assert(s != INVALID_SOCKET);
        refused = setsockopt(s, IPPROTO_IP, IP_TOS, (const char *) &values[i], sizeof(values[i])) != 0;
        closesocket(s);
        assert(strcmp(iperf_win32_tos_warning(values[i]), refused ?
                      "Windows refused the requested TOS/DSCP value" :
                      "Windows may ignore the requested TOS/DSCP value") == 0);
    }
}

/* The socket must take the value wherever Windows keeps one; tos_received()
 * asserts that. What arrives is only printed, and a real network card may still
 * treat it differently. */
static void
test_tos_marks(void)
{
    static const int family[] = { AF_INET, AF_INET6 };
    int i;

    for (i = 0; i < 2; i++) {
        int got = tos_received(family[i], 0xb8);

        if (got != 0xb8)
            printf("this Windows does not mark IPv%d (got %d): ", i == 0 ? 4 : 6, got);
    }
}

int
main(int argc, char **argv)
{
    ULONGLONG started;

    if (argc > 1 && strcmp(argv[1], "wait") == 0) {
        if (argc > 2) {                 /* first say that it runs */
            HANDLE runs = OpenEventA(EVENT_MODIFY_STATE, FALSE, argv[2]);

            if (runs == NULL || !SetEvent(runs))
                return 1;
        }
        Sleep(30000);
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "console") == 0)    /* before init */
        return console_host(argv[2]);
    assert(iperf_win32_init() == 0);
    if (argc > 1 && strcmp(argv[1], "wait-in-recv") == 0)
        return wait_in_recv();
    if (argc > 1 && strcmp(argv[1], "daemon-never-ready") == 0)
        return daemon_never_ready();
    if (argc > 2 && strcmp(argv[1], "end-session") == 0)
        return end_session_of(argv[2]);
    if (argc > 2 && strcmp(argv[1], "say") == 0)
        return say(argv[2]);
    if (argc > 1 && strcmp(argv[1], "typing") == 0)
        return typing();
    if (argc > 5 && strcmp(argv[1], "gso-server") == 0)
        return gso_server(argv[2], atoi(argv[3]), atoi(argv[4]), atoi(argv[5]));
    if (argc > 3 && strcmp(argv[1], "totals-server") == 0)
        return totals_server(argv[2], argv[3]);
    if (argc > 2 && strcmp(argv[1], "silent-server") == 0)
        return silent_server(argv[2]);
    assert(iperf_win32_init() == 0);    /* safe to repeat */
    started = GetTickCount64();
    assert(CreateTimerQueueTimer(&run_timer, NULL, run_hung, NULL, RUN_LIMIT_MIN * 60 * 1000, 0,
                                 WT_EXECUTEONLYONCE));
    RUN(test_full_speed);               /* first: it looks at what init did */
    RUN(test_getline_at_end);
    RUN(test_flush_close_later);
    RUN(test_flush_close_gone);
    RUN(test_port_scope);
    RUN(test_interface);
    RUN(test_bind_to_device);
    RUN(test_bind_no_family);
    RUN(test_bind_dev_streams);
    RUN(test_bind_dev_listener);
    RUN(test_typing);
    RUN(test_console_utf8);
    RUN(test_console_redirected);
    RUN(test_console_password);
    RUN(test_console_events);
    RUN(test_send_sees_signal);
    RUN(test_break_helper_takes_its_program);
    RUN(test_errno_mapping);
    RUN(test_errno_wire);
    RUN(test_errno_round_trip);
    RUN(test_socket_failure_is_minus_one);
    RUN(test_getsockname_unbound);
    RUN(test_mss);
    RUN(test_mss_server);
    RUN(test_tos_marks);
    RUN(test_tos_warning);
    RUN(test_congestion_names);
    RUN(test_congestion_socket);
    RUN(test_congestion_unsupported);
    RUN(test_snd_timeout);
    RUN(test_strftime);
    RUN(test_tcp_port_is_exclusive);
    RUN(test_tcp_port_rebinds);
    RUN(test_udp_one_stream_with_new_listener);
    RUN(test_udp_truncation);
    RUN(test_udp_peer_gone);
    RUN(test_udp_raised_send_buffer);
    RUN(test_udp_two_streams);
    RUN(test_udp_legacy_connect);
    RUN(test_udp_repeated_connect);
    RUN(test_udp_unknown_sender);
    RUN(test_udp_send_shared);
    RUN(test_udp_dont_fragment);
    RUN(test_udp_reader_role);
    RUN(test_udp_reader_leaves);
    RUN(test_udp_icmp_report);
    RUN(test_udp_wake_up_passed_on);
    RUN(test_udp_connect_during_test);
    RUN(test_udp_shared_closed);
    RUN(test_udp_gone_client);
    RUN(test_udp_end);
    RUN(test_udp_128_streams);
    RUN(test_udp_table_full);
    RUN(test_udp_port_free);
    RUN(test_gso_splits);
    RUN(test_gso_refused);
    RUN(test_gso_path_mtu);
    RUN(test_gso_soft_failure);
    RUN(test_gso_send_error);
    RUN(test_gso_error_before_test_end);
    RUN(test_send_error_as_senders_stop);
    RUN(test_client_terminate);
    RUN(test_gso_hard_error);
    RUN(test_gso_reset);
    RUN(test_totals);
    RUN(test_idle_timeout_errno);
    RUN(test_tcp_reset_is_an_error);
    RUN(test_rcvtimeo_timeval);
    RUN(test_select_empty);
    RUN(test_select_send_error);
    RUN(test_select_closed);
    RUN(test_ms_between);
    RUN(test_select_not_early);
    RUN(test_worker_recv_stops);
    RUN(test_worker_send_stops);
    RUN(test_worker_stopped_reads_nothing);
    RUN(test_worker_send_stops_soon);
    RUN(test_worker_waits_for_data);
    RUN(test_entropy);
    RUN(test_memory);
    RUN(test_cpu_clock);
    RUN(test_worker_sleep_stops);
    RUN(test_worker_sleep_wakes);
    RUN(test_stop_senders);
    RUN(test_drain_receivers);
    RUN(test_fine_timer);
    RUN(test_short_sleeps);
    RUN(test_process_exists);
    RUN(test_pidfile_link);
    RUN(test_process_other_program);
    RUN(test_process_not_opened);
    RUN(test_process_name);
    RUN(test_process_of_system);
    RUN(test_system_names);
    RUN(test_timeout_connect);
    RUN(test_count_retransmits);
    RUN(test_read_tcpinfo);
    RUN(test_save_tcpinfo);
    printf("t_win32: the tests took %.0f s\n", (GetTickCount64() - started) / 1000.0);
    return 0;
}
