/*
 * DLLs come from System32 only, so that a DLL put beside the exe is not loaded.
 *
 * This takes two settings. The load configuration of the exe covers the DLLs
 * that the exe imports; Windows reads it before any code of the exe runs. It
 * does not cover DLLs that are looked for by name while the exe runs, such as
 * cryptbase.dll, which rand_s() needs, and the zlib1.dll that OpenSSL tries.
 * SetDefaultDllDirectories() covers those. It is called from a TLS callback,
 * because a constructor of the MinGW-w64 runtime already calls rand_s() before
 * main().
 *
 * Both have to be in the exe itself, so the object is linked into iperf3.exe,
 * not the library.
 */
#include <windows.h>

/*
 * Nothing in the program refers to it, so say that the linker does, or -flto drops it.
 * clang has no externally_visible: there, used is enough.
 */
#ifdef __clang__
#define LOAD_CONFIG_ATTRIBUTES __attribute__((used))
#else
#define LOAD_CONFIG_ATTRIBUTES __attribute__((used, externally_visible))
#endif

const IMAGE_LOAD_CONFIG_DIRECTORY _load_config_used
    LOAD_CONFIG_ATTRIBUTES = {
    .Size = sizeof(IMAGE_LOAD_CONFIG_DIRECTORY),
    .DependentLoadFlags = LOAD_LIBRARY_SEARCH_SYSTEM32,
};

static void NTAPI
dlls_from_system32(PVOID module, DWORD reason, PVOID reserved)
{
    (void) module;
    (void) reserved;
    if (reason == DLL_PROCESS_ATTACH)
	SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
}

/* Windows calls the functions listed in .CRT$XL*, in the order of the names. */
static const PIMAGE_TLS_CALLBACK tls_callback
    __attribute__((section(".CRT$XLB"), used)) = dlls_from_system32;
