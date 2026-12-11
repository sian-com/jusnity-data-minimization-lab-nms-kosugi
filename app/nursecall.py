"""教材用のナースコールサーバー（架空。実在のシステム・製品の再現ではない）。

- /internal/patient-sync : 患者マスタ（registry）からの患者基本情報の自動連携を受ける
- /api/ward/*            : 病棟の呼び出し（ナースコール）と表示盤
- /maint/*               : 保守用の管理機能（ログイン・状態・患者データの書き出し）
"""
import csv
import hmac
import io
import os
import secrets
import threading
import time
from typing import Literal, Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import PlainTextResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-nursecall-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]
SYNC_KEY = os.environ.get("LAB_SYNC_KEY", "")
MAINT_USER = "lab_maint_admin"
SESSION_TTL = 900

# 問題（管理ログイン）：環境変数が無ければ推測しやすい既定値のまま動く
MAINT_PASSWORD = os.environ.get("LAB_MAINT_PASSWORD") or "admin"

app = FastAPI(title="Lab Nurse Call Server", docs_url=None, redoc_url=None, openapi_url=None)
_sessions: dict[str, float] = {}
_lock = threading.Lock()

PATIENT_COLUMNS = (
    "patient_id", "full_name", "sex", "birth_date", "address", "phone",
    "admission_status", "ward_code", "bed_code",
)


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def same_secret(a: str, b: str) -> bool:
    return hmac.compare_digest(a.encode("utf-8"), b.encode("utf-8"))


def require_sync_key(value: Optional[str]) -> None:
    if not SYNC_KEY or not value or not same_secret(value, SYNC_KEY):
        raise HTTPException(status_code=401, detail="sync_key_required")


def require_session(authorization: Optional[str]) -> None:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    token = authorization.removeprefix("Bearer ").strip()
    with _lock:
        exp = _sessions.get(token)
    if not exp or exp < time.time():
        raise HTTPException(status_code=401, detail="authentication_required")


@app.get("/ready")
def ready():
    with get_conn() as conn:
        conn.execute("SELECT 1")
    return {"status": "ok", "service": SERVICE, "variant": VARIANT}


@app.post("/internal/patient-sync")
async def patient_sync(request: Request, x_lab_sync_key: Optional[str] = Header(None)):
    require_sync_key(x_lab_sync_key)
    msg = await request.json()
    if not isinstance(msg, dict) or msg.get("op") != "upsert" or not isinstance(msg.get("patient_id"), str):
        raise HTTPException(status_code=422, detail="invalid_sync_message")
    # 問題（データ最小化）：入院の有無も項目も問わず、届いた患者基本情報をそのまま蓄積する
    values = [msg.get(c) for c in PATIENT_COLUMNS]
    sets = ", ".join(f"{c} = EXCLUDED.{c}" for c in PATIENT_COLUMNS[1:])
    with get_conn() as conn:
        conn.execute(
            f"INSERT INTO nc_patients ({', '.join(PATIENT_COLUMNS)}) "
            f"VALUES ({', '.join(['%s'] * len(PATIENT_COLUMNS))}) "
            f"ON CONFLICT (patient_id) DO UPDATE SET {sets}, synced_at = now()",
            values,
        )
    return {"stored": True}


class CallIn(BaseModel):
    bed_code: str = Field(min_length=1, max_length=32)
    call_kind: Literal["normal", "toilet", "emergency"] = "normal"


@app.post("/api/ward/calls", status_code=201)
def create_call(body: CallIn):
    with get_conn() as conn:
        row = conn.execute(
            "INSERT INTO nc_calls (bed_code, call_kind) VALUES (%s, %s) RETURNING call_id",
            (body.bed_code, body.call_kind),
        ).fetchone()
    return {"call_id": row["call_id"]}


@app.get("/api/ward/board")
def ward_board():
    with get_conn() as conn:
        rows = conn.execute(
            "SELECT c.call_id, c.bed_code, c.call_kind, p.full_name AS patient_name "
            "FROM nc_calls c LEFT JOIN nc_patients p "
            "  ON p.bed_code = c.bed_code AND p.admission_status = 'inpatient' "
            "WHERE NOT c.acknowledged ORDER BY c.call_id"
        ).fetchall()
    return {"calls": rows}


class LoginIn(BaseModel):
    username: str = Field(max_length=64)
    password: str = Field(max_length=256)


@app.post("/maint/login")
def maint_login(body: LoginIn):
    # 問題（管理ログイン）：失敗の回数を数えず、何度でも試せる（ロックアウトが無い）
    if body.username == MAINT_USER and same_secret(body.password, MAINT_PASSWORD):
        token = secrets.token_urlsafe(24)
        with _lock:
            _sessions[token] = time.time() + SESSION_TTL
        return {"token": token, "expires_in": SESSION_TTL}
    raise HTTPException(status_code=401, detail="invalid_credentials")


@app.get("/maint/status")
def maint_status(authorization: Optional[str] = Header(None)):
    require_session(authorization)
    with get_conn() as conn:
        cnt = conn.execute("SELECT count(*) AS n FROM nc_patients").fetchone()["n"]
    return {"maint": "ok", "patients_stored": cnt}


@app.get("/maint/export/patients.csv")
def maint_export(authorization: Optional[str] = Header(None)):
    require_session(authorization)
    with get_conn() as conn:
        rows = conn.execute(f"SELECT {', '.join(PATIENT_COLUMNS)} FROM nc_patients ORDER BY patient_id").fetchall()
    buf = io.StringIO()
    w = csv.DictWriter(buf, fieldnames=list(PATIENT_COLUMNS))
    w.writeheader()
    for r in rows:
        w.writerow(r)
    return PlainTextResponse(buf.getvalue(), media_type="text/csv; charset=utf-8")
