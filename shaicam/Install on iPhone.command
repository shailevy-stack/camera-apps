#!/bin/bash
# Builds ShaiCam signed with your Apple ID and installs it on your iPhone — log in install.log
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PWD/.tools/xcodegen/bin:$PATH"
DEVICE=00008150-000C10303640401C
TEAM=$(cat team.txt 2>/dev/null | tr -d "[:space:]"); TEAM=${TEAM:-6WF3NGGX23}
DD="$HOME/Library/Developer/Xcode/DerivedData/ShaiCam-cli"
{
  echo "== $(date)"
  xcodegen generate --quiet && echo "xcodegen OK"
  xcodebuild -project ShaiCam.xcodeproj -scheme ShaiCam -configuration Debug \
    -destination "id=$DEVICE" -derivedDataPath "$DD" \
    -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    DEVELOPMENT_TEAM=$TEAM build > .install-build.log 2>&1
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" .install-build.log | sort -u | head -60
  APP="$DD/Build/Products/Debug-iphoneos/ShaiCam.app"
  if [ -d "$APP" ] && grep -q "BUILD SUCCEEDED" .install-build.log; then
    echo "== installing"
    xcrun devicectl device install app --device $DEVICE "$APP" 2>&1 | tail -15
    echo "== launching"
    xcrun devicectl device process launch --device $DEVICE ws.shai.cam 2>&1 | tail -8
  fi
} > install.log 2>&1
echo done >> install.log
