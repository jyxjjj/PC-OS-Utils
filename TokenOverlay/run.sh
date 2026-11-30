#!/bin/bash
if [ ! -d ~/Downloads/TokenOverlay ]; then
    echo "Folder ~/Downloads/TokenOverlay not found, Please create it first."
    exit 1
fi
cat <<EOF > "$HOME/Library/LaunchAgents/com.desmg.TokenOverlay.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.desmg.TokenOverlay</string>
    <key>ProgramArguments</key>
    <array>
        <string>$HOME/Downloads/TokenOverlay/TokenOverlay</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
</dict>
</plist>
EOF

launchctl unload "$HOME/Library/LaunchAgents/com.desmg.TokenOverlay.plist" 2>/dev/null
launchctl load "$HOME/Library/LaunchAgents/com.desmg.TokenOverlay.plist" 2>/dev/null

ls -al "$HOME/Library/LaunchAgents/com.desmg.TokenOverlay.plist"
ps -ef | grep TokenOverlay | grep -v grep
