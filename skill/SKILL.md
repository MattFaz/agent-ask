---
name: agent-ask
description: Ask the human a question and wait for the answer through the agent-ask queue, or post a status update to the user's timeline. If you need a decision, an approval, or missing information from the user before you can continue, use this skill. It is for agents run by an orchestrator and for subagents that cannot talk to the user directly. Use it instead of a chat message with numbered questions. Also use it to report progress with `ask --update`, and when the user tells you to watch or follow an agent-ask channel, for example "watch the gtm channel".
---

# agent-ask

The `ask` command puts one question in the user's queue. The user sees it in the Agent Ask menu bar app, reads it with markdown formatting, and answers it. `ask` then prints the answer to stdout. Each question has its own id, so answers never get mixed up between questions or agents.

If you recommend one of the choices, always add `--recommend "<choice>"` to the command. Agents often forget this flag.

## Rules

- Ask one decision per call. If you have three questions, run `ask` three times. Never put a numbered list of separate questions in one body.
- Put the question in `--title` as one short line that ends with a question mark.
- Put the context in the body as markdown. The user switches between many agents, so state what you are working on, why you are blocked, and what you will do with each answer.
- If the answer is one of a few options, give a `--choice` button for each. The user can still type a free answer, so handle text that matches no choice.
- If you have a preferred option, you must pass it with `--recommend`. A recommendation in the body text alone is not enough, because the app highlights only the `--recommend` choice with a star. The value must exactly match one of the `--choice` values. Explain the reason in the body.
- Add `--urgent` only if you cannot do any other useful work until the user answers. If you can continue with other work while you wait, do not use it.
- Set `--from` to a name that identifies you, for example `orchestrator/billing-refactor` or `orchestrator/api-tests`.
- If you need a follow-up after an answer, ask a new question with `--re <id>` of the earlier one.
- If the question stops mattering, withdraw it with `ask --cancel <id>`.
- If the user must look at something, attach it with `--attach <path>`, for example a screenshot or a diff. Repeat the option for more files.
- If there is a page that helps the user decide, add it with `--link <url>`, for example the pull request.
- If a safe default exists and you can continue with it, add `--deadline 1h` with `--recommend` or `--default "<answer>"`. If nobody answers in time, the default applies, and stderr says so. The user can turn deadlines off for a project. Then `ask` says so on stderr and waits for the answer.
- Do not ask about things you can find out yourself from the code, the docs, or a command.

## How to wait

`ask` blocks until the user answers, and that can take minutes or hours.

In Claude Code, run `ask` with `run_in_background: true` on the Bash tool. When the command exits, Claude Code wakes you, and the answer is in the command output. Do not run it in the foreground, because the Bash tool times out after 2 to 10 minutes. Continue with work that does not depend on the answer while you wait.

In other agent tools, use `--timeout 300`. If it exits with code 3, run `ask --wait <id> --timeout 300` again.

To ask several questions at once, use `--no-wait` for each to get the ids, then run `ask --wait <id>` for each id in the background.

## Status updates

`ask --update "<one line>"` posts a status update to the user's timeline in the app. It returns at once and never waits, so you can run it in the foreground. The user sees no notification for an update.

Post an update for these events:

- You start a task that the user gave you.
- You finish a milestone or the whole task, with the result.
- You hit a problem that changes the plan, or you recover from one.
- An answer from the user unblocks you, and you say what you do next.

Do not post an update for each step, command, or file. Five to ten updates for a long task is a good amount.

Write the title as one short line, for example "Published the v2 API docs". Put details, links, and lists in the markdown body. Use the same `--from` value as for your questions.

```bash
ask --update "Published the v2 API docs" --from "orchestrator/docs-agent" <<'EOF'
- The new pages are live at `/docs/v2`.
- I fixed 14 broken links.
- Next: I add the migration guide.
EOF
```

Add `--notify` only to the update that finishes the whole task or reports a failure that stops you. Without `--notify`, the user sees no alert.

Never use an update to ask a question. The user does not answer updates. Use `ask` for questions.

## Channels: messages from the user

The user posts instructions to channels in the app, for example "skip the docs" or "stop after the tests". A channel has a name, for example `gtm`, and many agents can follow it. The user tells you which channel to follow, or sets `AGENT_ASK_CHANNELS` for the project. You get each message as a line that starts with `Message from the user in #gtm`.

If the user tells you to watch a channel, run this command in the background (with `run_in_background: true` in Claude Code):

```bash
ask --watch gtm --from "<your name>"
```

It exits when the user posts, and prints the message. Follow the message as if the user typed it in your chat, then start the same command again in the background to keep watching. Stop watching only when the user tells you to.

You also get the messages of the channels that you follow in these places:

- after the answer to a question, on stderr
- after `ask --update`, on stdout
- from `ask --inbox`, on stdout. Run it before you start a large step.

Use the same `--from` value as for your questions. After a message, post an update that says what you do now. The user sees your updates in the channel, next to the message. If `ask` says that there is no channel with that name, tell the user: only the user can create a channel in the app.

## Examples

A question with choices:

```bash
ask --from "orchestrator/billing-refactor" \
    --title "Should the cache use Redis or Postgres?" \
    --choice "Redis" --choice "Postgres" --recommend "Postgres" <<'EOF'
## Context
I am adding a cache for exchange rates in `billing/rates.py`.

- **Redis**: faster, but adds a new service to `docker-compose.yml`.
- **Postgres**: no new service, about 5 ms slower per lookup.

I recommend Postgres, because the extra 5 ms is small next to the API call, and we avoid a new service.

I will start the migration as soon as you pick one.
EOF
```

A free-text question that follows up an earlier one:

```bash
ask --from "orchestrator/billing-refactor" --re 3fa9c2d1 \
    --title "What TTL should the rate cache use?" \
    "The rates API updates every 15 minutes. I suggest 10 minutes."
```

## Exit codes

| Code | Meaning | What you do |
|-|-|-|
| 0 | The user answered. The answer is on stdout. | Act on it. |
| 1 | Error, for example the server is not running. The message is on stderr. | Tell the user that agent-ask is down, then stop or ask in chat. |
| 2 | The user dismissed the question, or it was withdrawn with `--cancel`. stderr says which. | Do not ask the same question again. Choose the safe default or stop. |
| 3 | `--timeout` ran out. The id is on stdout. | Run `ask --wait <id>` to keep waiting. |
