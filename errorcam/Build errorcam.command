#!/bin/bash
# Generates the Xcode project and compiles it (no signing, no phone) — results in build.log
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PWD/.tools/xcodegen/bin:$PATH"
{
  echo "== $(date)"
  xcodegen generate --quiet && echo "xcodegen OK"
  xcodebuild -project errorcam.xcodeproj -scheme errorcam -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/errorcam-cli" \
    CODE_SIGNING_ALLOWED=NO build > .build-full.log 2>&1
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" .build-full.log | sort -u | head -150
} > build.log 2>&1
echo "done" >> build.log
