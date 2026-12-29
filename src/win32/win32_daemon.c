/*
 * -D on native Windows, which has no fork(). The same command line is started
 * again as a process without a console, and the first process waits until that
 * one listens. The background process has a hidden window, so that a plain
 * "taskkill /PID" closes it as closing a console would.
 */
#define IPERF_WIN32_NO_REDIRECT
#include "win32_compat.h"

#include <direct.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

/* Set for the background process only: the number of its end of the pipe. */
#define DAEMON_VAR L"IPERF3_WIN32_DAEMON"

/* A background process that has not yet said that it is ready. */
static int starting;

/* ------------------------------------------------------- the first process */

static void *volatile background;
static volatile LONG interrupted;

/*
 * The first process never goes back to iperf3, which would delete the -I file of
 * a server that another process started.
 */
static void __attribute__ ((noreturn))
end_first(UINT code)
{
    fflush(stdout);
    fflush(stderr);
    iperf_win32_restore_console();      /* ExitProcess skips atexit() */
    ExitProcess(code);
}

static void __attribute__ ((noreturn))
cannot_start(const char *what)
{
    fprintf(stderr, "iperf3: error - unable to become a daemon: %s failed with Windows error %lu\n",
            what, GetLastError());
    end_first(1);
}

/* Ctrl+C while the first process waits. The pipe then ends. */
static BOOL WINAPI
stop_background(DWORD type)
{
    HANDLE process;

    if (type == CTRL_LOGOFF_EVENT)
        return FALSE;
    InterlockedExchange(&interrupted, 1);
    process = InterlockedCompareExchangePointer(&background, NULL, NULL);
    if (process != NULL)
        TerminateProcess(process, 1);
    return TRUE;
}

static void __attribute__ ((noreturn))
start_and_wait(void)
{
    static wchar_t exe[32768];
    static char said[16384];
    SECURITY_ATTRIBUTES inherit = { sizeof(inherit), NULL, TRUE };
    STARTUPINFOEXW si;
    PROCESS_INFORMATION pi;
    HANDLE from, to;
    SIZE_T size = 0;
    size_t used = 0;
    wchar_t number[32], *command;
    char piece[512];
    int ready = 0;
    DWORD n;

    if (!CreatePipe(&from, &to, &inherit, 0) || !SetHandleInformation(from, HANDLE_FLAG_INHERIT, 0))
        cannot_start("creating a pipe");
    n = GetModuleFileNameW(NULL, exe, sizeof(exe) / sizeof(exe[0]));
    if (n == 0 || n == sizeof(exe) / sizeof(exe[0]))
        cannot_start("finding the program");

    memset(&si, 0, sizeof(si));
    si.StartupInfo.cb = sizeof(si);
    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdError = to;
    /* Inherit the pipe and nothing else: a handle of whoever reads our output
     * would keep it waiting for as long as the server runs. */
    InitializeProcThreadAttributeList(NULL, 1, 0, &size);
    si.lpAttributeList = malloc(size);
    command = _wcsdup(GetCommandLineW());       /* CreateProcessW writes to it */
    _snwprintf(number, sizeof(number) / sizeof(number[0]), L"%llu", (unsigned long long) (uintptr_t) to);
    /* Neither of the two sets GetLastError(). */
    if (command == NULL || si.lpAttributeList == NULL) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        cannot_start("preparing the background process");
    }
    if (!InitializeProcThreadAttributeList(si.lpAttributeList, 1, 0, &size) ||
        !UpdateProcThreadAttribute(si.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                   &to, sizeof(to), NULL, NULL) ||
        !SetEnvironmentVariableW(DAEMON_VAR, number))
        cannot_start("preparing the background process");

    SetConsoleCtrlHandler(stop_background, TRUE);
    if (!CreateProcessW(exe, command, NULL, NULL, TRUE,
                        DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | EXTENDED_STARTUPINFO_PRESENT,
                        NULL, NULL, &si.StartupInfo, &pi))
        cannot_start("starting the background process");
    CloseHandle(to);                    /* so that the pipe ends with that process */
    InterlockedExchangePointer(&background, pi.hProcess);
    if (interrupted)
        TerminateProcess(pi.hProcess, 1);

    /* The pipe carries what goes wrong, then one byte 0 when the server listens. */
    while (!ready && ReadFile(from, piece, sizeof(piece), &n, NULL) && n > 0) {
        const char *zero = memchr(piece, '\0', n);

        if (zero != NULL) {
            ready = 1;
            n = (DWORD) (zero - piece);
        }
        if (n > sizeof(said) - used)
            n = (DWORD) (sizeof(said) - used);
        memcpy(said + used, piece, n);
        used += n;
    }
    if (ready && !interrupted)
        end_first(0);

    WaitForSingleObject(pi.hProcess, 5000);     /* let it close its files */
    if (used > 0)
        WriteFile(GetStdHandle(STD_ERROR_HANDLE), said, (DWORD) used, &n, NULL);
    if (interrupted)
        fprintf(stderr, "iperf3: interrupt - the background server was stopped\n");
    else if (used == 0)
        fprintf(stderr, "iperf3: error - unable to become a daemon: it ended without a reason\n");
    end_first(1);
}

