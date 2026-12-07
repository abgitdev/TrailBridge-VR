#!/bin/zsh

# Builds the TrailBridge OpenComposite fork: upstream OpenComposite (branch
# openxr) pinned by commit in runtime/opencomposite-fork/upstream.env, Valve's
# OpenVR headers pinned in openvr-headers.txt, and the patches in
# runtime/opencomposite-fork/patches. Produces the Windows x64 DLL
# runtime/build/opencomposite/fork-install/x86_64-windows/openvr_api.dll and
# the source archive of exactly what it was built from (GPL-3.0 corresponding
# source) next to it. Everything is downloaded, verified and built under the
# ignored runtime/build tree.

set -euo pipefail

script_dir=${0:A:h}
runtime_dir=${script_dir:h}
build_dir=${BUILD_DIR:-${runtime_dir}/build}
fork_dir=${runtime_dir}/opencomposite-fork

source "${fork_dir}/upstream.env"
readonly fork_tag=a27e7e6a-trailbridge

patches_dir=${fork_dir}/patches
work_dir=${build_dir}/opencomposite
src_dir=${work_dir}/src
cmake_dir=${work_dir}/build
headers_dir=${work_dir}/openvr-headers
install_dir=${work_dir}/fork-install

for tool in git cmake ninja python3 curl shasum tar x86_64-w64-mingw32-clang++; do
    if ! command -v ${tool} >/dev/null; then
        print -u2 "Missing ${tool}. See runtime/opencomposite-fork/README.md."
        exit 1
    fi
done
if [[ $(x86_64-w64-mingw32-clang++ --version 2>/dev/null) != *clang* ]]; then
    print -u2 "FAIL: x86_64-w64-mingw32-clang++ on PATH is not LLVM-MinGW"
    exit 1
fi
llvm_mingw_bin=$(command -v x86_64-w64-mingw32-clang++)
llvm_mingw_bin=${llvm_mingw_bin:A:h}

sha256_file() {
    shasum -a 256 "$1" | awk '{print $1}'
}

mkdir -p "${work_dir}" "${headers_dir}"

# --- Valve's OpenVR headers the patches add ---------------------------------

header_files=()
while read -r version commit sha256; do
    [[ -n ${version} ]] || continue
    header=${headers_dir}/openvr-${version}.h
    if [[ ! -f ${header} || $(sha256_file "${header}") != ${sha256} ]]; then
        partial=${header}.partial.$$
        curl --fail --location --silent --show-error --output "${partial}" \
            "https://raw.githubusercontent.com/ValveSoftware/openvr/${commit}/headers/openvr.h"
        if [[ $(sha256_file "${partial}") != ${sha256} ]]; then
            rm -f "${partial}"
            print -u2 "FAIL: Valve's openvr.h ${version} has the wrong SHA-256"
            exit 1
        fi
        mv "${partial}" "${header}"
    fi
    header_files+=("${header}")
done < "${fork_dir}/openvr-headers.txt"

# --- OpenComposite source at the pinned commit, with the patches committed ---

