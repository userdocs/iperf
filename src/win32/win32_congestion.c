/*
 * The TCP congestion control algorithm and the send timeout.
 */
#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"

#include <string.h>

/* Windows' numbers for TCP_CONGESTION_ALGORITHM are the positions here. */
static const char *const names[] = { NULL, "reno", "ctcp", "dctcp", "ledbat", "cubic", "bbr2" };
#define NAMES ((int) (sizeof(names) / sizeof(names[0])))

static int refuse;              /* for the unit tests: as older Windows would */

void
iperf_win32_refuse_tcp_options(int on)
{
    refuse = on;
}

/* Does Windows have this option of level IPPROTO_TCP? */
int
iperf_win32_has_tcp_option(int s, int option)
{
    DWORD value = 0;
    int len = sizeof(value);

    return !refuse && getsockopt(s, IPPROTO_TCP, option, (char *) &value, &len) == 0;
}

int
iperf_win32_congestion_number(const char *name)
{
    int i;

    if (strcmp(name, "newreno") == 0)
        name = "reno";
    else if (strcmp(name, "bbr") == 0)
        name = "bbr2";
    for (i = 1; i < NAMES; i++)
        if (strcmp(name, names[i]) == 0)
            return i;
    return -1;
}

const char *
iperf_win32_congestion_name(int number)
{
    return number > 0 && number < NAMES ? names[number] : "unknown";
}

/* The name to send to a peer, which may be Linux. */
const char *
iperf_win32_congestion_wire_name(const char *name)
{
    if (strcmp(name, "newreno") == 0)
        return "reno";
    if (strcmp(name, "bbr2") == 0)
        return "bbr";
    return name;
}

/* The algorithm of a socket, or 0 if Windows does not say. */
static int
read_number(int s)
{
    DWORD number = 0;
    int len = sizeof(number);

    if (refuse ||
        getsockopt(s, IPPROTO_TCP, TCP_CONGESTION_ALGORITHM, (char *) &number, &len) == SOCKET_ERROR)
        return 0;
    return (int) number;
}

int
iperf_win32_get_congestion(int s, char *name, socklen_t *len)
{
    const char *found = iperf_win32_congestion_name(read_number(s));
    size_t need = strlen(found) + 1;

    if (*len < (socklen_t) need) {
        errno = EINVAL;
        return -1;
    }
    memcpy(name, found, need);
    *len = (socklen_t) need;
    return 0;
}

/*
 * Windows takes a change only before connecting, and iperf3 sets the algorithm
 * again afterwards. So success is that the socket has the algorithm.
 */
int
iperf_win32_set_congestion(int s, const char *name, socklen_t len)
{
    char copy[TCP_CA_NAME_MAX] = "";
    DWORD number;
    int wanted;

    if (len > 0 && len < (socklen_t) sizeof(copy))
        memcpy(copy, name, len);
    wanted = iperf_win32_congestion_number(copy);
    if (wanted > 0) {
        if (read_number(s) == wanted)
            return 0;
        number = wanted;
        if (!refuse &&
            setsockopt(s, IPPROTO_TCP, TCP_CONGESTION_ALGORITHM,
                       (const char *) &number, sizeof(number)) == 0 &&
            read_number(s) == wanted)
            return 0;
    }
    errno = ENOENT;
    return -1;
}

/* TCP_MAXRTMS is newer; TCP_MAXRT counts in seconds. */
int
iperf_win32_set_user_timeout(int s, int ms)
{
    DWORD value = ms, seconds = (value + 999) / 1000;

    if (!refuse &&
        setsockopt(s, IPPROTO_TCP, TCP_MAXRTMS, (const char *) &value, sizeof(value)) == 0)
        return 0;
    if (setsockopt(s, IPPROTO_TCP, TCP_MAXRT, (const char *) &seconds, sizeof(seconds)) == 0)
        return 0;
    errno = iperf_win32_errno_from_wsa(WSAGetLastError());
    return -1;
}
