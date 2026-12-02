# netbird-updater

Update the local [NetBird](https://github.com/netbirdio/netbird) CLI to the latest (or a given) release.

## Usage

```sh
./update-netbird-for-linux.sh [version]
./update-netbird-for-macos.sh [version]
.\update-netbird-for-windows.ps1 [version]
```

`version` is optional and accepts `0.84.1` or `v0.84.1`; without it the latest release is installed. Start as a normal user: if NetBird is already at the target version the script exits at once, with no password or elevation prompt. Sudo (Linux, macOS) or elevation (Windows) is requested only when an install is needed.

Output is the same on all three:

```
netbird 0.83.0 -> 0.84.1
sha256 verified            # or: signature verified
done: netbird 0.84.1       # exit 0
```

| Line | Meaning |
|---|---|
| `netbird <have> is up to date` | nothing to do, exit 0 |
| `error: <reason>` | failed, exit 1 |
| `rolling back to <have>` / `rolled back to <have>` | Linux only: the upgrade failed and the old binary was restored |
| `rollback failed: <command>` | Linux only: run the printed command by hand |

## Linux

Binary install at `/usr/local/bin/netbird` under systemd; refuses package-managed installs. Verifies the tarball against the release `sha256` checksums. Stop, swap, start and verify run as a detached background job (own `systemd-run` unit, else `setsid`/`nohup`) so a dropped ssh session, such as one over the NetBird VPN, cannot interrupt it; the script prints `log: /var/log/netbird-update.log` and follows that log (exit code in `.rc` beside it). The old binary is kept as `netbird.prev` and restored automatically on failure. A lock directory prevents concurrent runs.

## macOS

Official `.pkg`; refuses Homebrew-managed installs (use `brew upgrade netbird`). Verifies the pkg signature and pins NetBird's Team ID. Only the `installer` step runs under `sudo`, as a detached background job writing `/var/log/netbird-update.log` (installer output in `.installer`, result in `.rc`), so the ssh drop caused by the restart does not abort it. Over ssh, use `ssh -t` so sudo can ask for the password. The script follows the log and exits with the job's result.

## Windows

Windows PowerShell 5.1+. Verifies the installer's Authenticode signature (valid, signed by NetBird GmbH). Elevates by UAC, or by `runas` to another admin account (`-AdminUser DOMAIN\user`, always by name since the first positional argument is the version); the elevated run's output is shown and its result decides the exit code. Gives up after 15 minutes and keeps the log in `%ProgramData%`.
