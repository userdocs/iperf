/*
 * Winsock wrappers with POSIX behaviour for native Windows builds.
 */
#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"

#include <iphlpapi.h>
#include <limits.h>
#include <process.h>
#include <stdlib.h>

/* How long a stream thread can take to notice that it should stop. */
#define WORKER_SLICE_MS 100
/* The end of a test waits for the threads that send, so theirs is shorter. */
#define SEND_SLICE_MS 10
#define CONNECT_SLICE_MS 200
#define SELECT_SLICE_MS 200
#define RECV_SLICE_MS 200
#define SEND_WAIT_SLICE_MS 200
#define STOP_SEND_LIMIT_MS 500
#define FLUSH_LIMIT_MS 500
#define FLUSH_THREADS 50

static int
fail(void)
{
    errno = iperf_win32_errno_from_wsa(WSAGetLastError());
    return -1;
}

static int
result(int r)
{
    return r == SOCKET_ERROR ? fail() : r;
}

static int
clamp(size_t len)
{
    return len > INT_MAX ? INT_MAX : (int) len;
}

static int
socket_type(int s)
{
    int type = 0, len = sizeof(type);

    getsockopt(s, SOL_SOCKET, SO_TYPE, (char *) &type, &len);
    return type;
}

/* GetTickCount64 is up to 16 ms behind, so that waits could end early. */
static long long
counter_now(void)
{
    LARGE_INTEGER now;

    QueryPerformanceCounter(&now);
    return now.QuadPart;
}

/*
 * Whole milliseconds between two values of the counter, rounded down. The two
 * are subtracted first: rounding each to a microsecond first could give one
 * microsecond too many, which let a wait end that much early.
 */
long long
iperf_win32_ms_between(long long from, long long to, long long frequency)
{
    long long ticks = to - from;

    return ticks / frequency * 1000 + ticks % frequency * 1000 / frequency;
}

/* Whole milliseconds that have passed, so that no wait ends early. */
static long long
ms_since(long long start)
{
    LARGE_INTEGER frequency;

    QueryPerformanceFrequency(&frequency);
    return iperf_win32_ms_between(start, counter_now(), frequency.QuadPart);
}

/* Round up, so that a short wait never becomes none. */
static DWORD
timeval_to_ms(const struct timeval *tv)
{
    return (DWORD) (tv->tv_sec * 1000 + (tv->tv_usec + 999) / 1000);
}

int
iperf_win32_init(void)
{
    static int started;
    WSADATA data;
    int err;

    if (started)
        return 0;
    if ((err = WSAStartup(MAKEWORD(2, 2), &data)) != 0) {
        errno = iperf_win32_errno_from_wsa(err);
        return -1;
    }
    iperf_win32_full_speed();
    started = 1;
    return 0;
}

int
iperf_win32_socket(int domain, int type, int protocol)
{
    SOCKET s = socket(domain, type, protocol);

    return s == INVALID_SOCKET ? fail() : (int) s;
}

/* Fetch a list of listening TCP sockets, to be freed by the caller. */
static void *
listener_table(int family)
{
    void *table = NULL;
    DWORD size = 16384, err;
    int tries;

    /* The list can grow between two calls. */
    for (tries = 0; tries < 5; tries++) {
        free(table);
        if ((table = malloc(size)) == NULL)
            return NULL;
        err = GetExtendedTcpTable(table, &size, FALSE, family, TCP_TABLE_OWNER_PID_LISTENER, 0);
        if (err == NO_ERROR)
            return table;
        if (err != ERROR_INSUFFICIENT_BUFFER)
            break;
        size += 4096;
    }
    free(table);
    return NULL;
}

/*
 * Is something already listening on this address and port, or on one that
 * includes it? Windows allows a second listener if the form of its address
 * differs, such as 127.0.0.1 after a wildcard, and then only one of the two gets
 * connections. SO_EXCLUSIVEADDRUSE does not catch every such case.
 *
 * A socket that serves both families is in both lists. If a list cannot be read,
 * leave the decision to bind().
 */
