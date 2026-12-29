/*
 * POSIX system services for native Windows builds.
 */
#define IPERF_WIN32_NO_REDIRECT
#include "iperf_config.h"
#include "win32_compat.h"

#include <bcrypt.h>
#include <io.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tlhelp32.h>
#if defined(HAVE_SSL)
#include <openssl/crypto.h>
#endif
/* build.sh writes this in its build folder; without build.sh there is none. */
#if __has_include("win32_commit.h")
#include "win32_commit.h"
#endif

/* ---------------------------------------------------------------- version */

/* What --version says on Windows besides what it says everywhere. */
void
iperf_win32_version_details(void)
{
#if defined(HAVE_SSL)
    printf("%s\n", OpenSSL_version(OPENSSL_VERSION));
#endif
#if defined(IPERF_WIN32_COMMIT)
    printf("Git commit: %s\n", IPERF_WIN32_COMMIT);
#endif
}

/* ------------------------------------------------------------------ files */

/* The C library follows a link. This opens the link itself, to refuse it. */
int
iperf_win32_open_nofollow(const char *path)
{
    BY_HANDLE_FILE_INFORMATION info;
    DWORD attributes, error;
    HANDLE file;
    int fd, err, disk;

    file = CreateFileA(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                       OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT, NULL);
    if (file == INVALID_HANDLE_VALUE) {
        /* A junction is a folder, which cannot be opened like this. */
        error = GetLastError();
        attributes = GetFileAttributesA(path);
        if (attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_REPARSE_POINT))
            errno = ELOOP;
        else
            errno = error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND ||
                    error == ERROR_INVALID_NAME ? ENOENT : EACCES;
        return -1;
    }
    /* A device such as NUL is no link and has no length. */
    disk = GetFileType(file) == FILE_TYPE_DISK;
    if (disk && !GetFileInformationByHandle(file, &info))
        err = EACCES;
    else if (disk && (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT))
        err = ELOOP;
    else if (disk && !SetEndOfFile(file))   /* empty it: the position is its start */
        err = EACCES;
    else if ((fd = _open_osfhandle((intptr_t) file, 0)) >= 0)
        return fd;              /* close() closes the handle too */
    else
        err = errno;
    CloseHandle(file);
    errno = err;
    return -1;
}

/* ----------------------------------------------------------------- memory */

