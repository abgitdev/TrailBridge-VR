#!/bin/zsh

# Checks the built OpenComposite fork without running it: a PE32+ x86-64 DLL
# with the markers the app looks for, every export of Valve's openvr_api.dll
# and VRHeadsetView, and the source archive beside it.

set -euo pipefail

readonly script_dir=${0:A:h}
readonly runtime_dir=${script_dir:h}
readonly install_dir=${BASALT_OPENCOMPOSITE_BUILD_DIR:-${runtime_dir}/build/opencomposite/fork-install}
readonly dll=${install_dir}/x86_64-windows/openvr_api.dll

for tool in file shasum llvm-readobj; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        print -u2 "FAIL: required artifact-inspection tool is unavailable: $tool"
        exit 1
    fi
done

if [[ ! -s $dll ]]; then
    print -u2 "FAIL: the OpenComposite DLL is missing or empty: $dll"
    exit 1
fi
description=$(file "$dll")
if [[ $description != *"PE32+ executable (DLL)"*"x86-64"* ]]; then
    print -u2 "FAIL: openvr_api.dll is not a PE32+ x86-64 DLL"
    print -u2 "      $description"
    exit 1
fi

for marker in OCOVR OpenComposite; do
    if ! LC_ALL=C grep -aqF "$marker" "$dll"; then
        print -u2 "FAIL: openvr_api.dll does not contain the marker $marker"
        exit 1
    fi
done

readonly required_exports=(
    HmdSystemFactory VRApplications VRChaperone VRChaperoneSetup VRClientCoreFactory VRCompositor
    VRExtendedDisplay VRHeadsetView VRNotifications VROverlay VRRenderModels VRSettings VRSystem
    VRTrackedCamera VR_GetGenericInterface VR_GetInitToken VR_GetStringForHmdError
    VR_GetVRInitErrorAsEnglishDescription VR_GetVRInitErrorAsSymbol VR_Init VR_InitInternal
    VR_InitInternal2 VR_IsHmdPresent VR_IsInterfaceVersionValid VR_IsRuntimeInstalled VR_RuntimePath
    VR_Shutdown VR_ShutdownInternal
)
exports=(${(f)"$(llvm-readobj --coff-exports "$dll" | awk '$1 == "Name:" { print $2 }')"})
for name in "${required_exports[@]}"; do
    if (( ! ${exports[(Ie)$name]} )); then
        print -u2 "FAIL: openvr_api.dll does not export $name"
        exit 1
    fi
done

sources=("${install_dir}"/OpenComposite-*-source.tar.gz(N))
if (( ${#sources} != 1 )) || [[ ! -s ${sources[1]} ]]; then
    print -u2 "FAIL: expected one OpenComposite source archive in $install_dir"
    exit 1
fi

print "Verified TrailBridge OpenComposite artifacts:"
shasum -a 256 "$dll" "${sources[1]}"
print "PASS: PE32+ x86-64, both markers, ${#required_exports} exports, source archive present"
