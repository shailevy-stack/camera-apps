#!/bin/bash
# Generates the Xcode project and compiles it (no signing) — results go to build.log
cd "$(dirname "$0")"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PWD/.tools/xcodegen/bin:$PATH"
{
  echo "== $(date)"
  if ! which xcodegen >/dev/null; then
    echo "Downloading XcodeGen…"
    mkdir -p .tools && cd .tools
    curl -sSL -o xcodegen.zip https://github.com/yonaskolb/XcodeGen/releases/latest/download/xcodegen.zip && unzip -oq xcodegen.zip
    cd ..
  fi
  which xcodegen
  xcodegen generate --quiet && echo "xcodegen OK"
  xcodebuild -project ShaiCam.xcodeproj -scheme ShaiCam -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/ShaiCam-cli" \
    CODE_SIGNING_ALLOWED=NO build > .build-full.log 2>&1
  grep -E "error:|BUILD (SUCCEEDED|FAILED)" .build-full.log | sort -u | head -150
} > build.log 2>&1
echo "done" >> build.log
