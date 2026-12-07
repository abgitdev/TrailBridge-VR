#!/bin/zsh

set -euo pipefail

script_dir=${0:A:h}
runtime_dir=${script_dir:h}
repo_dir=${runtime_dir:h}
build_dir=${BUILD_DIR:-${runtime_dir}/build}
source "${script_dir}/wine-sandbox.zsh"

install_dir=${BASALT_OPENCOMPOSITE_BUILD_DIR:-${build_dir}/opencomposite/fork-install}
dll=${install_dir}/x86_64-windows/openvr_api.dll
work_dir=${build_dir}/opencomposite/load-smoke
wine_bin=${WINE:-${build_dir}/wine-smoke/wine-11.10/Wine Devel.app/Contents/Resources/wine/bin/wine}

if [[ ! -s ${dll} ]]; then
    print -u2 "FAIL: the OpenComposite DLL is missing: ${dll}. Run runtime/scripts/build-opencomposite-fork.zsh."
    exit 1
fi
if ! command -v x86_64-w64-mingw32-clang >/dev/null || [[ ! -x ${wine_bin} ]]; then
    print -u2 "Missing LLVM-MinGW or Wine (${wine_bin}). Run runtime/scripts/test-wine.zsh once, or set WINE."
    exit 1
fi

wine_sandbox_default_prefix wine-smoke "${build_dir}/wineprefix"
wine_prefix=${${BASALT_WINEPREFIX:-${REPLY}}:a}
wine_sandbox_prepare "${wine_prefix}" BASALT_WINEPREFIX

rm -rf "${work_dir}"
mkdir -p "${work_dir}"
x86_64-w64-mingw32-clang -O1 -Wall -Wextra -Werror \
    -o "${work_dir}/load_smoke.exe" "${runtime_dir}/opencomposite-fork/load-smoke.c"
cp "${dll}" "${work_dir}/openvr_api.dll"

pushd "${work_dir}" >/dev/null
WINEPREFIX=${wine_prefix} WINEDEBUG=-all "${wine_bin}" ./load_smoke.exe openvr_api.dll
popd >/dev/null
wine_sandbox_verify "${wine_prefix}" BASALT_WINEPREFIX
