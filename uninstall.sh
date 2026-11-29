#!/bin/zsh
# Removes everything install.sh added. Keeps your question history in ~/.agent-ask unless you pass --purge.
set -uo pipefail
LABEL="io.github.mattfaz.agent-ask"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/.local/bin/ask" "$HOME/.claude/skills/agent-ask"
osascript -e 'quit app "AgentAsk"' 2>/dev/null
rm -rf "$HOME/Applications/AgentAsk.app"
[[ "${1:-}" == "--purge" ]] && rm -rf "$HOME/.agent-ask"
echo "agent-ask removed."