static int
tcp_port_in_use(int s, const struct sockaddr *addr)
{
    static const struct in6_addr any6 = IN6ADDR_ANY_INIT;
    const struct sockaddr_in *a4 = (const struct sockaddr_in *) addr;
    const struct sockaddr_in6 *a6 = (const struct sockaddr_in6 *) addr;
    int both = 0, used = 0, len = sizeof(int), v6only = 1;
    DWORD i;

    if (addr->sa_family == AF_INET6 && memcmp(&a6->sin6_addr, &any6, sizeof(any6)) == 0 &&
        getsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *) &v6only, &len) == 0)
        both = !v6only;

    if (addr->sa_family == AF_INET || both) {
        DWORD want = both ? INADDR_ANY : a4->sin_addr.s_addr;
        MIB_TCPTABLE_OWNER_PID *t = listener_table(AF_INET);

        for (i = 0; t != NULL && i < t->dwNumEntries; i++)
            if ((u_short) t->table[i].dwLocalPort == SS_PORT(addr) &&
                (want == INADDR_ANY || t->table[i].dwLocalAddr == INADDR_ANY ||
                 t->table[i].dwLocalAddr == want))
                used = 1;
        free(t);
    }
    if (addr->sa_family == AF_INET6) {
        MIB_TCP6TABLE_OWNER_PID *t = listener_table(AF_INET6);

        for (i = 0; t != NULL && i < t->dwNumEntries; i++)
            if ((u_short) t->table[i].dwLocalPort == SS_PORT(addr) &&
                (memcmp(&a6->sin6_addr, &any6, sizeof(any6)) == 0 ||
                 memcmp(t->table[i].ucLocalAddr, &any6, sizeof(any6)) == 0 ||
                 (memcmp(t->table[i].ucLocalAddr, &a6->sin6_addr, sizeof(any6)) == 0 &&
                  t->table[i].dwLocalScopeId == a6->sin6_scope_id)))
                used = 1;
        free(t);
    }
    return used;
}

int
iperf_win32_bind(int s, const struct sockaddr *addr, socklen_t len)
{
    if (SS_PORT(addr) != 0 && socket_type(s) == SOCK_STREAM && tcp_port_in_use(s, addr)) {
        errno = EADDRINUSE;
        return -1;
    }
    return result(bind(s, addr, len));
}

int
iperf_win32_listen(int s, int backlog)
{
    return result(listen(s, backlog));
}

int
iperf_win32_accept(int s, struct sockaddr *addr, socklen_t *len)
{
    SOCKET a = accept(s, addr, len);

    return a == INVALID_SOCKET ? fail() : (int) a;
}

int
iperf_win32_connect(int s, const struct sockaddr *addr, socklen_t len)
{
    if (connect(s, addr, len) == 0)
        return 0;
    if (WSAGetLastError() == WSAEWOULDBLOCK) {
        errno = EINPROGRESS;
        return -1;
    }
    return fail();
}

int
iperf_win32_shutdown(int s, int how)
{
    return result(shutdown(s, how));
}

int
iperf_win32_close(int s)
{
    iperf_win32_udp_closed(s);
    return result(closesocket(s));
}

/* SO_RCVTIMEO in milliseconds; 0: none. */
static DWORD
receive_limit(int s)
{
    DWORD limit = 0;
    int len = sizeof(limit);

    getsockopt(s, SOL_SOCKET, SO_RCVTIMEO, (char *) &limit, &len);
    return limit;
}

/*
 * A send or receive failed. Return 0 to try it again, or -1 with errno set.
 * On a stream thread, "would block" means wait here until the socket is ready
 * or the thread is told to stop.
 */
static int
retry_or_fail(int s, short event)
{
    int err = WSAGetLastError();
    WSAPOLLFD pfd;

    /* At the end of a test the server closes the socket while its stream thread
     * may be using it. Report that as being stopped, not as an error, or iperf3
     * throws away the part of a block that it has already received. */
    if (iperf_win32_worker_stopped()) {
        errno = EINTR;
        return -1;
    }
    if (err == WSAEWOULDBLOCK) {
        if (!iperf_win32_worker_begun()) {
            errno = EWOULDBLOCK;
            return -1;
        }
        pfd.fd = s;
        pfd.events = event;
        WSAPoll(&pfd, 1, event == POLLWRNORM ? SEND_SLICE_MS : WORKER_SLICE_MS);
        /* Stopped meanwhile: the socket may be closed by now, and Windows may
         * have given its number to a new one, which is not this thread's to use. */
        if (iperf_win32_worker_stopped()) {
            errno = EINTR;
            return -1;
        }
        return 0;                       /* the caller tries again, and sees any error */
    }
    if (iperf_win32_udp_icmp_error(err) && socket_type(s) == SOCK_DGRAM) {
        /* Time to live expired, which Linux does not report: go on. */
        if (err == WSAENETRESET)
            return 0;
        /* What Linux reports when the peer of a connected UDP socket has gone. */
        errno = ECONNREFUSED;
        return -1;
    }
    /* A receive ran into its limit: "try again", as on POSIX. Without a limit
     * it is the connection that has timed out. Winsock reports both as
     * WSAETIMEDOUT, so on a socket with SO_RCVTIMEO set a connection that itself
     * timed out reads as EAGAIN too. iperf3 sets the limit only on the client's
     * UDP socket. Here it was Winsock that kept the limit, which leaves the
     * socket in an undefined state: a program that uses libiperf without the
     * Ctrl+C handler should close it, not read on. iperf3.exe has the handler,
     * so wait_for_data() keeps the limit there. */
    if (err == WSAETIMEDOUT && event == POLLRDNORM && receive_limit(s) != 0) {
        errno = EAGAIN;
        return -1;
    }
    errno = iperf_win32_errno_from_wsa(err);
    return -1;
}

