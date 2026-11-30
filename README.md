# agent-ask

agent-ask is a question queue between AI agents and you. An agent runs `ask` with one question. The question appears in a macOS menu bar app with markdown formatting. You answer it, and `ask` prints your answer for the agent to use.

Each question has its own id, and each answer goes to that id. Answers do not get mixed up, even with many agents asking at the same time.

## Why

Agent orchestrators often send one chat message with a numbered list of questions. More questions arrive before you finish your reply. The agent then cannot tell which answer belongs to which question. agent-ask gives every question its own entry, which you answer and close one at a time.

## How it works

```
agent ──ask──▶ server (FastAPI + SQLite) ◀──── Agent Ask app ◀── you
      ◀─answer─┘
```

There are four parts:

- `bin/ask` is a Python CLI with no dependencies. It sends a question and waits for the answer.
- `server/ask_server.py` is a FastAPI server that stores questions in SQLite. It listens on `127.0.0.1:7317` only.
- `app/` is a SwiftUI menu bar app. It shows pending questions and sends a notification for each new one. It also keeps a searchable history.
- `skill/SKILL.md` is a Claude Code skill that teaches agents how to use `ask`.

The server runs as a launchd agent, so it starts at login and restarts after a crash. Agents do not depend on the app. If you quit the app, questions wait in the queue until you open it again.

## Requirements

- macOS 15 or later
- Xcode 16 or later
- [uv](https://docs.astral.sh/uv/), which runs the server and installs its dependencies
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), which generates the Xcode project
- Python 3.11 or later, for the `ask` CLI

To install the tools with Homebrew, run this command:

```bash
brew install uv xcodegen
```

## Install

```bash
git clone https://github.com/MattFaz/agent-ask.git agent-ask
cd agent-ask
./install.sh
```

The script does these steps:

1. It installs the server as the launchd agent `io.github.mattfaz.agent-ask` and starts it.
2. It links `ask` into `~/.local/bin`. Make sure that this folder is on your `PATH`.
3. It links the skill into `~/.claude/skills/agent-ask`.
4. It builds the app and copies it to `~/Applications/AgentAsk.app`, then opens it.

The first time the app runs, macOS asks for permission to show notifications. To start the app at login, open its menu bar menu and turn on Open at Login.

You can run `./install.sh` again at any time, for example after you change the code.

## Ask a question

```bash
ask --from "my-agent" \
    --title "Should the cache use Redis or Postgres?" \
    --choice "Redis" --choice "Postgres" --recommend "Postgres" <<'EOF'
## Context
I am adding a cache for exchange rates.

- **Redis** is faster, but it adds a new service.
- **Postgres** needs no new service, but it is about 5 ms slower per lookup.

I recommend Postgres, because we avoid a new service.
EOF
```

The command waits. After you click a choice or send a reply in the app, your answer appears on stdout.

## Answer questions

Click the question-bubble icon in the menu bar. The icon shows the number of pending questions. The window has two tabs:

- Pending lists open questions. If the agent recommends a choice, that button is orange with a star. Click a choice button, or type a reply and press ⌘↩. Dismiss closes a question without an answer.
- History lists answered and dismissed questions, newest first, with your answers.

Use the search field to filter either tab by title, body, source, or answer.

You can also answer from the notification. Choices show as buttons, and Reply lets you type an answer.

## CLI reference

```
ask --title TITLE [--from NAME] [--choice TEXT]... [--recommend CHOICE] [--re ID] [--no-wait] [--timeout SECONDS] [BODY]
ask --wait ID [--timeout SECONDS]
ask --cancel ID
```

| Option | Meaning |
|-|-|
| `BODY` | Markdown body. If you leave it out, `ask` reads the body from stdin. |
| `-t`, `--title` | One-line question. For a new question, this option is required. |
| `-f`, `--from` | Who is asking. The default is `$AGENT_ASK_FROM`, or else the name of the current folder. |
| `-c`, `--choice` | A quick-answer button. Repeat the option for more buttons. You can still type a free answer. |
| `-r`, `--recommend` | The choice that the agent recommends. It must exactly match one of the `--choice` values. The app marks it with a star. |
| `--re` | The id of an earlier question that this question follows up. |
| `--no-wait` | Print the new id and exit at once. |
| `--timeout` | Stop waiting after this many seconds. |
| `--wait` | Wait for the answer to an existing question. |
| `--cancel` | Withdraw a question that no longer needs an answer. |

| Exit code | Meaning |
|-|-|
| 0 | You answered. The answer is on stdout. |
| 1 | Error, for example the server is not running. The message is on stderr. |
| 2 | You dismissed the question, or the agent cancelled it. |
| 3 | The timeout ran out. The id is on stdout. Run `ask --wait ID` to keep waiting. |

## Use it with AI agents

The installer puts the skill in `~/.claude/skills/agent-ask`. Claude Code loads it in every session, and so do orchestrators that run Claude Code. The skill tells agents to do these things:

- Ask one decision per call.
- Put context in the markdown body.
- Run `ask` in the background, so the Bash tool does not time out while you think.

For other agent tools, copy the text of `skill/SKILL.md` into their instructions.

## HTTP API

The CLI and the app use this API. You can call it directly from any language.

| Method and path | Purpose |
|-|-|
| `POST /questions` | Create a question. Body: `{"source", "title", "body", "choices", "recommended", "re"}`. `recommended` must be one of `choices`. Returns the question with its `id`. |
| `GET /questions?status=pending` | List questions. `status` is `pending`, `answered`, `cancelled`, `closed` (answered or cancelled), or `all`. |
| `GET /questions/{id}?wait=60` | Get one question. If it is still pending, the server waits up to `wait` seconds (maximum 120) for an answer. |
| `POST /questions/{id}/answer` | Answer a question. Body: `{"answer": "..."}`. If the question is already closed, returns 409. |
| `POST /questions/{id}/cancel` | Close a question without an answer. |

While the server runs, interactive API docs are at `http://127.0.0.1:7317/docs`.

## Configuration

| Variable | Used by | Default |
|-|-|-|
| `AGENT_ASK_PORT` | Server, CLI | `7317` |
| `AGENT_ASK_DB` | Server | `~/.agent-ask/asks.db` |
| `AGENT_ASK_URL` | CLI, app | `http://127.0.0.1:7317` |
| `AGENT_ASK_FROM` | CLI | Name of the current folder |

The server log is at `~/.agent-ask/server.log`.

The app does not get variables from your shell. If you change the port, run `launchctl setenv AGENT_ASK_URL http://127.0.0.1:<port>`, then restart the app.

## Security

The server listens on `127.0.0.1` only and has no authentication. Any process on your Mac can ask and answer questions. Do not expose the port to a network.

## Development

To run the end-to-end tests, run this command from the repo root. The tests start a server on port 7399 with a temporary database and use the real CLI.

```bash
python3 tests/test_e2e.py
```

To work on the app in Xcode, generate the project first:

```bash
cd app && xcodegen generate && open AgentAsk.xcodeproj
```

The app icon comes from `scripts/make-icon.swift`. The script draws all shapes in code, so the icon has no font or symbol license terms. To change the icon, edit the script and run `swift scripts/make-icon.swift` from the repo root.

The app renders markdown with [Textual](https://github.com/gonzalezreal/textual), which is pre-1.0. A Textual update can change its API.

## Uninstall

```bash
./uninstall.sh          # keeps your question history in ~/.agent-ask
./uninstall.sh --purge  # also deletes the history
```

## License

MIT. See [LICENSE](LICENSE).
