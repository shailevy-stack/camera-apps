#!/bin/bash
# One-time setup: lets Claude start the build / install / TestFlight scripts while the Mac is locked.
# Claude drops a small request file (containing the path of a .command script) into ~/ClaudeBuildHelper/requests;
# a background helper (launchd) sees it and opens that script in Terminal — the same as double-clicking it.
# Only .command files inside ~/Documents/Claude/Projects are accepted. To remove: run "Disable Remote Builds.command".
set -e
H="$HOME/ClaudeBuildHelper"
mkdir -p "$H/requests"
cat > "$H/runner.sh" <<'EOF'
#!/bin/bash
H="$HOME/ClaudeBuildHelper"
ALLOWED="$HOME/Documents/Claude/Projects/"
for f in "$H/requests"/*; do
  [ -e "$f" ] || continue
  script="$(head -n 1 "$f" | tr -d '\r')"
  rm -f "$f"
  case "$script" in
    "$ALLOWED"*.command)
      echo "$(date '+%F %T')  run  $script" >> "$H/helper.log"
      open -a Terminal "$script" ;;
    *)
      echo "$(date '+%F %T')  REFUSED  $script" >> "$H/helper.log" ;;
  esac
done
EOF
chmod +x "$H/runner.sh"
P="$HOME/Library/LaunchAgents/ws.shai.claudebuildhelper.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$P" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>ws.shai.claudebuildhelper</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$H/runner.sh</string></array>
  <key>QueueDirectories</key><array><string>$H/requests</string></array>
  <key>StandardOutPath</key><string>$H/helper.log</string>
  <key>StandardErrorPath</key><string>$H/helper.log</string>
</dict></plist>
EOF
launchctl bootout "gui/$(id -u)" "$P" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$P"
echo "$(date '+%F %T')  helper enabled" >> "$H/helper.log"
echo
echo "Remote builds enabled. You can close this window."
