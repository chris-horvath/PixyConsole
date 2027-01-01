#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
./build.sh
source_app="$PWD/build/PixyConsole.app"
target="/Applications/PixyConsole.app"
bundle_id="hu.krisztianhorvath.pixyconsole"
codesign --verify --strict "$source_app"
if [[ -e "$target" ]]; then
    existing_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$target/Contents/Info.plist")
    if [[ "$existing_id" != "$bundle_id" ]]; then
        echo "Refusing to overwrite an unrelated app at $target." >&2
        exit 1
    fi
fi
# Stage a complete, verified bundle before replacing an installed copy.
stage=$(mktemp -d /Applications/.PixyConsole-install.XXXXXX)
backup="$stage/previous"
cleanup() {
    if [[ -d "$backup" && ! -e "$target" ]]; then mv "$backup" "$target"; fi
    rm -rf "$stage"
}
trap cleanup EXIT
ditto "$source_app" "$stage/PixyConsole.app"
codesign --verify --strict "$stage/PixyConsole.app"
osascript -e 'if application id "hu.krisztianhorvath.pixyconsole" is running then tell application id "hu.krisztianhorvath.pixyconsole" to quit'
if [[ -d "$target" ]]; then mv "$target" "$backup"; fi
mv "$stage/PixyConsole.app" "$target"
if ! codesign --verify --strict "$target"; then
    mv "$target" "$stage/invalid"
    exit 1
fi
open -n "$target"
echo "Installed $target"
