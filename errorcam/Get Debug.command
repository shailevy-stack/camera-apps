#!/bin/bash
cd "$(dirname "$0")"
DEVICE=00008150-000C10303640401C
rm -rf debug; mkdir -p debug
{
  echo "== $(date)"
  xcrun devicectl device copy from --device $DEVICE --domain-type appDataContainer --domain-identifier ws.shai.errorcam --source Documents/Debug --destination ./debug 2>&1 | tail -5
  ls -la debug | tail -40
  echo "== masters"
  xcrun devicectl device info files --device $DEVICE --domain-type appDataContainer --domain-identifier ws.shai.errorcam --subdirectory Documents/Masters 2>&1 | tail -30
  echo "== edits"
  xcrun devicectl device info files --device $DEVICE --domain-type appDataContainer --domain-identifier ws.shai.errorcam --subdirectory Documents/Edits 2>&1 | tail -10
} > debug.log 2>&1
echo done >> debug.log