void *
mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset)
{
    void *p;

    (void) addr; (void) prot; (void) flags; (void) fd; (void) offset;
    p = VirtualAlloc(NULL, len, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (p == NULL) {
        errno = ENOMEM;
        return MAP_FAILED;
    }
    return p;
}

int
munmap(void *addr, size_t len)
{
    (void) len;
    if (!VirtualFree(addr, 0, MEM_RELEASE)) {
        errno = EINVAL;
        return -1;
    }
    return 0;
}

int
iperf_win32_entropy(void *out, size_t len)
{
    unsigned char *p = out;

    while (len > 0) {
        ULONG n = len > INT_MAX ? INT_MAX : (ULONG) len;

        if (BCryptGenRandom(NULL, p, n, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
            errno = EIO;
            return -1;
        }
        p += n;
        len -= n;
    }
    return 0;
}

/* ------------------------------------------------------------------- time */

static unsigned long long
filetime_us(FILETIME t)
{
    return (((unsigned long long) t.dwHighDateTime << 32) | t.dwLowDateTime) / 10;
}

int
getrusage(int who, struct rusage *usage)
{
    FILETIME created, exited, kernel, user;
    unsigned long long us;

    (void) who;
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) {
        errno = EINVAL;
        return -1;
    }
    us = filetime_us(user);
    usage->ru_utime.tv_sec = (long) (us / 1000000);
    usage->ru_utime.tv_usec = (long) (us % 1000000);
    us = filetime_us(kernel);
    usage->ru_stime.tv_sec = (long) (us / 1000000);
    usage->ru_stime.tv_usec = (long) (us % 1000000);
    return 0;
}

clock_t
iperf_win32_clock(void)
{
    struct rusage u;

    if (getrusage(RUSAGE_SELF, &u) < 0)
        return (clock_t) -1;
    return (clock_t) ((u.ru_utime.tv_sec + u.ru_stime.tv_sec) * CLOCKS_PER_SEC +
        (long long) (u.ru_utime.tv_usec + u.ru_stime.tv_usec) * CLOCKS_PER_SEC / 1000000);
}

/* ----------------------------------------------------------------- system */

int
uname(struct utsname *name)
{
    typedef LONG (WINAPI *get_version_fn)(OSVERSIONINFOW *);
    OSVERSIONINFOW v = { .dwOSVersionInfoSize = sizeof(v) };
    /* Unlike GetVersionEx, this reports the real version without a manifest. */
    get_version_fn get_version = (get_version_fn) (void *)
        GetProcAddress(GetModuleHandleA("ntdll.dll"), "RtlGetVersion");
    DWORD len = sizeof(name->nodename);
    SYSTEM_INFO info;

    memset(name, 0, sizeof(*name));
    if (get_version != NULL)
        get_version(&v);
    snprintf(name->sysname, sizeof(name->sysname), "Windows");
    snprintf(name->release, sizeof(name->release), "%lu.%lu.%lu",
             v.dwMajorVersion, v.dwMinorVersion, v.dwBuildNumber);
    snprintf(name->version, sizeof(name->version), "native");
    if (!GetComputerNameExA(ComputerNameDnsHostname, name->nodename, &len))
        snprintf(name->nodename, sizeof(name->nodename), "unknown");
    GetNativeSystemInfo(&info);
    snprintf(name->machine, sizeof(name->machine), "%s",
             info.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_AMD64 ? "x86_64" :
             info.wProcessorArchitecture == PROCESSOR_ARCHITECTURE_ARM64 ? "aarch64" : "unknown");
    return 0;
}

/* The file name of a process in the list of all of them, which needs no access to
 * the process. NULL if it is not there. */
static const wchar_t *
listed_name(DWORD pid)
{
    static PROCESSENTRY32W entry;
    HANDLE list = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    const wchar_t *name = NULL;
    BOOL more;

    if (list == INVALID_HANDLE_VALUE)
        return NULL;
    entry.dwSize = sizeof(entry);
    for (more = Process32FirstW(list, &entry); more; more = Process32NextW(list, &entry))
        if (entry.th32ProcessID == pid) {
            name = entry.szExeFile;
            break;
        }
    CloseHandle(list);
    return name;
}

const wchar_t *
iperf_win32_process_name(unsigned long pid, void *process)
{
    static wchar_t path[32768];
    DWORD size = 32768;
    const wchar_t *name = NULL;

    if (process != NULL && QueryFullProcessImageNameW(process, 0, path, &size))
        name = wcsrchr(path, L'\\');
    /* No name from the process: another user's, or one of Windows, which may
     * have no file even when it can be opened. */
    return name != NULL ? name + 1 : listed_name(pid);
}

/*
 * Whether this process runs iperf3: a program with the file name of this one, or
 * one that starts with "iperf3". A PID file can outlive its server, and Windows
 * soon gives the number to another program. Yes if Windows will not say.
 */
static int
is_iperf3(DWORD pid)
{
    static wchar_t own[32768];
    DWORD own_size = 32768;
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    const wchar_t *name = iperf_win32_process_name(pid, process);

    if (process != NULL)
        CloseHandle(process);
    if (name == NULL || _wcsnicmp(name, L"iperf3", 6) == 0 ||
        !QueryFullProcessImageNameW(GetCurrentProcess(), 0, own, &own_size))
        return 1;
    return CompareStringOrdinal(wcsrchr(own, L'\\') + 1, -1, name, -1, TRUE) == CSTR_EQUAL;
}

int
kill(pid_t pid, int sig)
{
    HANDLE process;
    DWORD state;

    if (sig != 0) {
        errno = ENOSYS;
        return -1;
    }
    /* An old PID file can hold the number that this process got: it is not
     * another instance. */
    if ((DWORD) pid == GetCurrentProcessId() || !is_iperf3((DWORD) pid)) {
        errno = ESRCH;
        return -1;
    }
    process = OpenProcess(SYNCHRONIZE, FALSE, (DWORD) pid);
    if (process == NULL) {
        if (GetLastError() == ERROR_ACCESS_DENIED)
            return 0;                   /* it exists, but is not ours */
        errno = ESRCH;
        return -1;
    }
    /* A finished process stays visible while anything has it open. */
    state = WaitForSingleObject(process, 0);
    CloseHandle(process);
    if (state == WAIT_TIMEOUT)
        return 0;
    errno = ESRCH;
    return -1;
}

const char *
strsignal(int sig)
{
    switch (sig) {
        case SIGINT: return "Interrupt";
        case SIGTERM: return "Terminated";
        default: return "Unknown signal";
    }
}

/* ---------------------------------------------------------------- console */

static UINT old_code_page;              /* 0 if it was not changed */
/* A console whose echo tcsetattr() has turned off, for a password; else NULL. */
static HANDLE volatile echo_off;

/* May run twice, and on the console handler's thread while another one prints or
 * exits: it only ever sets the same values. */
void
iperf_win32_restore_console(void)
{
    HANDLE console = echo_off;
    DWORD mode;

    if (console != NULL && GetConsoleMode(console, &mode))
        SetConsoleMode(console, mode | ENABLE_ECHO_INPUT);
    if (old_code_page != 0)
        SetConsoleOutputCP(old_code_page);
}

/* The process is about to end: a second Ctrl+C, or one while none is caught. */
static BOOL WINAPI
restore_on_console_event(DWORD type)
{
    (void) type;
    iperf_win32_restore_console();
    return FALSE;                       /* go on as without this handler */
}

/* Put the console back when the process ends, however it does. */
static void
restore_at_end(void)
{
    static LONG added;

    if (InterlockedExchange(&added, 1) != 0)
        return;
    atexit(iperf_win32_restore_console);
    SetConsoleCtrlHandler(restore_on_console_event, TRUE);
}

/*
 * iperf3's text is UTF-8, which a console shows as such only with that code page.
 * The page belongs to the console and outlives the process, so put it back. If it
 * is UTF-8 already, another iperf3 may have set it and will restore it itself.
 */
void
iperf_win32_utf8_console(void)
{
    DWORD mode;
    UINT code_page;

    if (!GetConsoleMode(GetStdHandle(STD_OUTPUT_HANDLE), &mode) &&
        !GetConsoleMode(GetStdHandle(STD_ERROR_HANDLE), &mode))
        return;
    code_page = GetConsoleOutputCP();
    if (code_page == 0 || code_page == CP_UTF8)
        return;
    old_code_page = code_page;
    restore_at_end();
    SetConsoleOutputCP(CP_UTF8);
}

/* --------------------------------------------------------------- password */

/*
 * iperf3 only reads passwords with this. They must be UTF-8, because the server
 * checks a hash of the bytes, but the C library would give what is typed in the
 * console's own code page.
 */
ssize_t
getline(char **buf, size_t *bufsiz, FILE *fp)
{
    HANDLE console = (HANDLE) _get_osfhandle(_fileno(fp));
    DWORD mode;
    size_t used = 0;
    int is_console = GetConsoleMode(console, &mode) != 0, c = 0;

    /* Callers use the line even if there is none. */
    if (*buf == NULL || *bufsiz == 0) {
        char *p = realloc(*buf, 128);

        if (p == NULL)
            return -1;
        *buf = p;
        *bufsiz = 128;
    }
    (*buf)[0] = '\0';
    do {
        wchar_t typed[512];
        char piece[sizeof(typed) / sizeof(typed[0]) * 3];
        DWORD n = 0;
        int len;

        if (is_console) {
            if (!ReadConsoleW(console, typed, sizeof(typed) / sizeof(typed[0]), &n, NULL) || n == 0)
                return -1;
            len = WideCharToMultiByte(CP_UTF8, 0, typed, (int) n, piece, sizeof(piece), NULL, NULL);
            c = typed[n - 1];
        } else {
            if ((c = getc(fp)) == EOF)
                break;
            piece[0] = (char) c;
            len = 1;
        }
        if (used + len + 1 > *bufsiz) {
            size_t bigger = (used + len + 1) * 2;
            char *p = realloc(*buf, bigger);

            if (p == NULL)
                return -1;
            *buf = p;
            *bufsiz = bigger;
        }
        memcpy(*buf + used, piece, len);
        used += len;
        (*buf)[used] = '\0';
    } while (c != '\n');
    return used > 0 ? (ssize_t) used : -1;
}

int
tcgetattr(int fd, struct termios *t)
{
    DWORD mode;

    if (!GetConsoleMode((HANDLE) _get_osfhandle(fd), &mode)) {
        errno = ENOTTY;
        return -1;
    }
    t->c_lflag = (mode & ENABLE_ECHO_INPUT) ? ECHO : 0;
    return 0;
}

int
tcsetattr(int fd, int actions, const struct termios *t)
{
    HANDLE console = (HANDLE) _get_osfhandle(fd);
    DWORD mode, old;
    int hides;

    if (!GetConsoleMode(console, &mode)) {
        errno = ENOTTY;
        return -1;
    }
    old = mode;
    if (t->c_lflag & ECHO)
        mode |= ENABLE_ECHO_INPUT;
    else
        mode &= ~ENABLE_ECHO_INPUT;
    if (actions == TCSAFLUSH)
        FlushConsoleInputBuffer(console);
    /* The mode is the console's and outlives the process. Should the process end
     * while a password is typed, as by a Ctrl+C that iperf3 does not catch yet,
     * iperf_win32_restore_console() turns echo on again. */
    hides = (old & ENABLE_ECHO_INPUT) && !(mode & ENABLE_ECHO_INPUT);
    if (hides) {
        restore_at_end();
        echo_off = console;
    }
    if (!SetConsoleMode(console, mode)) {
        if (hides)
            echo_off = NULL;
        errno = EINVAL;
        return -1;
    }
    if (mode & ENABLE_ECHO_INPUT)
        echo_off = NULL;
    return 0;
}

/* ------------------------------------------------------------ text of dates */

/*
 * strftime with the additions of Linux that --timestamps is used with: %s, %k,
 * %l, %P, and %- for no padding. As there, what is unknown is copied. The one in
 * Windows' C library gives nothing at all if any part of the format is unknown.
 */
size_t
iperf_win32_strftime(char *out, size_t size, const char *format, const struct tm *tm)
{
    size_t used = 0, len;
    const char *p = format;

    while (*p != '\0') {
        const char *start = p, *copy = start;
        char spec[4], piece[256];
        int unpadded = 0;
        struct tm t = *tm;

        if (*p++ == '%') {
            if (*p == '-') {
                unpadded = 1;
                p++;
            }
            if (*p == 's')
                snprintf(piece, sizeof(piece), "%lld", (long long) mktime(&t));
            else if (*p == 'k')
                snprintf(piece, sizeof(piece), unpadded ? "%d" : "%2d", tm->tm_hour);
            else if (*p == 'l')
                snprintf(piece, sizeof(piece), unpadded ? "%d" : "%2d", (tm->tm_hour + 11) % 12 + 1);
            else if (*p == 'P')
                strcpy(piece, tm->tm_hour < 12 ? "am" : "pm");
            else if (*p != '\0' && strchr("aAbBcCdDeFgGhHIjmMnprRStTuUVwWxXyYzZ%", *p) != NULL) {
                snprintf(spec, sizeof(spec), unpadded ? "%%#%c" : "%%%c", *p);
                piece[0] = '\0';
                strftime(piece, sizeof(piece), spec, tm);
            } else
                goto unknown;
            p++;
            copy = piece;
            len = strlen(piece);
        } else {
          unknown:
            len = p - start;
        }
        if (len >= size - used)
            return 0;
        memcpy(out + used, copy, len);
        used += len;
    }
    if (size == 0)
        return 0;
    out[used] = '\0';
    return used;
}
