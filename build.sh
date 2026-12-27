#!/bin/sh
# Builds the app, and tells where it is.
#   ./build.sh                    only builds it
#   ./build.sh install [folder]   also puts it into /Applications, or another folder, in place of the one there
set -e
case "$1" in
    "") ;;
    install) folder=$(cd "${2:-/Applications}" && pwd -P) ;;
    *) echo "Usage: $0 [install [folder]]" >&2; exit 2 ;;
esac
cd "$(dirname "$0")"
xcodebuild -quiet -project FView.xcodeproj -scheme FView -configuration Release -derivedDataPath build/DerivedData build
built="$PWD/build/DerivedData/Build/Products/Release/FView.app"
echo "Built $built"

# With the app installed, files are to be opened by that one, and not by its copy in the build folder
register=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
installed=build/installed
if [ -z "$folder" ]; then
    if [ -f "$installed" ] && [ -d "$(cat "$installed")" ]; then "$register" -u "$built" || true; fi
    exit 0
fi

app="$folder/FView.app"
if [ -e "$app" ] && [ "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist" 2>/dev/null)" != io.github.karpov-sv.FView ]; then
    echo "$app is some other app, so it is left as it is" >&2; exit 1
fi
if ps -axo comm= | grep -qxF "$app/Contents/MacOS/FView"; then
    echo "FView is running from $folder: quit it, and install again" >&2; exit 1
fi
# The old one stays until the whole of the new one is there
new="$folder/.FView-new.app"
trap 'rm -rf "$new"' EXIT
rm -rf "$new"
ditto "$built" "$new"
rm -rf "$app"
mv "$new" "$app"
echo "$app" > "$installed"
"$register" -u "$built" || true
"$register" -f "$app" || true
echo "Installed $app"
