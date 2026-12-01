#!/usr/bin/env bash
set -euo pipefail

# Developer ID Installer: NetBird GmbH
EXPECTED_TEAM_ID="TA739QLA7A"

ARCH=$(uname -m)
case "$ARCH" in
  arm64)  PKG_ARCH="darwin_arm64" ;;
  x86_64) PKG_ARCH="darwin_amd64" ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

# Homebrew owns its own copy; installing the .pkg on top would make the two fight.
# Don't infer from the prefix: on Intel Macs /usr/local is also where the official .pkg installs.
NB_PATH=$(command -v netbird 2>/dev/null || true)
NB_REAL=""
# macOS readlink only gained -f in 12.3; resolve symlinks by hand so older systems still detect Cellar.
resolve_link() {
  local p=$1 t n=0
  while [[ -L "$p" && $n -lt 40 ]]; do
    t=$(readlink "$p") || break
    if [[ "$t" == /* ]]; then p=$t; else p="$(dirname "$p")/$t"; fi
    n=$((n + 1))
  done
  echo "$(cd -P "$(dirname "$p")" 2>/dev/null && pwd)/$(basename "$p")"
}
if [[ -n "$NB_PATH" ]]; then NB_REAL=$(resolve_link "$NB_PATH" 2>/dev/null || true); fi
if { command -v brew >/dev/null 2>&1 && brew list --formula netbird >/dev/null 2>&1; } \
   || [[ "$NB_REAL" == */Cellar/* ]]; then
  echo "netbird looks Homebrew-managed; update it with: brew upgrade netbird" >&2
  exit 1
fi

VERSION=$(curl -fsSL https://api.github.com/repos/netbirdio/netbird/releases/latest \
  | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p')

if [[ -z "$VERSION" ]]; then
  echo "Failed to determine latest netbird version" >&2
  exit 1
fi

CURRENT=""
if [[ -n "$NB_PATH" ]]; then
  CURRENT=$(netbird version 2>/dev/null | head -n1 | awk '{print $NF}' | sed 's/^v//' || true)
fi

echo "Latest:  $VERSION"
echo "Current: ${CURRENT:-not installed}"

if [[ "$CURRENT" == "$VERSION" ]]; then
  echo "Already up to date."
  exit 0
fi

PKG="netbird_${VERSION}_${PKG_ARCH}.pkg"
URL="https://github.com/netbirdio/netbird/releases/download/v${VERSION}/${PKG}"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/nbup.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
DEST="$WORK/$PKG"

echo "Downloading $URL"
curl -fL --progress-bar -o "$DEST" "$URL"

# --check-signature fails on unsigned or tampered packages; the Team ID pin
# additionally rejects a validly signed package from anyone else.
SIG=$(pkgutil --check-signature "$DEST" 2>&1) || { echo "Package signature check failed:" >&2; echo "$SIG" >&2; exit 1; }
# Only the leaf certificate (entry 1) counts; a Team ID further up the chain proves nothing.
LEAF=$(grep -E '^[[:space:]]*1\. ' <<<"$SIG" | head -n1)
if ! grep -Eq "Developer ID Installer: .*\(${EXPECTED_TEAM_ID}\)$" <<<"$LEAF"; then
  echo "Package is not signed by Team ID $EXPECTED_TEAM_ID:" >&2
  echo "$SIG" >&2
  exit 1
fi
echo "Signature OK (Team ID $EXPECTED_TEAM_ID)"

echo "Installing $PKG (sudo required)"
sudo installer -target / -pkg "$DEST"

INSTALLED=$(netbird version 2>/dev/null | head -n1 | awk '{print $NF}' | sed 's/^v//' || true)
if [[ "$INSTALLED" != "$VERSION" ]]; then
  echo "Installed version is '${INSTALLED:-unknown}', expected $VERSION" >&2
  exit 1
fi
echo "Done. Installed netbird $VERSION."

STATUS=$(netbird status 2>&1 || true)
if grep -Eq 'Management|Signal' <<<"$STATUS"; then
  grep -E 'Management|Signal' <<<"$STATUS"
else
  head -n 5 <<<"$STATUS"
fi
