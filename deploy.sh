#!/bin/zsh
# Deploy Folio to Harsha's iPhone without pressing Run in Xcode.
# Must run inside the macOS GUI login session (keychain unlocked there);
# over SSH, codesign fails with errSecInternalComponent. Trigger via the
# com.harsha.folio-deploy LaunchAgent, see README "Deploy to iPhone".
set -e
cd "$(dirname "$0")"
DEVICE_ID="${FOLIO_DEVICE_ID:-B95B7E5C-B2D6-52AC-B9E4-C86426503480}"
DERIVED="${FOLIO_DERIVED:-$HOME/Library/Developer/Xcode/DerivedData/Folio-deploy}"
echo "== Building Folio for device $DEVICE_ID"
xcodebuild -project Folio.xcodeproj -scheme Folio \
  -destination "id=$DEVICE_ID" -allowProvisioningUpdates \
  -derivedDataPath "$DERIVED" build
APP="$DERIVED/Build/Products/Debug-iphoneos/Folio.app"
echo "== Installing $APP"
xcrun devicectl device install app --device "$DEVICE_ID" "$APP"
# No auto-launch: install silently, Harsha opens the app himself (2026-12-23).
echo "== Done"
