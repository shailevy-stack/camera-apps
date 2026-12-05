#!/bin/bash
# Lists the Apple teams Xcode knows, signing identities and the phone — in setup.log
cd "$(dirname "$0")"
{
  echo "== teams (Xcode accounts)"
  defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>&1 | head -60
  echo "== team ids seen in provisioning profiles"
  for p in "$HOME/Library/MobileDevice/Provisioning Profiles"/*.mobileprovision "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"/*.mobileprovision; do
    [ -f "$p" ] || continue
    security cms -D -i "$p" 2>/dev/null | plutil -extract TeamIdentifier.0 raw - 2>/dev/null
  done | sort | uniq -c
  echo "== identities"; security find-identity -v -p codesigning 2>&1 | head
  echo "== devices"; xcrun devicectl list devices 2>&1 | head -20
  echo "== xcode"; xcodebuild -version
} > setup.log 2>&1
echo done >> setup.log