/* -------------------------------------------------- the background process */

static HANDLE window_made;
static HWND hidden_window;

static LRESULT CALLBACK
window_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
    if (message == WM_CLOSE || (message == WM_ENDSESSION && wparam)) {
        /* The same as closing a console: the main thread has some seconds to
         * end the program. A console's process then ends in any case. */
        iperf_win32_on_console_event(CTRL_CLOSE_EVENT);
        ExitProcess(1);
    }
    return DefWindowProcW(window, message, wparam, lparam);
}

/* A top-level window, never shown: taskkill looks for those. */
static unsigned __stdcall
window_thread(void *unused)
{
    WNDCLASSW wc = { .lpfnWndProc = window_proc, .lpszClassName = L"iperf3" };
    MSG msg;

    (void) unused;
    wc.hInstance = GetModuleHandleW(NULL);
    if (RegisterClassW(&wc))
        hidden_window = CreateWindowExW(0, wc.lpszClassName, L"iperf3", WS_OVERLAPPED,
                                        0, 0, 0, 0, NULL, NULL, wc.hInstance, NULL);
    SetEvent(window_made);
    while (hidden_window != NULL && GetMessageW(&msg, NULL, 0, 0) > 0)
        DispatchMessageW(&msg);
    return 0;
}

/* Failures end the process here, for the same reason as in the first one. */
static void
become_background(const wchar_t *number, int nochdir, int noclose)
{
    HANDLE pipe = (HANDLE) (uintptr_t) _wcstoui64(number, NULL, 10);
    uintptr_t thread;

    _wputenv_s(DAEMON_VAR, L"");        /* removes it */
    if (GetFileType(pipe) != FILE_TYPE_PIPE || pipe != GetStdHandle(STD_ERROR_HANDLE)) {
        fprintf(stderr, "iperf3: error - unable to become a daemon: IPERF3_WIN32_DAEMON is set\n");
        end_first(1);           /* the user's console: main() set UTF-8 in it */
    }
    if (!nochdir)
        (void) _chdir("\\");
    /* There is no console: what is not written to the log goes nowhere. */
    if (!noclose && (freopen("NUL", "r", stdin) == NULL || freopen("NUL", "w", stdout) == NULL)) {
        fprintf(stderr, "iperf3: error - unable to become a daemon: cannot open NUL\n");
        ExitProcess(1);
    }
    /* This thread does not keep the process alive when main() returns. */
    window_made = CreateEventW(NULL, TRUE, FALSE, NULL);
    thread = window_made == NULL ? 0 : _beginthreadex(NULL, 0, window_thread, NULL, 0, NULL);
    if (thread != 0)
        WaitForSingleObject(window_made, INFINITE);
    if (hidden_window == NULL) {
        fprintf(stderr, "iperf3: error - unable to become a daemon: cannot create its window\n");
        ExitProcess(1);
    }
    CloseHandle((HANDLE) thread);
    CloseHandle(window_made);
    starting = 1;
}

/* Returns 0 in the background process. It does not return in the first one. */
int
daemon(int nochdir, int noclose)
{
    wchar_t number[32];
    DWORD n = GetEnvironmentVariableW(DAEMON_VAR, number, sizeof(number) / sizeof(number[0]));

    if (n == 0 || n >= sizeof(number) / sizeof(number[0]))
        start_and_wait();
    become_background(number, nochdir, noclose);
    return 0;
}

void
iperf_win32_daemon_ready(void)
{
    if (!starting)
        return;
    starting = 0;
    fputc('\0', stderr);
    fflush(stderr);
    (void) freopen("NUL", "w", stderr);         /* closes the pipe */
}

void
iperf_win32_daemon_report(const char *message)
{
    if (starting) {
        fprintf(stderr, "iperf3: %s\n", message);
        fflush(stderr);
    }
}
