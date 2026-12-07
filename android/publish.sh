#!/bin/bash
# Builds the Android app and hands it to Batron on this Mac, which offers it to the phone and
# tablet: each installs it by itself on its next sync over Wi‑Fi (see Updater.java).
# Bump versionCode (and versionName) in app/build.gradle first: phones only take a higher one.
#
#   ./publish.sh            build, then publish
#   ./publish.sh --no-build publish the APK that's already built
set -euo pipefail
cd "$(dirname "$0")"

if [[ "${1:-}" != "--no-build" ]]; then
    JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21}" ./gradlew assembleDebug -q
fi

OUT=app/build/outputs/apk/debug
DEST="$HOME/Library/Application Support/Batron/Android"
read -r CODE NAME < <(python3 -c '
import json, sys
e = json.load(open(sys.argv[1]))["elements"][0]
print(e["versionCode"], e["versionName"])' "$OUT/output-metadata.json")

PUBLISHED=0
if [[ -f "$DEST/release.json" ]]; then
    PUBLISHED=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["versionCode"])' "$DEST/release.json")
fi
if (( CODE <= PUBLISHED )); then
    echo "versionCode $CODE isn't higher than the published $PUBLISHED: bump it in app/build.gradle." >&2
    exit 1
fi

mkdir -p "$DEST"
# The APK first, then the version that announces it.
cp "$OUT/app-debug.apk" "$DEST/Batron-android.apk.tmp"
mv "$DEST/Batron-android.apk.tmp" "$DEST/Batron-android.apk"
printf '{"versionCode": %s, "versionName": "%s"}\n' "$CODE" "$NAME" > "$DEST/release.json.tmp"
mv "$DEST/release.json.tmp" "$DEST/release.json"
echo "Published Batron $NAME ($CODE). Phones and tablets install it on their next sync over Wi‑Fi."
