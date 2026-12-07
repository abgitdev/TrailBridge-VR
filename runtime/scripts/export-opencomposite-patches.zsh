#!/bin/zsh

# Writes runtime/opencomposite-fork/patches from an OpenComposite working tree
# that holds the TrailBridge changes on top of the pinned upstream commit:
#
#   runtime/scripts/export-opencomposite-patches.zsh /path/to/OpenOVR
#
# The tree is only read: it is cloned into a temporary folder, its changed and
# new files are copied over the pinned commit there, and the difference is
# split into the patches below by file. Run it again whenever the tree changes;
# it replaces every patch in the folder.

set -euo pipefail

script_dir=${0:A:h}
runtime_dir=${script_dir:h}
patches_dir=${runtime_dir}/opencomposite-fork/patches

source "${runtime_dir}/opencomposite-fork/upstream.env"

if (( $# != 1 )); then
    print -u2 "Usage: ${0:t} OPENCOMPOSITE_TREE"
    exit 2
fi
tree=${1:A}
export GIT_OPTIONAL_LOCKS=0

[[ -d ${tree}/.git || -f ${tree}/.git ]] || { print -u2 "FAIL: not a Git checkout: ${tree}"; exit 1; }
git -C "${tree}" cat-file -e "${OPENCOMPOSITE_COMMIT}^{commit}" 2>/dev/null ||
    { print -u2 "FAIL: ${tree} does not contain ${OPENCOMPOSITE_COMMIT}"; exit 1; }

for submodule in libs/glm libs/libunwind libs/openxr-sdk; do
    case ${submodule} in
        libs/glm) expected=${OPENCOMPOSITE_GLM_COMMIT} ;;
        libs/libunwind) expected=${OPENCOMPOSITE_LIBUNWIND_COMMIT} ;;
        libs/openxr-sdk) expected=${OPENCOMPOSITE_OPENXR_SDK_COMMIT} ;;
    esac
    recorded=$(git -C "${tree}" ls-tree "${OPENCOMPOSITE_COMMIT}" "${submodule}" | awk '{print $3}')
    if [[ ${recorded} != ${expected} ]]; then
        print -u2 "FAIL: upstream records ${submodule} at ${recorded}, upstream.env pins ${expected}"
        exit 1
    fi
    if [[ -e ${tree}/${submodule}/.git ]]; then
        checked_out=$(git -C "${tree}/${submodule}" rev-parse HEAD)
        if [[ ${checked_out} != ${expected} ]] ||
           [[ -n $(git -C "${tree}/${submodule}" status --porcelain) ]]; then
            print -u2 "FAIL: ${submodule} in the tree is not the pinned, unchanged commit; changes there are not exported"
            exit 1
        fi
    fi
done

work=$(mktemp -d "${${TMPDIR:-/tmp}%/}/opencomposite-export.XXXXXX")
trap 'rm -rf "${work}"' EXIT
git clone --quiet --no-hardlinks --no-checkout "${tree}" "${work}/src"
git -C "${work}/src" checkout --quiet "${OPENCOMPOSITE_COMMIT}"

typeset -A valve_header_sha
while read -r version commit sha256; do
    [[ -n ${version} ]] && valve_header_sha[OpenVRHeaders/openvr-${version}.h]=${sha256}
done < "${runtime_dir}/opencomposite-fork/openvr-headers.txt"

changed=("${(@f)$(git -C "${tree}" diff --name-only "${OPENCOMPOSITE_COMMIT}" -- . \
    ':(exclude)libs/glm' ':(exclude)libs/libunwind' ':(exclude)libs/openxr-sdk')}")
added=("${(@f)$(git -C "${tree}" ls-files --others --exclude-standard)}")
for file in "${changed[@]}" "${added[@]}"; do
    [[ -n ${file} ]] || continue
    # Valve's headers are downloaded by the build at the commits pinned in
    # openvr-headers.txt, so they stay out of the patches.
    if [[ ${file} == OpenVRHeaders/openvr-*.h ]] &&
       ! git -C "${tree}" cat-file -e "${OPENCOMPOSITE_COMMIT}:${file}" 2>/dev/null; then
        if [[ $(shasum -a 256 "${tree}/${file}" | awk '{print $1}') != ${valve_header_sha[$file]:-none} ]]; then
            print -u2 "FAIL: ${file} is not a Valve header pinned in runtime/opencomposite-fork/openvr-headers.txt"
            exit 1
        fi
        continue
    fi
    if [[ -e ${tree}/${file} ]]; then
        mkdir -p "${work}/src/${file:h}"
        cp "${tree}/${file}" "${work}/src/${file}"
    else
        rm -f "${work}/src/${file}"
    fi
