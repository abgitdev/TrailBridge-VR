#include <stdint.h>
#include <stdio.h>
#include <windows.h>

typedef void *(*core_factory)(const char *, int *);
typedef int (*version_check)(void *, const char *);
typedef _Bool (*flat_version_check)(const char *);
typedef uint32_t (*init_call)(int *, int, const char *);
typedef uint32_t (*token_call)(void);
typedef void (*shutdown_call)(void);
typedef void *(*generic_call)(const char *, int *);
typedef _Bool (*vulkan_extensions_call)(int, uint32_t, char *, uint32_t *);

int main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: load_smoke.exe openvr_api.dll\n");
        return 2;
    }
    HMODULE dll = LoadLibraryA(argv[1]);
    if (!dll) {
        printf("FAIL: LoadLibrary error %lu\n", GetLastError());
        return 1;
    }
    core_factory factory = (core_factory)GetProcAddress(dll, "VRClientCoreFactory");
    flat_version_check flat = (flat_version_check)GetProcAddress(dll, "VR_IsInterfaceVersionValid");
    if (!factory || !flat || !GetProcAddress(dll, "VRHeadsetView")) {
        printf("FAIL: an export is missing\n");
        return 1;
    }
    int code = -1;
    void *core = factory("IVRClientCore_003", &code);
    if (!core || code != 0) {
        printf("FAIL: VRClientCoreFactory returned %p, code %d\n", core, code);
        return 1;
    }
    version_check check = (version_check)(*(void ***)core)[2];
    if (check(core, "IVRSystem_026") != 0 || !flat("IVRSystem_026")) {
        printf("FAIL: IVRSystem_026 is not accepted\n");
        return 1;
    }
    if (check(core, "IVRIPCResourceManagerClient_001") == 0 || flat("IVRIPCResourceManagerClient_001")) {
        printf("FAIL: IVRIPCResourceManagerClient_001 is accepted\n");
        return 1;
    }
    init_call init = (init_call)GetProcAddress(dll, "VR_InitInternal2");
    token_call token = (token_call)GetProcAddress(dll, "VR_GetInitToken");
    shutdown_call shutdown = (shutdown_call)GetProcAddress(dll, "VR_ShutdownInternal");
    generic_call generic = (generic_call)GetProcAddress(dll, "VR_GetGenericInterface");
    if (!init || !token || !shutdown || !generic) {
        printf("FAIL: an init export is missing\n");
        return 1;
    }
    uint32_t before = token();
    int error = -1;
    uint32_t started = init(&error, 14, NULL);
    if (error != 0 || started == before || token() != started) {
        printf("FAIL: RuntimeInformation init returned token %u after %u, error %d\n", started, before, error);
        return 1;
    }
    void **table = generic("FnTable:IVRRuntimeInformation_001", &error);
    uint32_t required = 7;
    if (!table || error != 0 || ((vulkan_extensions_call)table[0])(0, 0, NULL, &required) || required != 0) {
        printf("FAIL: FnTable:IVRRuntimeInformation_001 does not answer while initialised\n");
        return 1;
    }
    shutdown();
    uint32_t stopped = token();
    if (stopped == started || stopped == before) {
        printf("FAIL: the init token stayed %u across VR_ShutdownInternal\n", stopped);
        return 1;
    }
    if (generic("FnTable:IVRRuntimeInformation_001", &error) || error != 109) {
        printf("FAIL: an interface is handed out after VR_ShutdownInternal, error %d\n", error);
        return 1;
    }
    required = 7;
    if (((vulkan_extensions_call)table[0])(0, 0, NULL, &required) || required != 7) {
        printf("FAIL: a call through the FnTable kept from before VR_ShutdownInternal reached the interface\n");
        return 1;
    }
    printf("PASS: init token %u, %u after init, %u after shutdown; the kept FnTable returns without a call\n",
        before, started, stopped);
    printf("PASS: loaded, and IVRClientCore_003 answers through its table\n");
    return 0;
}
