#!/bin/sh
set -eu
cd "$(dirname "$0")"

# Both builds use Apple's on-device model when it is available and fall back to rules.
# The development build gets a separate bundle id so it can sit next to the release app.
case "${1:-development}" in
  development) variant=development; swiftflags="" ; dest="build/Sortie.app" ;;
  release) variant=release; swiftflags=""; dest="build/release/Sortie.app" ;;
  *) echo 'Usage: sh build.sh [development|release]' >&2; exit 2 ;;
esac
mkdir -p build/module-cache "$(dirname "$dest")"
stage=$(mktemp -d "$PWD/build/stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/Sortie.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
if test "$variant" = development; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.sortie.FolderView.ModelPreview' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Sortie Model Preview' "$app/Contents/Info.plist"
fi
cp examples.json "$app/Contents/Resources/"
xcrun swift -module-cache-path build/module-cache Assets/GenerateIcons.swift "$stage/Sortie.iconset" "$app/Contents/Resources"
iconutil -c icns "$stage/Sortie.iconset" -o "$app/Contents/Resources/Sortie.icns"
set --
for file in ./*.swift; do
    case "$file" in ./Evaluation.swift) continue ;; esac
    set -- "$@" "$file"
done
xcrun swiftc -O -target arm64-apple-macos26.0 -module-cache-path build/module-cache $swiftflags "$@" -o "$app/Contents/MacOS/Sortie"
codesign --force --sign - --entitlements Sortie.entitlements "$app"
codesign --verify --strict "$app"
codesign -d --entitlements - --xml "$app" > "$stage/signed.plist" 2>/dev/null
python3 - "$stage/signed.plist" <<'PY'
import plistlib,sys
with open(sys.argv[1],'rb') as source:
    actual=plistlib.load(source)
expected={key:True for key in ('com.apple.security.app-sandbox','com.apple.security.files.user-selected.read-write','com.apple.security.files.bookmarks.app-scope')}
if actual != expected:
    raise SystemExit('Unexpected signed entitlements')
PY
if test -d "$dest"; then mv "$dest" "$stage/previous.app"; fi
if ! mv "$app" "$dest"; then
    if test -d "$stage/previous.app"; then mv "$stage/previous.app" "$dest"; fi
    exit 1
fi
echo "Built $variant app at $dest"
