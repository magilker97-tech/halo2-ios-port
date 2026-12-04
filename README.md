# Halo 2 iOS Port (iPad)

An iPad port of the Halo 2 static recompilation: the Xbox game's code, lifted to C by the
xboxrecomp toolkit, running natively on Apple silicon with a Metal renderer.

**This repository has no game content and no app.** No game code (the recompiled C is
generated from your own `default.xbe`), no maps, sounds, videos or artwork, and no IPA. You
need your own retail Halo 2 disc. Halo is a trademark of Microsoft; this is an unofficial fan
project and is not affiliated with Microsoft or Bungie.

## What's here

| Folder | What it is |
|---|---|
| `ios/` | The iPad front end: start screen (launcher), touch controls, settings menu, performance HUD, Metal renderer with MetalFX upscaling, controller and external-display support |
| `xboxrecomp-toolkit/` | The toolkit with the changes this port needed (Xbox kernel, NV2A GPU, APU, USB, SDL window) |

## Building

The port builds on top of the Halo 2 recompilation project
([dalves408/halo2-recomp](https://github.com/dalves408/halo2-recomp)):

1. Set up that project and generate the recompiled code from **your own** disc's `default.xbe`
   (title update 1.5), as its README describes.
2. Put this repository's `ios/` folder next to its `halo2-native-tu15/`, and use this
   `xboxrecomp-toolkit/`.
3. Add your own app icons (`ios/res/README.md`).
4. Build with CMake and Xcode on a Mac (iOS 15 or newer, arm64), then sign the app yourself.
5. Copy your game files into the app's Documents folder as `game_files/` (Files app or Finder).

## Tested on

**iPad (A20 Pro, 6 cores, iPadOS 27.2), 2316 × 1512 screen**

| Setting | Result |
|---|---|
| 1280 × 960 (2×), 60 fps, MetalFX, 4× textures | 60 fps most of the time; GPU about 12–13 ms per frame; 44–55 fps in big fights |
| Memory | about 0.55 GB for the app, 0.45 GB GPU memory |
| Texture cache | about 200–350 MB, no evictions in normal play |
| Campaign | Played from the main menu through The Armory, Cairo Station and Outskirts |

Overall: **stable**, smooth gameplay on the A20 Pro.

## Known issues

- **Shadows:** shadows that read the depth buffer aren't drawn yet (skipped). Run 14 changes
  how texture borders are handled, which should remove the boxes that showed around
  characters' shadows and lights. That isn't confirmed on the iPad yet.
- **Textures:** some effects and textures can still look wrong.
- **Green flicker** on the Microsoft logo screen at startup.
- **Heat:** the iPad gets warm at 2× and higher; the "Cool & battery" style (640 × 480, 30
  fps) runs coolest. Run 15 reduces idle CPU wake-ups.
- **External display:** shows the game on the monitor, but this isn't fully tested.

## Changelog

**Run 15**: less heat. Idle waits back off to 1 ms instead of 0.2 ms (thousands fewer CPU
wake-ups a second). Touches and the on-screen controls redraw at most every 16 ms. The unused
software-renderer threads aren't started under Metal. "Balanced" uses 4× texture filtering.

**Run 14**: no crash after switching to another app (a GPU wait timed out while iOS paused
the app). Texture border colour fix for the shadow and light boxes.

**Run 13**: start screen gains MetalFX upscaling, texture quality (off/4×/8×/16×), a
2560 × 1920 resolution and every Controls & HUD setting. The CPU renderer option is removed
(Metal only). App renamed to "Halo 2". Controller connect notices. External display support.
Depth-texture draws skipped (they drew lit squares).

**Run 12**: fixes the white blocks on menus (compressed-texture path).

**Run 11**: finished frames go straight from the GPU to the screen. Compressed textures are
sampled by the GPU directly. Gear menu (edit controls, look speed, button size and style),
performance HUD, portrait and landscape.

**Run 8–10**: Metal renderer (smooth at 2×, 60 fps), touch controls, start screen.

**Run 6–7**: first boot on the iPad (shared memory, cache drive fixes).

## License

GPL-3.0 (`LICENSE`), as the project it builds on. The toolkit keeps its own license
(`xboxrecomp-toolkit/LICENSE`, `NOTICE`).
