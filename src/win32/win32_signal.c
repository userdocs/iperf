/*
 * Ctrl+C, and stopping threads, on native Windows.
 */
#include "iperf_config.h"

#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"
#include "iperf.h"

#include <signal.h>

/* The flags that stop the calling stream thread; NULL on other threads. */
static __thread volatile int *worker_stream_done, *worker_test_done;

int
iperf_win32_worker_begin(int s, volatile int *stream_done, volatile int *test_done)
{
    worker_stream_done = stream_done;
    worker_test_done = test_done;
    iperf_win32_fine_timer(1);          /* the first of a test also re-arms */
    iperf_win32_udp_worker(s);
    return iperf_win32_setnonblocking(s, 1);
}

int
iperf_win32_worker_begun(void)
{
    return worker_stream_done != NULL;
}

int
iperf_win32_worker_stopped(void)
{
    return iperf_win32_worker_begun() && (*worker_stream_done || *worker_test_done);
}

/* Signalled when a stream is stopped, so that a sleeping thread looks at its
 * flags at once. It stays so until the next test: other streams may go on. */
static INIT_ONCE wake_once = INIT_ONCE_STATIC_INIT;
static HANDLE wake_event;

static BOOL CALLBACK
create_wake_event(PINIT_ONCE once, PVOID parameter, PVOID *context)
{
    (void) once, (void) parameter, (void) context;
    wake_event = CreateEventW(NULL, TRUE, FALSE, NULL);
    return wake_event != NULL;
}

/* NULL if there is none; sleeps then end only by the timer. */
static HANDLE
get_wake_event(void)
{
    return InitOnceExecuteOnce(&wake_once, create_wake_event, NULL, NULL) ? wake_event : NULL;
}

void
iperf_win32_wake_workers(void)
{
    HANDLE event = get_wake_event();

    if (event != NULL)
        SetEvent(event);
}

void
iperf_win32_rearm_wake(void)
{
    HANDLE event = get_wake_event();

    if (event != NULL)
        ResetEvent(event);
}

/*
 * Stop the threads that send and wait for them, so that their totals stand
 * still. Whoever joins later finds thread_created cleared.
 */
void
iperf_win32_stop_senders(struct iperf_test *test)
{
    struct iperf_stream *sp;

    SLIST_FOREACH(sp, &test->streams, streams)
        if (sp->sender)
            sp->done = 1;               /* all of them at the same time */
    iperf_win32_wake_workers();         /* end their pacing sleeps */
    SLIST_FOREACH(sp, &test->streams, streams)
        if (sp->sender && sp->thread_created == 1 && pthread_join(sp->thr, NULL) == 0)
            sp->thread_created = 0;
}

/* Has data arrived on this TCP socket that nothing has read yet? */
static int
tcp_unread(int s)
{
    int type = 0, len = sizeof(type);
    u_long unread = 0;

    if (getsockopt(s, SOL_SOCKET, SO_TYPE, (char *) &type, &len) != 0 || type != SOCK_STREAM)
        return 0;
    return ioctlsocket(s, FIONREAD, &unread) == 0 && unread != 0;
}

/*
 * The client has said that it sent everything, and the server is about to
 * close the sockets of the streams, which discards what their threads have not
 * read. For a test that writes what it receives to a file (-F), wait until
 * those threads have read all that has arrived, or the file can lack its end:
 * the client ends the test within milliseconds of its last send. Call this
 * while the threads still run, before the test is marked as done. The wait has
 * a limit, for a thread that no longer reads.
 */
#define DRAIN_WAIT_MS 500

void
iperf_win32_drain_receivers(struct iperf_test *test)
{
    ULONGLONG start = GetTickCount64();
    struct iperf_stream *sp;
    int unread;

    if (test->diskfile_name == NULL)
        return;
    for (;;) {
        unread = 0;
        SLIST_FOREACH(sp, &test->streams, streams)
            if (!sp->sender && sp->thread_created == 1 && tcp_unread(sp->socket))
                unread = 1;
        if (!unread || GetTickCount64() - start >= DRAIN_WAIT_MS)
            return;
        Sleep(1);
    }
}

/*
 * Sleep so that a stream thread that is pacing its sends can be stopped:
 * iperf_win32_wake_workers() ends the sleep at once, and the slices catch flags
 * that are set without it. The high-resolution timer keeps short sleeps short;
 * the normal one is only accurate to about 16 ms.
 */
#define SLEEP_SLICE 1000000LL           /* 100 ms, in units of 100 ns */

