#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["fastapi>=0.115", "uvicorn>=0.30"]
# ///
"""agent-ask server: a queue of questions from AI agents, answered by a human, one at a time."""

import asyncio
import json
import os
import secrets
import sqlite3
import time
from pathlib import Path

from fastapi import FastAPI, HTTPException, Query
from pydantic import BaseModel, Field, model_validator

DB_PATH = Path(os.environ.get("AGENT_ASK_DB", "~/.agent-ask/asks.db")).expanduser()
PORT = int(os.environ.get("AGENT_ASK_PORT", "7317"))
MAX_WAIT = 120  # seconds one long-poll request can hold open

app = FastAPI(title="agent-ask")
waiters: dict[str, asyncio.Event] = {}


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
        cols = {r[1] for r in conn.execute("PRAGMA table_info(questions)")}
        if "recommended" not in cols:  # databases created before recommendations existed
            conn.execute("ALTER TABLE questions ADD COLUMN recommended TEXT")


init_db()


class NewQuestion(BaseModel):
    source: str = Field(min_length=1, max_length=200)
    title: str = Field(min_length=1, max_length=300)
    body: str = Field(default="", max_length=200_000)
    choices: list[str] = Field(default_factory=list, max_length=12)
    re: str | None = Field(default=None, max_length=64)
    recommended: str | None = Field(default=None, max_length=300)

    @model_validator(mode="after")
    def recommended_is_a_choice(self):
        if self.recommended is not None and self.recommended not in self.choices:
            raise ValueError("recommended must be one of the choices")
        return self


class Answer(BaseModel):
    answer: str = Field(min_length=1, max_length=200_000)


def row_to_dict(row: sqlite3.Row) -> dict:
    d = dict(row)
    d["choices"] = json.loads(d["choices"])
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
def create(q: NewQuestion) -> dict:
    qid = secrets.token_hex(4)
    with db() as conn:
        conn.execute(
            "INSERT INTO questions (id, source, title, body, choices, re, recommended, status, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?)",
            (qid, q.source, q.title, q.body, json.dumps(q.choices), q.re, q.recommended, time.time()),
        )
    return get_row(qid)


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
    sql += " ORDER BY created_at " + ("ASC" if status == "pending" else "DESC") + " LIMIT ?"
    args.append(limit)
    with db() as conn:
        return [row_to_dict(r) for r in conn.execute(sql, args)]


@app.get("/questions/{qid}")
async def get_question(qid: str, wait: int = Query(default=0, ge=0, le=MAX_WAIT)) -> dict:
    q = get_row(qid)
    if q["status"] != "pending" or wait == 0:
        return q
    # No await between the check above and registering the event, so an answer cannot slip in between.
    ev = waiters.setdefault(qid, asyncio.Event())
    try:
        await asyncio.wait_for(ev.wait(), timeout=wait)
    except asyncio.TimeoutError:
        pass
    return get_row(qid)


@app.post("/questions/{qid}/answer")
def answer(qid: str, a: Answer) -> dict:
    return close(qid, "answered", a.answer)


@app.post("/questions/{qid}/cancel")
def cancel(qid: str) -> dict:
    return close(qid, "cancelled", None)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="127.0.0.1", port=PORT, log_level="warning")
