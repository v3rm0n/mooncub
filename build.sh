#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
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
if [[ ! -x "$build/venv/bin/python" ]]; then uv venv --managed-python --python 3.12 "$build/venv"; fi
mkdir -p "$build/client"
for module in api const payload redact region; do
    cp "$source_dir/custom_components/philips_avent/$module.py" "$build/client/"
done
py="$build/venv/bin/python"
uv pip sync --python "$py" requirements.lock
cp "$("$py" -c 'import imageio_ffmpeg as f; print(f.get_ffmpeg_exe())')" "$build/video-decoder"
iconset="$build/Mooncub.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -Z "$size" assets/mooncub.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -Z "$((size * 2))" assets/mooncub.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset"
cp "$iconset/icon_128x128.png" "$build/mooncub.png"
swiftc -target arm64-apple-macosx11.0 -O viewer-watchdog.swift -o "$build/viewer-watchdog"

# Sign embedded libraries and helpers with the same identity as the app.
set --
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    set -- --codesign-identity "$SIGNING_IDENTITY"
fi
"$build/venv/bin/pyinstaller" --noconfirm --windowed --onedir --name 'Mooncub' \
    --icon "$build/Mooncub.icns" --add-data "$build/mooncub.png:assets" \
    --osx-bundle-identifier ee.enum.mooncub --workpath "$build/freeze" --specpath "$build" \
    --paths "$build/client" \
    --add-binary "$build/bridge:." --add-binary "$build/video-decoder:." \
    --add-binary "$build/viewer-watchdog:." \
    --add-data "$source_dir/LICENSE:licenses/aventproxy" \
    --add-data "$source_dir/avent-webrtc-bridge/LICENSE:licenses/bridge" \
    --hidden-import Crypto.Cipher.PKCS1_v1_5 --hidden-import Crypto.PublicKey.RSA \
    "$@" "$PWD/mooncub.py"

# PyInstaller defaults the macOS bundle version to 0.0.0.
version=0.3.0
app="$PWD/dist/Mooncub.app"
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$version" "$app/Contents/Info.plist"
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$app"
else
    codesign --force --sign - "$app"
fi
codesign --verify --deep --strict "$app"
