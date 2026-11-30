"""End-to-end check: real server on a temp port and temp DB, driven by the real `ask` CLI.

Run: python3 tests/test_e2e.py
"""

import json
import os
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
            return r.status, json.load(r)
    except urllib.error.HTTPError as e:
        e.close()
        return e.code, None


class E2E(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.env = {**os.environ, "AGENT_ASK_PORT": PORT, "AGENT_ASK_DB": f"{cls.tmp.name}/t.db"}
        cls.server = subprocess.Popen(["uv", "run", "--script", str(ROOT / "server/ask_server.py")], env=cls.env)
        for _ in range(100):
            try:
                urllib.request.urlopen(BASE + "/questions")
                return
            except OSError:
                time.sleep(0.2)
        raise RuntimeError("server did not start")

    @classmethod
    def tearDownClass(cls):
        cls.server.terminate()
        cls.server.wait()
        cls.tmp.cleanup()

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

    def test_validation(self):
        self.assertEqual(post("/questions", {"source": "x", "title": ""})[0], 422)
        self.assertEqual(self.ask("body-only").returncode, 2)  # argparse error: --title required
        bad = {"source": "x", "title": "t", "choices": ["A"], "recommended": "B"}
        self.assertEqual(post("/questions", bad)[0], 422)
        self.assertEqual(self.ask("-t", "t", "-c", "A", "-r", "B", "x").returncode, 2)


if __name__ == "__main__":
    unittest.main()
