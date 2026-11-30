#!/usr/bin/env bash
# fork-release.sh — build and publish an Echo Show 5 release of this fork, from GitHub Actions
# (.github/workflows/fork-release.yml) or any x86_64 Linux machine with qemu-user-static, binfmt-support
# and uidmap.
#
#   VERSION=v1.6.57 SIGN_KEY_FILE=<seed file> tools/fork-release.sh                 stable, tag VERSION
#   VERSION=v1.6.57-dev.1 CHANNEL=dev SIGN_KEY_FILE=<seed file> tools/fork-release.sh   the dev release
#
# What it does:
#   1. Refuses unless the signing seed's public half is releaseKey in echod/internal/update/trust.go:
#      a release signed with any other key is one no device built from this tree will take.
#   2. Takes the programs built from others' sources (ffmpeg, AirPlay, librespot, the echo canceller,
#      tailscaled) out of an upstream release's Show rootfs, after checking upstream's signed manifest
#      with upstream's key and the rootfs against it. Rebuilding those is hours of C/Rust for no
#      change; everything of this repository's own is built here.
#   3. Builds the rootfs with tools/linux/deploy-rootfs.sh --out, which builds the daemon too.
#   4. Writes and signs manifest.json with mkmanifest, and publishes with gh. The upstream release's
#      third-party source archive goes up beside it, since those are the binaries it carries.
#
# Environment: VERSION (required), SIGN_KEY_FILE (required: base64 ed25519 seed), CHANNEL (stable|dev),
# NOTES (release notes), UPSTREAM_TAG (upstream release to take the third-party programs from; default
# its latest), REPO (default $GITHUB_REPOSITORY), GH_TOKEN (for gh), GO (default go).
set -euo pipefail

VERSION=${VERSION:?set VERSION, e.g. v1.6.57}
SIGN_KEY_FILE=${SIGN_KEY_FILE:?set SIGN_KEY_FILE to the file holding the base64 ed25519 seed}
CHANNEL=${CHANNEL:-stable}
NOTES=${NOTES:-}
REPO=${REPO:-${GITHUB_REPOSITORY:?set REPO, e.g. jellybob/techo5}}
GO=${GO:-go}
UPSTREAM=HuskerMinion/techo5
# Upstream's release key (its echod/internal/update/trust.go), for checking the release the
# third-party programs come from.
UPSTREAM_KEY=KVUuQUbhyKwPBbIneqFEvXYSI+3Hkfu/heCTy5YNVMk=

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=$ROOT/build/fork-release
UP=$OUT/upstream
die() { echo "fork-release: $*" >&2; exit 1; }
say() { echo "== $*"; }

case "$CHANNEL" in
stable) TAG=$VERSION ;;
dev) TAG=dev ;;
*) die "CHANNEL is stable or dev, not $CHANNEL" ;;
esac
[ -s "$SIGN_KEY_FILE" ] || die "no signing seed in $SIGN_KEY_FILE"

rm -rf "$OUT"
mkdir -p "$OUT" "$UP/x" "$ROOT/bin"

# 1. The key. PKCS#8 for an ed25519 seed is this fixed prefix and the 32 bytes; SPKI for a public key
# is the other prefix and its 32 bytes.
say "checking the signing key against trust.go"
want=$(sed -n 's/^var releaseKey = "\(.*\)"$/\1/p' "$ROOT/echod/internal/update/trust.go")
[ -n "$want" ] || die "no releaseKey in echod/internal/update/trust.go"
seed_bytes=$(tr -d ' \r\n' < "$SIGN_KEY_FILE" | base64 -d | wc -c)
[ "$seed_bytes" = 32 ] || die "the signing key is not a base64 32-byte ed25519 seed"
got=$({ printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20'; tr -d ' \r\n' < "$SIGN_KEY_FILE" | base64 -d; } |
	openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64)
[ "$got" = "$want" ] || die "the signing key's public half is $got, but trust.go's releaseKey is $want: put the public key in trust.go"

# 2. The third-party programs, from upstream's signed release.
utag=${UPSTREAM_TAG:-$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$UPSTREAM/releases/latest" | sed 's|.*/tag/||')}
[ -n "$utag" ] || die "could not find upstream's latest release"
say "third-party programs from $UPSTREAM $utag"
base=https://github.com/$UPSTREAM/releases/download/$utag
curl -fsSL -o "$UP/manifest.json" "$base/manifest.json"
curl -fsSL -o "$UP/manifest.json.sig" "$base/manifest.json.sig"
{ printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; printf '%s' "$UPSTREAM_KEY" | base64 -d; } > "$UP/pub.der"
tr -d ' \r\n' < "$UP/manifest.json.sig" | base64 -d > "$UP/sig.bin"
openssl pkeyutl -verify -pubin -inkey "$UP/pub.der" -keyform DER -rawin -in "$UP/manifest.json" -sigfile "$UP/sig.bin" >/dev/null ||
	die "upstream's $utag manifest is not signed by upstream's release key"
read -r rurl rsha < <(python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1]))["rootfs"]["arm"]; print(r["url"], r["sha256"])' "$UP/manifest.json")
case "$rurl" in "https://github.com/$UPSTREAM/releases/download/$utag/"*) ;; *) die "upstream's manifest names a rootfs at $rurl" ;; esac
curl -fsSL -o "$UP/rootfs.tar.gz" "$rurl"
echo "$rsha  $UP/rootfs.tar.gz" | sha256sum -c --quiet - || die "upstream's rootfs is not the one its signed manifest names"
progs=(techo5-aec techo5-librespot techo5-ffmpeg techo5-shairport-sync techo5-nqptp)
tar -xzf "$UP/rootfs.tar.gz" -C "$UP/x" --no-same-owner \
	"${progs[@]/#/./usr/local/bin/}" ./usr/local/bin/tailscaled ./usr/share/licenses/tailscale/LICENSE
