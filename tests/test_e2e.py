"""End-to-end check: real server on a temp port and temp DB, driven by the real `ask` CLI.

Run: python3 tests/test_e2e.py
"""

import base64
import http.server
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PORT = "7399"
BASE = f"http://127.0.0.1:{PORT}"
TOKEN = "test-token-" + "x" * 32
_opener = urllib.request.build_opener()
_opener.addheaders = [("Authorization", f"Bearer {TOKEN}")]
urllib.request.install_opener(_opener)  # every urlopen below sends the token


def post(path, data=None):
    req = urllib.request.Request(BASE + path, data=json.dumps(data or {}).encode(), method="POST",
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req) as r:
            body = r.read()
            return r.status, json.loads(body) if body else None
    except urllib.error.HTTPError as e:
        e.close()
        return e.code, None


class E2E(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.env = {**os.environ, "AGENT_ASK_PORT": PORT, "AGENT_ASK_DB": f"{cls.tmp.name}/t.db",
                   "AGENT_ASK_WAITING_GRACE": "2", "AGENT_ASK_TOKEN": TOKEN, "AGENT_ASK_UNDO_SECONDS": "1",
                   "AGENT_ASK_URL": f"http://127.0.0.1:{PORT}"}  # else the CLI uses ~/.agent-ask/url
        for key in ("CLAUDE_CODE_SESSION_ID", "AGENT_ASK_CHANNELS", "AGENT_ASK_FROM"):  # set when Claude runs this
            cls.env.pop(key, None)
        cls.start_server()

    @classmethod
    def start_server(cls):
        cls.server = subprocess.Popen(["uv", "run", "--script", str(ROOT / "server/ask_server.py")], env=cls.env)
        for _ in range(100):
            try:
                urllib.request.urlopen(BASE + "/questions")
                return
            except OSError:
                time.sleep(0.2)
        raise RuntimeError("server did not start")

    @classmethod
    def stop_server(cls):
        cls.server.terminate()
        cls.server.wait()

    @classmethod
    def tearDownClass(cls):
        cls.stop_server()
        cls.tmp.cleanup()

    def question(self, qid):
        with urllib.request.urlopen(BASE + "/questions?status=all&limit=1000") as r:
            return next(q for q in json.load(r) if q["id"] == qid)

    def ask(self, *args, stdin="", env=None):
        return subprocess.run([sys.executable, str(ROOT / "bin/ask"), *args], env=env or self.env,
                              input=stdin, capture_output=True, text=True, timeout=30)

    def ask_in_thread(self, *args, stdin="", env=None):
        out = {}
        t = threading.Thread(target=lambda: out.update(r=self.ask(*args, stdin=stdin, env=env)))
        t.start()
        return t, out

    def pending_titled(self, title):
        for _ in range(100):
            with urllib.request.urlopen(BASE + "/questions") as r:
                found = [q for q in json.load(r) if q["title"] == title]
            if found:
                return found[0]
            time.sleep(0.1)
        raise AssertionError(f"no pending question {title!r}")

    def test_blocking_ask_gets_answer(self):
        out = {}
        t = threading.Thread(target=lambda: out.update(r=self.ask("-t", "Pick DB", "-c", "Redis", "-c", "PG", "-r", "PG", "-f", "test",
                                                                     stdin="## Why\nNeed a cache")))
        t.start()
        for _ in range(50):
            with urllib.request.urlopen(BASE + "/questions") as r:
                pending = [q for q in json.load(r) if q["title"] == "Pick DB"]
            if pending:
                break
            time.sleep(0.1)
        q = pending[0]
        self.assertEqual((q["body"], q["choices"], q["source"], q["recommended"]),
                         ("## Why\nNeed a cache", ["Redis", "PG"], "test", "PG"))
        self.assertEqual(post(f"/questions/{q['id']}/answer", {"answer": "Redis"})[0], 200)
        t.join()
        self.assertEqual((out["r"].returncode, out["r"].stdout), (0, "Redis\n"))
        self.assertEqual(post(f"/questions/{q['id']}/answer", {"answer": "again"})[0], 409)

    def test_no_wait_then_wait_and_timeout(self):
        qid = self.ask("-t", "Later", "--no-wait", "body").stdout.strip()
        r = self.ask("--wait", qid, "--timeout", "1")
        self.assertEqual((r.returncode, r.stdout.strip()), (3, qid))
        post(f"/questions/{qid}/answer", {"answer": "done"})
        self.assertEqual(self.ask("--wait", qid).stdout, "done\n")
        with urllib.request.urlopen(BASE + "/questions?status=closed") as r:
            self.assertIn(qid, [q["id"] for q in json.load(r)])
        with urllib.request.urlopen(BASE + "/questions") as r:
            self.assertNotIn(qid, [q["id"] for q in json.load(r)])

    def test_cancel_exits_2(self):
        qid = self.ask("-t", "Drop me", "--no-wait", "").stdout.strip()
        self.assertEqual(self.ask("--cancel", qid).returncode, 0)
        r = self.ask("--wait", qid)
        self.assertEqual(r.returncode, 2)
        self.assertIn("withdrawn", r.stderr)
        self.assertEqual(self.question(qid)["status"], "cancelled")

    def test_dismiss_is_not_cancel(self):
        t, out = self.ask_in_thread("-t", "Dismiss me")
        q = self.pending_titled("Dismiss me")
        self.assertEqual(post(f"/questions/{q['id']}/dismiss")[0], 200)
        t.join()
        self.assertEqual(out["r"].returncode, 2)
        self.assertIn("dismissed", out["r"].stderr)
        self.assertEqual(self.question(q["id"])["status"], "dismissed")

    def test_undo_before_the_agent_gets_the_answer(self):
        t, out = self.ask_in_thread("-t", "Undo me")
        q = self.pending_titled("Undo me")
        post(f"/questions/{q['id']}/answer", {"answer": "wrong"})
        self.assertIsNotNone(self.question(q["id"])["undo_until"])
        self.assertEqual(post(f"/questions/{q['id']}/undo")[0], 200)  # inside the 1 s window
        time.sleep(1.5)
        self.assertTrue(t.is_alive())  # the agent never saw "wrong"
        self.assertEqual(self.question(q["id"])["status"], "pending")
        post(f"/questions/{q['id']}/answer", {"answer": "right"})
        t.join()
        self.assertEqual(out["r"].stdout, "right\n")
        self.assertEqual(post(f"/questions/{q['id']}/undo")[0], 409)  # delivered, too late

        late = self.ask("-t", "Nobody waits", "--no-wait", "").stdout.strip()
        post(f"/questions/{late}/dismiss")
        time.sleep(1.5)
        self.assertEqual(post(f"/questions/{late}/undo")[0], 200)  # not delivered, so undo still works

    def test_retry_with_the_same_id_makes_one_question(self):
        body = {"id": "abcdef0123", "source": "x", "title": "Once"}
        self.assertEqual(post("/questions", body)[1]["id"], "abcdef0123")
        self.assertEqual(post("/questions", body)[1]["id"], "abcdef0123")
        with urllib.request.urlopen(BASE + "/questions?status=all&limit=1000") as r:
            self.assertEqual([q["title"] for q in json.load(r)].count("Once"), 1)
        self.assertEqual(post("/questions", {**body, "title": "Other"})[0], 409)
        self.ask("--cancel", "abcdef0123")

    def test_wait_survives_a_server_restart(self):
        qid = self.ask("-t", "Restart", "--no-wait", "").stdout.strip()
        t, out = self.ask_in_thread("--wait", qid)
        time.sleep(1)
        self.stop_server()
        time.sleep(1)
        self.start_server()
        post(f"/questions/{qid}/answer", {"answer": "still here"})
        t.join()
        self.assertEqual((out["r"].returncode, out["r"].stdout), (0, "still here\n"))

    def test_wait_retries_a_bad_gateway(self):
        hits = []

        class Proxy(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # a proxy whose server is down for two requests, then back
                hits.append(self.path)
                ok = len(hits) > 2 and self.path.startswith("/questions/")
                payload = json.dumps({"id": "q1", "source": "s", "status": "answered", "answer": "up"} if ok else [])
                self.send_response(200 if ok or not self.path.startswith("/questions/") else 502)
                self.end_headers()
                self.wfile.write(payload.encode())

            def log_message(self, *_):
                pass

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        r = self.ask("--wait", "q1", env={**self.env, "AGENT_ASK_URL": f"http://127.0.0.1:{srv.server_port}"})
        srv.shutdown()
        self.assertEqual((r.returncode, r.stdout), (0, "up\n"))

    def test_follow_up_shows_the_earlier_question(self):
        first = self.ask("-t", "First?", "--no-wait", "").stdout.strip()
        post(f"/questions/{first}/answer", {"answer": "Yes"})
        second = self.ask("-t", "Second?", "--re", first, "--no-wait", "").stdout.strip()
        q = self.question(second)
        self.assertEqual((q["re_title"], q["re_answer"]), ("First?", "Yes"))
        self.ask("--cancel", second)

    def channel(self, name):
        with urllib.request.urlopen(BASE + "/channels") as r:
            return next(c for c in json.load(r) if c["name"] == name)

    def test_channels(self):
        self.assertEqual(post("/channels", {"name": "gtm", "description": "GTM agents"})[0], 201)
        self.assertEqual(post("/channels", {"name": "gtm"})[0], 409)
        self.assertEqual(post("/channels", {"name": "Bad name"})[0], 422)
        r = self.ask("--watch", "nope", "-f", "gtm-a")
        self.assertEqual(r.returncode, 1)
        self.assertIn("no channel named nope", r.stderr)
        self.assertEqual(self.ask("--watch", "-f", "gtm-a").returncode, 2)  # no channel named
        post("/channels/gtm/messages", {"body": "Before anyone follows"})  # a new follower skips the backlog

        watchers = [self.ask_in_thread("--watch", "#GTM", "-f", name) for name in ("gtm-a", "gtm-b")]
        for _ in range(100):
            if sum(r["watching"] for r in self.channel("gtm")["readers"]) == 2:
                break
            time.sleep(0.1)
        else:
            raise AssertionError("the agents are not watching")
        self.assertEqual(post("/channels/gtm/messages", {"body": "Ship the deck"})[0], 201)
        for t, out in watchers:  # every follower gets the message
            t.join(10)
            self.assertEqual(out["r"].returncode, 0)
            self.assertRegex(out["r"].stdout, r"^Message from the user in #gtm \(\d\d:\d\d\): Ship the deck\n$")

        self.assertEqual(self.ask("--inbox", "-f", "gtm-a").stdout, "")  # each agent has its own read position
        post("/channels/gtm/messages", {"body": "Second"})
        self.assertIn("in #gtm", self.ask("-u", "Deck shipped", "-f", "gtm-a", "").stdout)
        readers = {r["name"]: r for r in self.channel("gtm")["readers"]}
        self.assertEqual((readers["gtm-a"]["unread"], readers["gtm-b"]["unread"]), (0, 1))
        r = self.ask("--watch", "gtm", "-f", "gtm-b", "--timeout", "1")
        self.assertIn("Second", r.stdout)
        self.assertEqual(self.ask("--watch", "gtm", "-f", "gtm-b", "--timeout", "1").returncode, 3)

        with urllib.request.urlopen(BASE + "/channels/gtm/messages") as resp:
            self.assertEqual([m["body"] for m in json.load(resp)], ["Before anyone follows", "Ship the deck", "Second"])
        req = urllib.request.Request(BASE + "/channels/gtm", method="DELETE")
        self.assertEqual(urllib.request.urlopen(req).status, 204)
        self.assertEqual(post("/channels/gtm/messages", {"body": "Gone"})[0], 404)

    def test_inbox_hook_follows_the_project_channels(self):
        post("/channels", {"name": "actuali"})
        event = json.dumps({"session_id": "sess-1", "cwd": "/x"})
        project = {**self.env, "AGENT_ASK_CHANNELS": "actuali"}
        self.assertEqual(self.ask("--hook", "inbox", stdin=event, env=project).stdout, "")  # follows from now on
        post("/channels/actuali/messages", {"body": "Use the staging DB"})
        r = self.ask("--hook", "inbox", stdin=event, env=project)
        ctx = json.loads(r.stdout)["hookSpecificOutput"]["additionalContext"]
        self.assertIn("in #actuali", ctx)
        self.assertIn("Use the staging DB", ctx)
        self.assertEqual(self.ask("--hook", "inbox", stdin=event, env=project).stdout, "")
        # Without the variable, the hook still gets the channels that this session followed with ask --watch.
        post("/channels/actuali/messages", {"body": "Also this"})
        self.assertIn("Also this", self.ask("--hook", "inbox", stdin=event).stdout)
        self.assertEqual(self.ask("--hook", "inbox", stdin=json.dumps({"session_id": "other"})).stdout, "")
        env = {**self.env, "CLAUDE_CODE_SESSION_ID": "sess-1"}
        self.ask("--inbox", "-f", "actuali-agent", env=env)  # an explicit name wins over the folder name
        self.ask("--hook", "inbox", stdin=event)
        self.assertEqual([r["name"] for r in self.channel("actuali")["readers"]], ["actuali-agent"])
        r = self.ask("--hook", "inbox", stdin=event, env={**project, "AGENT_ASK_URL": "http://127.0.0.1:1"})
        self.assertEqual((r.returncode, r.stdout), (0, ""))  # a server that is down never blocks Claude

    def test_deadline_applies_the_default_only_when_turned_on(self):
        on = {**self.env, "AGENT_ASK_DEADLINES": "on"}
        r = self.ask("-t", "Proceed?", "-c", "A", "-c", "B", "-r", "B", "--deadline", "2s", "", env=on)
        self.assertEqual((r.returncode, r.stdout), (0, "B\n"))
        self.assertIn("default answer applies", r.stderr)
        r = self.ask("-t", "Off?", "-c", "A", "-r", "A", "--deadline", "1s", "--timeout", "3", "")
        self.assertEqual(r.returncode, 3)  # deadlines are off by default, so it keeps waiting
        self.assertIn("deadlines are off", r.stderr)
        self.ask("--cancel", r.stdout.strip())
        qid = self.ask("-t", "Hold?", "--default", "go", "--deadline", "2s", "--no-wait", "", env=on).stdout.strip()
        self.assertIsNotNone(self.question(qid)["deadline"])
        self.assertEqual(post(f"/questions/{qid}/clear-deadline")[0], 200)
        time.sleep(2.5)
        self.assertEqual(self.question(qid)["status"], "pending")
        self.ask("--cancel", qid)
        self.assertEqual(self.ask("-t", "x", "--deadline", "1m", "", env=on).returncode, 2)  # no default

    def test_link_attachments_and_notify(self):
        tmp = Path(self.tmp.name)
        (tmp / "change.diff").write_text("-old\n+new\n")
        (tmp / "shot.png").write_bytes(b"\x89PNG fake")
        qid = self.ask("-t", "Looks right?", "--link", "https://example.com/pr/1", "-a", str(tmp / "change.diff"),
                       "-a", str(tmp / "shot.png"), "--no-wait", "").stdout.strip()
        q = self.question(qid)
        self.assertEqual(q["link"], "https://example.com/pr/1")
        self.assertEqual([(a["name"], a["mime"]) for a in q["attachments"]],
                         [("change.diff", "text/plain"), ("shot.png", "image/png")])
        with urllib.request.urlopen(BASE + f"/attachments/{q['attachments'][1]['id']}") as r:
            self.assertEqual(r.read(), b"\x89PNG fake")
        self.ask("--cancel", qid)
        big = {"source": "x", "title": "t", "attachments": [{"name": "a", "data": "not base64!"}]}
        self.assertEqual(post("/questions", big)[0], 422)

        self.ask("-u", "Done", "--notify", "-f", "bot-n", "")
        self.ask("-u", "Quiet", "-f", "bot-n", "")
        with urllib.request.urlopen(BASE + "/updates?source=bot-n&notify=true") as r:
            self.assertEqual([u["title"] for u in json.load(r)], ["Done"])

    def test_permission_hook(self):
        event = {"session_id": "s", "cwd": "/repo/proj", "hook_event_name": "PermissionRequest",
                 "tool_name": "Bash", "tool_input": {"command": "rm -rf build", "description": "Clean"}}
        for answer, behavior in [("Allow", "allow"), ("Deny", "deny"), ("no, run make clean", "deny")]:
            t, out = self.ask_in_thread("--hook", "permission", stdin=json.dumps(event))
            q = self.pending_titled("Allow Bash: rm -rf build?")
            self.assertEqual((q["source"], q["urgent"], q["choices"]), ("proj", True, ["Allow", "Deny"]))
            post(f"/questions/{q['id']}/answer", {"answer": answer})
            t.join()
            decision = json.loads(out["r"].stdout)["hookSpecificOutput"]["decision"]
            self.assertEqual(decision["behavior"], behavior)
            if answer.startswith("no"):
                self.assertIn("run make clean", decision["message"])
        r = self.ask("--hook", "permission", "--timeout", "1", stdin=json.dumps(event))
        self.assertEqual(r.stdout, "")  # nobody answered: the terminal asks
        with urllib.request.urlopen(BASE + "/questions") as resp:
            self.assertNotIn("Allow Bash: rm -rf build?", [q["title"] for q in json.load(resp)])

    def test_notification_hook_posts_an_alert(self):
        event = {"cwd": "/repo/proj2", "message": "Claude is waiting for your input", "notification_type": "idle_prompt"}
        self.assertEqual(self.ask("--hook", "notification", stdin=json.dumps(event)).returncode, 0)
        with urllib.request.urlopen(BASE + "/updates?source=proj2") as r:
            u = json.load(r)[0]
        self.assertEqual((u["title"], u["notify"]), ("Claude is waiting for your input", True))

    def test_mcp_server(self):
        mcp = subprocess.Popen([sys.executable, str(ROOT / "bin/ask"), "--mcp"], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, text=True, env={**self.env, "AGENT_ASK_MCP_WAIT": "1"})

        def rpc(mid, method, params=None):
            mcp.stdin.write(json.dumps({"jsonrpc": "2.0", "id": mid, "method": method, "params": params or {}}) + "\n")
            mcp.stdin.flush()
            return json.loads(mcp.stdout.readline())

        try:
            init = rpc(1, "initialize", {"protocolVersion": "2025-06-18", "clientInfo": {"name": "cursor"}})
            self.assertEqual(init["result"]["serverInfo"]["name"], "agent-ask")
            mcp.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            names = [t["name"] for t in rpc(2, "tools/list")["result"]["tools"]]
            self.assertIn("ask_user", names)
            res = rpc(3, "tools/call", {"name": "ask_user", "arguments": {"title": "Via MCP?"}})["result"]
            self.assertIn("No answer yet", res["content"][0]["text"])
            q = self.pending_titled("Via MCP?")
            self.assertEqual(q["source"], "cursor")
            post(f"/questions/{q['id']}/answer", {"answer": "sure"})
            res = rpc(4, "tools/call", {"name": "wait_for_answer", "arguments": {"id": q["id"]}})["result"]
            self.assertIn("The user answered: sure", res["content"][0]["text"])
            res = rpc(5, "tools/call", {"name": "ask_user", "arguments": {}})["result"]
            self.assertTrue(res["isError"])  # title is missing
            self.assertEqual(rpc(6, "nope")["error"]["code"], -32601)
            post("/channels", {"name": "mcp-chan"})
            res = rpc(7, "tools/call", {"name": "check_messages", "arguments": {"channels": ["mcp-chan"]}})["result"]
            self.assertEqual(res["content"][0]["text"], "No messages.")
            post("/channels/mcp-chan/messages", {"body": "Hi from the phone"})
            res = rpc(8, "tools/call", {"name": "check_messages", "arguments": {"wait": 1}})["result"]
            self.assertIn("in #mcp-chan", res["content"][0]["text"])
        finally:
            mcp.kill()
            mcp.wait()

    def test_updates_timeline(self):
        r = self.ask("-u", "Started the import", "-f", "bot-a", stdin="Working on **#1**")
        self.assertEqual(r.returncode, 0)
        self.assertTrue(r.stdout.startswith("posted update "))
        self.ask("-u", "Merged PR", "-f", "bot-b", "")
        with urllib.request.urlopen(BASE + "/updates") as resp:
            titles = [u["title"] for u in json.load(resp)]
        self.assertEqual(titles[:2], ["Merged PR", "Started the import"])  # newest first
        with urllib.request.urlopen(BASE + "/updates?source=bot-a") as resp:
            only_a = json.load(resp)
        self.assertEqual([(u["source"], u["body"]) for u in only_a], [("bot-a", "Working on **#1**")])
        self.assertEqual(post("/updates", {"source": "x", "title": ""})[0], 422)

    def test_token_required_even_on_localhost(self):
        def get(path, auth):
            req = urllib.request.Request(BASE + path, headers={"Authorization": auth} if auth else {})
            try:
                with urllib.request.build_opener().open(req, timeout=5) as r:  # a fresh opener, without the token
                    return r.status
            except urllib.error.HTTPError as e:
                e.close()
                return e.code

        for path in ("/questions", "/pairing"):
            self.assertEqual(get(path, None), 401)
            self.assertEqual(get(path, f"Bearer {TOKEN[:-1]}"), 401)
            self.assertEqual(get(path, TOKEN), 401)  # the Bearer prefix is required
            self.assertEqual(get(path, f"Bearer {TOKEN}"), 200)
        r = self.ask("-u", "x", "", env={**self.env, "AGENT_ASK_TOKEN": "wrong"})  # 4xx fails at once
        self.assertEqual(r.returncode, 1)
        self.assertIn("401", r.stderr)

    def test_agent_waiting_and_delivery(self):
        out = {}
        t = threading.Thread(target=lambda: out.update(r=self.ask("-t", "Alive?", "-f", "w")))
        t.start()
        time.sleep(3)  # longer than the 2 s grace, so only the open long-poll keeps it "waiting"
        with urllib.request.urlopen(BASE + "/questions") as r:
            q = next(q for q in json.load(r) if q["title"] == "Alive?")
        self.assertTrue(q["agent_waiting"])
        self.assertIsNone(q["delivered_at"])
        post(f"/questions/{q['id']}/answer", {"answer": "yes"})
        t.join()
        self.assertIsNotNone(self.question(q["id"])["delivered_at"])

        qid = self.ask("-t", "Nobody home", "--no-wait", "").stdout.strip()
        time.sleep(3)
        self.assertFalse(self.question(qid)["agent_waiting"])  # no long-poll and grace passed
        post(f"/questions/{qid}/answer", {"answer": "late"})
        self.assertIsNone(self.question(qid)["delivered_at"])  # the agent never picked it up

    def test_urgent_sorts_first(self):
        normal = self.ask("-t", "Normal", "--no-wait", "").stdout.strip()
        urgent = self.ask("-t", "Urgent", "--urgent", "--no-wait", "").stdout.strip()
        with urllib.request.urlopen(BASE + "/questions") as r:
            ids = [q["id"] for q in json.load(r)]
        self.assertLess(ids.index(urgent), ids.index(normal))
        self.assertTrue(self.question(urgent)["urgent"])
        for qid in (normal, urgent):
            self.ask("--cancel", qid)

    def test_devices_validation(self):
        self.assertEqual(post("/devices", {"token": "ab" * 32, "sandbox": True})[0], 204)
        self.assertEqual(post("/devices", {"token": "not-hex", "sandbox": True})[0], 422)

    def test_retention_prunes_old_closed_items(self):
        old = time.time() - 40 * 86400
        pending = self.ask("-t", "Old but open", "--no-wait", "").stdout.strip()
        closed = self.ask("-t", "Old and closed", "--no-wait", "").stdout.strip()
        post(f"/questions/{closed}/answer", {"answer": "x"})
        self.ask("-u", "Old update", "")
        conn = sqlite3.connect(self.env["AGENT_ASK_DB"])
        with conn:
            conn.execute("UPDATE questions SET created_at = ?, closed_at = ? WHERE id IN (?, ?)",
                         (old, old, pending, closed))
            conn.execute("UPDATE questions SET closed_at = NULL WHERE id = ?", (pending,))
            conn.execute("UPDATE updates SET created_at = ? WHERE title = 'Old update'", (old,))
        conn.close()
        self.stop_server()
        self.start_server()  # pruning runs at startup, then hourly
        with urllib.request.urlopen(BASE + "/questions?status=all&limit=1000") as r:
            ids = [q["id"] for q in json.load(r)]
        self.assertIn(pending, ids)
        self.assertNotIn(closed, ids)
        with urllib.request.urlopen(BASE + "/updates") as r:
            self.assertNotIn("Old update", [u["title"] for u in json.load(r)])
        self.ask("--cancel", pending)

    def test_validation(self):
        self.assertEqual(post("/questions", {"source": "x", "title": ""})[0], 422)
        self.assertEqual(self.ask("body-only").returncode, 2)  # argparse error: --title required
        bad = {"source": "x", "title": "t", "choices": ["A"], "recommended": "B"}
        self.assertEqual(post("/questions", bad)[0], 422)
        self.assertEqual(self.ask("-t", "t", "-c", "A", "-r", "B", "x").returncode, 2)


if __name__ == "__main__":
    unittest.main()
