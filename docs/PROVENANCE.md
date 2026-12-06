# Source provenance and publication boundary

This standalone repository snapshots [seedds/nxnative](https://github.com/seedds/nxnative)
at commit `39f77b69` (2026-12-05), preserving upstream MIT copyright/license
(`LICENSE`), the original upstream README (`README.upstream.md`), and all
bundled third-party license notices (`dm/third_party/README.md`).

## Local additions on top of upstream `nxnative`

- **iPhone Duo DS-mode gamepad & skin renderer** (`dm/ios/Sources/DmDSSkin.h`,
  `dm/ios/Sources/DmDSSkin.m`, `dm/ios/Sources/DmGamepad.m`):
  - Renders themed DS-mode touch controls in half-folded and portrait layouts,
    fetching and caching skin packs from `https://skins.venivci.com` with strong
    `ETag` validation and an offline procedural vector fallback.
  - Enlarges the anchored dynamic left stick (`+17%`) and expands right-stick
    camera swipe to the right half of the touch pad.
- **Save States ("Suspend Points")** (`dm/host/hle_savestate.h`,
  `dm/host/hle_savestate.c`, `dm/host/entry.S`, `dm/gfx/nvn/nvn_savestate.m`,
  `dm/ios/Sources/DmSaveStatesView.swift`, `dm/host/savestate_mac.h`, plus host
  kernel/thread/clock/FS/NVN hooks and unit/GPU tests `dm/host/tests/t_savestate.c`
  and `dm/gfx/tests/t_savestate_nvn.m`):
  - Full Stop-the-World snapshot and instant in-session resume of guest ARM64
    registers, LZ4-compressed resident guest memory (in-place diff restore to keep
    zero-copy Metal pools coherent), Horizon threads/waits/clock, Metal VRAM
    render targets, and APFS `clonefile` save directories.
  - Switch Online–inspired screenshot gallery UI on iOS/iPadOS/Duo (SwiftUI) and
    macOS (AppKit HUD + `States` menu shortcuts).
- **Standalone Ocarina of Time documentation** (`README.md`, `docs/PROVENANCE.md`)
  focused on building and running `0400486024DEC000` (`v131072` / 1.1.1) on
  iPhone, iPhone Duo, iPad, and Apple Silicon Mac.

## Upstream attribution

All Switch 2 (`Ounce` / NVN2 / Ampere) runtime support, the `0400486024DEC000`
game profile, 19-hook `DM_SCREEN_ASPECT` taller-screen adaptation, shader
translation, prewarm tooling, and Duo `UIHingeInteraction` / `deviceMotionBody`
plumbing originate in [seedds/nxnative](https://github.com/seedds/nxnative) and
its upstream credits (`d2r-mobile`, `MacNativeGames`, `Ryujinx`, `Atmosphère`,
`LibHac`, `SPIRV-Cross`, `glslang`, `a55uka/nup`, and the libraries listed in
`dm/third_party/README.md`).

## Publication boundary

This repository is source-only: it contains no game binaries, RomFS assets,
keys, compiled game shaders, saves, provisioning profiles, or signed IPAs.
Redistributable build tools under `dm/gfx/tools/*_bin` and `dm/tools/nx_extract_bin`
are upstream open-source tools matching `dmsh_chain.lock`, not game assets.
