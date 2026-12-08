# TrailBridge OpenComposite fork

The OpenComposite build that comes with TrailBridge VR: `openvr_api.dll` for Windows x64, which
OpenVR games load in place of Valve's DLL (or as `vrclient_x64.dll` in runtime mode, see
`docs/BOTTLES.md`). It translates OpenVR to the OpenXR runtime of this repository.

## Base and license

- Upstream: [OpenComposite](https://gitlab.com/znixian/OpenOVR), branch `openxr`, commit
  `a27e7e6a64bdcd1eff6b7fba1ea2ea34bcf1273d` (`upstream.env`), with its submodules at the commits
  the upstream tree records (GLM, the Khronos OpenXR SDK 1.0.12, libunwind).
- Valve's OpenVR headers 2.12.1, 2.12.14, 2.15.6 and 2.18.4 from
  [ValveSoftware/openvr](https://github.com/ValveSoftware/openvr), pinned by commit and SHA-256 in
  `openvr-headers.txt`. They are downloaded by the build, unchanged, and keep Valve's
  BSD-3-Clause notice (`LICENSES/OpenVR-BSD-3-Clause.txt`).
- OpenComposite is GPL-3.0-or-later, and so are the patches here, which change it
  (`LICENSES/GPL-3.0.txt`). The scripts that build and check it (`runtime/scripts/*opencomposite*`,
  `verify-abi.py`) are MIT like the rest of TrailBridge VR.

The build writes `OpenComposite-a27e7e6a-trailbridge-source.tar.gz` beside the DLL: the patched
upstream tree with Valve's headers, the submodules, and this folder with the build scripts. It is
the complete corresponding source of the DLL and is published with every release that contains it
(`make release` copies it next to the DMG).

## Patches

Each changed file is in exactly one patch; the series applies in order and builds as a whole.

- `0001-cross-build-with-llvm-mingw.patch`: a CMake toolchain file for LLVM-MinGW, the
  `OC_D3D11_ONLY` option (Direct3D 11 compositor only; no Vulkan, Direct3D 12 or OpenGL), the
  Windows header and library differences of MinGW, and a log stream constructed on first use.
- `0002-microsoft-abi-interface-tables.patch`: MinGW's C++ ABI differs from Microsoft's for
  virtual methods that return a structure. The generated interfaces now publish Microsoft-layout
  tables of thunks (`MsvcInterface.h`) that take `this` in RCX and the result storage in RDX, as
  Valve's DLL does; `FnTable:` interfaces keep their C tables. `VRHeadsetView` is exported.
  `VR_GetInitToken` changes on every successful init and on shutdown, as Valve's does; a call
  through a `FnTable:` interface kept past shutdown returns zero instead of reaching the freed
  object.
- `0003-parse-openvr-2.18-headers.patch`: the header splitter and parser handle the newer
  headers' multi-line declarations and scoped enums.
- `0004-openvr-interface-versions.patch`: `IVRSystem_023` and `_026`, `IVRCompositor_029`,
  `IVRInput_011` and `_012`, `IVROverlay_028` and `_029`, `IVRApplications_008`,
  `IVRChaperoneSetup_007` and `IVRRuntimeInformation_001`. Calls without an OpenXR counterpart
  return the documented failure value. `IVRIPCResourceManagerClient_*` reports
  `VRInitError_Init_InterfaceNotFound`.
- `0005-input-system-and-hmd-fixes.patch`:
  - change history of action reads per action and per hand, and `logActionReads` in
    `opencomposite.ini` (off by default) to log the reads that change;
  - Half-Life: Alyx's "press trigger" interstitial is dismissed by one synthetic
    `/actions/dev/in/MenuDismiss` press per `show_message` (`autoDismissInterstitials`, on by
    default);
  - `IVRSystem::GetOutputDevice` returns the adapter LUID of the OpenXR system;
  - `overrideHmdIdentity`, `hmdModelNumber` and `hmdManufacturerName` (off by default).
  - a manifest action of a type it does not implement (`eyetracking`, `vector3`) is skipped and
    logged; an unknown requirement or set usage and a haptic binding it cannot use are logged.

## Building

```sh
runtime/scripts/build-opencomposite-fork.zsh     # or: make opencomposite-build
runtime/scripts/verify-opencomposite-artifacts.zsh   # or: make opencomposite-verify
runtime/scripts/test-opencomposite.zsh           # or: make opencomposite-test
```

Needs Git, CMake, Ninja, Python 3, curl and LLVM-MinGW (`x86_64-w64-mingw32-clang++` and
`llvm-readobj` on `PATH`); `scripts/trailbridge-dev.zsh` puts the pinned ones from `.local/tools`
first. The source is cloned into `runtime/build/opencomposite/src`, the patches are committed
there with their hash and tagged `a27e7e6a-trailbridge`, and a later run reuses the checkout only
if the patches are unchanged. Output: `runtime/build/opencomposite/fork-install/`.

The build runs `verify-abi.py`, which compiles a call of every generated virtual method with
Clang's Microsoft target and checks the slot order and thunk signature of the DLL's tables
(3,296 methods in 84 interface versions), and the Windows record layouts of five SDK versions.
`verify-opencomposite-artifacts.zsh` checks that the DLL is PE32+ x86-64, carries the `OCOVR`
and `OpenComposite` markers the app looks for, exports all 27 functions of Valve's DLL plus
`VRHeadsetView`, and has its source archive beside it. `test-opencomposite.zsh` loads the DLL in
the pinned Wine that `make runtime-test` sets up, without a headset: its static initialisers run,
`VRClientCoreFactory` hands out `IVRClientCore_003`, and calls through that table accept
`IVRSystem_026` and refuse `IVRIPCResourceManagerClient_001`; a `RuntimeInformation` init and
shutdown change the init token and leave a kept `FnTable:` harmless (`load-smoke.c`). It does not
start an OpenXR session, so the interfaces themselves are covered only by a run in the headset.

32-bit (x86) games are not supported: `MsvcInterface.h` implements the Windows x64 convention
only.

## Updating the patches

The patches are exported from an OpenComposite working tree that holds the changes on top of the
pinned commit:

```sh
runtime/scripts/export-opencomposite-patches.zsh /path/to/OpenOVR
```

The tree is only read. New Valve headers in it must be listed in `openvr-headers.txt` first; a
file with no patch of its own goes into `0005` with a note. The script checks that the series
reproduces the tree and prints the hash the build records.
