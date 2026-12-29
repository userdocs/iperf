/* For the case planted_dll of test.ps1: see control.c. */
#include <windows.h>
__declspec(dllexport) DWORD WINAPI
load(LPVOID unused)
{
    (void) unused;
    return LoadLibraryA("cryptbase.dll") == NULL;
}
