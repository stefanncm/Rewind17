# Rewind17

Back up and restore your jailbreak tweaks on **Dopamine**, RootHide or rootless (iOS 15–17, every iOS version Dopamine supports on your device).

- Pick tweaks from everything installed (or all packages); their dependencies are added automatically.
- One dated `.zip` in `/var/mobile/Documents/Rewind17/` with:
  - `debs/`: the packages' `.deb` files, from the apt/Sileo cache or rebuilt from the installed files, so restores work offline
  - `prefs/jbroot/` and `prefs/real/`: the tweaks' preference plists from both Preferences folders
  - `sources/`: your Sileo / apt sources
  - `manifest.json`: date, device, iOS, package versions
- Restore from any zip in Files / iCloud: sources are merged, offline debs are installed first and the rest comes from your sources, preferences are written back, then a userspace reboot.
- Saved backups list with dates, swipe to share or delete, Import Only / Restore & Import.

**Sileo source:** https://stefanncm.github.io/Rewind17/ (Sileo picks the right build: `iphoneos-arm64e` for RootHide, `iphoneos-arm64` for rootless)

Backups are tied to their jailbreak type for the `.deb` files: restoring a RootHide backup on rootless (or the other way) installs every package from your sources instead, and still restores preferences and sources.

Root work (dpkg/apt, rebuilding debs, writing sources) is done by a small setuid helper, `rewind17helper`, that only accepts a fixed set of commands and only paths inside Rewind17's work folder.

Zip support uses [miniz](https://github.com/richgel999/miniz) (MIT, see `rewind17app/miniz/LICENSE`).

License: GPL-3.0.
