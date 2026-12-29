/*
 * POSIX system services that native Windows lacks. Included by win32_compat.h.
 */
#ifndef IPERF_WIN32_SYSTEM_H
#define IPERF_WIN32_SYSTEM_H

#include <pthread.h>
#include <stdio.h>
#include <time.h>

struct option;                  /* from <getopt.h> */

/* <sys/mman.h>: private memory only, which is all iperf3 needs. */
#define PROT_READ  1
#define PROT_WRITE 2
#define MAP_SHARED 1
#define MAP_FAILED ((void *) -1)
void *mmap(void *addr, size_t len, int prot, int flags, int fd, off_t offset);
int munmap(void *addr, size_t len);     /* always frees the whole block */

/* <sys/resource.h> */
#define RUSAGE_SELF 0
struct rusage {
    struct timeval ru_utime;
    struct timeval ru_stime;
};
int getrusage(int who, struct rusage *usage);

/* <sys/utsname.h> */
struct utsname {
    char sysname[16];
    char nodename[256];
    char release[32];
    char version[32];
    char machine[16];
};
int uname(struct utsname *name);

/* <termios.h>: only for turning echo off while a password is typed. */
#define ECHO      1u
#define TCSAFLUSH 2
struct termios {
    unsigned c_lflag;
};
int tcgetattr(int fd, struct termios *t);
int tcsetattr(int fd, int actions, const struct termios *t);

/* Only sig 0: does the process exist, and run iperf3, as far as its file name
 * says? */
int kill(pid_t pid, int sig);
const char *strsignal(int sig);
ssize_t getline(char **buf, size_t *bufsiz, FILE *fp);    /* UTF-8 from a console */
/* -D. daemon() starts the program again in the background and waits there until
 * that process is ready: it returns 0 in the new process and never in the first. */
int daemon(int nochdir, int noclose);
void iperf_win32_daemon_ready(void);    /* the server listens; else does nothing */
void iperf_win32_daemon_report(const char *message);    /* an error before that */

void iperf_win32_version_details(void); /* OpenSSL version and Git commit */
/* open() with O_WRONLY|O_CREAT|O_TRUNC|O_NOFOLLOW, which Windows lacks: a
 * link, or any other reparse point, is refused with ELOOP. */
int iperf_win32_open_nofollow(const char *path);
/* The file name of a process; process is a handle to it, or NULL. */
const wchar_t *iperf_win32_process_name(unsigned long pid, void *process);
void iperf_win32_full_speed(void);       /* opt out of power throttling */
void iperf_win32_utf8_console(void);    /* until the process ends */
void iperf_win32_restore_console(void); /* safe to repeat, on any thread */
int iperf_win32_fine_timer(int on);     /* a 1 ms timer period; safe to repeat; was it on? */
int iperf_win32_entropy(void *out, size_t len);
clock_t iperf_win32_clock(void);        /* CPU time; Windows clock() is not */
size_t iperf_win32_strftime(char *out, size_t size, const char *format, const struct tm *tm);
int iperf_win32_nanosleep(const struct timespec *req, struct timespec *rem);
int iperf_win32_timeout_connect(int s, const struct sockaddr *addr, socklen_t len, int timeout_ms);

/*
 * Options. iperf_win32_unavailable() returns the name of the first option on the
 * command line that this exe never has, or NULL. It takes iperf3's option tables,
 * to know which options have a value. The name it returns, or one given to
 * iperf_win32_refuse(), is what the message for IEUNIMP names.
 */
const char *iperf_win32_unavailable(int argc, char **argv, const char *shortopts,
                                    const struct option *longopts);
void iperf_win32_refuse(const char *option);
const char *iperf_win32_refused(void);
/* Say something where a server's messages go, without breaking -J output. */
struct iperf_test;
void iperf_win32_server_note(struct iperf_test *test, const char *text);

#endif /* IPERF_WIN32_SYSTEM_H */
