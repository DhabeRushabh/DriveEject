# DriveEject

Minimal macOS menu bar app for safely ejecting external drives, designed to stay completely out of memory when no drive is attached.

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-blue.svg)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-black.svg)

## Why

exFAT has no filesystem journal, so unplugging an external drive with buffered writes or letting macOS sleep before volumes flush cleanly can cause filesystem corruption and "Disk Not Ejected Properly" warnings.

DriveEject keeps the workflow simple:

- Stays unloaded (`0 MB` RAM, `0%` CPU) when no external disk is mounted
- Shows a single menu bar button while an external physical disk is mounted
- Runs non-forced whole-disk `diskutil eject` on click and alerts with the blocking PID if a file is open
- Flushes and ejects mounted external drives before macOS goes to sleep, and warns on wake if a lock prevented ejection

## Requirements

- Apple Silicon Mac (`arm64`) running macOS 14.0 or later
- Xcode Command Line Tools (`xcode-select --install`)

## Build and Install

Build `build/DriveEject.app` locally without modifying `/Applications` or `LaunchAgents`:

```sh
make
```

Install to `/Applications/DriveEject.app` and load the `launchd` `/Volumes` watcher (`~/Library/LaunchAgents/io.driveeject.watch.plist`):

```sh
git clone https://github.com/DhabeRushabh/DriveEject.git
cd DriveEject
make install
```

Or download `DriveEject-arm64.zip` from [Releases](https://github.com/DhabeRushabh/DriveEject/releases), remove the browser quarantine attribute (`xattr -cr DriveEject.app`, required for ad-hoc signed builds without Apple notarization), and move `DriveEject.app` to `/Applications` (use `make install` from a clone if you want the automatic `/Volumes` watcher configured for you).

## Usage

- Left-click the menu bar item to eject mounted physical disk(s). If a process holds an open file, DriveEject beeps and displays the dissenting PID instead of force-unmounting.
- Right-click or Control-click the menu bar item to open the menu (`Eject <Name>` / `Eject All`, `Quit`).
- Once all external drives unmount, DriveEject terminates automatically until `/Volumes` changes again.

## Architecture

- `launchd` watches `/Volumes` (`ThrottleInterval = 1`) and invokes `DriveEject --watch`.
- `DriveManager` inspects mounted local volumes through `DiskArbitration`, filtering out internal disks, `.dmg`/`ASIF` disk images, hidden volumes, boot-volume symlinks, and iOS device images. Multi-partition drives are grouped by whole-disk BSD node.
- When a mount entry appears before `DAVolumePath` is populated, `--watch` waits up to `2.5s` on `DARegisterDiskAppearedCallback` and `DARegisterDiskDescriptionChangedCallback` before exiting.
- `AppDelegate` registers with `IORegisterForSystemPower` (`kIOMessageSystemWillSleep`) to eject mounted drives before sleep (up to an 8s ceiling before releasing the sleep assertion).

## Testing and Logs

Run unit assertions and automated end-to-end ExFAT tests (requires Accessibility permission for `System Events` UI automation):

```sh
make test
```

Inspect recent logs:

```sh
log show --predicate 'subsystem == "io.driveeject.app"' --last 10m
```

## Uninstall

```sh
make uninstall
```

Or remove installed files manually:

```sh
pkill -x DriveEject || true
launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/io.driveeject.watch.plist" 2>/dev/null || true
rm -rf /Applications/DriveEject.app "$HOME/Library/LaunchAgents/io.driveeject.watch.plist" "$HOME/Library/Preferences/io.driveeject.app.plist"
```

## Credits

Inspired by [Ejectify](https://github.com/nielsmouthaan/ejectify-macos) ([ejectify.app](https://ejectify.app)) by [Niels Mouthaan](https://github.com/nielsmouthaan) (MIT License). Ejectify supports broader features such as post-wake remounting, encrypted APFS Keychain unlocking, Sparkle updates, and localized settings. DriveEject was written separately from scratch for a narrower use case: non-forced whole-disk ejection with zero background memory when unplugged.

## License

[MIT](LICENSE)
