/*
 * Native Windows compatibility layer.
 *
 * The POSIX-named headers in src/win32/include all include this file, so the
 * rest of iperf3 can keep its usual #include lines.
 */
#ifndef IPERF_WIN32_COMPAT_H
#define IPERF_WIN32_COMPAT_H

#ifndef _WIN32
#error "win32_compat.h is only for native Windows builds"
#endif

/* winsock2.h must come before windows.h. */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <errno.h>
#include <io.h>
#include <process.h>
#include <stdint.h>
#include <sys/time.h>
#include <sys/types.h>
#include <unistd.h>

#ifndef SHUT_RD
#define SHUT_RD   SD_RECEIVE
#endif
#ifndef SHUT_WR
#define SHUT_WR   SD_SEND
#endif
#ifndef SHUT_RDWR
#define SHUT_RDWR SD_BOTH
#endif

#ifndef IFNAMSIZ
#define IFNAMSIZ 16
#endif
#ifndef IF_NAMESIZE                     /* Windows writes scopes as numbers */
#define IF_NAMESIZE IFNAMSIZ
#endif

/* The receive buffer of a UDP socket without -w. Windows' 64 KB is too small. */
#define IPERF_WIN32_UDP_RCVBUF (4 * 1024 * 1024)

/* Not available, but net.c tests for it without a guard. */
#ifndef MSG_TRUNC
#define MSG_TRUNC 0
#endif

/* Names that configure and the shared code look for. The wrappers translate them. */
#define TCP_CONGESTION   TCP_CONGESTION_ALGORITHM
#define TCP_CA_NAME_MAX  16
#define TCP_USER_TIMEOUT 0x2000         /* milliseconds; not a Windows option */

typedef unsigned int uint;

#include "win32_system.h"

/* Error numbers: Winsock to errno, and errno to and from the Linux values that
 * iperf3 peers expect on the control connection. */
int iperf_win32_errno_from_wsa(int wsa_error);
int iperf_win32_errno_to_wire(int err);
int iperf_win32_errno_from_wire(int err);

/*
 * Socket calls with POSIX behaviour: int descriptors, -1 and errno on failure.
 * Windows guarantees that socket handles fit in 32 bits.
 */
int iperf_win32_init(void);             /* start Winsock; safe to repeat */
int iperf_win32_socket(int domain, int type, int protocol);
int iperf_win32_bind(int s, const struct sockaddr *addr, socklen_t len);
int iperf_win32_listen(int s, int backlog);
int iperf_win32_accept(int s, struct sockaddr *addr, socklen_t *len);
int iperf_win32_connect(int s, const struct sockaddr *addr, socklen_t len);
int iperf_win32_shutdown(int s, int how);
int iperf_win32_close(int s);
ssize_t iperf_win32_send(int s, const void *buf, size_t len, int flags);
ssize_t iperf_win32_recv(int s, void *buf, size_t len, int flags);
ssize_t iperf_win32_sendto(int s, const void *buf, size_t len, int flags,
                           const struct sockaddr *to, socklen_t tolen);
ssize_t iperf_win32_recvfrom(int s, void *buf, size_t len, int flags,
                             struct sockaddr *from, socklen_t *fromlen);
ssize_t iperf_win32_write(int s, const void *buf, size_t len);
ssize_t iperf_win32_read(int s, void *buf, size_t len);
int iperf_win32_select(int nfds, fd_set *readfds, fd_set *writefds,
                       fd_set *exceptfds, struct timeval *timeout);
/*
 * A stream thread that cannot send leaves errno in a note for the main thread,
 * which ends the test. The first error counts. A main loop names the note before
 * it calls select(): that one call also returns 0, within 200 ms, once it is set.
 */
void iperf_win32_note_send_error(volatile long *note, int err);
int iperf_win32_send_error(volatile long *note);        /* 0: none */
void iperf_win32_select_also_ends(volatile long *note);
/* How the waits measure their time; here for the tests. */
long long iperf_win32_ms_between(long long from, long long to, long long frequency);
int iperf_win32_getsockopt(int s, int level, int name, void *value, socklen_t *len);
int iperf_win32_setsockopt(int s, int level, int name, const void *value, socklen_t len);
const char *iperf_win32_tos_warning(int tos);
int iperf_win32_getsockname(int s, struct sockaddr *addr, socklen_t *len);
int iperf_win32_getpeername(int s, struct sockaddr *addr, socklen_t *len);
int iperf_win32_setnonblocking(int s, int on);