for p in "${progs[@]}"; do install -m 755 "$UP/x/usr/local/bin/$p" "$ROOT/bin/$p-arm"; done
install -m 755 "$UP/x/usr/local/bin/tailscaled" "$ROOT/bin/tailscaled-arm64"
install -m 644 "$UP/x/usr/share/licenses/tailscale/LICENSE" "$ROOT/bin/tailscaled-arm64.LICENSE"
curl -fsSL -o "$OUT/techo5-third-party-sources-$VERSION.tar.gz" "$base/techo5-third-party-sources-$utag.tar.gz" ||
	die "upstream's $utag has no techo5-third-party-sources-$utag.tar.gz"

# 3. Inputs and the rootfs (deploy-rootfs.sh builds the daemon and stamps it with VERSION).
say "build inputs"
python3 -I "$ROOT/tools/fetch-inputs.py" --out "$ROOT/inputs"
mkdir -p "$HOME/apk" && install -m 755 "$ROOT/inputs/apk.static" "$HOME/apk/apk.static"
say "rootfs $VERSION"
rootfs=$OUT/rootfs-$VERSION.tar.gz
GO=$GO TECHO5_INPUTS=$ROOT/inputs bash "$ROOT/tools/linux/deploy-rootfs.sh" --out "$rootfs" --version "$VERSION"
install -m 755 "$ROOT/bin/echod-arm" "$OUT/echod-arm"

# 4. The manifest, signed, and the release.
say "manifest"
(cd "$ROOT/echod" && "$GO" run ./cmd/mkmanifest -version "$VERSION" -title "TECHO5 $VERSION" -notes "$NOTES" \
	-release-url "https://github.com/$REPO/releases/tag/$TAG" -from "https://github.com/$REPO/releases/download/$TAG" \
	-arm "$OUT/echod-arm" -rootfs-arm "$rootfs" -out "$OUT/manifest.json" -sign-key "$SIGN_KEY_FILE")
cat "$OUT/manifest.json"
assets=("$OUT/echod-arm" "$rootfs" "$OUT/techo5-third-party-sources-$VERSION.tar.gz" "$OUT/manifest.json" "$OUT/manifest.json.sig")
(cd "$OUT" && sha256sum "${assets[@]##*/}" > SHA256SUMS)
assets+=("$OUT/SHA256SUMS")

say "publishing $TAG on $REPO"
if [ "$CHANNEL" = dev ]; then
	# The rolling dev release: its assets are replaced each time. Kept a prerelease, so "latest" (the
	# stable channel) never points at it.
	gh release view dev --repo "$REPO" >/dev/null 2>&1 ||
		gh release create dev --repo "$REPO" --prerelease --title dev --notes "Rolling dev channel." --target "${GITHUB_SHA:-$(git -C "$ROOT" rev-parse HEAD)}"
	gh release upload dev "${assets[@]}" --repo "$REPO" --clobber
else
	flags=(--verify-tag --title "$VERSION")
	if [ -n "$NOTES" ]; then flags+=(--notes "$NOTES"); else flags+=(--generate-notes); fi
	# A version with a suffix ranks below the release of the same numbers: never "latest".
	case "$VERSION" in *-*) flags+=(--prerelease) ;; *) flags+=(--latest) ;; esac
	gh release create "$VERSION" "${assets[@]}" --repo "$REPO" "${flags[@]}"
fi
say "published: https://github.com/$REPO/releases/tag/$TAG"