# The checkout is reused only if it was made from the patch files and header
# list on disk on top of the pinned commit.
patches_sha=$(cat "${patches_dir}"/*.patch "${fork_dir}/openvr-headers.txt" | shasum -a 256 | awk '{print $1}')

if [[ ! -d ${src_dir}/.git ]]; then
    git clone --branch "${OPENCOMPOSITE_BRANCH}" "${OPENCOMPOSITE_REPO}" "${src_dir}"
fi

if [[ -n $(git -C "${src_dir}" rev-parse --verify --quiet "${fork_tag}^{commit}") ]] &&
   git -C "${src_dir}" diff --quiet "${fork_tag}" &&
   [[ $(git -C "${src_dir}" rev-parse HEAD) == $(git -C "${src_dir}" rev-parse "${fork_tag}^{commit}") ]] &&
   [[ $(git -C "${src_dir}" rev-parse "${fork_tag}^{commit}^") == ${OPENCOMPOSITE_COMMIT} ]] &&
   git -C "${src_dir}" log -1 --format=%B "${fork_tag}" | grep -q "patches-sha ${patches_sha}"; then
    print "Using existing ${fork_tag} checkout (patches ${patches_sha[1,12]})"
else
    if ! git -C "${src_dir}" diff --quiet || ! git -C "${src_dir}" diff --cached --quiet; then
        print -u2 "FAIL: ${src_dir} has uncommitted changes; refusing to reset."
        exit 1
    fi
    if ! git -C "${src_dir}" cat-file -e "${OPENCOMPOSITE_COMMIT}^{commit}" 2>/dev/null; then
        git -C "${src_dir}" fetch origin "${OPENCOMPOSITE_BRANCH}"
    fi
    git -C "${src_dir}" checkout --quiet --detach "${OPENCOMPOSITE_COMMIT}"
    if [[ $(git -C "${src_dir}" rev-parse HEAD) != ${OPENCOMPOSITE_COMMIT} ]]; then
        print -u2 "FAIL: the OpenComposite checkout is not the pinned commit ${OPENCOMPOSITE_COMMIT}"
        exit 1
    fi
    git -C "${src_dir}" clean -fdq
    for patch in "${patches_dir}"/*.patch; do
        if ! git -C "${src_dir}" apply --check --whitespace=nowarn "${patch}"; then
            print -u2 "FAIL: ${patch:t} does not apply to ${OPENCOMPOSITE_COMMIT[1,12]}; tree left untouched."
            exit 1
        fi
    done
    for patch in "${patches_dir}"/*.patch; do
        git -C "${src_dir}" apply --index --whitespace=nowarn "${patch}"
        print "Applied ${patch:t}"
    done
    for header in "${header_files[@]}"; do
        cp "${header}" "${src_dir}/OpenVRHeaders/${header:t}"
        git -C "${src_dir}" add "OpenVRHeaders/${header:t}"
    done
    git -C "${src_dir}" -c user.name="TrailBridge VR build" -c user.email="build@trailbridge.invalid" \
        commit --quiet --message "TrailBridge OpenComposite (${fork_tag}) patches-sha ${patches_sha}"
    git -C "${src_dir}" tag --force "${fork_tag}"
fi

typeset -A pinned_submodules=(
    libs/glm "${OPENCOMPOSITE_GLM_COMMIT}"
    libs/libunwind "${OPENCOMPOSITE_LIBUNWIND_COMMIT}"
    libs/openxr-sdk "${OPENCOMPOSITE_OPENXR_SDK_COMMIT}"
)
git -C "${src_dir}" submodule update --init -- ${(k)pinned_submodules}
for submodule in ${(k)pinned_submodules}; do
    if [[ $(git -C "${src_dir}/${submodule}" rev-parse HEAD) != ${pinned_submodules[$submodule]} ]]; then
        print -u2 "FAIL: ${submodule} is not at the pinned commit ${pinned_submodules[$submodule]}"
        exit 1
    fi
    if [[ -n $(git -C "${src_dir}/${submodule}" status --porcelain) ]]; then
        print -u2 "FAIL: ${submodule} has local changes"
        exit 1
    fi
done

# --- Windows x64 cross build -------------------------------------------------

# A build that fails must not leave an older DLL beside the new source.
rm -rf "${install_dir}"
mkdir -p "${cmake_dir}/tmp"
TMPDIR="${cmake_dir}/tmp/" cmake -S "${src_dir}" -B "${cmake_dir}" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON \
    -DCMAKE_TOOLCHAIN_FILE="${src_dir}/scripts/cmake/llvm-mingw.cmake" \
    -DLLVM_MINGW_BIN="${llvm_mingw_bin}" \
    -DPython_EXECUTABLE="$(command -v python3)" \
    -DOC_D3D11_ONLY=ON \
    -DOC_VERSION="TrailBridgeVR-${OPENCOMPOSITE_COMMIT[1,8]}-${patches_sha[1,8]}"
TMPDIR="${cmake_dir}/tmp/" cmake --build "${cmake_dir}" --parallel

built=${cmake_dir}/bin/vrclient_x64.dll
if [[ ! -s ${built} ]]; then
    print -u2 "FAIL: the build did not produce ${built}"
    exit 1
fi

PYTHONDONTWRITEBYTECODE=1 python3 "${fork_dir}/verify-abi.py" \
    --source "${src_dir}" --build "${cmake_dir}" --llvm-mingw-bin "${llvm_mingw_bin}"

# --- Install and source archive ---------------------------------------------

mkdir -p "${install_dir}/x86_64-windows"
cp "${built}" "${install_dir}/x86_64-windows/openvr_api.dll"

archive=${install_dir}/OpenComposite-${fork_tag}-source.tar.gz
parts=${work_dir}/source-parts
rm -rf "${parts}"
mkdir -p "${parts}"
git -C "${src_dir}" archive --format=tar --prefix=OpenComposite/ --output="${parts}/main.tar" HEAD
for submodule in ${(ko)pinned_submodules}; do
    git -C "${src_dir}/${submodule}" archive --format=tar --prefix="OpenComposite/${submodule}/" \
        --output="${parts}/${submodule:t}.tar" HEAD
done
mkdir -p "${parts}/trailbridge/OpenComposite/trailbridge"
cp -R "${fork_dir}/." "${parts}/trailbridge/OpenComposite/trailbridge/"
cp "${script_dir}/build-opencomposite-fork.zsh" "${script_dir}/verify-opencomposite-artifacts.zsh" \
    "${parts}/trailbridge/OpenComposite/trailbridge/"
patches_date=$(git -C "${runtime_dir}" log -1 --format=%cs -- opencomposite-fork/patches 2>/dev/null || true)
cat > "${parts}/trailbridge/OpenComposite/MODIFIED.txt" <<EOF
This is a modified version of OpenComposite (https://gitlab.com/znixian/OpenOVR),
branch ${OPENCOMPOSITE_BRANCH}, commit ${OPENCOMPOSITE_COMMIT}.

TrailBridge VR changed it with the patches in trailbridge/patches and added Valve's
OpenVR headers listed in trailbridge/openvr-headers.txt. The tree here has the patches
applied. Patch set ${patches_sha}, committed ${patches_date:-(not committed yet)}.
Built on $(date -u +%Y-%m-%d) with trailbridge/build-opencomposite-fork.zsh.

To build this tree as it is, with LLVM-MinGW, CMake, Ninja and Python 3 installed:
  cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release \\
      -DCMAKE_TOOLCHAIN_FILE=scripts/cmake/llvm-mingw.cmake \\
      -DLLVM_MINGW_BIN=/path/to/llvm-mingw/bin -DOC_D3D11_ONLY=ON
  cmake --build build
The DLL is build/bin/vrclient_x64.dll; the app installs it as openvr_api.dll.
trailbridge/build-opencomposite-fork.zsh is the script TrailBridge VR's repository
uses to make this tree from upstream and build it.

OpenComposite and these changes are licensed under the GNU General Public License,
version 3 or (at your option) any later version: see LICENSE.txt.
EOF
# The archive is published: its entries name no local account.
COPYFILE_DISABLE=1 tar -C "${parts}/trailbridge" --uid 0 --gid 0 --uname root --gname root \
    --no-mac-metadata --no-xattrs -cf "${parts}/trailbridge.tar" OpenComposite
tar -czf "${archive}" @"${parts}/main.tar" @"${parts}/glm.tar" @"${parts}/libunwind.tar" \
    @"${parts}/openxr-sdk.tar" @"${parts}/trailbridge.tar"
rm -rf "${parts}"

BASALT_OPENCOMPOSITE_BUILD_DIR="${install_dir}" "${script_dir}/verify-opencomposite-artifacts.zsh"

print ""
print "TrailBridge OpenComposite ${fork_tag} installed:"
print "  $(sha256_file "${install_dir}/x86_64-windows/openvr_api.dll")  x86_64-windows/openvr_api.dll"
print "  $(sha256_file "${archive}")  ${archive:t}"
print "PASS: built ${fork_tag} from ${OPENCOMPOSITE_COMMIT[1,12]} + $(ls "${patches_dir}" | wc -l | tr -d ' ') patches"