/* One network interface, by number or UTF-8 name. _interface() returns 0 with
 * errno ENODEV if there is none. _bind_to_device() steers what the socket sends. */
unsigned iperf_win32_interface(const char *name_or_number);
int iperf_win32_bind_to_device(int s, const char *dev);

/*
 * Congestion control, behind TCP_CONGESTION, and the send timeout, behind
 * TCP_USER_TIMEOUT. Windows numbers its algorithms and has other names for them.
 */
int iperf_win32_congestion_number(const char *name);        /* -1: unknown */
const char *iperf_win32_congestion_name(int number);        /* "unknown" if not known */
const char *iperf_win32_congestion_wire_name(const char *name); /* newreno -> reno, bbr2 -> bbr */
int iperf_win32_get_congestion(int s, char *name, socklen_t *len);
int iperf_win32_set_congestion(int s, const char *name, socklen_t len);
int iperf_win32_set_user_timeout(int s, int ms);
void iperf_win32_refuse_tcp_options(int on);                /* for the unit tests */
int iperf_win32_has_tcp_option(int s, int option);          /* for the unit tests */

/*
 * TCP statistics. A stream keeps one of these, and each interval gets a copy.
 */
struct iperf_win32_tcpinfo {
    uint32_t bytes_retrans;     /* Windows' counter at the last reading */
    int64_t retransmits;        /* running total, in segments */
    long snd_cwnd, snd_wnd, rtt, pmtu;
};
void iperf_win32_count_retransmits(struct iperf_win32_tcpinfo *info, uint32_t bytes_retrans, uint32_t mss);
int iperf_win32_read_tcpinfo(int s, struct iperf_win32_tcpinfo *info);  /* on failure: -1, *info unchanged */
/* The path MTU to the peer of a connected socket, or -1. *ipv6 is set if the
 * datagrams have IPv6 headers. */
long iperf_win32_path_mtu(int s, int *ipv6);

/*
 * One UDP socket for several streams. Windows gives every datagram for a port to
 * the first socket bound to it. These return -1 with errno on failure.
 */
#define IPERF_WIN32_UDP_NOTHING (-2)
/* Read one datagram on `listener` while streams are being set up. A connect message
 * from a new sender returns a placeholder socket connected to it. A repeated one is
 * answered again, anything else is dropped; both return IPERF_WIN32_UDP_NOTHING. */
int iperf_win32_udp_accept(int listener);
int iperf_win32_udp_connect_message(const void *datagram, int len);     /* opens a stream? */
int iperf_win32_udp_active(void);               /* is there a shared socket? */
int iperf_win32_udp_socket(void);               /* the shared socket, or -1 */
/* Remember which stream a placeholder belongs to. */
int iperf_win32_udp_set_stream(int placeholder, void *stream);
/* Take the reader role, read one datagram into buf and set *stream to its owner. Waits
 * at most 100 ms for the role or for data, then returns 0. A thread that got a
 * datagram stays the reader, so that it can finish the accounting for it, until a
 * call returns none or the thread ends. It must call again or end. A repeated
 * connect message is not data and is dropped. */
int iperf_win32_udp_recv(void *buf, size_t len, void **stream);
/* Close the shared socket and the placeholders; safe to repeat. Call it only after
 * all stream threads are joined. Callers must not close the shared socket. */
void iperf_win32_udp_end(void);
/* For the socket wrappers. A stream thread notes its socket once. If that is a
 * placeholder, _destination() gives the shared socket and the client's address. */
void iperf_win32_udp_worker(int s);
const struct sockaddr *iperf_win32_udp_destination(int *s, socklen_t *len);
void iperf_win32_udp_closed(int s);             /* a socket is being closed */
int iperf_win32_udp_icmp_error(int wsa_error);  /* only an ICMP report about an earlier send? */

