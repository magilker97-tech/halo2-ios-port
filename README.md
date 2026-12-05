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
| `ios/` | The iPad app: start screen (launcher), touch controls, settings menu, performance HUD, Metal renderer with MetalFX upscaling, controller and external-display support |
| `halo2-native-tu15/` | The Halo 2 recompilation project (from the PC version), without the generated game code |
| `xboxrecomp-toolkit/` | The toolkit: the lifter and the reimplemented Xbox kernel, NV2A GPU, APU, USB and SDL window |
| `.github/workflows/ipad.yml` | The GitHub Actions build that makes the IPA on a macOS runner |

## Building from your own disc

Everything needed is here except the game. You supply the disc; the game code is generated
from it on your machine.

1. **Game files.** Dump your retail Halo 2 disc (USA or Europe) and apply title update 1.5.
   `halo2-native-tu15/installer/tu15_install.py` patches the disc's `default.xbe` and checks
   the result byte for byte (4,919,296 bytes).
2. **Generate the game code.** Copy that `default.xbe` to `halo2-native-tu15/analysis/` and
   run `analysis/run-pipeline.ps1`, then `analysis/run-lift.ps1` (Python 3). This writes
   `halo2-native-tu15/src/recomp/gen/`. Don't publish that folder: it is the game's code.
3. **App icons.** Add your own (`ios/res/README.md`).
4. **Build the IPA.** On a Mac with Xcode: configure `ios/` with CMake for iOS (arm64, iOS 15
   or newer) and build. Or keep the generated code in a **private** fork and let
   `.github/workflows/ipad.yml` build it on GitHub's macOS runners.
5. **Install.** The IPA is unsigned: sign and install it with Sideloadly or AltStore. Then
   copy your game files into the app's folder (**On My iPad › Halo 2**) as `game_files/`.

## Tested on

**iPad (A20 Pro, 6 cores, iPadOS 27.2), 2316 × 1512 screen**

| Setting | Result |
|---|---|
| 960 × 720 (1.5×, default since build 24), 60 fps, MetalFX, 4× textures | steady 59–60 fps in the campaign (Old Mombasa) |
| 1280 × 960 (2×) | 60 fps most of the time, 44–55 fps in big fights, but the iPad gets hot |
| Memory | about 0.55 GB for the app, 0.45 GB GPU memory |
| Campaign | Played from the main menu through The Armory, Cairo Station, Outskirts and Old Mombasa |

Overall: **stable**, smooth gameplay on the A20 Pro. Heat is the main thing being worked on.

## Known issues

- **Heat:** long sessions still warm the iPad. Builds 23–25 cut GPU work and memory traffic;
  results from longer play sessions are still being collected. "Cool & battery" (640 × 480,
  30 fps) runs coolest.
- **Shadows:** shadows that read the depth buffer aren't drawn yet (skipped).
- **Widescreen:** markers over people and objects may sit a little towards the middle,
  cutscenes show the wider view without black bars, and water at the far edges may show bands.
  Turn widescreen off for the original 4:3.
- **Cutscene overlay:** a purple overlay with a hard edge was seen in one cutscene. Build 21
  added window clipping, the likely fix; not confirmed yet.
- **Textures:** some effects and textures can still look wrong.
- **Green flicker** on the Microsoft logo screen at startup.
- **External display:** works, but isn't fully tested.
- **Sideloading:** with a free Apple ID the app stops opening after 7 days; install it again
  to renew.

## Changelog

**Build 25**: fewer GPU passes: whole-screen clears are done by the next drawing pass instead
of a pass of their own. Cached map copies left behind by earlier sessions are deleted at
startup (one test device got about 28 GB of storage back). The log shows the iOS heat
level every 5 seconds.

**Build 24**: new default resolution 960 × 720 (1.5×): 44% fewer pixels than 2×, still
upscaled to the full screen by MetalFX. 2× stays available, marked "hot"; the higher
resolutions are gone.

**Build 23**: less GPU memory traffic: depth and stencil aren't loaded or stored while they
hold only their clear value. Fewer CPU spikes: the pipeline cache saves every 2 minutes
instead of every 30 seconds.

**Build 22**: less stutter on iPhone (new quality styles, small buffers drawn at their own
size, a texture cache three times bigger). Widescreen mode, a controller vibration switch and
LiveContainer support. Fixes for the active camouflage, water and glass effects.

**Build 21**: fixes a crash when saving the pipeline cache. Effects are limited to their
screen area (window clipping). Faster cutscenes: reflection maps are copied only when they
change.

**Build 16–20**: iPhone support and stability work.

**Build 15**: less heat. Idle waits back off to 1 ms instead of 0.2 ms (thousands fewer CPU
wake-ups a second). Touches and the on-screen controls redraw at most every 16 ms. The unused
software-renderer threads aren't started under Metal. "Balanced" uses 4× texture filtering.

**Build 14**: no crash after switching to another app (a GPU wait timed out while iOS paused
the app). Texture border colour fix for the shadow and light boxes.

**Build 13**: start screen gains MetalFX upscaling, texture quality (off/4×/8×/16×), a
2560 × 1920 resolution and every Controls & HUD setting. The CPU renderer option is removed
(Metal only). App renamed to "Halo 2". Controller connect notices. External display support.
Depth-texture draws skipped (they drew lit squares).

**Build 12**: fixes the white blocks on menus (compressed-texture path).

**Build 11**: finished frames go straight from the GPU to the screen. Compressed textures are
sampled by the GPU directly. Gear menu (edit controls, look speed, button size and style),
performance HUD, portrait and landscape.

**Build 8–10**: Metal renderer (smooth at 2×, 60 fps), touch controls, start screen.

**Build 6–7**: first boot on the iPad (shared memory, cache drive fixes).

## Credits

- **[dalves408](https://github.com/dalves408)**, for
  [halo2-recomp](https://github.com/dalves408/halo2-recomp): the Halo 2 static recompilation
  for PC that this port is built from. The recompilation, the PC renderer and most of the
  game-side work are theirs.
- **sp00nz**, for the xboxrecomp toolkit (MIT): the lifter and the reimplemented Xbox
  hardware and kernel.
- **Bungie and Microsoft**, for Halo 2.
- IGVartolu/IGGhost (CLaude) for the Port (Metal renderer, MetalFX, touch controls, launcher, HUD, controller and
  external-display support): this repository.

## License

GPL-3.0 (`LICENSE`), as the project it builds on. The toolkit keeps its own license
(`xboxrecomp-toolkit/LICENSE`, `NOTICE`).
