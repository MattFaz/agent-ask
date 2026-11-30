"""End-to-end check: real server on a temp port and temp DB, driven by the real `ask` CLI.

Run: python3 tests/test_e2e.py
"""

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
                   "AGENT_ASK_WAITING_GRACE": "2"}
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

    def ask(self, *args, stdin=""):
        return subprocess.run([sys.executable, str(ROOT / "bin/ask"), *args], env=self.env,
                              input=stdin, capture_output=True, text=True, timeout=30)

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
        self.assertEqual(self.ask("--wait", qid).returncode, 2)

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

    def test_lan_needs_pairing_code(self):
        ip = subprocess.run(["ipconfig", "getifaddr", "en0"], capture_output=True, text=True).stdout.strip()
        if not ip:
            self.skipTest("no LAN address on en0")
        with urllib.request.urlopen(BASE + "/pairing") as r:
            pairing = json.load(r)
        self.assertRegex(pairing["code"], r"^\d{6}$")
        lan = f"http://{ip}:{PORT}/questions"

        def get(code):
            req = urllib.request.Request(lan, headers={"X-Agent-Ask-Code": code} if code else {})
            try:
                with urllib.request.urlopen(req, timeout=5) as r:
                    return r.status
            except urllib.error.HTTPError as e:
                e.close()
                return e.code

        self.assertEqual(get(None), 401)
        self.assertEqual(get("000000" if pairing["code"] != "000000" else "111111"), 401)
        self.assertEqual(get(pairing["code"]), 200)
        req = urllib.request.Request(f"http://{ip}:{PORT}/pairing", headers={"X-Agent-Ask-Code": pairing["code"]})
        with self.assertRaises(urllib.error.HTTPError) as cm:
            urllib.request.urlopen(req, timeout=5)
        self.assertEqual(cm.exception.code, 403)  # the code is never handed out over the LAN
        cm.exception.close()
        wrong = "000000" if pairing["code"] != "000000" else "111111"
        statuses = [get(wrong) for _ in range(21)]
        self.assertEqual((statuses[19], statuses[20]), (401, 429))  # 20 wrong codes, then locked out
        self.assertEqual(get(pairing["code"]), 429)  # even the right code waits out the lockout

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
