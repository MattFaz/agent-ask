#!/bin/zsh
# Installs agent-ask: the server as a launchd agent, the `ask` CLI, the Claude Code skill, and the menu bar app.
# Safe to run again after changes.
set -euo pipefail

ROOT="${0:A:h}"
LABEL="io.github.mattfaz.agent-ask"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
UV="$(command -v uv)"
mkdir -p "$HOME/.agent-ask" "$HOME/.local/bin" "$HOME/.claude/skills" "$HOME/Applications" "$HOME/Library/LaunchAgents"

echo "Server: launchd agent $LABEL"
# Pass server variables set for this install on to launchd, for example AGENT_ASK_RETENTION_DAYS=90 ./install.sh
ENV_XML=""
for v in AGENT_ASK_HOST AGENT_ASK_PORT AGENT_ASK_DB AGENT_ASK_RETENTION_DAYS AGENT_ASK_WAITING_GRACE; do
  [ -n "$(printenv "$v")" ] || continue
  ENV_XML="$ENV_XML<key>$v</key><string>$(printenv "$v")</string>"
done
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$UV</string><string>run</string><string>--script</string><string>$ROOT/server/ask_server.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>EnvironmentVariables</key><dict>$ENV_XML</dict>
  <key>StandardOutPath</key><string>$HOME/.agent-ask/server.log</string>
  <key>StandardErrorPath</key><string>$HOME/.agent-ask/server.log</string>
</dict>
</plist>
EOF
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# bootout returns before the job is gone, and bootstrap fails while it still exists.
for _ in {1..50}; do launchctl print "gui/$(id -u)/$LABEL" &>/dev/null || break; sleep 0.1; done
launchctl bootstrap "gui/$(id -u)" "$PLIST"

echo "CLI: $HOME/.local/bin/ask"
ln -sf "$ROOT/bin/ask" "$HOME/.local/bin/ask"

echo "Skill: $HOME/.claude/skills/agent-ask"
ln -sfn "$ROOT/skill" "$HOME/.claude/skills/agent-ask"

echo "App: building"
cd "$ROOT/app"
xcodegen generate --quiet
xcodebuild -project AgentAsk.xcodeproj -scheme AgentAsk -configuration Release -derivedDataPath build \
  -destination 'platform=macOS' build -quiet
osascript -e 'quit app "AgentAsk"' 2>/dev/null || true
for _ in {1..50}; do pgrep -x AgentAsk >/dev/null || break; sleep 0.1; done
rm -rf "$HOME/Applications/AgentAsk.app"
cp -R build/Build/Products/Release/AgentAsk.app "$HOME/Applications/"
open "$HOME/Applications/AgentAsk.app"
echo "Done. App: $HOME/Applications/AgentAsk.app"