/*
 * On the thread that handles Ctrl+C, wait in slices until the socket takes data,
 * so that it can. That thread's sockets are in blocking mode, and a control
 * connection whose peer no longer reads would keep a send for good, with Ctrl+C
 * and the closing of a -D server unseen. Windows takes a send whole while less
 * than the send buffer's size waits to go out, which is also when it calls the
 * socket writable, so the send that follows does not wait.
 *
 * The handler itself tells the peer that the test has ended, on the connection
 * that may be the full one, and no further Ctrl+C is looked at meanwhile. So in
 * the handler the wait has a limit: -1 with EAGAIN, which Nwrite() takes as
 * nothing sent, and the stop goes on to its report.
 */
static int
wait_to_send(int s)
{
    WSAPOLLFD pfd = { .fd = s, .events = POLLWRNORM };
    struct sockaddr_storage peer;
    long long start;
    int len = sizeof(peer);

    /* A socket that is not connected never becomes writable: send says so, and a
     * UDP socket that sends to an address takes it at once. */
    if (!iperf_win32_catches_signals() || getpeername(s, (struct sockaddr *) &peer, &len) != 0)
        return 0;
    start = counter_now();
    for (;;) {
        iperf_win32_check_signal();
        if (WSAPoll(&pfd, 1, SEND_WAIT_SLICE_MS) != 0)
            return 0;                   /* send will tell what happened */
        if (iperf_win32_handles_signal() && ms_since(start) >= STOP_SEND_LIMIT_MS) {
            errno = EAGAIN;
            return -1;
        }
    }
}

ssize_t
iperf_win32_send(int s, const void *buf, size_t len, int flags)
{
    const struct sockaddr *to;
    socklen_t tolen;
    int r;

    /* A UDP stream of a server may send through the shared socket. */
    if ((to = iperf_win32_udp_destination(&s, &tolen)) != NULL)
        return iperf_win32_sendto(s, buf, len, flags, to, tolen);
    if (wait_to_send(s) < 0)
        return -1;
    while ((r = send(s, buf, clamp(len), flags)) == SOCKET_ERROR)
        if (retry_or_fail(s, POLLWRNORM) < 0)
            return -1;
    return r;
}

ssize_t
iperf_win32_sendto(int s, const void *buf, size_t len, int flags,
                   const struct sockaddr *to, socklen_t tolen)
{
    int r;

    if (wait_to_send(s) < 0)
        return -1;
    while ((r = sendto(s, buf, clamp(len), flags, to, tolen)) == SOCKET_ERROR)
        if (retry_or_fail(s, POLLWRNORM) < 0)
            return -1;
    return r;
}

/*
 * On the thread that handles Ctrl+C, wait for data in slices so that it can.
 * This also keeps to SO_RCVTIMEO, after which Winsock would leave the socket in
 * an undefined state. Returns -1 with errno set if the time is up.
 */
static int
wait_for_data(int s)
{
    long long start = counter_now();
    DWORD limit = receive_limit(s), slice = RECV_SLICE_MS;
    WSAPOLLFD pfd = { .fd = s, .events = POLLRDNORM };

    for (;;) {
        iperf_win32_check_signal();
        if (limit != 0) {
            long long waited = ms_since(start);

            if (waited >= limit) {
                errno = EAGAIN;
                return -1;
            }
            slice = limit - waited < RECV_SLICE_MS ? (DWORD) (limit - waited) : RECV_SLICE_MS;
        }
        if (WSAPoll(&pfd, 1, slice) != 0)
            return 0;                   /* recv will tell what happened */
    }
}

