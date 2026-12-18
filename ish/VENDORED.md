# Vendored iSH core

This folder contains the core of **iSH** (https://github.com/ish-app/ish), a
Linux shell for iOS by the iSH contributors. iSH is licensed under the
**GNU General Public License, version 3**, with the additional terms in
[`LICENSE.IOS`](LICENSE.IOS). See [`LICENSE.md`](LICENSE.md) for the upstream
license notes and copyright list, and [`README-UPSTREAM.md`](README-UPSTREAM.md)
for the upstream README.

- Upstream commit: `35bf43d137364ebbbc155be7d1d7aa980b49333d` (2026-12-05)
- Vendored folders: `emu/`, `kernel/`, `fs/`, `platform/`, `asbestos/`, `util/`,
  `vdso/`, `tools/` (only the `fakefsify` tool is built by us), plus
  `meson.build`, `meson_options.txt`, `deps/meson.build`, `main.c`, `xX_main_Xx.h`,
  `debug.h`, `misc.h`.
- Not vendored: the iSH app UI, iSH Xcode project, nested submodules
  (`deps/libapps`, `deps/libarchive`, `deps/linux`). Those are not needed by
  the embedded runtime. `tools/fakefsify` links the host's libarchive instead.
- Changes made for DeepSeek Agent:
  - `app/iSH.xcconfig`: unique `ROOT_BUNDLE_IDENTIFIER` (`com.deepseekagent.ish`)
    and no development team, provisioning profile or signing identity.
  - Added `../ISHHost.m` / `../ISHHost.h` (the minimal host glue that boots
    the iSH kernel, forwards console output, mounts the shared workspace,
    and starts an inlined bridge).
  - Added `../scripts/build_ish_ios.sh` and `../scripts/build_rootfs.sh`.
  - Added `../LinuxRuntimeManager.swift` for the runtime, log and token bridge.

The complete corresponding source of this app is the repository that contains
this folder. The build workflow also publishes a source zip with each release.