int
iperf_win32_nanosleep(const struct timespec *req, struct timespec *rem)
{
    long long left = req->tv_sec * 10000000LL + (req->tv_nsec + 99) / 100;
    LARGE_INTEGER due;
    HANDLE timer, wake[2];
    DWORD woken;
    int r = 0;

    (void) rem;
    timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    if (timer == NULL)
        timer = CreateWaitableTimerExW(NULL, NULL, 0, TIMER_ALL_ACCESS);
    if (timer == NULL) {
        errno = ENOMEM;
        return -1;
    }
    wake[0] = timer;
    wake[1] = get_wake_event();
    while (left > 0) {
        if (iperf_win32_worker_stopped()) {
            errno = EINTR;
            r = -1;
            break;
        }
        due.QuadPart = -(left > SLEEP_SLICE ? SLEEP_SLICE : left);     /* negative: from now */
        left += due.QuadPart;
        woken = WAIT_FAILED;
        if (SetWaitableTimer(timer, &due, 0, NULL, NULL, FALSE))
            woken = WaitForMultipleObjects(wake[1] != NULL ? 2 : 1, wake, FALSE, INFINITE);
        if (woken == WAIT_OBJECT_0 + 1) {
            /* A stream was stopped. If not this one, sleep on. */
            if (iperf_win32_worker_stopped()) {
                errno = EINTR;
                r = -1;
                break;
            }
            woken = WaitForSingleObject(timer, INFINITE);
        }
        if (woken != WAIT_OBJECT_0) {
            errno = EINVAL;
            r = -1;
            break;
        }
    }
    CloseHandle(timer);
    return r;
}

/* ----------------------------------------------------------------- Ctrl+C */

/* Windows ends the process about 5 s after a close event, or as soon as the
 * handler returns. */
#define CLOSE_WAIT_MS 4500
/* A second Ctrl+C ends the process, but not before the stop that the first one
 * began has had this long: it tells the peer and then prints its report, which
 * would be lost. A program that is stuck ends all the same. */
#define SECOND_WAIT_MS 2000

static void (*volatile signal_handler)(int);
static DWORD signal_thread;
static volatile LONG pending_signal;
static volatile LONG64 first_event;     /* when the stop began, by GetTickCount64() */
static volatile LONG64 second_event;    /* the first_event that a second one followed */
static int handling_signal;

/*
 * A second Ctrl+C came: end the process as Windows would have, once the stop
 * has had its time. On a thread of its own, not in the handler of the event:
 * with the wait there, a program whose stop took a moment was seen to end only
 * when the 2 s were over.
 */
static DWORD WINAPI
end_after_second_event(LPVOID arg)
{
    LONG64 first = second_event, waited = (LONG64) GetTickCount64() - first;

    (void) arg;
    if (first == 0)
        return 0;
    if (waited >= 0 && waited < SECOND_WAIT_MS)
        Sleep((DWORD) (SECOND_WAIT_MS - waited));
    if (first_event == first && second_event == first) {    /* still that stop */
        iperf_win32_restore_console();
        ExitProcess((UINT) STATUS_CONTROL_C_EXIT);
    }
    return 0;
}

BOOL WINAPI
iperf_win32_on_console_event(DWORD type)
{
    int interrupt = type == CTRL_C_EVENT || type == CTRL_BREAK_EVENT;
    LONG64 now = (LONG64) GetTickCount64(), first;
    HANDLE thread;
    LONG earlier;

    if (type == CTRL_LOGOFF_EVENT)      /* a service gets it when any user signs out */
        return TRUE;
    earlier = InterlockedCompareExchange(&pending_signal, interrupt ? SIGINT : SIGTERM, 0);
    if (earlier == 0)
        InterlockedExchange64(&first_event, now);       /* a stop begins */
    if (interrupt) {
        if (earlier == 0)
            return TRUE;
        /* Pressed again, for the first time in this stop. */
        first = first_event;
        if (first != 0 && InterlockedExchange64(&second_event, first) != first) {
            thread = CreateThread(NULL, 0, end_after_second_event, NULL, 0, NULL);
            if (thread == NULL)
                return FALSE;           /* let Windows end the process now */
            CloseHandle(thread);
        }
        return TRUE;
    }
    Sleep(CLOSE_WAIT_MS);
    iperf_win32_restore_console();      /* Windows ends the process now */
    return TRUE;
}

void
iperf_win32_catch_sigend(void (*handler)(int))
{
    SetConsoleCtrlHandler(iperf_win32_on_console_event, FALSE);
    signal_handler = NULL;
    first_event = 0;
    second_event = 0;
    pending_signal = 0;
    handling_signal = 0;
    SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_NORMAL);
    if (handler != SIG_DFL) {
        signal_handler = handler;
        signal_thread = GetCurrentThreadId();
        SetConsoleCtrlHandler(iperf_win32_on_console_event, TRUE);
        /* This thread runs the timers and the control connection, and mostly
         * waits. Windows would otherwise let many busy stream threads keep it
         * from running for seconds, and tests would end late. */
        SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST);
    }
}

int
iperf_win32_catches_signals(void)
{
    return signal_handler != NULL && GetCurrentThreadId() == signal_thread;
}

/* Is this thread inside the handler? iperf3's ends the program from there. */
int
iperf_win32_handles_signal(void)
{
    return iperf_win32_catches_signals() && handling_signal;
}

void
iperf_win32_check_signal(void)
{
    if (!iperf_win32_catches_signals() || pending_signal == 0 || handling_signal)
        return;
    handling_signal = 1;
    signal_handler((int) pending_signal);       /* iperf3's does not return */
    handling_signal = 0;
    /* The stop is over. In this order: an event in between begins a new stop,
     * with a new time, and what was to end the old one finds that. */
    pending_signal = 0;
    second_event = 0;
}