/*
 * UDP segmentation offload (Windows 10 2004). With UDP_SEND_MSG_SIZE a socket
 * sends what is written to it as datagrams of that size.
 */
#ifndef UDP_SEND_MSG_SIZE
#define UDP_SEND_MSG_SIZE 2
#endif
/* Set it on `s`, or clear it with size 0. `peer` is `s`, or a socket connected to
 * where the datagrams of `s` go; a size that the path to its peer cannot carry
 * whole is refused with EMSGSIZE. Returns -1 and errno on failure, with the
 * setting off. */
int iperf_win32_udp_segment(int s, int peer, int size);
extern int iperf_win32_udp_segment_refused;     /* for the unit tests */
extern long iperf_win32_udp_segment_mtu;        /* for the unit tests; 0: ask */

/*
 * Stopping stream threads. Nothing wakes a thread that is blocked in a Winsock
 * call, so a stream thread calls iperf_win32_worker_begin() first. Its socket
 * calls still wait as usual, but fail with EINTR soon after either flag is set.
 */
int iperf_win32_worker_begin(int s, volatile int *stream_done, volatile int *test_done);
int iperf_win32_worker_begun(void);     /* is this a stream thread? */
int iperf_win32_worker_stopped(void);   /* always 0 on other threads */
void iperf_win32_wake_workers(void);    /* end their sleeps; set their flags first */
void iperf_win32_rearm_wake(void);      /* for a new test */
struct iperf_test;
/* Stop and join the sending stream threads, before their totals are read. */
void iperf_win32_stop_senders(struct iperf_test *test);
/* With -F, wait until the receiving threads have read what has arrived. */
void iperf_win32_drain_receivers(struct iperf_test *test);

/*
 * Ctrl+C. Windows reports it on a thread of its own, where the handler could not
 * use longjmp(). So it is only noted there, and the thread that registered the
 * handler runs it, from inside select() or a connect.
 */
void iperf_win32_catch_sigend(void (*handler)(int));    /* SIG_DFL: stop catching */
void iperf_win32_check_signal(void);
BOOL WINAPI iperf_win32_on_console_event(DWORD type);     /* for the unit tests */
int iperf_win32_catches_signals(void);  /* is this the thread that handles it? */
int iperf_win32_handles_signal(void);   /* and is it inside the handler now? */

/* Is mss, a client's -M, under what Windows can keep to on this connection? Only
 * over IPv6, below 1220. For a server, whose listener cannot tell. */
int iperf_win32_mss_too_small(int s, int mss);

/* Close a socket without losing what was just sent. Windows can discard it when
 * the process exits. */
void iperf_win32_flush_close(int s);
void iperf_win32_flush_close_later(int s);      /* the same, without waiting */

/*
 * Redirect the POSIX names. These are object-like macros so that the members of
 * struct protocol with the same names are renamed everywhere, consistently.
 *
 * Windows keeps files and sockets apart, but read, write and close serve both on
 * POSIX. They mean sockets, except in a file that defines IPERF_WIN32_FILE_IO.
 */
#ifndef IPERF_WIN32_NO_REDIRECT
#define socket iperf_win32_socket
#define bind iperf_win32_bind
#define listen iperf_win32_listen
#define accept iperf_win32_accept
#define connect iperf_win32_connect
#define shutdown iperf_win32_shutdown
#define send iperf_win32_send
#define recv iperf_win32_recv
#define sendto iperf_win32_sendto
#define recvfrom iperf_win32_recvfrom
#define select iperf_win32_select
#define getsockopt iperf_win32_getsockopt
#define setsockopt iperf_win32_setsockopt
#define getsockname iperf_win32_getsockname
#define getpeername iperf_win32_getpeername
#define clock iperf_win32_clock
#define nanosleep iperf_win32_nanosleep
#define strftime iperf_win32_strftime
#ifndef IPERF_WIN32_FILE_IO
#define read iperf_win32_read
#define write iperf_win32_write
#define close iperf_win32_close
#endif
#endif /* IPERF_WIN32_NO_REDIRECT */

#endif /* IPERF_WIN32_COMPAT_H */