ssize_t
iperf_win32_recvfrom(int s, void *buf, size_t len, int flags,
                     struct sockaddr *from, socklen_t *fromlen)
{
    int r;

    for (;;) {                          /* each try may have to wait again */
        if (iperf_win32_catches_signals() && wait_for_data(s) < 0)
            return -1;
        if ((r = recvfrom(s, buf, clamp(len), flags, from, fromlen)) != SOCKET_ERROR)
            return r;
        /* The datagram was longer than the buffer, which is now full. */
        if (WSAGetLastError() == WSAEMSGSIZE)
            return clamp(len);
        if (retry_or_fail(s, POLLRDNORM) < 0)
            return -1;
    }
}

ssize_t
iperf_win32_recv(int s, void *buf, size_t len, int flags)
{
    return iperf_win32_recvfrom(s, buf, len, flags, NULL, NULL);
}

ssize_t
iperf_win32_write(int s, const void *buf, size_t len)
{
    return iperf_win32_send(s, buf, len, 0);
}

ssize_t
iperf_win32_read(int s, void *buf, size_t len)
{
    return iperf_win32_recv(s, buf, len, 0);
}

/* The note that ends the next select() of this thread early; NULL: none. */
static __thread volatile long *select_note;

void
iperf_win32_note_send_error(volatile long *note, int err)
{
    InterlockedCompareExchange(note, err, 0);
}

int
iperf_win32_send_error(volatile long *note)
{
    return (int) InterlockedCompareExchange(note, 0, 0);
}

void
iperf_win32_select_also_ends(volatile long *note)
{
    select_note = note;
}

/* Wait in slices, so that Ctrl+C and a send error are noticed soon. */
int
iperf_win32_select(int nfds, fd_set *readfds, fd_set *writefds,
                   fd_set *exceptfds, struct timeval *timeout)
{
    long long start = counter_now();
    long long left = timeout == NULL ? 0 : timeval_to_ms(timeout);
    volatile long *note = select_note;
    fd_set r, w, e;
    int n, nothing;

    (void) nfds;                        /* Winsock does not need it */
    select_note = NULL;                 /* for this call only */
    nothing = (readfds == NULL || readfds->fd_count == 0) &&
              (writefds == NULL || writefds->fd_count == 0) &&
              (exceptfds == NULL || exceptfds->fd_count == 0);
    for (;;) {
        DWORD ms = timeout != NULL && left < SELECT_SLICE_MS ? (DWORD) left : SELECT_SLICE_MS;
        struct timeval slice = { 0, (long) ms * 1000 };

        iperf_win32_check_signal();
        if (nothing) {
            /* Winsock rejects this, but POSIX uses it to sleep. */
            Sleep(ms);
            n = 0;
        } else {
            if (readfds != NULL)
                r = *readfds;
            if (writefds != NULL)
                w = *writefds;
            if (exceptfds != NULL)
                e = *exceptfds;
            n = select(0, readfds != NULL ? &r : NULL, writefds != NULL ? &w : NULL,
                       exceptfds != NULL ? &e : NULL, &slice);
            if (n == SOCKET_ERROR)
                return fail();
        }
        if (timeout != NULL)
            left = timeval_to_ms(timeout) - ms_since(start);
        if (n > 0 || (timeout != NULL && left <= 0) ||
            (note != NULL && iperf_win32_send_error(note) != 0))
            break;
    }
    if (!nothing) {
        if (readfds != NULL)
            *readfds = r;
        if (writefds != NULL)
            *writefds = w;
        if (exceptfds != NULL)
            *exceptfds = e;
    }
    iperf_win32_check_signal();
    return n;
}

int
iperf_win32_getsockopt(int s, int level, int name, void *value, socklen_t *len)
{
    if (level == IPPROTO_TCP && name == TCP_CONGESTION)
        return iperf_win32_get_congestion(s, value, len);
    return result(getsockopt(s, level, name, value, len));
}

/*
 * Limit the segments of a TCP socket, and of those it accepts. Windows cannot set
 * TCP_MAXSEG, but it can limit the size of a packet with its headers. IPv6
 * needs at least 1280 bytes for that.
 */
