# netbird-updater

Update the local [NetBird](https://github.com/netbirdio/netbird) CLI to the latest release.

## macOS

```sh
./update-netbird-for-macos.sh
```

Aborts before installing if netbird is Homebrew-managed (`brew list --formula netbird` succeeds, or the binary resolves into a `Cellar`) or the `.pkg`'s leaf certificate is not NetBird's Developer ID Team ID; afterwards it re-checks the installed version.

## Linux

For a binary install at `/usr/local/bin/netbird` managed by systemd. Without an argument it updates to the latest release; optionally pass a version (e.g. `0.60.0`). The old binary is kept as `netbird.prev` and restored if the upgrade fails.

```sh
./update-netbird-for-linux.sh [version]
```

Run it as a normal user: it only re-runs itself through `sudo` (asking for your password) once an update is actually needed, so "already up to date" never prompts. A lock directory (`/run/netbird-update.lock`, or under `/var/lock`) stops a second run while one is in progress. Checks, download and verification run in the foreground; the stop, swap, start and verify (with rollback) phase then runs detached in the background (in its own `systemd-run` unit when available, otherwise `setsid`/`nohup`), so an ssh session dropped by stopping NetBird (e.g. when connected over the NetBird VPN) does not interrupt it. The script echoes the log and exits with the background job's result; if you lose the session, read `/var/log/netbird-update.log` (exit code in `/var/log/netbird-update.log.rc`). If the foreground script is killed or the background job dies without a result, it reports that instead of waiting. If restoring the old binary itself fails, the old binary is kept as `netbird.old` and the log prints the manual restore command.

Before touching the service it aborts if netbird looks package-managed (`/usr/bin/netbird`, or on `PATH` elsewhere), the architecture has no release asset, or the tarball fails its `sha256sum` check against the release checksums. The binary is swapped atomically; `netbird.prev` is only refreshed when the current binary runs. After a rollback it re-verifies the old version and service.

## Windows

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\update-netbird-for-windows.ps1
```

Verifies the installer's Authenticode signature (must be `Valid` and signed by `O=` and `CN=` NetBird GmbH) before running it, checks the installer exit code and the installed version, always deletes the temp installer, and reports failures instead of exiting silently: the elevated run writes its output to a per-run `%ProgramData%\netbird-update-<guid>.log` (UTF-16LE) and an `OK`/`FAIL` marker next to it, and the script prints the log and exits 1 on `FAIL`. After a 15-minute timeout it exits 1 and keeps the log, since the elevated run may still be going.
