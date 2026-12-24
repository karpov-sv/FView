#!/bin/sh
# Builds the app, and tells where it is.
set -e
cd "$(dirname "$0")"
xcodebuild -quiet -project FView.xcodeproj -scheme FView -configuration Release -derivedDataPath build/DerivedData build
echo "Built $PWD/build/DerivedData/Build/Products/Release/FView.app"
