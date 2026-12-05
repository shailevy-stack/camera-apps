#!/bin/bash
# Archives ShaiCam (Release), signs it with your paid team and uploads it to TestFlight — log in testflight.log
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PWD/.tools/xcodegen/bin:$PATH"
TEAM=$(cat team.txt 2>/dev/null | tr -d '[:space:]'); TEAM=${TEAM:-6WF3NGGX23}
BUILD=$(date +%Y%m%d%H%M)
BASE="$HOME/Library/Developer/Xcode/Archives/ShaiCam-cli"
AR="$BASE/ShaiCam-$BUILD.xcarchive"
mkdir -p "$BASE"
{
  echo "== $(date)  team $TEAM  build $BUILD"
  xcodegen generate --quiet && echo "xcodegen OK"
  xcodebuild -project ShaiCam.xcodeproj -scheme ShaiCam -configuration Release \
    -destination "generic/platform=iOS" -archivePath "$AR" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM=$TEAM CURRENT_PROJECT_VERSION=$BUILD archive > .archive.log 2>&1
  grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)" .archive.log | sort -u | head -40
  if grep -q "ARCHIVE SUCCEEDED" .archive.log; then
    cat > .ExportOptions.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
</dict></plist>
EOF
    echo "== uploading"
    xcodebuild -exportArchive -archivePath "$AR" -exportOptionsPlist .ExportOptions.plist \
      -exportPath "$BASE/export-$BUILD" -allowProvisioningUpdates > .upload.log 2>&1
    grep -iE "error|upload succeeded|uploaded|EXPORT (SUCCEEDED|FAILED)" .upload.log | sort -u | head -40
  fi
} > testflight.log 2>&1
echo done >> testflight.log