done
git -C "${work}/src" add -A

# Each changed file goes into exactly one patch; a file that carries more than
# one change sits in the patch of its main change. The series applies in order
# and builds as a whole.
typeset -A patch_for
patch_names=(
    0001-cross-build-with-llvm-mingw
    0002-microsoft-abi-interface-tables
    0003-parse-openvr-2.18-headers
    0004-openvr-interface-versions
    0005-input-system-and-hmd-fixes
)
assign() {
    local patch=$1
    shift
    for file in "$@"; do patch_for[$file]=$patch; done
}
assign 0001-cross-build-with-llvm-mingw \
    CMakeLists.txt scripts/cmake/llvm-mingw.cmake \
    DrvOpenXR/DrvOpenXR.cpp DrvOpenXR/XrBackend.cpp \
    OpenOVR/Compositor/compositor.h OpenOVR/Compositor/dx11compositor.cpp \
    OpenOVR/Misc/Keyboard/VRKeyboard.cpp OpenOVR/Reimpl/BaseClientCore.cpp \
    OpenOVR/logging.cpp OpenOVR/logging.h
assign 0002-microsoft-abi-interface-tables \
    scripts/stubs/codegen.py OpenOVR/Reimpl/MsvcInterface.h OpenOVR/BaseCommon.h \
    OpenOVR/Reimpl/Interfaces.h OCOVR/openvr_api.cpp
assign 0003-parse-openvr-2.18-headers \
    scripts/split_headers.py scripts/libparse.py
assign 0004-openvr-interface-versions \
    scripts/stubs.py OpenOVR/Reimpl/BaseRuntimeInformation.h OpenOVR/Reimpl/CVRRuntimeInformation.cpp \
    OpenOVR/Reimpl/BaseApplications.cpp OpenOVR/Reimpl/BaseApplications.h \
    OpenOVR/Reimpl/BaseChaperoneSetup.cpp OpenOVR/Reimpl/BaseChaperoneSetup.h \
    OpenOVR/Reimpl/BaseCompositor.cpp OpenOVR/Reimpl/BaseCompositor.h \
    OpenOVR/Reimpl/BaseOverlay.cpp OpenOVR/Reimpl/BaseOverlay.h
assign 0005-input-system-and-hmd-fixes \
    OpenOVR/Misc/Config.cpp OpenOVR/Misc/Config.h DrvOpenXR/XrHMD.cpp \
    OpenOVR/Reimpl/BaseMailbox.cpp OpenOVR/Reimpl/BaseMailbox.h \
    OpenOVR/Reimpl/BaseInput.cpp OpenOVR/Reimpl/BaseInput.h \
    OpenOVR/Reimpl/BaseSystem.cpp OpenOVR/Reimpl/BaseSystem.h

typeset -A files_in
for file in "${(@f)$(git -C "${work}/src" diff --cached --name-only)}"; do
    [[ -n ${file} ]] || continue
    patch=${patch_for[$file]:-}
    if [[ -z ${patch} ]]; then
        case ${file} in
            OpenVRHeaders/*) patch=0003-parse-openvr-2.18-headers ;;
            OpenOVR/Reimpl/CVR*.cpp) patch=0004-openvr-interface-versions ;;
            *)
                patch=0005-input-system-and-hmd-fixes
                print -u2 "note: ${file} has no patch of its own; it goes into ${patch}"
                ;;
        esac
    fi
    files_in[$patch]+="${file}"$'\n'
done

mkdir -p "${patches_dir}"
for old in "${patches_dir}"/*.patch(N); do
    rm -f "${old}"
done
for patch in "${patch_names[@]}"; do
    files=("${(@f)${${files_in[$patch]:-}%$'\n'}}")
    [[ -n ${files[1]:-} ]] || continue
    git -C "${work}/src" diff --cached --binary --full-index -- "${files[@]}" > "${patches_dir}/${patch}.patch"
    print "Wrote ${patch}.patch (${#files} file(s))"
done

git -C "${work}/src" diff --cached --binary --full-index > "${work}/whole.patch"
git -C "${work}/src" reset --quiet --hard "${OPENCOMPOSITE_COMMIT}"
for patch in "${patches_dir}"/*.patch; do
    git -C "${work}/src" apply --index --whitespace=nowarn "${patch}"
done
if ! git -C "${work}/src" diff --cached --binary --full-index | cmp -s - "${work}/whole.patch"; then
    print -u2 "FAIL: the patch series does not reproduce the tree"
    exit 1
fi
print "PASS: the series reproduces ${tree} over ${OPENCOMPOSITE_COMMIT[1,12]}"
print "patches-sha $(cat "${patches_dir}"/*.patch | shasum -a 256 | awk '{print $1}')"
