/*
 * One UDP socket for several streams.
 *
 * Windows gives every datagram for a port to the first socket bound to it, so
 * the streams of a UDP server cannot each have a connected socket, as they do on
 * Linux. They share the listener instead. Each stream gets a placeholder socket
 * connected to its client, which gives shared code a number and an address for
 * it, but no data passes through it.
 *
 * Datagrams are read by one stream thread at a time, the reader, which finds the
 * stream by the sender's address and does the accounting for it. Handing each
 * datagram to the thread of its stream halved the speed and lost half of them.
 * So the reader keeps the role after a call returns a datagram, which also keeps
 * two threads from accounting for one stream at once or out of order. It gives
 * the role up when a later call returns none, or when its thread ends.
 */
#include "iperf_config.h"

#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"
#include "iperf.h"

#include <limits.h>
#include <mswsock.h>
#include <string.h>

#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif
#ifndef SIO_UDP_NETRESET
#define SIO_UDP_NETRESET _WSAIOW(IOC_VENDOR, 15)
#endif

/* The value that clients up to iperf 3.0 sent. */
#define LEGACY_UDP_CONNECT_MSG 123456789

/* How long a call waits for the role or for data. */
#define WAIT_MS 100

/* Room for both directions of MAX_STREAMS streams. */
#define TABLE_SIZE 256

struct peer {
    int used;
    int placeholder;            /* -1 once it is closed */
    void *stream;
    struct sockaddr_storage addr;
};

/*
 * Only the server's main thread changes the table, and only while no stream
 * thread receives, except to note that a placeholder was closed.
 */
static struct peer table[TABLE_SIZE];
static int shared = -1;                 /* -1 also once a caller closed it */

static CRITICAL_SECTION role;           /* held by the reader */
static HANDLE role_freed;               /* wakes one of the threads that wait */
static DWORD role_slot = FLS_OUT_OF_INDEXES;    /* set on the reader's thread */

/* The socket of the calling stream thread, if it is a placeholder. */
static __thread int sender_placeholder;
static __thread struct sockaddr_storage sender_addr;
static __thread socklen_t sender_addr_len;      /* 0: it is not one */

static int
fail(int wsa_error)
{
    errno = iperf_win32_errno_from_wsa(wsa_error);
    return -1;
}

static socklen_t
address_length(const struct sockaddr_storage *a)
{
    return a->ss_family == AF_INET6 ? sizeof(struct sockaddr_in6) : sizeof(struct sockaddr_in);
}

static void
release_role(void)
{
    if (FlsGetValue(role_slot) != NULL) {
        FlsSetValue(role_slot, NULL);
        LeaveCriticalSection(&role);
        SetEvent(role_freed);
    }
}

/* A thread that ends while it is the reader has done its accounting, and this is
 * the last chance to give the role up. */
static VOID WINAPI
reader_ended(PVOID holding)
{
    if (holding != NULL) {
        LeaveCriticalSection(&role);
        SetEvent(role_freed);
    }
}

static int
take_role(void)
{
    if (!TryEnterCriticalSection(&role))
        return 0;
    if (!FlsSetValue(role_slot, &role)) {
        /* The thread could not tell later that it holds the role. */
        LeaveCriticalSection(&role);
        SetEvent(role_freed);
        return 0;
    }
    return 1;
}

/* Only the server's main thread comes here, before there are stream threads. */
static int
init_role(void)
{
    if (role_slot != FLS_OUT_OF_INDEXES)
        return 0;
    if (role_freed == NULL && (role_freed = CreateEventW(NULL, FALSE, FALSE, NULL)) == NULL) {
        errno = ENOMEM;
        return -1;
    }
    InitializeCriticalSection(&role);
    if ((role_slot = FlsAlloc(reader_ended)) == FLS_OUT_OF_INDEXES) {
        DeleteCriticalSection(&role);
        errno = ENOMEM;
        return -1;
    }
    return 0;
}

static unsigned int
hash_of(const struct sockaddr_storage *a)
{
    unsigned int h = ntohs(SS_PORT(a)), i;

    if (a->ss_family == AF_INET6) {
        const struct in6_addr *in6 = &((const struct sockaddr_in6 *) a)->sin6_addr;

        for (i = 0; i < 16; i++)
            h += in6->s6_addr[i];
    } else
        h += ntohl(((const struct sockaddr_in *) a)->sin_addr.s_addr);
    return h % TABLE_SIZE;
}

static int
same_sender(const struct sockaddr_storage *a, const struct sockaddr_storage *b)
{
    const struct sockaddr_in6 *a6 = (const struct sockaddr_in6 *) a;
    const struct sockaddr_in6 *b6 = (const struct sockaddr_in6 *) b;

    if (a->ss_family != b->ss_family || SS_PORT(a) != SS_PORT(b))
        return 0;
    if (a->ss_family != AF_INET6)
        return ((const struct sockaddr_in *) a)->sin_addr.s_addr ==
               ((const struct sockaddr_in *) b)->sin_addr.s_addr;
    if (memcmp(&a6->sin6_addr, &b6->sin6_addr, sizeof(a6->sin6_addr)) != 0)
        return 0;
    /* The same link-local address on another interface is another sender. */
    return !IN6_IS_ADDR_LINKLOCAL(&a6->sin6_addr) || a6->sin6_scope_id == b6->sin6_scope_id;
}

