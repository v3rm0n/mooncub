#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

version=0.3.0
build="$PWD/.build"
pin=fadd40befee787a97b4fa8991a329994d1fbb549
source_dir="$build/aventproxy-$pin"
mkdir -p "$build"

if [[ ! -d "$source_dir" ]]; then
    curl -fsSL "https://codeload.github.com/thekoma/aventproxy/tar.gz/$pin" -o "$build/avent.tgz"
    tar -xzf "$build/avent.tgz" -C "$build"
fi

if [[ ! -x "$build/go/bin/go" ]]; then
    curl -fsSL https://go.dev/dl/go1.26.12.darwin-arm64.tar.gz -o "$build/go.tgz"
    (cd "$build" && echo '8b4ad658d0e26c675a8ea1577dd19720e0abaa71d1b74745fb780e271889674d  go.tgz' | shasum -a 256 -c -)
    tar -xzf "$build/go.tgz" -C "$build"
fi

# Patch a disposable copy so repeated builds leave the pinned source intact.
(
    stage=$(mktemp -d "$build/bridge.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    cp -R "$source_dir/avent-webrtc-bridge" "$stage/src"
    patch -s -d "$stage/src" -p1 < bridge-relay.patch
    patch -s -d "$stage/src" -p1 < bridge-timing.patch
    cd "$stage/src"
    GOTOOLCHAIN=local "$build/go/bin/go" build -trimpath -o "$build/bridge" .
)

swift build -c release --arch arm64
bin_dir=$(swift build -c release --arch arm64 --show-bin-path)

iconset="$build/Mooncub.iconset"
rm -rf "$iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -Z "$size" assets/mooncub.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -Z "$((size * 2))" assets/mooncub.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$build/Mooncub.icns"

app="$PWD/dist/Mooncub.app"
rm -rf "$app"
mkdir -p \
    "$app/Contents/MacOS" \
    "$app/Contents/Helpers" \
    "$app/Contents/Resources/licenses/aventproxy" \
    "$app/Contents/Resources/licenses/bridge" \
    "$app/Contents/Resources/licenses/mooncub"

cp "$bin_dir/Mooncub" "$app/Contents/MacOS/Mooncub"
cp "$build/bridge" "$app/Contents/Helpers/bridge"
cp "$bin_dir/ViewerWatchdog" "$app/Contents/Helpers/viewer-watchdog"
chmod 755 \
    "$app/Contents/MacOS/Mooncub" \
    "$app/Contents/Helpers/bridge" \
    "$app/Contents/Helpers/viewer-watchdog"

cp "$build/Mooncub.icns" "$app/Contents/Resources/Mooncub.icns"
cp "$source_dir/LICENSE" "$app/Contents/Resources/licenses/aventproxy/LICENSE"
cp "$source_dir/avent-webrtc-bridge/LICENSE" "$app/Contents/Resources/licenses/bridge/LICENSE"
cp "$PWD/LICENSE" "$app/Contents/Resources/licenses/mooncub/LICENSE"
printf 'APPL????' > "$app/Contents/PkgInfo"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Mooncub</string>
    <key>CFBundleExecutable</key>
    <string>Mooncub</string>
    <key>CFBundleIconFile</key>
    <string>Mooncub</string>
    <key>CFBundleIdentifier</key>
    <string>ee.enum.mooncub</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Mooncub</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${version}</string>
    <key>CFBundleVersion</key>
    <string>${version}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
PLIST

# Sign nested helper executables inside-out before signing the outer app bundle.
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$app/Contents/Helpers/bridge"
    codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$app/Contents/Helpers/viewer-watchdog"
    codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$app"
else
    codesign --force --sign - "$app/Contents/Helpers/bridge"
    codesign --force --sign - "$app/Contents/Helpers/viewer-watchdog"
    codesign --force --sign - "$app"
fi

codesign --verify --deep --strict "$app"
