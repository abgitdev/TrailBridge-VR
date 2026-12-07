#include <stdio.h>
#include <windows.h>

typedef void *(*core_factory)(const char *, int *);
typedef int (*version_check)(void *, const char *);
typedef _Bool (*flat_version_check)(const char *);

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
    printf("PASS: loaded, and IVRClientCore_003 answers through its table\n");
    return 0;
}