/* The entry of a sender, or else the free one where it belongs. NULL if it is
 * not there and the table is full. */
static struct peer *
find_sender(const struct sockaddr_storage *a)
{
    unsigned int i, h = hash_of(a);
    struct peer *p;

    for (i = 0; i < TABLE_SIZE; i++) {
        p = &table[(h + i) % TABLE_SIZE];
        if (!p->used || same_sender(&p->addr, a))
            return p;
    }
    return NULL;
}

static struct peer *
find_placeholder(int s)
{
    int i;

    for (i = 0; i < TABLE_SIZE; i++)
        if (table[i].used && table[i].placeholder == s)
            return &table[i];
    return NULL;
}

/* Is this only Windows passing on an ICMP message about a datagram sent earlier:
 * port unreachable, or time to live expired? */
int
iperf_win32_udp_icmp_error(int wsa_error)
{
    return wsa_error == WSAECONNRESET || wsa_error == WSAENETRESET;
}

int iperf_win32_udp_segment_refused;
long iperf_win32_udp_segment_mtu;

int
iperf_win32_udp_segment(int s, int peer, int size)
{
    DWORD value = size;
    int err = 0, ipv6 = 0;
    long mtu;

    if (size > 0) {
        mtu = iperf_win32_path_mtu(peer, &ipv6);      /* -1 without a peer */
        if (iperf_win32_udp_segment_mtu != 0 && mtu != -1)
            mtu = iperf_win32_udp_segment_mtu;
        /* Less the IP and UDP headers. */
        if (mtu > 0 && size > mtu - (ipv6 ? 48 : 28))
            err = EMSGSIZE;
    }
    if (err == 0) {
        if (iperf_win32_udp_segment_refused)
            err = ENOPROTOOPT;
        else if (setsockopt(s, IPPROTO_UDP, UDP_SEND_MSG_SIZE,
                            (const char *) &value, sizeof(value)) == 0)
            return 0;
        else
            err = iperf_win32_errno_from_wsa(WSAGetLastError());
    }
    value = 0;
    setsockopt(s, IPPROTO_UDP, UDP_SEND_MSG_SIZE, (const char *) &value, sizeof(value));
    errno = err;
    return -1;
}

static int
adopt(int listener)
{
    BOOL report = FALSE;
    DWORD n;

    if (init_role() < 0)
        return -1;
    /* Otherwise one client that goes away makes a receive fail. */
    if (WSAIoctl(listener, SIO_UDP_CONNRESET, &report, sizeof(report), NULL, 0, &n, NULL, NULL) != 0)
        return fail(WSAGetLastError());
    /* The same for one whose datagrams expire on the way. A system that cannot
     * turn this off still works, as receives pass over the report. */
    WSAIoctl(listener, SIO_UDP_NETRESET, &report, sizeof(report), NULL, 0, &n, NULL, NULL);
    if (iperf_win32_setnonblocking(listener, 1) < 0)
        return -1;
    shared = listener;
    return 0;
}

/* Is this datagram the message that opens a stream? */
int
iperf_win32_udp_connect_message(const void *datagram, int len)
{
    uint32_t msg;

    if (len != sizeof(msg))
        return 0;
    memcpy(&msg, datagram, sizeof(msg));
    return msg == UDP_CONNECT_MSG || msg == __builtin_bswap32(UDP_CONNECT_MSG) ||
           msg == LEGACY_UDP_CONNECT_MSG || msg == __builtin_bswap32(LEGACY_UDP_CONNECT_MSG);
}

static int
send_reply(const struct sockaddr_storage *to)
{
    uint32_t reply = UDP_CONNECT_REPLY;

    if (sendto(shared, (const char *) &reply, sizeof(reply), 0,
               (const struct sockaddr *) to, address_length(to)) == SOCKET_ERROR)
        return fail(WSAGetLastError());
    return 0;
}

static int
make_placeholder(const struct sockaddr_storage *to)
{
    SOCKET s = socket(to->ss_family, SOCK_DGRAM, IPPROTO_UDP);
    DWORD off = 0;
    int err;

    if (s == INVALID_SOCKET)
        return fail(WSAGetLastError());
    /* For an IPv4 client of a server that takes both families. */
    if (to->ss_family == AF_INET6)
        setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (const char *) &off, sizeof(off));
    /* This also binds it to a free port. */
    if (connect(s, (const struct sockaddr *) to, address_length(to)) != 0) {
        err = WSAGetLastError();
        closesocket(s);
        return fail(err);
    }
    return (int) s;
}

