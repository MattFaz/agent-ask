#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["fastapi>=0.115", "uvicorn>=0.30", "httpx[http2]>=0.27", "pyjwt[crypto]>=2.8"]
# ///
"""agent-ask server: a queue of questions from AI agents, answered by a human, one at a time."""

import asyncio
import json
import os
import secrets
import sqlite3
import subprocess
import time
from pathlib import Path

from contextlib import asynccontextmanager

import httpx
import jwt
from fastapi import BackgroundTasks, FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field, model_validator

DB_PATH = Path(os.environ.get("AGENT_ASK_DB", "~/.agent-ask/asks.db")).expanduser()
PORT = int(os.environ.get("AGENT_ASK_PORT", "7317"))
HOST = os.environ.get("AGENT_ASK_HOST", "0.0.0.0")  # 127.0.0.1 turns off LAN access
CODE_PATH = DB_PATH.parent / "pairing-code"
LOCAL_CLIENTS = {"127.0.0.1", "::1"}
MAX_FAILURES = 20  # wrong codes per client IP before it is locked out
LOCKOUT_SECONDS = 600
MAX_WAIT = 120  # seconds one long-poll request can hold open
# An agent counts as waiting while a long-poll is open, or if it polled within this many seconds.
WAITING_GRACE = float(os.environ.get("AGENT_ASK_WAITING_GRACE", "90"))
RETENTION_DAYS = float(os.environ.get("AGENT_ASK_RETENTION_DAYS", "30"))  # 0 keeps everything
APNS_CONFIG = DB_PATH.parent / "apns.json"

waiters: dict[str, asyncio.Event] = {}
listening: dict[str, int] = {}  # question id -> long-polls open right now


