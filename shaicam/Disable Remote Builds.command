#!/bin/bash
P="$HOME/Library/LaunchAgents/ws.shai.claudebuildhelper.plist"
launchctl bootout "gui/$(id -u)" "$P" 2>/dev/null || true
rm -f "$P"
echo "$(date '+%F %T')  helper disabled" >> "$HOME/ClaudeBuildHelper/helper.log"
echo "Remote builds disabled. You can close this window."
