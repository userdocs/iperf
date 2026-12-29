/* For the case planted_dll of test.ps1: a program that does nothing against false
 * DLLs beside it. It has one loaded: from main(); with "call" through
 * outsider.dll, which stands for code that other software puts into programs; with
 * "own" the same on a thread of its own, whose stack has one function of this
 * program with Windows' code behind it; with any other word on a thread of
 * outsider.dll's. It names outsider.dll without a path, since main() cannot be
 * given every path. */
#include <windows.h>
#include <string.h>
static LPTHREAD_START_ROUTINE load;

/* Not a jump to load(), which would leave nothing of the exe on the stack. */
static DWORD WINAPI
own_thread(LPVOID unused)
{
    volatile DWORD code = load(unused);

    return code;
}

int
main(int argc, char **argv)
{
    HANDLE thread;
    DWORD code = 1;

    if (argc < 2)
        return LoadLibraryA("cryptbase.dll") ? 0 : 1;
    load = (LPTHREAD_START_ROUTINE) GetProcAddress(LoadLibraryA(".\\outsider.dll"), "load");
    if (load == NULL)
        return 2;
    if (strcmp(argv[1], "call") == 0)
        return load(NULL);
    thread = CreateThread(NULL, 0, strcmp(argv[1], "own") == 0 ? own_thread : load, NULL, 0, NULL);
    if (thread == NULL)
        return 3;
    WaitForSingleObject(thread, INFINITE);
    GetExitCodeThread(thread, &code);
    return code;
}
