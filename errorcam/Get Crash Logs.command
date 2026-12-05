#!/bin/bash
cd "$(dirname "$0")"
DEVICE=00008150-000C10303640401C
OUT="$HOME/Library/Caches/errorcamCrashes"
rm -rf "$OUT"; mkdir -p "$OUT" crashlogs
{
  echo "== $(date)"
  xcrun devicectl device copy from --device $DEVICE --domain-type systemCrashLogs --source . --destination "$OUT" 2>&1 | tail -5
  find "$OUT" -iname "errorcam*" -newermt "$(date -v-3H '+%Y-%m-%d %H:%M:%S')" -print -exec cp {} crashlogs/ \; 2>&1
  ls -la crashlogs
} > crash.log 2>&1
echo done >> crash.log
