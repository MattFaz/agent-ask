#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["fastapi>=0.115", "uvicorn>=0.30", "httpx[http2]>=0.27", "pyjwt[crypto]>=2.8"]
# ///
"""agent-ask server: a queue of questions from AI agents, answered by a human, one at a time."""

import asyncio
import base64
import json
import os
import secrets
import sqlite3
import subprocess
import time
from pathlib import Path
from typing import Annotated

from contextlib import asynccontextmanager
from urllib.parse import quote

import httpx
import jwt
from fastapi import BackgroundTasks, FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel, Field, field_validator, model_validator

DB_PATH = Path(os.environ.get("AGENT_ASK_DB", "~/.agent-ask/asks.db")).expanduser()
PORT = int(os.environ.get("AGENT_ASK_PORT", "7317"))
HOST = os.environ.get("AGENT_ASK_HOST", "0.0.0.0")  # 127.0.0.1 turns off LAN access
PUBLIC_URL = os.environ.get("AGENT_ASK_PUBLIC_URL", "")  # the address clients use, e.g. behind a reverse proxy
TOKEN_PATH = DB_PATH.parent / "token"
MAX_WAIT = 120  # seconds one long-poll request can hold open
# An agent counts as waiting while a long-poll is open, or if it polled within this many seconds.
WAITING_GRACE = float(os.environ.get("AGENT_ASK_WAITING_GRACE", "90"))
RETENTION_DAYS = float(os.environ.get("AGENT_ASK_RETENTION_DAYS", "30"))  # 0 keeps everything
# An answer or a dismissal reaches a waiting agent only after this many seconds, so the user can undo it.
UNDO_SECONDS = float(os.environ.get("AGENT_ASK_UNDO_SECONDS", "5"))
APNS_CONFIG = DB_PATH.parent / "apns.json"
MAX_ATTACHMENT = 10 * 1024 * 1024  # bytes per file

