#!/bin/bash
# Archives errorcam (Release), signs it with the paid team and uploads it to TestFlight — log in testflight.log
# Needs: team.txt with the paid team id, and an app record for ws.shai.errorcam in App Store Connect.
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PWD/.tools/xcodegen/bin:$PATH"
TEAM=$(cat team.txt 2>/dev/null | tr -d '[:space:]')
BUILD=$(date +%Y%m%d%H%M)
BASE="$HOME/Library/Developer/Xcode/Archives/errorcam-cli"
AR="$BASE/errorcam-$BUILD.xcarchive"
mkdir -p "$BASE"
{
  echo "== $(date)  team ${TEAM:-MISSING}  build $BUILD"
  if [ -z "$TEAM" ] || [ "$TEAM" = "6WF3NGGX23" ]; then
    echo "error: put the paid team id in team.txt (the free Personal Team can't upload to TestFlight)"
  else
    xcodegen generate --quiet && echo "xcodegen OK"
    xcodebuild -project errorcam.xcodeproj -scheme errorcam -configuration Release \
      -destination "generic/platform=iOS" -archivePath "$AR" \
      -allowProvisioningUpdates DEVELOPMENT_TEAM=$TEAM CURRENT_PROJECT_VERSION=$BUILD archive > .archive.log 2>&1
    grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)" .archive.log | sort -u | head -40
    if grep -q "ARCHIVE SUCCEEDED" .archive.log; then
      cat > .ExportOptions.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingStyle</key><string>automatic</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
PLIST
      echo "== uploading"
      xcodebuild -exportArchive -archivePath "$AR" -exportOptionsPlist .ExportOptions.plist \
        -exportPath "$BASE/export-$BUILD" -allowProvisioningUpdates > .upload.log 2>&1
      grep -iE "error|upload succeeded|uploaded|EXPORT (SUCCEEDED|FAILED)" .upload.log | sort -u | head -40
    fi
  fi
} > testflight.log 2>&1
echo done >> testflight.log
