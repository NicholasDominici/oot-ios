# The Legend of Zelda: Ocarina of Time for iPhone, iPad and Mac

Native Apple Silicon port tooling for **The Legend of Zelda: Ocarina of Time** (`0400486024DEC000`, Switch 2 update `1.1.1` / `v131072`), with Metal graphics, taller-screen aspect support (iPad, iPhone Duo, 16:10, 3:2), physical controller support, and an iPhone Duo DS-mode touch gamepad with themed skins.

It is not an emulator: the game's ARM64 code runs directly on Apple Silicon, with Switch 2 services implemented by the host and NVN2 graphics translated to Metal. No JIT or jailbreak is required.

Provide your own **`.nup` container or dump folder** for `0400486024DEC000` (`v131072`). Nothing from Nintendo or any game is in this repository, and this project is not affiliated with Nintendo.

Built on **[seedds/nxnative](https://github.com/seedds/nxnative)** (snapshot `39f77b69`).

## What's included

- **Native Switch 2 (`Ounce` / NVN2 / Ampere) runtime** from [seedds/nxnative](https://github.com/seedds/nxnative), including the full [`0400486024DEC000`](dm/games/0400486024DEC000/README.md) profile:
  - 60 fps and 40 fps (`DM_FPS_TARGET=40`) frame-step support with real-time game speed
  - MetalFX upscaling, host-side NDVE movie kernels, AV1/VP9/Opus decoding, and prewarm manifests (`pso_manifest.tsv.gz`)
  - Terrain CPU-upload tracking (`tex_dirty_upload`, `tex_flush_upload`), render-condition replay, game-mode draw barriers, and Horizon application-pool memory accounting (`mem_map_limit`)
- **Taller-screen aspect adaptation (`DM_SCREEN_ASPECT`)**:
  - Vert+ 3D perspective expansion with corner-anchored HUD widgets, unstretched pause/option menus, full-screen capture backdrops, and properly letterboxed 16:9 title/opening movies for iPad (`4:3`), iPhone Duo (`1.43:1`), `3:2`, and `16:10` screens
- **iPhone Duo DS-mode gamepad & themed skin**:
  - Half-folded and portrait DS-mode layout (`UIHingeInteraction`) placing the game screen on top and touch controls on the bottom half
  - Generic DS-mode skin renderer (`DmDSSkin.m`) that fetches and caches the Ocarina of Time tapestry skin pack from `https://skins.venivci.com` with strong `ETag` caching and built-in offline vector fallback
  - `+17%` anchored dynamic left stick and right-half camera swipe
  - Duo inner-display gyro (`deviceMotionBody`) and Switch 2 / PlayStation / Xbox / MFi physical controller & keyboard support
- **Save States**:
  - Minimal floating screenshot strip anchored along the bottom of the live game: tap any screenshot to resume, tap `+` to save, press and hold to overwrite or delete, or tap the game above to dismiss
  - Full gamepad navigation: press `ZL + ZR + Minus` on any controller to toggle the strip (gameplay input is locked while open), D-pad / Left Stick to focus cards, `A` to resume or save, hold `A` (or press `X`/`Y`) for Overwrite/Delete, `B` to dismiss
  - Full Stop-the-World snapshot and in-place LZ4-compressed restore of all guest ARM64 thread contexts, resident memory (preserving zero-copy Metal pools), Horizon kernel wait objects, monotonic guest clock, Metal render-target/GPU-writable VRAM textures, and APFS zero-copy (`clonefile`) `Documents/save` state
  - Accessible from the in-game menu on iPhone/iPad/Duo (`Save States`), the `States` menu on macOS (`⌘⇧L`), or `ZL + ZR + Minus` on any controller
  - Note: instant full-state resume currently operates within the running session (thumbnails, slot metadata, and APFS save snapshots persist on disk across launches; cold-boot cross-launch full-memory resume is planned as a follow-up)
- **iCloud Drive save sync** and **local Files/Finder saves** (`Documents/save`)

## Requirements

- **Mac:** Apple Silicon, macOS 26.6 or later, [Xcode 27.2](https://developer.apple.com/download/all/?q=Xcode%2027.2) with the Metal toolchain and iOS platform, Homebrew, and arm64 Python 3.12+
- **iPhone / iPhone Duo:** A17 Pro or later, iOS 26 or later (iOS 27+ for Duo hinge/display APIs)
- **iPad:** M1 or later, iPadOS 26 or later
- **Game files:** Your own `0400486024DEC000` (`v131072` / 1.1.1) [NUP](https://github.com/a55uka/nup) file or dump folder (no `prod.keys` required for Switch 2 NUP/dump inputs)

## Build and install

**1. Install tools (once):**

```sh
sudo xcode-select -s /Applications/Xcode.app
xcodebuild -downloadComponent MetalToolchain
brew install xcodegen zstd glslang
python3 -m pip install lz4 "capstone>=5,<6" fonttools nsz zbic "backports.zstd; python_version < '3.14'"
```

**2. Build for iOS / iPadOS / iPhone Duo:**

```sh
python3 scripts/build_ipa_from_nsp.py "/path/to/The Legend of Zelda Ocarina of Time [0400486024DEC000][v131072].nup"
```

Add `--prepare-xcode` to open and sign/install directly from Xcode (recommended for large IPAs and **Increased Memory Limit**), or `--romfs separate` to transfer RomFS separately over USB.

**3. Build for macOS (optional):**

```sh
python3 scripts/build_ipa_from_nsp.py "/path/to/The Legend of Zelda Ocarina of Time [0400486024DEC000][v131072].nup" --platform mac-app
```

For full runtime options, controls, saves, and troubleshooting, see [Playing](docs/playing.md), [Settings](docs/settings.md), the [Ocarina of Time technical notes](dm/games/0400486024DEC000/README.md), and the [preserved upstream nxnative README](README.upstream.md).

## Credits and license

This repository is built on the work of the upstream projects below (see [source provenance](docs/PROVENANCE.md) and [third-party licenses](dm/third_party/README.md)):

- **[seedds/nxnative](https://github.com/seedds/nxnative)** (MIT): the Switch / Switch 2 native runtime, NSO rewriter, Horizon HLE host, NVN2-on-Metal renderer, `0400486024DEC000` Ocarina of Time profile, taller-screen hooks, and build/packaging pipeline.
- **[d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile)** (MIT): original native-execution architecture (NSO rewriter, Horizon host, NVN-on-Metal, and iOS app shell) that `nxnative` started from.
- **[MacNativeGames](https://github.com/ly05010419/MacNativeGames)** (MIT): GPU 8-bit index widening, in-pass clear triangles, and visibility-counter lowering used by `nxnative`.
- **Ryujinx** (MIT): shader translator (`Ryujinx.Graphics.Shader`, `Ryujinx.Common`, `Spv.Generator` 1.3.2) and kernel/service reference.
- **[Atmosphère](https://github.com/Atmosphere-NX/Atmosphere)**: mesosphère kernel synchronization reference.
- **[LibHac](https://github.com/Thealexbarney/LibHac)**: NSP reading and update layering.
- **[SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross)** & **[glslang](https://github.com/KhronosGroup/glslang)**: SPIR-V / MSL shader compilation.
- **[nup](https://github.com/a55uka/nup)**: Switch 2 NUP container format support.
- **Vendored libraries** ([dm/third_party/README.md](dm/third_party/README.md)): NVIDIA FLIP, `dav1d`, `libvpx`, `libopus`, `stb_vorbis`, `Vulkan-Headers`, Rich Geldreich's `LZHAM`, and `deko3d`.

Port source is MIT ([LICENSE](LICENSE)). Third-party components retain their original licenses. Nintendo owns *The Legend of Zelda: Ocarina of Time* and all game assets; game files are never included in this repository.

Related ports: [Tears of the Kingdom](https://github.com/NicholasDominici/totk-ios) · [Super Mario Odyssey](https://github.com/NicholasDominici/super-mario-odyssey-ios) · [Super Smash Bros. Ultimate](https://github.com/NicholasDominici/super-smash-bros-ultimate-ios) · [Halo: CE](https://github.com/NicholasDominici/halo-ce-ios)