static int
set_mss(int s, int mss)
{
    WSAPROTOCOL_INFOW info;
    int len = sizeof(info), v6only = 1, both = 0, r4 = -1, r6 = -1;
    DWORD mtu4 = mss + 40, mtu6 = mss + 60;

    if (getsockopt(s, SOL_SOCKET, SO_PROTOCOL_INFOW, (char *) &info, &len) == SOCKET_ERROR)
        return fail();
    if (info.iAddressFamily == AF_INET6) {
        /* iperf3 allows IPv4 on the socket later, but the limit for IPv4 can
         * only be set while it is allowed. A socket that is bound is final. */
        len = sizeof(v6only);
        getsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *) &v6only, &len);
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *) &both, sizeof(both));
        r4 = setsockopt(s, IPPROTO_IP, IP_USER_MTU, (char *) &mtu4, sizeof(mtu4));
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *) &v6only, sizeof(v6only));
        r6 = setsockopt(s, IPPROTO_IPV6, IPV6_USER_MTU, (char *) &mtu6, sizeof(mtu6));
    } else
        r4 = setsockopt(s, IPPROTO_IP, IP_USER_MTU, (char *) &mtu4, sizeof(mtu4));
    /* A socket for both families does not know yet which one it will serve. */
    return r4 == 0 || r6 == 0 ? 0 : fail();
}

/*
 * Would a limit of mss bytes be lost on the connection of socket s? A listener
 * for both families takes one below the IPv6 minimum, for its IPv4 callers
 * (set_mss), and then sends whole segments over IPv6 without a word. A server
 * asks this of its control connection: its peer is the family of the test, and
 * on a socket for both an IPv4 peer has an IPv4-mapped address.
 */
int
iperf_win32_mss_too_small(int s, int mss)
{
    struct sockaddr_storage peer;
    int len = sizeof(peer);

    if (mss <= 0 || mss >= 1220)
        return 0;
    if (getpeername(s, (struct sockaddr *) &peer, &len) != 0 || peer.ss_family != AF_INET6)
        return 0;
    return !IN6_IS_ADDR_V4MAPPED(&((struct sockaddr_in6 *) &peer)->sin6_addr);
}

/* The warning for -S and --dscp. Windows refuses values with ECN bits, and cs6
 * and cs7 without administrator rights. */
const char *
iperf_win32_tos_warning(int tos)
{
    SOCKET s = socket(AF_INET, SOCK_DGRAM, 0);
    int refused = 0;

    if (s != INVALID_SOCKET) {
        refused = setsockopt(s, IPPROTO_IP, IP_TOS, (const char *) &tos, sizeof(tos)) == SOCKET_ERROR;
        closesocket(s);
    }
    return refused ? "Windows refused the requested TOS/DSCP value"
                   : "Windows may ignore the requested TOS/DSCP value";
}

int
iperf_win32_setsockopt(int s, int level, int name, const void *value, socklen_t len)
{
    if (level == IPPROTO_TCP && name == TCP_MAXSEG)
        return set_mss(s, *(const int *) value);
    if (level == IPPROTO_TCP && name == TCP_CONGESTION)
        return iperf_win32_set_congestion(s, value, len);
    if (level == IPPROTO_TCP && name == TCP_USER_TIMEOUT)
        return iperf_win32_set_user_timeout(s, *(const int *) value);

    /* Windows normally ignores the value, so do not end a test because it
     * refuses to set it. The client has given a warning. */
    if ((level == IPPROTO_IP && name == IP_TOS) || (level == IPPROTO_IPV6 && name == IPV6_TCLASS)) {
        setsockopt(s, level, name, value, len);
        return 0;
    }

    /* On Windows this would let two TCP servers share a port. Restarting a
     * server, which is what it is for elsewhere, works without it. */
    if (level == SOL_SOCKET && name == SO_REUSEADDR && socket_type(s) == SOCK_STREAM)
        return 0;

    if (level == SOL_SOCKET && (name == SO_RCVTIMEO || name == SO_SNDTIMEO) &&
        len == sizeof(struct timeval)) {
        DWORD ms = timeval_to_ms(value);

        return result(setsockopt(s, level, name, (const char *) &ms, sizeof(ms)));
    }
    return result(setsockopt(s, level, name, value, len));
}

