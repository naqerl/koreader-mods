# koreader-mods

Small, self-contained patches for [KOReader](https://github.com/koreader/koreader).

Drop a patch into `koreader/patches/` on the device, restart KOReader, done.
The numeric prefix is the patch priority (`1-` early, `2-` late — applied after
UIManager is up; see `frontend/userpatch.lua` in KOReader).

## Patches

### `2-filemanager-auto-refresh.lua`

Keeps the file browser in sync with what is actually on disk.

KOReader only re-reads a directory when something explicitly asks it to
(navigating into it, closing a book, after one of its own file operations such
as a Calibre wireless transfer). If a folder listing is left on screen and files
appear or disappear from outside — USB networking + scp, Syncthing, a mounted
share, Calibre's content server, a shell on the device — the listing keeps
showing the old contents until you navigate away and back.

Core has no filesystem watcher for this, so the patch polls the visible
directory (one listing per interval, no recursion) and calls the same
`refreshPath()` that the file manager's own refresh action uses:

* 5 second interval by default, override with `fm_auto_refresh_interval`
  (2–60 seconds) in `settings.reader.lua`:

  ```lua
  return {
      -- ...
      fm_auto_refresh_interval = 10,
  }
  ```

* Scroll position and focus are preserved (KOReader restores them itself).
* Skipped while select mode is active, so a selection is never disturbed.
* Each refresh logs one `AutoRefresh: <path> changed, refreshed` line to
  `crash.log` / stdout. Set `local DEBUG = true` at the top of the patch for a
  line on every poll (noisy, only useful while debugging).
* Removing the file turns it off; there are no other moving parts.

Note that if you only want an occasional manual refresh, KOReader already has
one: **hold a corner of the screen in the file browser** (top right by default)
→ "Refresh content", rebindable in Settings → Taps and gestures → Gestures in
file browser.

## Install

```sh
./install.sh                 # pushes patches/ to root@kindle:/mnt/us/koreader/patches
./install.sh user@192.0.2.10 # or another host
```

Then restart KOReader (or just press "Restart KOReader" in its menu) for the
patch to load. `install.sh` does not restart KOReader for you: a restart
interrupts whatever the device is showing.

## Manual install

```sh
mkdir -p /mnt/us/koreader/patches
scp patches/*.lua root@kindle:/mnt/us/koreader/patches/
```

## Compatibility

Written against KOReader 2026.07.2 (`FileManager:init`, `FileChooser:refreshPath`,
`UIManager:scheduleIn`); those interfaces have been stable for years, but a
major file manager rewrite could break it. Patches are unsupported by upstream
KOReader — report bugs here, not to the KOReader issue tracker.
