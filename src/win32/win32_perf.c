/*
 * Keeping Windows from slowing iperf3 down.
 */
#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"

#include <timeapi.h>

static void
opt_out(ULONG limits)
{
    PROCESS_POWER_THROTTLING_STATE t = { PROCESS_POWER_THROTTLING_CURRENT_VERSION, limits, 0 };

    SetProcessInformation(GetCurrentProcess(), ProcessPowerThrottling, &t, sizeof(t));
}

/*
 * Without this, waits end only every 15.6 ms, so that reporting intervals and
 * the end of a test are late. A test turns it on and off again, so that an idle
 * server, or a program that runs several clients, does not hold it. Returns
 * whether it was on.
 */
int
iperf_win32_fine_timer(int on)
{
    static volatile LONG fine;
    int was;

    on = on != 0;
    if ((was = InterlockedExchange(&fine, on)) == on)
        return was;                     /* each Begin needs exactly one End */
    if (on) {
        iperf_win32_rearm_wake();       /* a new test */
        timeBeginPeriod(1);
    } else
        timeEndPeriod(1);
    return was;
}

/*
 * A process of a minimized or hidden window can be moved to slow CPUs, and have
 * its timer resolution ignored, which spoils the results of a test.
 *
 * Each call replaces the one before, so the second names both limits. Windows 10
 * does not know the one for the timer and refuses that call, which leaves the
 * first in force.
 */
void
iperf_win32_full_speed(void)
{
    opt_out(PROCESS_POWER_THROTTLING_EXECUTION_SPEED);
    opt_out(PROCESS_POWER_THROTTLING_EXECUTION_SPEED |
            PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION);
}
