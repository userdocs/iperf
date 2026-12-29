/* For the case planted_dll of test.ps1: one false DLL that stands beside the exe
 * under many names. If it is loaded it writes who asked for it to a file. */
#include <windows.h>
#include <stdio.h>
#include <string.h>
#define FRAMES 62

/* DllMain runs under the loader lock, so one at a time, and no large frames. */
static char text[FRAMES * 3072 + 16];

void
planted_stub(void)
{
}

/* The addresses on the stack, from here outwards: how many of at most FRAMES. */
static int
walk_stack(void **stack)
{
#ifdef __aarch64__
    /* On ARM64, CaptureStackBackTrace left out the caller of every function
     * that keeps no frame pointer, as clang's do unless told otherwise
     * (measured in runs 52389045799 and 52409509363 on GitHub; that it
     * follows the frame pointers is assumed from that). The unwind data,
     * which Windows itself uses to find the handler of an exception, tells
     * the caller of every function: in the second run this walk showed the
     * exe behind outsider.dll where the other did not. */
    static CONTEXT context;
    PRUNTIME_FUNCTION function;
    ULONG_PTR base, frame, pc;
    PVOID data;
    int frames = 0;

    RtlCaptureContext(&context);
    while (frames < FRAMES && context.Pc != 0) {
        stack[frames++] = (void *) context.Pc;
        /* After the first, an address is where a call returns to, and control
         * left that function one instruction before it. */
        pc = context.Pc;
        if (context.ContextFlags & CONTEXT_UNWOUND_TO_CALL)
            pc -= 4;
        function = RtlLookupFunctionEntry(pc, &base, NULL);
        /* Code without unwind data, as a hook may write it: its caller
         * cannot be told, and the stack ends here. */
        if (function == NULL)
            break;
        RtlVirtualUnwind(UNW_FLAG_NHANDLER, base, pc, function, &context, &data, &frame, NULL);
    }
    return frames;
#else
    return CaptureStackBackTrace(0, FRAMES, stack, NULL);
#endif
}

/* The module of each frame of the stack, from here outwards, a line each. */
static void
list_stack(void)
{
    static wchar_t path[1024];
    void *stack[FRAMES];
    HMODULE module;
    DWORD length;
    char *end = text;
    int frames, i;

    frames = walk_stack(stack);
    for (i = 0; i < frames; i++) {
        if (!GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, (LPCSTR) stack[i], &module)) {
            strcpy(end, "?");
        } else {
            /* "!": a module whose path cannot be told. */
            length = GetModuleFileNameW(module, path, 1024);
            if (length == 0 || length >= 1024 ||
                !WideCharToMultiByte(CP_UTF8, 0, path, -1, end, 3072, NULL, NULL))
                strcpy(end, "!");
        }
        end += strlen(end);
        *end++ = '\n';
    }
    strcpy(end, frames == FRAMES ? "cut\nend\n" : "end\n");
}

BOOL WINAPI
DllMain(HINSTANCE dll, DWORD reason, LPVOID reserved)
{
    wchar_t path[MAX_PATH + 8];
    HANDLE file;
    DWORD written;

    (void) reserved;
    if (reason == DLL_PROCESS_ATTACH && GetModuleFileNameW(dll, path, MAX_PATH)) {
        wcscat(path, L".loaded");
        list_stack();
        file = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL,
                           OPEN_ALWAYS, 0, NULL);
        WriteFile(file, text, strlen(text), &written, NULL);
        CloseHandle(file);
    }
    return TRUE;
}
