# netbird-updater

Update the local [NetBird](https://github.com/netbirdio/netbird) CLI to the latest release.

## macOS

```sh
./update-netbird-for-macos.sh
```

## Linux

For a binary install at `/usr/local/bin/netbird` managed by systemd. Optionally pass a version (e.g. `0.60.0`); the old binary is kept as `netbird.prev` and restored if the upgrade fails.

```sh
./update-netbird-for-linux.sh [version]
```

## Windows

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\update-netbird-for-windows.ps1
```
