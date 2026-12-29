/*
 * Error number translation for native Windows builds.
 */
#include "win32_compat.h"

#include <stddef.h>

static const struct { int wsa; int err; } wsa_errors[] = {
    { WSAEINTR, EINTR },
    { WSAEBADF, EBADF },
    { WSAEACCES, EACCES },
    { WSAEFAULT, EFAULT },
    { WSAEINVAL, EINVAL },
    { WSAEMFILE, EMFILE },
    { WSAEWOULDBLOCK, EWOULDBLOCK },
    { WSAEINPROGRESS, EINPROGRESS },
    { WSAEALREADY, EALREADY },
    { WSAENOTSOCK, EBADF },             /* what POSIX gives for a closed socket */
    { WSAEDESTADDRREQ, EDESTADDRREQ },
    { WSAEMSGSIZE, EMSGSIZE },
    { WSAEPROTOTYPE, EPROTOTYPE },
    { WSAENOPROTOOPT, ENOPROTOOPT },
    { WSAEPROTONOSUPPORT, EPROTONOSUPPORT },
    { WSAESOCKTNOSUPPORT, EPROTONOSUPPORT },
    { WSAEOPNOTSUPP, EOPNOTSUPP },
    { WSAEPFNOSUPPORT, EAFNOSUPPORT },
    { WSAEAFNOSUPPORT, EAFNOSUPPORT },
    { WSAEADDRINUSE, EADDRINUSE },
    { WSAEADDRNOTAVAIL, EADDRNOTAVAIL },
    { WSAENETDOWN, ENETDOWN },
    { WSAENETUNREACH, ENETUNREACH },
    { WSAENETRESET, ENETRESET },
    { WSAECONNABORTED, ECONNABORTED },
    { WSAECONNRESET, ECONNRESET },
    { WSAENOBUFS, ENOBUFS },
    { WSAEISCONN, EISCONN },
    { WSAENOTCONN, ENOTCONN },
    { WSAESHUTDOWN, EPIPE },
    { WSAETIMEDOUT, ETIMEDOUT },
    { WSAECONNREFUSED, ECONNREFUSED },
    { WSAEHOSTDOWN, EHOSTUNREACH },
    { WSAEHOSTUNREACH, EHOSTUNREACH },
    { WSA_OPERATION_ABORTED, ECANCELED },
};

/* Only values that differ. Numbers up to 34 are the same on both systems. */
static const struct { int err; int linux_value; } wire_errors[] = {
    { EWOULDBLOCK, 11 },
    { EDEADLK, 35 },
    { ENAMETOOLONG, 36 },
    { ENOLCK, 37 },
    { ENOSYS, 38 },
    { ENOTEMPTY, 39 },
    { ELOOP, 40 },
    { ENOTSOCK, 88 },
    { EDESTADDRREQ, 89 },
    { EMSGSIZE, 90 },
    { EPROTOTYPE, 91 },
    { ENOPROTOOPT, 92 },
    { EPROTONOSUPPORT, 93 },
    { EOPNOTSUPP, 95 },
    { ENOTSUP, 95 },
    { EAFNOSUPPORT, 97 },
    { EADDRINUSE, 98 },
    { EADDRNOTAVAIL, 99 },
    { ENETDOWN, 100 },
    { ENETUNREACH, 101 },
    { ENETRESET, 102 },
    { ECONNABORTED, 103 },
    { ECONNRESET, 104 },
    { ENOBUFS, 105 },
    { EISCONN, 106 },
    { ENOTCONN, 107 },
    { ETIMEDOUT, 110 },
    { ECONNREFUSED, 111 },
    { EHOSTUNREACH, 113 },
    { EALREADY, 114 },
    { EINPROGRESS, 115 },
    { ECANCELED, 125 },
};

#define COUNT(array) (sizeof(array) / sizeof((array)[0]))

int
iperf_win32_errno_from_wsa(int wsa_error)
{
    size_t i;

    for (i = 0; i < COUNT(wsa_errors); i++)
        if (wsa_errors[i].wsa == wsa_error)
            return wsa_errors[i].err;
    return EIO;
}

int
iperf_win32_errno_to_wire(int err)
{
    size_t i;

    for (i = 0; i < COUNT(wire_errors); i++)
        if (wire_errors[i].err == err)
            return wire_errors[i].linux_value;
    return err;
}

int
iperf_win32_errno_from_wire(int err)
{
    size_t i;

    for (i = 0; i < COUNT(wire_errors); i++)
        if (wire_errors[i].linux_value == err)
            return wire_errors[i].err;
    return err;
}