waiters: dict[str, asyncio.Event] = {}
listening: dict[str, int] = {}  # question id -> long-polls open right now
watching: dict[str, int] = {}  # channel reader -> inbox long-polls open right now
loop: asyncio.AbstractEventLoop | None = None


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
            """CREATE TABLE IF NOT EXISTS channels (
                name TEXT PRIMARY KEY,
                description TEXT NOT NULL,
                created_at REAL NOT NULL
            )"""
        )
        conn.execute(
            """CREATE TABLE IF NOT EXISTS channel_messages (
                seq INTEGER PRIMARY KEY AUTOINCREMENT,
                channel TEXT NOT NULL,
                body TEXT NOT NULL,
                created_at REAL NOT NULL
            )"""
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_channel_messages ON channel_messages(channel, seq)")
        # One row per agent and channel. cursor is the seq of the last message that the agent received.
        conn.execute(
            """CREATE TABLE IF NOT EXISTS channel_readers (
                reader TEXT NOT NULL,
                channel TEXT NOT NULL,
                name TEXT NOT NULL,
                cursor INTEGER NOT NULL,
                last_seen REAL NOT NULL,
                PRIMARY KEY (reader, channel)
            )"""
        )
        conn.execute("DROP TABLE IF EXISTS messages")  # the per-agent messages that channels replace
        conn.execute(
            """CREATE TABLE IF NOT EXISTS attachments (
                id TEXT PRIMARY KEY,
                question_id TEXT NOT NULL,
                name TEXT NOT NULL,
                mime TEXT NOT NULL,
                size INTEGER NOT NULL,
                data BLOB NOT NULL
            )"""
        )
        conn.execute("CREATE INDEX IF NOT EXISTS idx_attachments ON attachments(question_id)")
        conn.execute(
            """CREATE TABLE IF NOT EXISTS devices (
                token TEXT PRIMARY KEY,
                sandbox INTEGER NOT NULL,
                created_at REAL NOT NULL
            )"""
        )
        # Columns added after the first release. Older databases gain them here.
        for table, new in [("questions", [("recommended", "TEXT"), ("urgent", "INTEGER NOT NULL DEFAULT 0"),
                                          ("last_seen", "REAL"), ("delivered_at", "REAL"), ("link", "TEXT"),
                                          ("default_answer", "TEXT"), ("deadline", "REAL"),
                                          ("auto", "INTEGER NOT NULL DEFAULT 0")]),
                           ("updates", [("notify", "INTEGER NOT NULL DEFAULT 0"), ("link", "TEXT")])]:
            cols = {r[1] for r in conn.execute(f"PRAGMA table_info({table})")}
            for col, kind in new:
                if col not in cols:
                    conn.execute(f"ALTER TABLE {table} ADD COLUMN {col} {kind}")
            if "session" in cols:  # used only by the per-agent messages
                conn.execute(f"ALTER TABLE {table} DROP COLUMN session")


init_db()


def prune() -> int:
    """Delete closed questions and updates older than RETENTION_DAYS. Pending questions are never deleted."""
    if RETENTION_DAYS <= 0:
        return 0
    cutoff = time.time() - RETENTION_DAYS * 86400
    with db() as conn:
        n = conn.execute("DELETE FROM questions WHERE status != 'pending' AND closed_at < ?", (cutoff,)).rowcount
        n += conn.execute("DELETE FROM updates WHERE created_at < ?", (cutoff,)).rowcount
        n += conn.execute("DELETE FROM channel_messages WHERE created_at < ?", (cutoff,)).rowcount
        conn.execute("DELETE FROM channel_readers WHERE last_seen < ?", (cutoff,))
        conn.execute("DELETE FROM attachments WHERE question_id NOT IN (SELECT id FROM questions)")
    return n


async def prune_hourly() -> None:
    while True:
        prune()
        await asyncio.sleep(3600)


@asynccontextmanager
async def lifespan(_: FastAPI):
    global loop
    loop = asyncio.get_running_loop()
    task = asyncio.create_task(prune_hourly())
    yield
    task.cancel()


app = FastAPI(title="agent-ask", lifespan=lifespan)


def load_token() -> str:
    if token := os.environ.get("AGENT_ASK_TOKEN", "").strip():
        return token
    if not TOKEN_PATH.exists():
        TOKEN_PATH.touch(mode=0o600)
        TOKEN_PATH.write_text(secrets.token_urlsafe(32))
    return TOKEN_PATH.read_text().strip()


TOKEN = load_token()
if len(TOKEN) < 32:
    raise SystemExit("agent-ask: the token must be at least 32 characters")


@app.middleware("http")
async def require_token(request: Request, call_next):
    # Every client needs the token, even on localhost: behind a reverse proxy, internet traffic arrives from localhost.
    # A 32-byte random token cannot be guessed, so there is no lockout, which would let one client lock out everyone.
    if not secrets.compare_digest(request.headers.get("authorization", ""), f"Bearer {TOKEN}"):
        return JSONResponse({"detail": "wrong or missing token"}, status_code=401)
    return await call_next(request)


def sh(*cmd: str) -> str:
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=2).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        return ""


@app.get("/pairing")
def pairing() -> dict:
    """The addresses a phone can use. The token is not here: every caller already has it."""
    urls = [PUBLIC_URL] if PUBLIC_URL else []
    if HOST != "127.0.0.1":
        if name := sh("scutil", "--get", "LocalHostName"):
            urls.append(f"http://{name}.local:{PORT}")
        if ip := sh("ipconfig", "getifaddr", "en0"):
            urls.append(f"http://{ip}:{PORT}")
    return {"urls": urls, "push": push.enabled}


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
    def question_payload(q: dict) -> dict:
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
            "kind": "question",
            "recommended": q["recommended"],
        }

    @staticmethod
    def update_payload(u: dict) -> dict:
        return {
            "aps": {
                "alert": {"title": u["title"], "subtitle": u["source"], "body": u["body"][:300]},
                "sound": "default",
                "category": "update",
                "thread-id": u["source"],
            },
            "id": u["id"],
            "kind": "update",
        }

    async def send(self, payload: dict, collapse_id: str) -> None:
        if not self.enabled:
            return
        self.client = self.client or httpx.AsyncClient(http2=True, timeout=10)
        with db() as conn:
            devices = conn.execute("SELECT token, sandbox FROM devices").fetchall()
        for d in devices:
            host = "api.sandbox.push.apple.com" if d["sandbox"] else "api.push.apple.com"
            try:
                r = await self.client.post(
                    f"https://{host}/3/device/{d['token']}", json=payload,
                    headers={"authorization": f"bearer {self.bearer()}", "apns-topic": self.config["topic"],
                             "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": collapse_id})
            except httpx.HTTPError as e:
                print(f"push to {d['token'][:8]}… failed: {e}", flush=True)
                continue
            if r.status_code == 410 or (r.status_code == 400 and "BadDeviceToken" in r.text):
                with db() as conn:  # the app was deleted or the token belongs to the other APNs environment
                    conn.execute("DELETE FROM devices WHERE token = ?", (d["token"],))
            elif r.status_code != 200:
                print(f"push to {d['token'][:8]}… got {r.status_code}: {r.text}", flush=True)


