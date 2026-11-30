#!/usr/bin/env bash
# deploy-rootfs-from-github.sh — deploy-rootfs.sh's install half, with the rootfs a GitHub release already
# carries (.github/workflows/fork-release.yml builds and publishes it) instead of one built here.
#
#   HOST=<unit> tools/linux/deploy-rootfs-from-github.sh [--version vX.Y.Z[.N] | --dev] [--install] [--reboot]
#   tools/linux/deploy-rootfs-from-github.sh --version vX.Y.Z --out rootfs.tar.gz      download only, keep the file
#
# The release's manifest.json is checked against its signature with releaseKey from
# echod/internal/update/trust.go (the key the devices themselves trust), and the rootfs against the
# manifest's SHA-256, before anything reaches the unit: the same checks the updater makes on the device.
# Then it goes to /data/techo5-linux on the unit, and with --install into the inactive slot (slotctl).
#
# Default release: the latest stable one. --dev takes the rolling dev release.
#
# Environment: HOST (the unit; needed unless --out), KEY (the SSH key the unit accepts; default
# TECHO5_SSH_KEY, else ~/.ssh/id_ed25519), REPO (default: the origin remote's GitHub repository),
# RELEASE_KEY (default: releaseKey in trust.go).
# Needs curl, python3 and OpenSSL 3 (ed25519); on macOS with Nix:
#   nix shell nixpkgs#openssl nixpkgs#python3 --command tools/linux/deploy-rootfs-from-github.sh ...
set -euo pipefail

HOST=${HOST:-}
KEY=${KEY:-${TECHO5_SSH_KEY:-$HOME/.ssh/id_ed25519}}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
VERSION=; DEV=; INSTALL=; REBOOT=; KEEP=
while [ $# -gt 0 ]; do
	case "$1" in
	--version) VERSION=$2; shift 2;;
	--dev) DEV=1; shift;;
	--install) INSTALL=1; shift;;
	--reboot) REBOOT=1; shift;;
	--out) KEEP=$2; shift 2;;
	*) echo "unknown argument: $1" >&2; exit 1;;
	esac
done
die() { echo "deploy-rootfs-from-github: $*" >&2; exit 1; }
[ -z "$VERSION" ] || [ -z "$DEV" ] || die "--version and --dev do not go together"
[ -n "$HOST" ] || [ -n "$KEEP" ] || die "HOST is not set: HOST=<the device's address> $0 ..., or $0 --out rootfs.tar.gz"
[ -z "$REBOOT" ] || [ -n "$INSTALL" ] || die "--reboot goes with --install"

if [ -z "${REPO:-}" ]; then
	REPO=$(git -C "$ROOT" remote get-url origin | sed -E 's#^(https://github\.com/|git@github\.com:)##; s#\.git$##')
fi
case "$REPO" in */*) ;; *) die "REPO is not owner/name: $REPO" ;; esac
RELEASE_KEY=${RELEASE_KEY:-$(sed -n 's/^var releaseKey = "\(.*\)"$/\1/p' "$ROOT/echod/internal/update/trust.go")}
[ -n "$RELEASE_KEY" ] || die "no releaseKey in echod/internal/update/trust.go"
openssl version | grep -q '^OpenSSL [3-9]' || die "needs OpenSSL 3 for ed25519 (macOS's openssl is LibreSSL): nix shell nixpkgs#openssl"

if [ -n "$DEV" ]; then base=https://github.com/$REPO/releases/download/dev
elif [ -n "$VERSION" ]; then base=https://github.com/$REPO/releases/download/$VERSION
else base=https://github.com/$REPO/releases/latest/download
fi

DL=$ROOT/build/rootfs-download
mkdir -p "$DL"
echo "== manifest from $base"
curl -fsSL -o "$DL/manifest.json" "$base/manifest.json" || die "no manifest.json at $base"
curl -fsSL -o "$DL/manifest.json.sig" "$base/manifest.json.sig" || die "no manifest.json.sig at $base"

# SPKI for an ed25519 public key is this fixed prefix and its 32 bytes.
{ printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; printf '%s' "$RELEASE_KEY" | base64 -d; } > "$DL/pub.der"
tr -d ' \r\n' < "$DL/manifest.json.sig" | base64 -d > "$DL/sig.bin"
openssl pkeyutl -verify -pubin -inkey "$DL/pub.der" -keyform DER -rawin -in "$DL/manifest.json" -sigfile "$DL/sig.bin" >/dev/null 2>&1 ||
	die "the manifest at $base is NOT signed by releaseKey: not installing it"

read -r got_version rurl rsha < <(python3 -I -c '
import json, sys
m = json.load(open(sys.argv[1]))
r = (m.get("rootfs") or {}).get("arm")
if not r:
    sys.exit("the manifest names no Show rootfs (rootfs.arm)")
print(m["version"], r["url"], r["sha256"])' "$DL/manifest.json") || die "could not read the manifest"
[ -z "$VERSION" ] || [ "$got_version" = "$VERSION" ] || die "the $VERSION release's manifest says $got_version"
case "$rurl" in "https://github.com/$REPO/releases/download/"*) ;; *) die "the manifest names a rootfs outside $REPO: $rurl" ;; esac
echo "== $got_version, signed by releaseKey"

file=$DL/$(basename "$rurl")
sum() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
if [ -f "$file" ] && [ "$(sum "$file")" = "$rsha" ]; then
	echo "== $file already downloaded"
else
	echo "== downloading $rurl"
	curl -fL --retry 3 -o "$file" "$rurl"
	[ "$(sum "$file")" = "$rsha" ] || { rm -f "$file"; die "the rootfs is not the one the signed manifest names"; }
fi
echo "== sha256 $rsha matches the manifest"

if [ -n "$KEEP" ]; then
	mkdir -p "$(dirname "$KEEP")"; cp "$file" "$KEEP"; echo "downloaded: $KEEP"
	[ -n "$HOST" ] || exit 0
fi

OUT=/data/techo5-linux/techo5-rootfs-$got_version.tar.gz
SSH=(ssh -i "$KEY" -o StrictHostKeyChecking=no "root@$HOST")
echo "== shipping the rootfs to $HOST"
"${SSH[@]}" "mkdir -p /data/techo5-linux"
scp -O -i "$KEY" -o StrictHostKeyChecking=no "$file" "root@$HOST:$OUT"

if [ -n "$INSTALL" ]; then
	echo "== installing into the inactive slot"
	"${SSH[@]}" "PATH=/usr/local/sbin:\$PATH; slotctl install $OUT && slotctl status"
	if [ -n "$REBOOT" ]; then
		echo "== rebooting"
		"${SSH[@]}" "sync; reboot" || true
	fi
else
	echo "on the device: $OUT. Install with: slotctl install $OUT"
fi