def db() -> sqlite3.Connection:
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    with db() as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(
            """CREATE TABLE IF NOT EXISTS questions (
                id TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                title TEXT NOT NULL,
                body TEXT NOT NULL,
                choices TEXT NOT NULL,
                re TEXT,
                recommended TEXT,
                status TEXT NOT NULL,
                answer TEXT,
                created_at REAL NOT NULL,
                closed_at REAL
            )"""
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_status ON questions(status, created_at)")
        conn.execute(
            """CREATE TABLE IF NOT EXISTS updates (
                id TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                title TEXT NOT NULL,
                body TEXT NOT NULL,
                created_at REAL NOT NULL
            )"""
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_updates ON updates(created_at)")
        conn.execute(
            """CREATE TABLE IF NOT EXISTS devices (
                token TEXT PRIMARY KEY,
                sandbox INTEGER NOT NULL,
                created_at REAL NOT NULL
            )"""
        )
        cols = {r[1] for r in conn.execute("PRAGMA table_info(questions)")}
        # Columns added after the first release. Older databases gain them here.
        for col, kind in [("recommended", "TEXT"), ("urgent", "INTEGER NOT NULL DEFAULT 0"),
                          ("last_seen", "REAL"), ("delivered_at", "REAL")]:
            if col not in cols:
                conn.execute(f"ALTER TABLE questions ADD COLUMN {col} {kind}")


init_db()


def prune() -> int:
    """Delete closed questions and updates older than RETENTION_DAYS. Pending questions are never deleted."""
    if RETENTION_DAYS <= 0:
        return 0
    cutoff = time.time() - RETENTION_DAYS * 86400
    with db() as conn:
        n = conn.execute("DELETE FROM questions WHERE status != 'pending' AND closed_at < ?", (cutoff,)).rowcount
        n += conn.execute("DELETE FROM updates WHERE created_at < ?", (cutoff,)).rowcount
    return n


async def prune_hourly() -> None:
    while True:
        prune()
        await asyncio.sleep(3600)


@asynccontextmanager
async def lifespan(_: FastAPI):
    task = asyncio.create_task(prune_hourly())
    yield
    task.cancel()


app = FastAPI(title="agent-ask", lifespan=lifespan)


def pairing_code() -> str:
    if not CODE_PATH.exists():
        CODE_PATH.write_text(f"{secrets.randbelow(10**6):06d}")
        CODE_PATH.chmod(0o600)
    return CODE_PATH.read_text().strip()


CODE = pairing_code()
failures: dict[str, tuple[int, float]] = {}  # client IP -> (wrong codes, time of first one)


@app.middleware("http")
async def require_code_off_this_mac(request: Request, call_next):
    ip = request.client.host if request.client else ""
    if ip in LOCAL_CLIENTS:
        return await call_next(request)
    count, since = failures.get(ip, (0, time.time()))
    if time.time() - since > LOCKOUT_SECONDS:
        count, since = 0, time.time()
    if count >= MAX_FAILURES:
        return JSONResponse({"detail": "too many wrong pairing codes, try again later"}, status_code=429)
    if not secrets.compare_digest(request.headers.get("x-agent-ask-code", ""), CODE):
        failures[ip] = (count + 1, since)
        return JSONResponse({"detail": "wrong or missing pairing code"}, status_code=401)
    failures.pop(ip, None)
    return await call_next(request)


def sh(*cmd: str) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=2).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


@app.get("/pairing")
def pairing(request: Request) -> dict:
    """What a phone needs to connect. Only answers on this Mac, so the code never leaves it this way."""
    if request.client is None or request.client.host not in LOCAL_CLIENTS:
        raise HTTPException(403, "pairing details are only available on this Mac")
    urls = []
    if HOST != "127.0.0.1":
        if name := sh("scutil", "--get", "LocalHostName"):
            urls.append(f"http://{name}.local:{PORT}")
        if ip := sh("ipconfig", "getifaddr", "en0"):
            urls.append(f"http://{ip}:{PORT}")
    return {"code": CODE, "lan": HOST != "127.0.0.1", "urls": urls, "push": push.enabled}


class Push:
    """Sends question alerts to registered iPhones through Apple's push service (APNs).

    Turned on by ~/.agent-ask/apns.json: {"key_path", "key_id", "team_id", "topic"}.
    """

    def __init__(self) -> None:
        self.config = json.loads(APNS_CONFIG.read_text()) if APNS_CONFIG.exists() else None
        self.key = Path(self.config["key_path"]).expanduser().read_text() if self.config else None
        self.token: tuple[str, float] | None = None
        self.client: httpx.AsyncClient | None = None

    @property
    def enabled(self) -> bool:
        return self.config is not None

    def bearer(self) -> str:
        # Apple rejects tokens older than an hour and throttles new ones made more often than every 20 minutes.
        if self.token is None or time.time() - self.token[1] > 40 * 60:
            claims = {"iss": self.config["team_id"], "iat": int(time.time())}
            self.token = (jwt.encode(claims, self.key, algorithm="ES256", headers={"kid": self.config["key_id"]}),
                          time.time())
        return self.token[0]

    @staticmethod
    def payload(q: dict) -> dict:
        subtitle = q["source"] + (f" · recommends {q['recommended']}" if q["recommended"] else "")
        return {
            "aps": {
                "alert": {"title": q["title"], "subtitle": subtitle, "body": q["body"][:300]},
                "sound": "default",
                "category": "question-rec" if q["recommended"] else "question",
                "thread-id": q["source"],
                "interruption-level": "time-sensitive" if q["urgent"] else "active",
            },
            "id": q["id"],
            "recommended": q["recommended"],
        }

    async def send(self, q: dict) -> None:
        if not self.enabled:
            return
        self.client = self.client or httpx.AsyncClient(http2=True, timeout=10)
        with db() as conn:
            devices = conn.execute("SELECT token, sandbox FROM devices").fetchall()
        for d in devices:
            host = "api.sandbox.push.apple.com" if d["sandbox"] else "api.push.apple.com"
            try:
                r = await self.client.post(
                    f"https://{host}/3/device/{d['token']}", json=self.payload(q),
                    headers={"authorization": f"bearer {self.bearer()}", "apns-topic": self.config["topic"],
                             "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": q["id"]})
            except httpx.HTTPError as e:
                print(f"push to {d['token'][:8]}… failed: {e}", flush=True)
                continue
            if r.status_code == 410 or (r.status_code == 400 and "BadDeviceToken" in r.text):
                with db() as conn:  # the app was deleted or the token belongs to the other APNs environment
                    conn.execute("DELETE FROM devices WHERE token = ?", (d["token"],))
            elif r.status_code != 200:
                print(f"push to {d['token'][:8]}… got {r.status_code}: {r.text}", flush=True)


push = Push()


class NewQuestion(BaseModel):
    source: str = Field(min_length=1, max_length=200)
    title: str = Field(min_length=1, max_length=300)
    body: str = Field(default="", max_length=200_000)
    choices: list[str] = Field(default_factory=list, max_length=12)
    re: str | None = Field(default=None, max_length=64)
    recommended: str | None = Field(default=None, max_length=300)
    urgent: bool = False

    @model_validator(mode="after")
    def recommended_is_a_choice(self):
        if self.recommended is not None and self.recommended not in self.choices:
            raise ValueError("recommended must be one of the choices")
        return self


class NewUpdate(BaseModel):
    source: str = Field(min_length=1, max_length=200)
    title: str = Field(min_length=1, max_length=300)
    body: str = Field(default="", max_length=200_000)


class Device(BaseModel):
    token: str = Field(pattern="^[0-9a-f]{64,200}$")
    sandbox: bool


class Answer(BaseModel):
    answer: str = Field(min_length=1, max_length=200_000)


def row_to_dict(row: sqlite3.Row) -> dict:
    d = dict(row)
    d["choices"] = json.loads(d["choices"])
    d["urgent"] = bool(d["urgent"])
    d["agent_waiting"] = d["status"] == "pending" and (
        listening.get(d["id"], 0) > 0 or time.time() - (d["last_seen"] or 0) < WAITING_GRACE)
    return d


def get_row(qid: str) -> dict:
    with db() as conn:
        row = conn.execute("SELECT * FROM questions WHERE id = ?", (qid,)).fetchone()
    if row is None:
        raise HTTPException(404, f"no question with id {qid}")
    return row_to_dict(row)


def close(qid: str, status: str, answer: str | None) -> dict:
    with db() as conn:
        cur = conn.execute(
            "UPDATE questions SET status = ?, answer = ?, closed_at = ? WHERE id = ? AND status = 'pending'",
            (status, answer, time.time(), qid),
        )
    if cur.rowcount == 0:
        q = get_row(qid)  # raises 404 if missing
        raise HTTPException(409, f"question {qid} is already {q['status']}")
    ev = waiters.pop(qid, None)
    if ev:
        ev.set()
    return get_row(qid)


@app.post("/questions", status_code=201)
def create(q: NewQuestion, background: BackgroundTasks) -> dict:
    qid, now = secrets.token_hex(4), time.time()
    with db() as conn:
        conn.execute(
            "INSERT INTO questions (id, source, title, body, choices, re, recommended, urgent, status, created_at, "
            "last_seen) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)",
            (qid, q.source, q.title, q.body, json.dumps(q.choices), q.re, q.recommended, q.urgent, now, now),
        )
    row = get_row(qid)
    background.add_task(push.send, row)
    return row


@app.get("/questions")
def list_questions(
    status: str = Query(default="pending", pattern="^(pending|answered|cancelled|closed|all)$"),
    limit: int = Query(default=200, ge=1, le=1000),
) -> list[dict]:
    sql, args = "SELECT * FROM questions", []
    if status == "closed":
        sql += " WHERE status != 'pending'"
    elif status != "all":
        sql += " WHERE status = ?"
        args.append(status)
    sql += " ORDER BY urgent DESC, created_at ASC" if status == "pending" else " ORDER BY created_at DESC"
    sql += " LIMIT ?"
    args.append(limit)
    with db() as conn:
        return [row_to_dict(r) for r in conn.execute(sql, args)]


def seen_by_agent(qid: str) -> dict:
    """Only the asking agent reads a single question, so each read is a sign of life, and a closed read is delivery."""
    now = time.time()
    with db() as conn:
        conn.execute("UPDATE questions SET last_seen = ? WHERE id = ?", (now, qid))
        conn.execute("UPDATE questions SET delivered_at = ? WHERE id = ? AND status != 'pending' "
                     "AND delivered_at IS NULL", (now, qid))
    return get_row(qid)


@app.get("/questions/{qid}")
async def get_question(qid: str, wait: int = Query(default=0, ge=0, le=MAX_WAIT)) -> dict:
    q = seen_by_agent(qid)
    if q["status"] != "pending" or wait == 0:
        return q
    # No await between the check above and registering the event, so an answer cannot slip in between.
    ev = waiters.setdefault(qid, asyncio.Event())
    listening[qid] = listening.get(qid, 0) + 1
    try:
        await asyncio.wait_for(ev.wait(), timeout=wait)
    except asyncio.TimeoutError:
        pass
    finally:
        listening[qid] -= 1
        if not listening[qid]:
            del listening[qid]
    return seen_by_agent(qid)


@app.post("/questions/{qid}/answer")
def answer(qid: str, a: Answer) -> dict:
    return close(qid, "answered", a.answer)


@app.post("/questions/{qid}/cancel")
def cancel(qid: str) -> dict:
    return close(qid, "cancelled", None)


@app.post("/devices", status_code=204)
def register_device(d: Device) -> None:
    with db() as conn:
        conn.execute("INSERT OR REPLACE INTO devices (token, sandbox, created_at) VALUES (?, ?, ?)",
                     (d.token, d.sandbox, time.time()))


@app.post("/updates", status_code=201)
def create_update(u: NewUpdate) -> dict:
    uid = secrets.token_hex(4)
    with db() as conn:
        conn.execute(
            "INSERT INTO updates (id, source, title, body, created_at) VALUES (?, ?, ?, ?, ?)",
            (uid, u.source, u.title, u.body, time.time()),
        )
        return dict(conn.execute("SELECT * FROM updates WHERE id = ?", (uid,)).fetchone())


@app.get("/updates")
def list_updates(
    source: str | None = Query(default=None, max_length=200),
    limit: int = Query(default=500, ge=1, le=5000),
) -> list[dict]:
    sql, args = "SELECT * FROM updates", []
    if source:
        sql += " WHERE source = ?"
        args.append(source)
    sql += " ORDER BY created_at DESC LIMIT ?"
    args.append(limit)
    with db() as conn:
        return [dict(r) for r in conn.execute(sql, args)]


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host=HOST, port=PORT, log_level="warning")
