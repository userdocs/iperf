/*
 * --bind-dev and host%device: send through one network interface.
 */
#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"

#include <iphlpapi.h>
#include <stdlib.h>
#include <string.h>

/*
 * The index of an interface, given as its number or as its name in UTF-8, such
 * as "Ethernet 2". Returns 0 with errno ENODEV if there is no such interface.
 */
unsigned
iperf_win32_interface(const char *name_or_number)
{
    wchar_t name[IF_MAX_STRING_SIZE + 1];
    NET_IFINDEX index = 0;
    NET_LUID luid;

    if (*name_or_number == '\0') {
        /* Windows would find an interface for an empty name. */
        errno = ENODEV;
        return 0;
    }
    if (!name_or_number[strspn(name_or_number, "0123456789")]) {
        index = strtoul(name_or_number, NULL, 10);
        if (ConvertInterfaceIndexToLuid(index, &luid) == NO_ERROR)
            return index;
        /* It may still be a name: an adapter can be called "2024". */
    }
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, name_or_number, -1,
                                   name, IF_MAX_STRING_SIZE + 1) > 0 &&
               ConvertInterfaceAliasToLuid(name, &luid) == NO_ERROR &&
               ConvertInterfaceLuidToIndex(&luid, &index) == NO_ERROR) {
        return index;
    }
    errno = ENODEV;
    return 0;
}

static int
failed(void)
{
    errno = iperf_win32_errno_from_wsa(WSAGetLastError());
    return -1;
}

/* An option that steers was refused. EINVAL: the interface has no address of
 * that family. */
static int
not_steered(void)
{
    failed();
    if (errno == EINVAL)
        errno = EADDRNOTAVAIL;
    return -1;
}

/*
 * Only what the socket sends is steered. The socket is asked for its family,
 * because the caller's is often unspecified. Windows takes the IPv4 index in
 * network byte order and the IPv6 index in host byte order.
 */
int
iperf_win32_bind_to_device(int s, const char *dev)
{
    DWORD index, v4_index, v6only = 1;
    WSAPROTOCOL_INFOW info;
    int len = sizeof(info);

    index = iperf_win32_interface(dev);
    if (index == 0)
        return -1;
    v4_index = htonl(index);
    if (getsockopt(s, SOL_SOCKET, SO_PROTOCOL_INFOW, (char *) &info, &len) == SOCKET_ERROR)
        return failed();

    if (info.iAddressFamily == AF_INET6) {
        if (setsockopt(s, IPPROTO_IPV6, IPV6_UNICAST_IF, (char *) &index, sizeof(index)) == SOCKET_ERROR)
            return not_steered();
        len = sizeof(v6only);
        if (getsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, (char *) &v6only, &len) == SOCKET_ERROR)
            return failed();
        if (v6only)
            return 0;
        /* A dual-stack socket also sends IPv4. */
    }
    if (setsockopt(s, IPPROTO_IP, IP_UNICAST_IF, (char *) &v4_index, sizeof(v4_index)) == SOCKET_ERROR)
        return not_steered();
    return 0;
}
