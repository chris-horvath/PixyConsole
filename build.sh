#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.0
rm -rf build/PixyConsole.app
mkdir -p build/PixyConsole.app/Contents/MacOS
# Build the pinned upstream shared library for this Mac. The app contains
# the dylib, license, and exact corresponding source; no Homebrew required.
libusb_version=1.0.30
libusb_sha256=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
deps="$PWD/build/deps"
archive="$deps/libusb-$libusb_version.tar.bz2"
source_url="https://github.com/libusb/libusb/releases/download/v$libusb_version/libusb-$libusb_version.tar.bz2"
prefix="$deps/libusb-$libusb_version-$(uname -m)-macos14"
mkdir -p "$deps"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 2 "$source_url" -o "$archive.part"
    mv "$archive.part" "$archive"
fi
printf '%s  %s\n' "$libusb_sha256" "$archive" | shasum -a 256 -c -
if [[ ! -f "$prefix/lib/libusb-1.0.0.dylib" ]]; then
    work=$(mktemp -d "$deps/build-libusb.XXXXXX")
    tar -xjf "$archive" -C "$work"
    (cd "$work/libusb-$libusb_version"
     MACOSX_DEPLOYMENT_TARGET=14.0 CFLAGS="-O2 -mmacosx-version-min=14.0" \
       ./configure --prefix="$prefix" --enable-shared --disable-static
     make -j"$(sysctl -n hw.logicalcpu)"
     make install)
    rm -rf "$work"
fi
frameworks="$PWD/build/PixyConsole.app/Contents/Frameworks"
thirdparty="$PWD/build/PixyConsole.app/Contents/Resources/ThirdParty/libusb"
mkdir -p "$frameworks" "$thirdparty"
cp -L "$prefix/lib/libusb-1.0.0.dylib" "$frameworks/libusb-1.0.0.dylib"
chmod u+w "$frameworks/libusb-1.0.0.dylib"
install_name_tool -id @rpath/libusb-1.0.0.dylib "$frameworks/libusb-1.0.0.dylib"
codesign --force --sign - "$frameworks/libusb-1.0.0.dylib"
tar -xOf "$archive" "libusb-$libusb_version/COPYING" > "$thirdparty/COPYING"
tar -xOf "$archive" "libusb-$libusb_version/AUTHORS" > "$thirdparty/AUTHORS"
cp "$archive" "$thirdparty/"
printf 'libusb %s — LGPL-2.1-or-later\nUpstream source: %s\nSHA-256: %s\nThe unmodified corresponding source archive is included alongside this notice.\n' "$libusb_version" "$source_url" "$libusb_sha256" > "$thirdparty/NOTICE.txt"
icons="build/PixyConsole.app/Contents/Resources/StatusIcons"
mkdir -p "$icons"
# Rebuild the complete icon set from four original SVGs.
rm -f "$icons"/pixy_*.svg
for name in standard standard_muted privacy; do
    test -s "Resources/StatusIcons/pixy_$name.svg"
    cp "Resources/StatusIcons/pixy_$name.svg" "$icons/"
done
# Tracking uses the blue face accent even when muted; the microphone glyph
# stays red to distinguish the combined state.
grep -q '#0FE500' "$icons/pixy_standard.svg"
grep -q '#E50004' "$icons/pixy_standard_muted.svg"
sed 's/#0FE500/#039EFE/g' "$icons/pixy_standard.svg" > "$icons/pixy_tracking.svg"
# Only recolor the mouth path; retain both red microphone shapes.
sed '/<path d="M10\.5 15C/ s/#E50004/#039EFE/' "$icons/pixy_standard_muted.svg" > "$icons/pixy_tracking_muted.svg"
grep -q '#039EFE' "$icons/pixy_tracking_muted.svg"
grep -q '#E50004' "$icons/pixy_tracking_muted.svg"
# Use the supplied slashed camera artwork for disconnected or unavailable devices.
test -s Resources/StatusIcons/pixy_not_connected.svg
cp Resources/StatusIcons/pixy_not_connected.svg "$icons/pixy_unavailable.svg"
# Light-mode accents target 4.5:1 against the panel reference background (#F7F7FA).
for name in standard standard_muted tracking tracking_muted privacy unavailable; do
    sed -e 's/fill="white"/fill="#1C1C1E"/g' -e 's/#0FE500/#00842F/g' -e 's/#039EFE/#0276BE/g' -e 's/#E50004/#E11820/g' -e 's/#8E8E93/#717177/g' "$icons/pixy_$name.svg" > "$icons/pixy_${name}_light.svg"
done
# Preserve the supplied app artwork and generate a native multi-resolution icon.
iconset="build/PixyConsole.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Resources/PixyConsole_app_icon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    if [[ "$size" -lt 512 ]]; then
        pixels=$((size * 2))
        sips -z "$pixels" "$pixels" Resources/PixyConsole_app_icon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
    fi
done
iconutil -c icns "$iconset" -o build/PixyConsole.app/Contents/Resources/PixyConsole.icns
clang -mmacosx-version-min=14.0 -c Sources/CameraBridge.c -o build/CameraBridge.o
cp Sources/PixyConsole.swift build/main.swift
swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 -import-objc-header Sources/CameraBridge.h Sources/VideoFormat.swift Sources/TrackingMath.swift Sources/QuietStop.swift Sources/TrackingFaces.swift Sources/SoftwareTracking.swift Sources/StatusLED.swift build/main.swift build/CameraBridge.o -framework IOKit -framework CoreFoundation -framework CoreAudio -framework AVFoundation -framework CoreMedia -framework Vision -framework CoreVideo -framework ImageIO -framework ServiceManagement -o build/PixyConsole.app/Contents/MacOS/PixyConsole
cat > build/PixyConsole.app/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>PixyConsole</string><key>CFBundleIdentifier</key><string>hu.krisztianhorvath.pixyconsole</string><key>CFBundleName</key><string>PixyConsole</string><key>CFBundleDisplayName</key><string>PixyConsole</string><key>CFBundleIconFile</key><string>PixyConsole.icns</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>0.1.57</string><key>CFBundleVersion</key><string>58</string><key>NSHumanReadableCopyright</key><string>© 2026–2027 Krisztián Horváth</string><key>NSCameraUsageDescription</key><string>Use the EMEET PIXY for local face tracking only when Software Tracking is enabled.</string><key>LSUIElement</key><true/><key>LSMinimumSystemVersion</key><string>14.0</string></dict></plist>
PLIST
# Preserve project and upstream license notices in the distributable app.
cp LICENSE THIRD_PARTY_NOTICES.md build/PixyConsole.app/Contents/Resources/
codesign --force --sign - build/PixyConsole.app
