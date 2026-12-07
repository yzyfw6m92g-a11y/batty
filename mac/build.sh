#!/bin/bash
# Builds Batron.app next to this script. (The Swift package keeps its working name, BatteryBar.)
#
#   ./build.sh                 this Mac's architecture
#   ./build.sh --universal     Apple silicon and Intel in one app (what releases ship)
#   ./build.sh --dmg           universal, then Batron.dmg next to the app
#   ./build.sh --install       build, put it in /Applications and start it
set -euo pipefail
cd "$(dirname "$0")"

MODE="${1:-}"
if [ "$MODE" = "--universal" ] || [ "$MODE" = "--dmg" ]; then
    # One architecture at a time, then joined: a two-arch `swift build` needs full Xcode.
    swift build -c release --arch arm64
    swift build -c release --arch x86_64
    BIN=".build/universal"
    mkdir -p "$BIN"
    for product in BatteryBar BatteryWidget BatronFan; do
        lipo -create -output "$BIN/$product" \
            ".build/arm64-apple-macosx/release/$product" ".build/x86_64-apple-macosx/release/$product"
    done
else
    swift build -c release
    BIN=".build/release"
fi

APP="Batron.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/BatteryBar" "$APP/Contents/MacOS/Batron"
# The fan helper: the one part that runs as root (helper-setup.sh installs a root-owned copy).
cp "$BIN/BatronFan" "$APP/Contents/MacOS/batron-fan"
codesign --force --sign - "$APP/Contents/MacOS/batron-fan"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp awake.sh "$APP/Contents/Resources/awake.sh"
cp helper-setup.sh "$APP/Contents/Resources/helper-setup.sh"

# Desktop widget: a sandboxed app extension inside the app. Signed first, then the app.
APPEX="$APP/Contents/PlugIns/BatteryWidget.appex"
mkdir -p "$APPEX/Contents/MacOS"
cp "$BIN/BatteryWidget" "$APPEX/Contents/MacOS/BatteryWidget"
cp Widget/Info.plist "$APPEX/Contents/Info.plist"
codesign --force --sign - --entitlements Widget/Widget.entitlements "$APPEX"

codesign --force --sign - "$APP"

# macOS's app registry (LaunchServices) notices app bundles wherever they appear, so the build
# output becomes a second "Batron" next to the installed one. Two copies with the same identifier
# but different builds are one way WidgetKit loses track of the desktop widget: keep the registry
# to the installed copy only.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$(pwd)/$APP" 2>/dev/null || true

echo "Built $(pwd)/$APP"

if [ "$MODE" = "--dmg" ]; then
    # A disk image with the app and a shortcut to Applications to drag it onto.
    STAGE="$(mktemp -d)"
    cp -R "$APP" "$STAGE/"
    ln -s /Applications "$STAGE/Applications"
    rm -f Batron.dmg
    hdiutil create -volname "Batron" -srcfolder "$STAGE" -ov -format UDZO -fs HFS+ Batron.dmg >/dev/null
    rm -rf "$STAGE"
    echo "Built $(pwd)/Batron.dmg"
elif [ "$MODE" = "--install" ]; then
    # Put it in /Applications and run it from there (the copy "Open at Login" points to).
    pkill -x Batron 2>/dev/null || true
    # The app's former name (before 1.6): the same app under another file name. Two copies with one
    # identifier confuse macOS's registry and the desktop widget, so the old one goes.
    pkill -x Batty 2>/dev/null || true
    if [ -d "/Applications/Batty.app" ]; then
        "$LSREGISTER" -u "/Applications/Batty.app" 2>/dev/null || true
        rm -rf "/Applications/Batty.app"
    fi
    pkill -f 'BatteryWidget.appex' 2>/dev/null || true     # the old widget process
    rm -rf "/Applications/$APP"
    cp -R "$APP" "/Applications/$APP"
    # A new build number in the same place isn't noticed by macOS on its own: WidgetKit then
    # refuses every widget reload ("Bundle version did not match") and the desktop widget goes
    # stale for good. Registering the installed copy afresh fixes that.
    "$LSREGISTER" -u "$(pwd)/$APP" 2>/dev/null || true
    "$LSREGISTER" -f -R -trusted "/Applications/$APP"
    pluginkit -a "/Applications/$APP/Contents/PlugIns/BatteryWidget.appex" 2>/dev/null || true
    open "/Applications/$APP"
    echo "Installed to /Applications/$APP and launched"
else
    echo "Open it with: open \"$(pwd)/$APP\"   (or ./build.sh --install)"
fi
