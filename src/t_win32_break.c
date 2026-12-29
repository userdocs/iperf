/*
 * Test helper: run a program and press Ctrl+Break in it.
 *
 * Usage: t_win32_break DELAY_MS PROGRAM [ARGUMENTS...]
 *
 * Exits with the program's own exit code, or 99 if it is still running
 * STOP_LIMIT_MS after the event. Prints how long it took to stop. If BREAK_AFTER
 * is set, the delay starts when a file of that name exists.
 *
 * The program goes with this helper should the helper be stopped before its end.
 *
 * Ctrl+Break is used because Ctrl+C is ignored in a new process group, and
 * without a new group the event would reach the test script too. iperf3 handles
 * both in the same way.
 */
#include <winsock2.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STOP_LIMIT_MS 10000
#define FILE_LIMIT_MS 30000

int
main(int argc, char **argv)
{
    STARTUPINFOA si = { .cb = sizeof(si) };
    PROCESS_INFORMATION pi;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit = {0};
    HANDLE job;
    char command[4096] = "";
    ULONGLONG start, before = 0;
    DWORD code;
    int i;

    if (argc < 3) {
        fprintf(stderr, "usage: t_win32_break DELAY_MS PROGRAM [ARGUMENTS...]\n");
        return 98;
    }
    for (i = 2; i < argc; i++) {
        if (strlen(command) + strlen(argv[i]) + 4 > sizeof(command))
            return 98;
        strcat(command, i > 2 ? " \"" : "\"");
        strcat(command, argv[i]);
        strcat(command, "\"");
    }
    /* The event needs a console. Use our own if there is none. */
    if (GetConsoleWindow() == NULL && GetConsoleCP() == 0)
        AllocConsole();
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    si.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
    si.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    /* In a group of its own, the program gets no Ctrl+C from the caller. A job
     * ends it instead, when the last handle of the job closes with this process. */
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    job = CreateJobObjectA(NULL, NULL);
    if (job == NULL ||
        !SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, sizeof(limit))) {
        fprintf(stderr, "t_win32_break: cannot make a job: error %lu\n", GetLastError());
        return 98;
    }
    if (!CreateProcessA(NULL, command, NULL, NULL, TRUE, CREATE_NEW_PROCESS_GROUP | CREATE_SUSPENDED,
                        NULL, NULL, &si, &pi)) {
        fprintf(stderr, "t_win32_break: cannot start %s: error %lu\n", argv[2], GetLastError());
        return 98;
    }
    if (!AssignProcessToJobObject(job, pi.hProcess)) {
        fprintf(stderr, "t_win32_break: cannot put %s in a job: error %lu\n", argv[2], GetLastError());
        TerminateProcess(pi.hProcess, 98);
        return 98;
    }
    ResumeThread(pi.hThread);
    start = GetTickCount64();
    while (getenv("BREAK_AFTER") != NULL &&
           GetFileAttributesA(getenv("BREAK_AFTER")) == INVALID_FILE_ATTRIBUTES &&
           GetTickCount64() - start < FILE_LIMIT_MS &&
           WaitForSingleObject(pi.hProcess, 50) != WAIT_OBJECT_0)
        ;
    if (WaitForSingleObject(pi.hProcess, atoi(argv[1])) == WAIT_OBJECT_0)
        fprintf(stderr, "t_win32_break: the program ended before the event\n");
    else {
        before = GetTickCount64();
        if (!GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pi.dwProcessId))
            fprintf(stderr, "t_win32_break: cannot send the event: error %lu\n", GetLastError());
    }
    start = GetTickCount64();
    if (before == 0)
        before = start;
    if (WaitForSingleObject(pi.hProcess, STOP_LIMIT_MS) != WAIT_OBJECT_0) {
        TerminateProcess(pi.hProcess, 99);
        code = 99;
    } else {
        /* The ticks are those of GetTickCount64() in any process, so a program
         * that prints its own shows where a slow stop spent its time. */
        fprintf(stderr, "t_win32_break: stopped after %llu ms (the event took %llu ms to send, was sent at tick %llu)\n",
                GetTickCount64() - start, start - before, start);
        GetExitCodeProcess(pi.hProcess, &code);
    }
    /* The end as meant: what the program left running stays, so that a test
     * can see it (test.ps1, case_daemon_break). */
    limit.BasicLimitInformation.LimitFlags = 0;
    SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, sizeof(limit));
    return (int) code;
}
