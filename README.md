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

## Plugins

### `plansubmit.koplugin`

Pushes the open plan and its Ink Away note to the DSH host, so a review is
delivered while the device is awake instead of waiting for the host to poll the
Kindle over SSH.

Menu: **Plan submit** →

- **Submit this plan to the host** — the plan currently open in the reader plus
  the `.inkaway` note attached to it, POSTed as JSON with a bearer token.
- **Submit all queued plans** — retries whatever could not be delivered.

Delivery goes to `POST /plans-kindle/api/submit` (host plugin
[plans-kindle](https://github.com/naqerl/plans-kindle)), which answers `200
{ok:true}` and stores the submission in its inbox; `plans_kindle_submissions`
on the host lists them. When the network is down, the token is wrong, or the
host is unreachable, the payload is written to
`/mnt/us/koreader/settings/plansubmit-queue/` and retried later — nothing is
lost. The same failure also drops the legacy
`/mnt/us/documents/plans/.review/<plan>.ready` sentinel, so a host that can
still SSH into the Kindle notices the review even though the push never landed;
a successful push writes no sentinel, so one tap produces exactly one signal.
This replaces the older `plansreview.koplugin` item *Done redacting — ready for
review*, which only ever wrote that sentinel and left the note to be pulled.

`install.sh` generates the bearer token on the host
(`~/.dsh/plugin-data/plans-kindle/submit-token`), copies the plugin to
`/mnt/us/koreader/plugins/`, and writes
`/mnt/us/koreader/settings/plansubmit.lua` over ssh stdin:

```lua
return {
    url = "https://dsh.naqerl.com/plans-kindle/api/submit",
    token = "…",
    device = "kindle",
}
```

Prerequisites: the host must be reachable from the device (the default URL is a
Tailscale-only DSH behind its trusted-host fence), and the `plans-kindle` host
plugin must be enabled in the profile that serves it — otherwise the endpoint
answers 404 and the device keeps queueing.

Security note: the token is a device-side bearer secret sitting in plaintext on
the Kindle. It only permits *submitting* plans, not reading or deleting them,
and it is not the DSH session token. Rotate by deleting the host token file and
re-running `install.sh`.

## Compatibility

Written against KOReader 2026.07.2 (`FileManager:init`, `FileChooser:refreshPath`,
`UIManager:scheduleIn`); those interfaces have been stable for years, but a
major file manager rewrite could break it. Patches are unsupported by upstream
KOReader — report bugs here, not to the KOReader issue tracker.
