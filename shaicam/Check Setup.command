#!/bin/bash
cd "$(dirname "$0")"
{
  echo "== teams"; defaults read com.apple.dt.Xcode IDEProvisioningTeamByIdentifier 2>&1 | head -40
  defaults read com.apple.dt.Xcode IDEProvisioningTeams 2>&1 | head -40
  echo "== identities"; security find-identity -v -p codesigning 2>&1 | head
  echo "== devices"; xcrun devicectl list devices 2>&1 | head -20
  echo "== xcode"; xcodebuild -version
} > setup.log 2>&1
echo done >> setup.log