int
iperf_win32_getsockname(int s, struct sockaddr *addr, socklen_t *len)
{
    WSAPROTOCOL_INFOW info;
    int size = sizeof(info), full = *len, err;

    if (getsockname(s, addr, len) == 0)
        return 0;
    /* Windows refuses if the socket has no address yet. POSIX gives an empty
     * address of the right family, which iperf3 uses to learn the family. */
    if ((err = WSAGetLastError()) == WSAEINVAL &&
        getsockopt(s, SOL_SOCKET, SO_PROTOCOL_INFOW, (char *) &info, &size) == 0 &&
        full >= info.iMinSockAddr) {
        memset(addr, 0, full);
        addr->sa_family = (ADDRESS_FAMILY) info.iAddressFamily;
        *len = info.iAddressFamily == AF_INET6 ? sizeof(struct sockaddr_in6) : sizeof(struct sockaddr_in);
        return 0;
    }
    WSASetLastError(err);
    return result(getsockname(s, addr, len));
}

int
iperf_win32_getpeername(int s, struct sockaddr *addr, socklen_t *len)
{
    return result(getpeername(s, addr, len));
}

int
iperf_win32_setnonblocking(int s, int on)
{
    u_long mode = on ? 1 : 0;

    return result(ioctlsocket(s, FIONBIO, &mode));
}

/* connect() with a limit in milliseconds, or none if it is -1. */
int
iperf_win32_timeout_connect(int s, const struct sockaddr *addr, socklen_t len, int timeout_ms)
{
    long long start = counter_now();
    int err = 0, errlen = sizeof(err), r, saved_errno = errno;

    if (iperf_win32_setnonblocking(s, 1) < 0)
        return -1;
    r = iperf_win32_connect(s, addr, len);
    if (r < 0 && errno == EINPROGRESS) {
        for (;;) {
            struct timeval slice = {0, CONNECT_SLICE_MS * 1000};
            fd_set done, failed;

            if (timeout_ms != -1) {
                long long left = timeout_ms - ms_since(start);

                if (left <= 0) {
                    errno = ETIMEDOUT;
                    return -1;
                }
                if (left < CONNECT_SLICE_MS)
                    slice.tv_usec = (long) left * 1000;
            }
            iperf_win32_check_signal();
            /* Winsock reports a failed connect as an exception. */
            FD_ZERO(&done);
            FD_SET((SOCKET) s, &done);
            failed = done;
            r = select(0, NULL, &done, &failed, &slice);
            if (r == SOCKET_ERROR)
                return fail();
            if (r > 0)
                break;
        }
        if (getsockopt(s, SOL_SOCKET, SO_ERROR, (char *) &err, &errlen) == SOCKET_ERROR)
            return fail();
        if (err != 0) {
            errno = iperf_win32_errno_from_wsa(err);
            return -1;
        }
        r = 0;
    }
    if (r == 0)
        r = iperf_win32_setnonblocking(s, 0);
    if (r == 0)
        errno = saved_errno;            /* not EINPROGRESS */
    return r;
}

void
iperf_win32_flush_close(int s)
{
    long long start = counter_now();
    char scrap[4096];

    shutdown(s, SD_SEND);
    iperf_win32_setnonblocking(s, 1);
    while (ms_since(start) < FLUSH_LIMIT_MS) {
        WSAPOLLFD pfd = { .fd = s, .events = POLLRDNORM };
        int n = WSAPoll(&pfd, 1, 50);

        /* Closed by someone else: the number may soon be another socket's. */
        if (n > 0 && (pfd.revents & POLLNVAL))
            return;
        if (n > 0 && (n = recv(s, scrap, sizeof(scrap), 0)) == 0)
            break;                      /* the peer has closed */
        if (n < 0) {
            if (WSAGetLastError() == WSAENOTSOCK)
                return;                 /* the same */
            break;
        }
    }
    closesocket(s);
}

static LONG flushing;

static unsigned __stdcall
flush_close_thread(void *arg)
{
    iperf_win32_flush_close((int) (intptr_t) arg);
    InterlockedDecrement(&flushing);
    return 0;
}

/* If too many are waiting, as when something floods the port, just close. */
void
iperf_win32_flush_close_later(int s)
{
    uintptr_t thread = 0;

    if (InterlockedIncrement(&flushing) <= FLUSH_THREADS)
        thread = _beginthreadex(NULL, 0, flush_close_thread, (void *) (intptr_t) s, 0, NULL);
    if (thread != 0)
        CloseHandle((HANDLE) thread);
    else {
        InterlockedDecrement(&flushing);
        closesocket(s);
    }
}
