#!/bin/sh
# Run the same on-device classifier as the development app on a synthetic fixture.
set -eu
cd "$(dirname "$0")/.."
case "${1:-acceptance}" in
    acceptance) fixture=Tests/classifier-acceptance.json ;;
    regression) fixture=Tests/classifier-holdout.json ;;
    instructions) fixture=Tests/classifier-instructions.json ;;
    examples) fixture=examples.json ;;
    *) echo 'Usage: sh Tests/evaluate.sh [acceptance|regression|instructions|examples]' >&2; exit 2 ;;
esac
work=$(mktemp -d "${TMPDIR:-/tmp}/sortie-evaluation.XXXXXX")
trap 'rm -rf "$work"' EXIT
app="$work/Model Check.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" build/module-cache
cp Info.plist "$app/Contents/Info.plist"
plutil -remove CFBundleIconFile "$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string local.sortie.Qualification "$app/Contents/Info.plist"
cp "$fixture" "$app/Contents/Resources/fixture.json"
xcrun swiftc -O -target arm64-apple-macos26.0 -module-cache-path build/module-cache \
    Classifier.swift Evaluation.swift -o "$app/Contents/MacOS/Sortie"
codesign --force --sign - --entitlements Sortie.entitlements "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/Sortie" "$app/Contents/Resources/fixture.json"