int
iperf_win32_udp_accept(int listener)
{
    struct sockaddr_storage from;
    int len = sizeof(from), r, s, err;
    struct peer *p;
    uint32_t msg;

    if (shared == -1) {
        if (adopt(listener) < 0)
            return -1;
    } else if (listener != shared) {
        errno = EINVAL;
        return -1;
    }

    memset(&from, 0, sizeof(from));
    r = recvfrom(shared, (char *) &msg, sizeof(msg), 0, (struct sockaddr *) &from, &len);
    if (r == SOCKET_ERROR) {
        err = WSAGetLastError();
        /* Nothing to read, or a datagram that is too long to be a message. */
        if (err == WSAEWOULDBLOCK || err == WSAEMSGSIZE || iperf_win32_udp_icmp_error(err))
            return IPERF_WIN32_UDP_NOTHING;
        return fail(err);
    }
    if (!iperf_win32_udp_connect_message(&msg, r))
        return IPERF_WIN32_UDP_NOTHING;

    p = find_sender(&from);
    if (p == NULL) {
        errno = ENOBUFS;
        return -1;
    }
    if (p->used) {                      /* it did not get the reply */
        send_reply(&from);
        return IPERF_WIN32_UDP_NOTHING;
    }
    if ((s = make_placeholder(&from)) < 0)
        return -1;
    if (send_reply(&from) < 0) {
        err = errno;
        closesocket(s);
        errno = err;
        return -1;
    }
    p->addr = from;
    p->placeholder = s;
    p->stream = NULL;
    p->used = 1;
    return s;
}

int
iperf_win32_udp_active(void)
{
    return shared != -1;
}

int
iperf_win32_udp_socket(void)
{
    return shared;
}

int
iperf_win32_udp_set_stream(int placeholder, void *stream)
{
    struct peer *p = find_placeholder(placeholder);

    if (p == NULL) {
        errno = EINVAL;
        return -1;
    }
    p->stream = stream;
    return 0;
}

int
iperf_win32_udp_recv(void *buf, size_t len, void **stream)
{
    struct sockaddr_storage from;
    WSAPOLLFD pfd = { .events = POLLRDNORM };
    ULONGLONG now, deadline = 0;
    struct peer *p;
    int r, err, from_len;

    *stream = NULL;
    if (shared == -1) {
        errno = EBADF;
        return -1;
    }
    while (!iperf_win32_worker_stopped()) {
        int reader = FlsGetValue(role_slot) != NULL;

        if (reader) {
            from_len = sizeof(from);
            memset(&from, 0, sizeof(from));
            r = recvfrom(shared, buf, len > INT_MAX ? INT_MAX : (int) len, 0,
                         (struct sockaddr *) &from, &from_len);
            if (r == SOCKET_ERROR) {
                err = WSAGetLastError();
                if (err == WSAEMSGSIZE)     /* the buffer is now full */
                    r = (int) len;
                else if (err != WSAEWOULDBLOCK && !iperf_win32_udp_icmp_error(err)) {
                    release_role();
                    return fail(err);
                }
            }
            /* A repeated connect message is not data. */
            if (r > 0 && !iperf_win32_udp_connect_message(buf, r)) {
                p = find_sender(&from);
                if (p != NULL && p->used && p->stream != NULL) {
                    *stream = p->stream;
                    return r;               /* and stay the reader */
                }
            }
            /* Nothing to read, or a datagram that is dropped: of no stream,
             * or no data. */
        } else if (take_role())
            continue;

        now = GetTickCount64();
        if (deadline == 0)
            deadline = now + WAIT_MS;
        else if (now >= deadline)
            break;
        if (reader) {
            pfd.fd = shared;
            WSAPoll(&pfd, 1, (int) (deadline - now));
        } else
            WaitForSingleObject(role_freed, (DWORD) (deadline - now));
    }
    if (FlsGetValue(role_slot) != NULL)
        release_role();
    else
        SetEvent(role_freed);       /* pass on a wake-up this thread may have had */
    return 0;
}

void
iperf_win32_udp_end(void)
{
    int i;

    if (role_slot == FLS_OUT_OF_INDEXES)    /* there never was a shared socket */
        return;
    release_role();
    for (i = 0; i < TABLE_SIZE; i++)
        if (table[i].used && table[i].placeholder != -1)
            closesocket(table[i].placeholder);
    memset(table, 0, sizeof(table));
    if (shared != -1) {
        closesocket(shared);
        shared = -1;
    }
}

void
iperf_win32_udp_closed(int s)
{
    struct peer *p;

    if (s == shared)
        shared = -1;                /* the number may soon be another socket's */
    else if ((p = find_placeholder(s)) != NULL)
        p->placeholder = -1;
}

void
iperf_win32_udp_worker(int s)
{
    struct peer *p = shared == -1 ? NULL : find_placeholder(s);

    sender_addr_len = 0;
    if (p != NULL) {
        sender_placeholder = s;
        sender_addr = p->addr;
        sender_addr_len = address_length(&p->addr);
    }
}

const struct sockaddr *
iperf_win32_udp_destination(int *s, socklen_t *len)
{
    if (sender_addr_len == 0 || *s != sender_placeholder)
        return NULL;
    *s = shared;
    *len = sender_addr_len;
    return (const struct sockaddr *) &sender_addr;
}