push = Push()


LINK = r"^[A-Za-z][A-Za-z0-9+.-]*:\S+$"  # any URL scheme: https, a terminal's own scheme, file
CLIENT_ID = "^[0-9a-f]{8,32}$"
CHANNEL = "^[a-z0-9][a-z0-9_-]{0,39}$"
ChannelName = Annotated[str, Field(pattern=CHANNEL)]


class NewAttachment(BaseModel):
    name: str = Field(min_length=1, max_length=255)
    mime: str = Field(default="application/octet-stream", min_length=1, max_length=100)
    data: str = Field(max_length=MAX_ATTACHMENT * 4 // 3 + 4)  # base64

    @field_validator("data")
    @classmethod
    def is_base64(cls, v: str) -> str:
        try:
            size = len(base64.b64decode(v, validate=True))
        except ValueError:
            raise ValueError("data must be base64") from None
        if size > MAX_ATTACHMENT:
            raise ValueError("an attachment can be at most 10 MB")
        return v


class NewQuestion(BaseModel):
    # Clients set the id, so a request sent again after a lost response does not make a second question.
    id: str | None = Field(default=None, pattern=CLIENT_ID)
    source: str = Field(min_length=1, max_length=200)
    title: str = Field(min_length=1, max_length=300)
    body: str = Field(default="", max_length=200_000)
    choices: list[str] = Field(default_factory=list, max_length=12)
    re: str | None = Field(default=None, max_length=64)
    recommended: str | None = Field(default=None, max_length=300)
    urgent: bool = False
    link: str | None = Field(default=None, max_length=2000, pattern=LINK)
    default_answer: str | None = Field(default=None, min_length=1, max_length=200_000)
    deadline_in: float | None = Field(default=None, gt=0, le=30 * 86400)  # seconds from now
    attachments: list[NewAttachment] = Field(default_factory=list, max_length=10)

    @model_validator(mode="after")
    def check(self):
        if self.recommended is not None and self.recommended not in self.choices:
            raise ValueError("recommended must be one of the choices")
        if self.deadline_in is not None and self.default_answer is None:
            raise ValueError("deadline_in needs a default_answer")
        return self


class NewUpdate(BaseModel):
    id: str | None = Field(default=None, pattern=CLIENT_ID)
    source: str = Field(min_length=1, max_length=200)
    title: str = Field(min_length=1, max_length=300)
    body: str = Field(default="", max_length=200_000)
    notify: bool = False
    link: str | None = Field(default=None, max_length=2000, pattern=LINK)


class NewChannel(BaseModel):
    name: ChannelName
    description: str = Field(default="", max_length=2000)


class NewChannelMessage(BaseModel):
    body: str = Field(min_length=1, max_length=20_000)


class Inbox(BaseModel):
    reader: str = Field(min_length=1, max_length=200)  # one agent: its Claude Code session id, or its name
    name: str = Field(min_length=1, max_length=200)  # the agent's name, which the app shows
    channels: list[ChannelName] = Field(default_factory=list, max_length=20)
    wait: int = Field(default=0, ge=0, le=MAX_WAIT)
    keep_name: bool = False  # the name is only for new channels: the inbox hook knows only the folder name


class InboxAck(BaseModel):
    reader: str = Field(min_length=1, max_length=200)
    cursors: dict[ChannelName, int]  # channel -> the seq of the last message that the agent received


class Device(BaseModel):
    token: str = Field(pattern="^[0-9a-f]{64,200}$")
    sandbox: bool


class Answer(BaseModel):
    answer: str = Field(min_length=1, max_length=200_000)


SELECT_Q = ("SELECT q.*, p.title AS re_title, p.answer AS re_answer FROM questions q "
            "LEFT JOIN questions p ON p.id = q.re")
UNDOABLE = ("answered", "dismissed")


def to_dicts(rows: list[sqlite3.Row]) -> list[dict]:
    """Questions as the API returns them, each with its list of attachments."""
    out = []
    for row in rows:
        d = dict(row)
        d["choices"] = json.loads(d["choices"])
        d["urgent"], d["auto"] = bool(d["urgent"]), bool(d["auto"])
        d["agent_waiting"] = d["status"] == "pending" and (
            listening.get(d["id"], 0) > 0 or time.time() - (d["last_seen"] or 0) < WAITING_GRACE)
        # The end of the window in which an undo always works. After it, undo works until the agent picks it up.
        d["undo_until"] = (d["closed_at"] + UNDO_SECONDS
                           if d["status"] in UNDOABLE and d["delivered_at"] is None else None)
        d["attachments"] = []
        out.append(d)
    if out:
        by_id = {d["id"]: d for d in out}
        with db() as conn:
            for a in conn.execute("SELECT id, question_id, name, mime, size FROM attachments WHERE question_id IN "
                                  f"({','.join('?' * len(by_id))}) ORDER BY rowid", list(by_id)):
                by_id[a["question_id"]]["attachments"].append(
                    {"id": a["id"], "name": a["name"], "mime": a["mime"], "size": a["size"]})
    return out


def get_row(qid: str) -> dict:
    with db() as conn:
        row = conn.execute(SELECT_Q + " WHERE q.id = ?", (qid,)).fetchone()
    if row is None:
        raise HTTPException(404, f"no question with id {qid}")
    return to_dicts([row])[0]


def wake(qid: str) -> None:
    """Ends the open long-polls that wait on a key (a question id, or #inbox). Safe from any thread: sync endpoints run in a thread pool."""
    def set_event() -> None:
        if ev := waiters.pop(qid, None):
            ev.set()

    if loop:
        loop.call_soon_threadsafe(set_event)


def close(qid: str, status: str, answer: str | None) -> dict:
    with db() as conn:
        cur = conn.execute(
            "UPDATE questions SET status = ?, answer = ?, closed_at = ? WHERE id = ? AND status = 'pending'",
            (status, answer, time.time(), qid),
        )
    if cur.rowcount == 0:
        q = get_row(qid)  # raises 404 if missing
        raise HTTPException(409, f"question {qid} is already {q['status']}")
    wake(qid)
    return get_row(qid)


def expire_defaults() -> None:
    """Answers each pending question whose deadline passed with its default answer."""
    now = time.time()
    with db() as conn:
        ids = [r[0] for r in conn.execute("SELECT id FROM questions WHERE status = 'pending' AND deadline <= ?",
                                          (now,))]
        if ids:
            conn.execute("UPDATE questions SET status = 'answered', answer = default_answer, auto = 1, "
                         "closed_at = deadline WHERE status = 'pending' AND deadline <= ?", (now,))
    for qid in ids:
        wake(qid)


@app.post("/questions", status_code=201)
def create(q: NewQuestion, background: BackgroundTasks) -> dict:
    qid, now = q.id or secrets.token_hex(4), time.time()
    with db() as conn:
        cur = conn.execute(
            "INSERT OR IGNORE INTO questions (id, source, title, body, choices, re, recommended, urgent, status, "
            "created_at, last_seen, link, default_answer, deadline) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?, ?, ?, ?)",
            (qid, q.source, q.title, q.body, json.dumps(q.choices), q.re, q.recommended, q.urgent, now, now,
             q.link, q.default_answer, now + q.deadline_in if q.deadline_in else None),
        )
        if cur.rowcount:
            conn.executemany(
                "INSERT INTO attachments (id, question_id, name, mime, size, data) VALUES (?, ?, ?, ?, ?, ?)",
                [(secrets.token_hex(8), qid, a.name, a.mime, len(raw), raw)
                 for a in q.attachments for raw in [base64.b64decode(a.data)]])
    row = get_row(qid)
    if not cur.rowcount:  # the same request again, after its response got lost
        if (row["source"], row["title"]) != (q.source, q.title):
            raise HTTPException(409, f"another question already has the id {qid}")
        return row
    background.add_task(push.send, Push.question_payload(row), qid)
    return row


@app.get("/questions")
def list_questions(
    status: str = Query(default="pending", pattern="^(pending|answered|dismissed|cancelled|closed|all)$"),
    limit: int = Query(default=200, ge=1, le=1000),
) -> list[dict]:
    expire_defaults()
    sql, args = SELECT_Q, []
    if status == "closed":
        sql += " WHERE q.status != 'pending'"
    elif status != "all":
        sql += " WHERE q.status = ?"
        args.append(status)
    sql += " ORDER BY q.urgent DESC, q.created_at ASC" if status == "pending" else " ORDER BY q.created_at DESC"
    sql += " LIMIT ?"
    args.append(limit)
    with db() as conn:
        return to_dicts(conn.execute(sql, args).fetchall())


def seen_by_agent(qid: str) -> tuple[dict, float | None]:
    """Only the asking agent reads a single question, so each read is a sign of life, and a closed read is delivery.

    An answer or a dismissal reaches the agent only after the undo window, so until then the agent sees the
    question as pending. Returns the agent's view and the time the question can change by itself, if any.
    """
    expire_defaults()
    now = time.time()
    with db() as conn:
        conn.execute("UPDATE questions SET last_seen = ? WHERE id = ?", (now, qid))
        conn.execute("UPDATE questions SET delivered_at = ? WHERE id = ? AND status != 'pending' "
                     "AND delivered_at IS NULL AND (status = 'cancelled' OR auto = 1 OR closed_at <= ?)",
                     (now, qid, now - UNDO_SECONDS))
    q = get_row(qid)
    if q["status"] == "pending":
        return q, q["deadline"]
    if q["delivered_at"] is None:  # in the undo window
        return {**q, "status": "pending", "answer": None, "closed_at": None}, q["closed_at"] + UNDO_SECONDS
    return q, None


@app.get("/questions/{qid}")
async def get_question(qid: str, wait: int = Query(default=0, ge=0, le=MAX_WAIT)) -> dict:
    end = time.time() + wait
    listening[qid] = listening.get(qid, 0) + 1
    try:
        while True:
            q, changes_at = seen_by_agent(qid)
            now = time.time()
            if q["status"] != "pending" or now >= end:
                return q
            # No await between the check above and registering the event, so an answer cannot slip in between.
            ev = waiters.setdefault(qid, asyncio.Event())
            try:
                await asyncio.wait_for(ev.wait(), timeout=max(0.05, min(end, changes_at or end) - now))
            except asyncio.TimeoutError:
                pass
    finally:
        listening[qid] -= 1
        if not listening[qid]:
            del listening[qid]


@app.post("/questions/{qid}/answer")
def answer(qid: str, a: Answer) -> dict:
    return close(qid, "answered", a.answer)


@app.post("/questions/{qid}/dismiss")
def dismiss(qid: str) -> dict:
    """The user closes the question without an answer."""
    return close(qid, "dismissed", None)


@app.post("/questions/{qid}/cancel")
def cancel(qid: str) -> dict:
    """The agent withdraws its own question."""
    return close(qid, "cancelled", None)


@app.post("/questions/{qid}/undo")
def undo(qid: str) -> dict:
    """Takes back an answer or a dismissal that the agent has not received. It also turns off the deadline."""
    with db() as conn:
        cur = conn.execute("UPDATE questions SET status = 'pending', answer = NULL, closed_at = NULL, auto = 0, "
                           "deadline = NULL WHERE id = ? AND status IN ('answered', 'dismissed') "
                           "AND delivered_at IS NULL", (qid,))
    if cur.rowcount == 0:
        q = get_row(qid)
        raise HTTPException(409, "the agent already received the answer" if q["delivered_at"]
                            else f"question {qid} is {q['status']}")
    return get_row(qid)


@app.post("/questions/{qid}/clear-deadline")
def clear_deadline(qid: str) -> dict:
    """The question waits for the user, and its default answer does not apply."""
    with db() as conn:
        cur = conn.execute("UPDATE questions SET deadline = NULL WHERE id = ? AND status = 'pending'", (qid,))
    if cur.rowcount == 0:
        raise HTTPException(409, f"question {qid} is already {get_row(qid)['status']}")
    return get_row(qid)


@app.get("/attachments/{aid}")
def attachment(aid: str) -> Response:
    with db() as conn:
        a = conn.execute("SELECT name, mime, data FROM attachments WHERE id = ?", (aid,)).fetchone()
    if a is None:
        raise HTTPException(404, f"no attachment with id {aid}")
    return Response(a["data"], media_type=a["mime"], headers={
        "Content-Disposition": f"attachment; filename*=UTF-8''{quote(a['name'])}",
        "X-Content-Type-Options": "nosniff"})


@app.post("/devices", status_code=204)
def register_device(d: Device) -> None:
    with db() as conn:
        conn.execute("INSERT OR REPLACE INTO devices (token, sandbox, created_at) VALUES (?, ?, ?)",
                     (d.token, d.sandbox, time.time()))


def update_dict(row: sqlite3.Row) -> dict:
    return {**dict(row), "notify": bool(row["notify"])}


@app.post("/updates", status_code=201)
def create_update(u: NewUpdate, background: BackgroundTasks) -> dict:
    uid = u.id or secrets.token_hex(4)
    with db() as conn:
        cur = conn.execute(
            "INSERT OR IGNORE INTO updates (id, source, title, body, notify, link, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)",
            (uid, u.source, u.title, u.body, u.notify, u.link, time.time()),
        )
        row = update_dict(conn.execute("SELECT * FROM updates WHERE id = ?", (uid,)).fetchone())
    if not cur.rowcount:  # the same request again, after its response got lost
        if (row["source"], row["title"]) != (u.source, u.title):
            raise HTTPException(409, f"another update already has the id {uid}")
        return row
    if u.notify:
        background.add_task(push.send, Push.update_payload(row), uid)
    return row


@app.get("/updates")
def list_updates(
    source: str | None = Query(default=None, max_length=200),
    notify: bool | None = None,
    limit: int = Query(default=500, ge=1, le=5000),
) -> list[dict]:
    where, args = [], []
    if source:
        where.append("source = ?")
        args.append(source)
    if notify is not None:
        where.append("notify = ?")
        args.append(notify)
    sql = "SELECT * FROM updates" + (" WHERE " + " AND ".join(where) if where else "")
    with db() as conn:
        return [update_dict(r) for r in conn.execute(sql + " ORDER BY created_at DESC LIMIT ?", [*args, limit])]


# Channels: the user posts to a channel, and every agent that follows it gets each message.

def channel_dicts(where: str = "", args: tuple = ()) -> list[dict]:
    """Channels with the agents that follow them. unread counts the messages that an agent did not receive."""
    with db() as conn:
        chans = {r["name"]: {**dict(r), "readers": []} for r in conn.execute(
            "SELECT c.*, (SELECT MAX(created_at) FROM channel_messages m WHERE m.channel = c.name) AS last_message_at "
            f"FROM channels c {where} ORDER BY c.name", args)}
        for r in conn.execute("SELECT r.*, (SELECT COUNT(*) FROM channel_messages m WHERE m.channel = r.channel "
                              "AND m.seq > r.cursor) AS unread FROM channel_readers r ORDER BY r.last_seen DESC"):
            if c := chans.get(r["channel"]):
                c["readers"].append({"reader": r["reader"], "name": r["name"], "last_seen": r["last_seen"],
                                     "unread": r["unread"], "watching": watching.get(r["reader"], 0) > 0})
    return list(chans.values())


def get_channel(name: str) -> dict:
    if not (c := channel_dicts("WHERE c.name = ?", (name,))):
        raise HTTPException(404, f"no channel named {name}. The user creates channels in the app.")
    return c[0]


@app.get("/channels")
def list_channels() -> list[dict]:
    return channel_dicts()


@app.post("/channels", status_code=201)
def create_channel(c: NewChannel) -> dict:
    with db() as conn:
        cur = conn.execute("INSERT OR IGNORE INTO channels (name, description, created_at) VALUES (?, ?, ?)",
                           (c.name, c.description, time.time()))
    if not cur.rowcount:
        raise HTTPException(409, f"a channel named {c.name} already exists")
    return get_channel(c.name)


@app.delete("/channels/{name}", status_code=204)
def delete_channel(name: str) -> None:
    with db() as conn:
        if not conn.execute("DELETE FROM channels WHERE name = ?", (name,)).rowcount:
            raise HTTPException(404, f"no channel named {name}")
        conn.execute("DELETE FROM channel_messages WHERE channel = ?", (name,))
        conn.execute("DELETE FROM channel_readers WHERE channel = ?", (name,))


@app.get("/channels/{name}/messages")
def list_channel_messages(name: str, limit: int = Query(default=200, ge=1, le=5000)) -> list[dict]:
    """The newest messages of a channel, oldest first."""
    get_channel(name)
    with db() as conn:
        return [dict(r) for r in conn.execute(
            "SELECT * FROM (SELECT * FROM channel_messages WHERE channel = ? ORDER BY seq DESC LIMIT ?) ORDER BY seq",
            (name, limit))]


@app.post("/channels/{name}/messages", status_code=201)
def post_channel_message(name: str, m: NewChannelMessage) -> dict:
    get_channel(name)
    with db() as conn:
        cur = conn.execute("INSERT INTO channel_messages (channel, body, created_at) VALUES (?, ?, ?)",
                           (name, m.body, time.time()))
        row = dict(conn.execute("SELECT * FROM channel_messages WHERE seq = ?", (cur.lastrowid,)).fetchone())
    wake("#inbox")
    return row


def subscribe(r: Inbox) -> None:
    """Adds the channels to the agent's channels. A new follower starts at the newest message, without the backlog."""
    now = time.time()
    with db() as conn:
        if r.channels:
            known = {row[0] for row in conn.execute(
                f"SELECT name FROM channels WHERE name IN ({','.join('?' * len(r.channels))})", r.channels)}
            if missing := [c for c in r.channels if c not in known]:
                raise HTTPException(404, f"no channel named {', '.join(missing)}. "
                                         "The user creates channels in the app.")
            conn.executemany(
                "INSERT OR IGNORE INTO channel_readers (reader, channel, name, cursor, last_seen) VALUES "
                "(?, ?, ?, (SELECT COALESCE(MAX(seq), 0) FROM channel_messages WHERE channel = ?), ?)",
                [(r.reader, c, r.name, c, now) for c in r.channels])
        if r.keep_name:
            conn.execute("UPDATE channel_readers SET last_seen = ? WHERE reader = ?", (now, r.reader))
        else:
            conn.execute("UPDATE channel_readers SET name = ?, last_seen = ? WHERE reader = ?",
                         (r.name, now, r.reader))


def unread(reader: str) -> list[dict]:
    with db() as conn:
        return [dict(m) for m in conn.execute(
            "SELECT m.* FROM channel_messages m JOIN channel_readers r ON r.channel = m.channel AND r.reader = ? "
            "WHERE m.seq > r.cursor ORDER BY m.seq LIMIT 100", (reader,))]


@app.post("/inbox")
async def inbox(r: Inbox) -> list[dict]:
    """Follows the channels, and returns the agent's unread messages from all the channels it follows, oldest
    first. With wait, it waits that many seconds for a message. The messages stay unread until /inbox/ack,
    so a lost response does not lose them."""
    subscribe(r)
    end = time.time() + r.wait
    watching[r.reader] = watching.get(r.reader, 0) + 1
    try:
        while True:
            msgs, now = unread(r.reader), time.time()
            if msgs or now >= end:
                return msgs
            ev = waiters.setdefault("#inbox", asyncio.Event())  # no await since the check, as in get_question
            try:
                await asyncio.wait_for(ev.wait(), timeout=end - now)
            except asyncio.TimeoutError:
                pass
    finally:
        watching[r.reader] -= 1
        if not watching[r.reader]:
            del watching[r.reader]
        with db() as conn:
            conn.execute("UPDATE channel_readers SET last_seen = ? WHERE reader = ?", (time.time(), r.reader))


@app.post("/inbox/ack", status_code=204)
def inbox_ack(a: InboxAck) -> None:
    with db() as conn:
        conn.executemany("UPDATE channel_readers SET cursor = MAX(cursor, ?) WHERE reader = ? AND channel = ?",
                         [(seq, a.reader, ch) for ch, seq in a.cursors.items()])


if __name__ == "__main__":
    import uvicorn

    # Do not wait for open long-polls on shutdown: they can last 50 s, and every client retries.
    uvicorn.run(app, host=HOST, port=PORT, log_level="warning", timeout_graceful_shutdown=1)
