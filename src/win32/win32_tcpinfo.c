/*
 * TCP statistics from Windows (SIO_TCP_INFO, Windows 10 1703).
 */
#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"

#include <mstcpip.h>

/*
 * Windows counts the bytes that were sent again, not the segments, so the total
 * is an estimate. The counter is 32 bits wide and wraps. Without a segment size
 * the bytes wait for the next reading.
 */
void
iperf_win32_count_retransmits(struct iperf_win32_tcpinfo *info, uint32_t bytes_retrans, uint32_t mss)
{
    uint32_t bytes = bytes_retrans - info->bytes_retrans;

    if (mss == 0)
        return;
    info->retransmits += bytes / mss + (bytes % mss != 0);
    info->bytes_retrans = bytes_retrans;
}

/* The path MTU, or -1. An IPv6 socket can have an IPv4 peer. */
long
iperf_win32_path_mtu(int s, int *ipv6)
{
    struct sockaddr_storage peer;
    int len = sizeof(peer), level = IPPROTO_IP, name = IP_MTU;
    DWORD mtu;

    if (getpeername(s, (struct sockaddr *) &peer, &len) == SOCKET_ERROR)
        return -1;
    if (peer.ss_family == AF_INET6 &&
        !IN6_IS_ADDR_V4MAPPED(&((struct sockaddr_in6 *) &peer)->sin6_addr)) {
        level = IPPROTO_IPV6;
        name = IPV6_MTU;
    }
    *ipv6 = level == IPPROTO_IPV6;
    len = sizeof(mtu);
    if (getsockopt(s, level, name, (char *) &mtu, &len) == SOCKET_ERROR)
        return -1;
    return mtu;
}

int
iperf_win32_read_tcpinfo(int s, struct iperf_win32_tcpinfo *info)
{
    TCP_INFO_v0 v0;
    DWORD version = 0, returned;
    long mtu;
    int ipv6;

    if (WSAIoctl((SOCKET) s, SIO_TCP_INFO, &version, sizeof(version), &v0, sizeof(v0),
                 &returned, NULL, NULL) == SOCKET_ERROR)
        return -1;
    iperf_win32_count_retransmits(info, v0.BytesRetrans, v0.Mss);
    info->snd_cwnd = v0.Cwnd;
    info->snd_wnd = v0.SndWnd;
    info->rtt = v0.RttUs;
    mtu = iperf_win32_path_mtu(s, &ipv6);
    if (mtu >= 0)
        info->pmtu = mtu;
    else if (info->pmtu == 0)
        info->pmtu = -1;        /* as on platforms without the value */
    return 0;
}
