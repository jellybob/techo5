#!/bin/sh
# fork-panel.sh — builds the TECHO5 Panel app for a release of this fork, from .github/workflows/
# fork-release.yml (job panel): echod's two libraries from this checkout (as build.yml's panel job
# builds them), the APK around them (techo5-panel's tools/build-apk.sh with PREBUILT_LIBS, so it
# carries exactly those) and version.json, in <panel checkout>/build/release. The workflow attaches
# the APK and version.json to the release; tablets read <PANEL_UPDATE_URL>/version.json and install
# the APK it names (techo5-panel's Updater.java).
#
#   PANEL=<techo5-panel checkout> KEYSTORE=<file> KEYSTORE_PASS_FILE=<file> NDK=<ndk> \
#     PANEL_UPDATE_URL=https://github.com/<repo>/releases/latest/download tools/fork-panel.sh
set -eu

techo5=$(cd "$(dirname "$0")/.." && pwd)
here=$(cd "${PANEL:?set PANEL to the techo5-panel checkout}" && pwd)
die() { echo "fork-panel: $*" >&2; exit 1; }
say() { echo "== $*"; }

NDK=${NDK:?set NDK to the Android NDK}
API=26
url=${PANEL_UPDATE_URL:?set PANEL_UPDATE_URL, e.g. https://github.com/jellybob/techo5/releases/latest/download}
b=$here/build
libs=$b/ci-libs
rm -rf "$libs" "$b/release"
mkdir -p "$libs" "$b/release" "$b/models"

# The version: minutes since 2026-01-01 UTC, as build-apk.sh and release.sh count it.
code=$(( ( $(date -u +%s) - 1767225600 ) / 60 ))
name=0.1.$code
commit=$(git -C "$techo5" rev-parse HEAD)
say "TECHO5 Panel $name, echod from techo5 $commit"

# 1. echod's libraries, as techo5's build.yml panel job builds them.
say "echod"
bin=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin
ldflags="-s -w -X github.com/HuskerMinion/techo5/echod/internal/layout.Version=v$name"
(cd "$techo5/echod" &&
	go test -tags panel ./... &&
	GOOS=android CGO_ENABLED=1 GOARCH=arm64 CC="$bin/aarch64-linux-android$API-clang" \
		go build -tags panel -trimpath -ldflags "$ldflags" -o "$libs/libechod-arm64-v8a.so" ./cmd/echod &&
	GOOS=android CGO_ENABLED=1 GOARCH=arm GOARM=7 CC="$bin/armv7a-linux-androideabi$API-clang" \
		go build -tags panel -trimpath -ldflags "$ldflags" -o "$libs/libechod-armeabi-v7a.so" ./cmd/echod)
(cd "$libs" && sha256sum libechod-*.so > SHA256SUMS)
echo "$code" > "$libs/version-code"

# 2. The wake word models the APK carries (techo5's tools/fetch-inputs.py, models only).
say "wake word models"
python3 -I - "$techo5/tools/fetch-inputs.py" "$b/models" <<'PY'
import importlib.util, json, os, sys
script, out = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.dirname(script))
spec = importlib.util.spec_from_file_location('fetch_inputs', script)
f = importlib.util.module_from_spec(spec)
spec.loader.exec_module(f)
for m in f.MODELS:
    for ext in ('tflite', 'json'):
        name = '%s.%s' % (m, ext)
        f.download_checked('%s/%s' % (f.MODELS_REPO, name), os.path.join(out, name), f.MODEL_SHA256[name])
for m, (path, phrase) in f.EXTRA_MODELS.items():
    name = '%s.tflite' % m
    f.download_checked('%s/%s' % (f.EXTRA_MODELS_REPO, path), os.path.join(out, name), f.MODEL_SHA256[name])
    with open(os.path.join(out, '%s.json' % m), 'w') as js:
        json.dump({'wake_word': phrase, 'model': name, 'trained_languages': ['en']}, js, indent=2)
PY

# 3. The APK, around exactly those libraries, updating from this repository's latest release.
say "APK"
PREBUILT_LIBS=$libs VERSION_CODE=$code MODELS=$b/models PANEL_UPDATE_URL=$url sh "$here/tools/build-apk.sh" "$techo5"
[ "$(cat "$b/kind")" = release ] || die "build-apk.sh made a $(cat "$b/kind") build"
[ "$(cat "$b/update-url")" = "$url" ] || die "the APK updates from $(cat "$b/update-url"), not $url"
[ "$(cat "$b/version-code")" = "$code" ] || die "the APK is version $(cat "$b/version-code"), not $code"

apk=techo5-panel-$code.apk
cp "$b/techo5-panel.apk" "$b/release/$apk"
cp "$here/NOTICE" "$here/LICENSE" "$b/release/"
sha=$(sha256sum "$b/release/$apk" | cut -d' ' -f1)
printf '{\n  "versionCode": %s,\n  "versionName": "%s",\n  "apk": "%s",\n  "sha256": "%s"\n}\n' \
	"$code" "$name" "$apk" "$sha" > "$b/release/version.json"
cat "$b/release/version.json"

say "built in $b/release"
