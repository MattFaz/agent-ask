# agent-ask

agent-ask is a question queue between AI agents and you. An agent runs `ask` with one question. The question appears in a macOS menu bar app with markdown formatting. You answer it, and `ask` prints your answer for the agent to use.

Agents can also post status updates with `ask --update`. The app shows them as a timeline, which you can filter by agent.

An iPhone app shows the same questions and updates. The server can run on your Mac, or in a container on another host, for example a NAS.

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
- `server/ask_server.py` is a FastAPI server that stores questions in SQLite. It listens on port 7317.
- `app/` holds two SwiftUI apps that share their views. The macOS menu bar app shows pending questions and sends a notification for each new one. The iOS app connects to the server over your local network or the internet.
- `skill/SKILL.md` is a Claude Code skill that teaches agents how to use `ask`.

By default, the server runs on your Mac as a launchd agent, so it starts at login and restarts after a crash. To run it on another host, see [Run the server on another host](#run-the-server-on-another-host). Agents do not depend on the app. If you quit the app, questions wait in the queue until you open it again.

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

## Run the server on another host

Run the server on another host if your Mac cannot accept connections from the iPhone, for example because a work VPN blocks LAN access. The host can be a NAS or any always-on machine with Docker.

GitHub Actions builds an image of the server and publishes it to `ghcr.io/mattfaz/agent-ask` on each push to `main`. The image is for amd64 and arm64. It has two tags: `latest`, and the commit SHA, which you can use to pin a version. You do not need to build anything on the host.

1. On the host, copy `compose.yaml` and set `AGENT_ASK_PUBLIC_URL` to the address of your reverse proxy. Then pull the image and start the container. The database and the token are in the `agent-ask-data` volume.

   ```bash
   docker compose pull && docker compose up -d
   ```

   To update the server, run the same command again. If the pull fails with `denied`, run `docker login ghcr.io` with a GitHub personal access token that has the `read:packages` scope. To build the image on the host instead, run `docker compose up -d --build` in a clone of the repo.

2. Put a reverse proxy with TLS in front of port 7317. The token goes in a header on every request, so do not expose the server to the internet over plain HTTP. If Caddy runs in Docker on the same network as the container, this is the complete site block, and you do not need to publish port 7317:

   ```
   ask.example.com {
       reverse_proxy agent-ask:7317
   }
   ```

   A Cloudflare proxy in front of Caddy also works.

3. Get the token. If you do not set `AGENT_ASK_TOKEN` in `compose.yaml`, the server makes a random token on its first start:

   ```bash
   docker exec agent-ask cat /data/token
   ```

   To choose the token yourself, set `AGENT_ASK_TOKEN` to at least 32 characters, for example the output of `openssl rand -hex 32`.

4. On the Mac, run the installer with the server address and the token. The installer stops the local server if there is one. It writes the address and the token to `~/.agent-ask/url` and `~/.agent-ask/token`, where the CLI and the app read them.

   ```bash
   AGENT_ASK_URL=https://ask.example.com AGENT_ASK_TOKEN=<token> ./install.sh
   ```

5. On the iPhone, enter the same address and token in Settings, then tap Test Connection. Build the iPhone app from the same commit as the server. Builds from before the token change send a pairing code, and the server rejects them.

The container runs as user 1000. If you mount a host folder at `/data` instead of a volume, user 1000 must own it, and also every file that you copy into it later. Run `sudo chown -R 1000:1000 <folder>` after each copy. If the server cannot write to the folder, it stops with `unable to open database file`. You can also add `user:` to the service with a user that can write to the folder. The image ignores `PUID` and `PGID`.

For push notifications, put `apns.json` and the `.p8` key in `/data`, and set `key_path` to the path inside the container, for example `/data/AuthKey_ABC123DEFG.p8`. Restart the container, then open the iPhone app once, so that it sends its device token to the new server.

If the reverse proxy logs `no such host` or `connection refused` for `agent-ask`, the container is stopped or restarting. Run `docker logs agent-ask` to see the error.

### Move from a server on your Mac

To keep your questions, updates, and push configuration, do these steps before step 4:

1. Stop the local server, so that SQLite writes all changes into `asks.db`:

   ```bash
   launchctl bootout gui/$(id -u)/io.github.mattfaz.agent-ask
   ```

2. Copy `~/.agent-ask/asks.db`, `~/.agent-ask/apns.json`, and the `.p8` key to the folder or volume that the container mounts at `/data`.
3. In the copied `apns.json`, set `key_path` to the path inside the container.
4. Run `chown` on the copied files if you use a host folder, then run `docker restart agent-ask`.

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

## Post a status update

```bash
ask --update "Published the v2 API docs" --from "my-agent" "Next: I add the migration guide."
```

The command returns at once. Updates do not send notifications and do not wait for an answer.

## Answer questions

Click the question-bubble icon in the menu bar. The icon shows the number of pending questions. The window has three tabs:

- Pending lists open questions, grouped by agent. Urgent questions come first and have a red mark. If the agent recommends a choice, that button is orange with a star. Click a choice button, or type a reply and press ⌘↩. Dismiss closes a question without an answer.
- History lists answered and dismissed questions, newest first, with your answers.
- Timeline shows the status updates and the question events (asked, answered, dismissed), grouped by day. Select an agent in the sidebar to see only its events.

Each question shows whether its agent still waits for the answer. An agent waits while `ask` runs. If the agent stopped, for example because its session ended, the question shows a moon icon and the time the agent was last seen. After an answer, History shows whether the agent picked it up.

If an agent stopped over an hour ago, its question is stale. Pending then shows a button that dismisses all stale questions at once.

Use the search field to filter any tab by title, body, source, or answer.

You can also answer from the notification. Choices show as buttons, and Reply lets you type an answer.

## iPhone app

The iPhone app connects to the server on your Mac over your local network, or to a server on another host. It shows the same Pending, History, and Timeline tabs.

To install it on your iPhone, do these steps on the Mac:

1. Connect your iPhone, or pair it with Xcode over Wi-Fi.
2. Generate the project with your Apple Developer team ID:

   ```bash
   cd app
   AGENT_ASK_TEAM=<your team ID> xcodegen generate
   open AgentAsk.xcodeproj
   ```

3. In Xcode, select the AgentAskiOS scheme and your iPhone, then click Run.

To connect the app, open the Agent Ask menu in the Mac menu bar. It shows the iPhone address, for example `http://Your-Mac.local:7317`, and has a Copy Token item. On the iPhone, enter the address and the token in Settings, then tap Test Connection. For a LAN address, type the `http://`. If you type only a host name, the app uses `https://`.

The first time the iPhone app connects, iOS asks for permission to use the local network. Allow it. If the macOS firewall is on, macOS can also ask to allow incoming connections for `python3`. Allow that too.

The iPhone app refreshes only while it is open. To get alerts when the app is closed, set up push notifications.

### Push notifications

The server sends each new question to the iPhone through the Apple Push Notification service (APNs). The alert has an Accept recommendation action and a Reply action. Urgent questions are time-sensitive, so they show during a Focus mode. Push needs a paid Apple Developer account.

1. On the Apple Developer site, open Certificates, Identifiers & Profiles, then Keys. Create a key with Apple Push Notifications service (APNs) turned on.
2. Download the `.p8` key file and save it in `~/.agent-ask/`. Write down the key ID.
3. Create `~/.agent-ask/apns.json`:

   ```json
   {
     "key_path": "~/.agent-ask/AuthKey_ABC123DEFG.p8",
     "key_id": "ABC123DEFG",
     "team_id": "<your team ID>",
     "topic": "com.mfazz.agentask"
   }
   ```

   The `topic` is the bundle ID of the iPhone app. If you changed the bundle ID, use your bundle ID.
4. Restart the server with `launchctl kickstart -k gui/$(id -u)/io.github.mattfaz.agent-ask`. For a container, run `docker restart agent-ask`.
5. Open the iPhone app and allow notifications. The app sends its device token to the server.

The push goes through Apple, so the server host needs internet access. The iPhone gets the alert on any network. To answer, the iPhone must reach the server.

## CLI reference

```
ask --title TITLE [--from NAME] [--choice TEXT]... [--recommend CHOICE] [--urgent] [--re ID] [--no-wait] [--timeout SECONDS] [BODY]
ask --wait ID [--timeout SECONDS]
ask --cancel ID
ask --update TITLE [--from NAME] [BODY]
```

| Option | Meaning |
|-|-|
| `BODY` | Markdown body. If you leave it out, `ask` reads the body from stdin. |
| `-t`, `--title` | One-line question. For a new question, this option is required. |
| `-f`, `--from` | Who is asking. The default is `$AGENT_ASK_FROM`, or else the name of the current folder. |
| `-c`, `--choice` | A quick-answer button. Repeat the option for more buttons. You can still type a free answer. |
| `-r`, `--recommend` | The choice that the agent recommends. It must exactly match one of the `--choice` values. The app marks it with a star. |
| `--urgent` | The agent cannot do any other work until you answer. The app lists the question first, and the notification is time-sensitive. |
| `--re` | The id of an earlier question that this question follows up. |
| `--no-wait` | Print the new id and exit at once. |
| `--timeout` | Stop waiting after this many seconds. |
| `--wait` | Wait for the answer to an existing question. |
| `--cancel` | Withdraw a question that no longer needs an answer. |
| `-u`, `--update` | Post a status update with this title, then exit. `BODY` is optional. |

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

The CLI and the app use this API. You can call it directly from any language. Every request must send the token in the header `Authorization: Bearer <token>`.

| Method and path | Purpose |
|-|-|
| `POST /questions` | Create a question. Body: `{"source", "title", "body", "choices", "recommended", "urgent", "re"}`. `recommended` must be one of `choices`. Returns the question with its `id`. |
| `GET /questions?status=pending` | List questions. `status` is `pending`, `answered`, `cancelled`, `closed` (answered or cancelled), or `all`. Pending lists urgent questions first. |
| `GET /questions/{id}?wait=60` | Get one question. If it is still pending, the server waits up to `wait` seconds (maximum 120) for an answer. Only the asking agent calls this, so each call updates `last_seen`, and the first call after the answer sets `delivered_at`. |
| `POST /questions/{id}/answer` | Answer a question. Body: `{"answer": "..."}`. If the question is already closed, returns 409. |
| `POST /questions/{id}/cancel` | Close a question without an answer. |
| `POST /updates` | Post a status update. Body: `{"source", "title", "body"}`. |
| `GET /updates?source=NAME&limit=500` | List updates, newest first. `source` is optional. |
| `POST /devices` | Register an iPhone for push. Body: `{"token", "sandbox"}`. The app calls this itself. |
| `GET /pairing` | The addresses for the iPhone app and whether push is on. |

A question also has these fields: `agent_waiting` is true while a long-poll is open or the agent polled in the last 90 seconds. `last_seen` and `delivered_at` are Unix times.

While the server runs, interactive API docs are at `http://127.0.0.1:7317/docs`.

## Configuration

| Variable | Used by | Default |
|-|-|-|
| `AGENT_ASK_PORT` | Server, CLI | `7317` |
| `AGENT_ASK_HOST` | Server | `0.0.0.0` (all networks). Set `127.0.0.1` to turn off LAN access. |
| `AGENT_ASK_DB` | Server | `~/.agent-ask/asks.db` |
| `AGENT_ASK_URL` | CLI, app | The contents of `~/.agent-ask/url`, or else `http://127.0.0.1:7317` |
| `AGENT_ASK_TOKEN` | Server, CLI, app | The contents of `~/.agent-ask/token`. The server makes this file with a random token if it does not exist. A token must have at least 32 characters. |
| `AGENT_ASK_PUBLIC_URL` | Server | None. The address that `GET /pairing` reports first, for example the address of your reverse proxy. |
| `AGENT_ASK_FROM` | CLI | Name of the current folder |
| `AGENT_ASK_RETENTION_DAYS` | Server | `30`. The server deletes answered and dismissed questions and updates older than this, at start and then every hour. It never deletes pending questions. Set `0` to keep everything. |
| `AGENT_ASK_WAITING_GRACE` | Server | `90`. Seconds after its last poll that an agent still counts as waiting. |

To set a server variable, run the installer with it, for example `AGENT_ASK_RETENTION_DAYS=90 ./install.sh`. The installer writes the variable into the launchd plist. Run the installer with the same variables each time, because it writes a new plist.

The server log is at `~/.agent-ask/server.log`. To get a new token, delete `~/.agent-ask/token` and restart the server with `launchctl kickstart -k gui/$(id -u)/io.github.mattfaz.agent-ask`. Then enter the new token on the iPhone.

The app does not get variables from your shell. It reads `~/.agent-ask/url` and `~/.agent-ask/token` each time it polls. If you change the port, write the new address to `~/.agent-ask/url`.

## Security

The server listens on all networks, so the iPhone app can reach it.

- Every request must send the token, also requests from the Mac itself. Without the correct token, the server returns 401. A reverse proxy on the same host sends requests from `127.0.0.1`, so the server does not trust that address.
- The token is 32 random bytes, so nobody can guess it. For this reason the server does not block addresses after wrong tokens.
- The token file has mode 600. Any process that runs as your user can read it, and so can ask and answer questions.
- On the iPhone, the token is in the Keychain.
- The server itself speaks plain HTTP. On a LAN, other devices on the same network can read the traffic, including the token. On the internet, put a reverse proxy with TLS in front of the server.

To turn off LAN access to a server on your Mac, set `AGENT_ASK_HOST=127.0.0.1` in the launchd plist.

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
