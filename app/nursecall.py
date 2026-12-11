"""教材用のナースコールサーバー（架空。実在のシステム・製品の再現ではない）。

- /internal/patient-sync : 患者マスタ（registry）からの連携を受ける（入院中の患者の最小項目だけ）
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
from typing import Annotated, Literal, Optional, Union

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import JSONResponse, PlainTextResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, ConfigDict, Field, TypeAdapter, ValidationError

SERVICE = "jusnity-nursecall-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]
SYNC_KEY = os.environ.get("LAB_SYNC_KEY", "")
MAINT_USER = "lab_maint_admin"
SESSION_TTL = 900

# 修正（管理ログイン）：短い・よく使われる・単純なパスワードは使わない。ロックアウトを入れる
MIN_MAINT_PASSWORD_LEN = 16
MIN_MAINT_UNIQUE_CHARS = 6
WEAK_PASSWORD_TOKENS = ("admin", "password", "lab-admin", "nursecall", "12345678", "changeme")
LOCKOUT_THRESHOLD = 5
LOCKOUT_SECONDS = 900
GENERATED_PASSWORD_FILE = "/run/lab_maint/admin_password"


def is_strong_maint_password(env_value: Optional[str]) -> bool:
    """16文字以上（前後空白なし）・2種類以上の文字種と十分な多様性があり、単純な弱い語だけで構成されていないか判定する。"""
    if not env_value or env_value != env_value.strip():
        return False
    if len(env_value) < MIN_MAINT_PASSWORD_LEN or len(set(env_value)) < MIN_MAINT_UNIQUE_CHARS:
        return False
    categories = sum([
        any(c.islower() for c in env_value),
        any(c.isupper() for c in env_value),
        any(c.isdigit() for c in env_value),
        any(not c.isalnum() for c in env_value),
    ])
    if categories < 2:
        return False
    lower = env_value.lower()
    if any(lower.replace(tok, "").strip("-_0123456789 ") == "" for tok in WEAK_PASSWORD_TOKENS):
        return False
    return True


def resolve_maint_password(env_value: Optional[str]) -> tuple[str, bool]:
    """(使うパスワード, 生成したか) を返す。短い・弱い値は使わずに長いものを生成する。"""
    if is_strong_maint_password(env_value):
        return env_value, False
    return secrets.token_urlsafe(24), True


def load_or_store_generated(generated: str) -> str:
    """生成したパスワードをコンテナ内のファイル（0600）に置く。既にあればそれを使い回す（再起動しても変わらない）。"""
    try:
        with open(GENERATED_PASSWORD_FILE, encoding="utf-8") as f:
            existing = f.read().strip()
        if len(existing) >= MIN_MAINT_PASSWORD_LEN:
            return existing
    except FileNotFoundError:
        pass
    fd = os.open(GENERATED_PASSWORD_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(generated + "\n")
    return generated


MAINT_PASSWORD, _generated = resolve_maint_password(os.environ.get("LAB_MAINT_PASSWORD"))
if _generated:
    # 環境変数で十分な長さのパスワードが渡されなかったときだけ、生成した値を使う
    MAINT_PASSWORD = load_or_store_generated(MAINT_PASSWORD)

app = FastAPI(title="Lab Nurse Call Server", docs_url=None, redoc_url=None, openapi_url=None)
_sessions: dict[str, float] = {}
_failures = {"count": 0, "locked_until": 0.0}
_lock = threading.Lock()

EXPORT_COLUMNS = ("patient_id", "display_name", "ward_code", "bed_code")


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


# 修正（データ最小化）：受け取る形を「入院中の患者の最小項目の upsert」と「remove」の2つに限る。
# 住所・電話番号・生年月日などの項目が混ざった連携は 422 で拒否し、保存しない。
class PatientUpsert(BaseModel):
    model_config = ConfigDict(extra="forbid")
    op: Literal["upsert"]
    patient_id: str = Field(pattern=r"^P-[0-9]{4}$")
    display_name: str = Field(min_length=1, max_length=64)
    ward_code: str = Field(pattern=r"^W[0-9]{1,2}$")
    bed_code: str = Field(pattern=r"^W[0-9]{1,2}-[0-9]{3}[A-D]$")


class PatientRemove(BaseModel):
    model_config = ConfigDict(extra="forbid")
    op: Literal["remove"]
    patient_id: str = Field(pattern=r"^P-[0-9]{4}$")


SYNC_MESSAGE = TypeAdapter(Annotated[Union[PatientUpsert, PatientRemove], Field(discriminator="op")])


@app.post("/internal/patient-sync")
async def patient_sync(request: Request, x_lab_sync_key: Optional[str] = Header(None)):
    require_sync_key(x_lab_sync_key)
    try:
        msg = SYNC_MESSAGE.validate_python(await request.json())
    except (ValidationError, ValueError):
        return JSONResponse(status_code=422, content={"detail": "invalid_sync_message"})
    with get_conn() as conn, conn.transaction():
        if isinstance(msg, PatientRemove):
            n = conn.execute("DELETE FROM nc_patients WHERE patient_id = %s", (msg.patient_id,)).rowcount
            return {"removed": n}
        # 同じベッドに前の患者の行が残っていれば消す（ベッドの割り当ては1人だけ）
        conn.execute("DELETE FROM nc_patients WHERE bed_code = %s AND patient_id <> %s", (msg.bed_code, msg.patient_id))
        conn.execute(
            "INSERT INTO nc_patients (patient_id, display_name, ward_code, bed_code) VALUES (%s, %s, %s, %s) "
            "ON CONFLICT (patient_id) DO UPDATE SET display_name = EXCLUDED.display_name, "
            "ward_code = EXCLUDED.ward_code, bed_code = EXCLUDED.bed_code, synced_at = now()",
            (msg.patient_id, msg.display_name, msg.ward_code, msg.bed_code),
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
            "SELECT c.call_id, c.bed_code, c.call_kind, p.display_name AS patient_name "
            "FROM nc_calls c LEFT JOIN nc_patients p ON p.bed_code = c.bed_code "
            "WHERE NOT c.acknowledged ORDER BY c.call_id"
        ).fetchall()
    return {"calls": rows}


class LoginIn(BaseModel):
    username: str = Field(max_length=64)
    password: str = Field(max_length=256)


@app.post("/maint/login")
def maint_login(body: LoginIn):
    now = time.time()
    with _lock:
        # 修正（管理ログイン）：続けて5回失敗したら15分ロックし、その間は正しいパスワードでも入れない
        if _failures["locked_until"] > now:
            raise HTTPException(status_code=423, detail="account_locked")
        if body.username == MAINT_USER and same_secret(body.password, MAINT_PASSWORD):
            _failures["count"] = 0
            token = secrets.token_urlsafe(24)
            _sessions[token] = now + SESSION_TTL
            return {"token": token, "expires_in": SESSION_TTL}
        _failures["count"] += 1
        if _failures["count"] >= LOCKOUT_THRESHOLD:
            _failures["count"] = 0
            _failures["locked_until"] = now + LOCKOUT_SECONDS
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
        rows = conn.execute(f"SELECT {', '.join(EXPORT_COLUMNS)} FROM nc_patients ORDER BY patient_id").fetchall()
    buf = io.StringIO()
    w = csv.DictWriter(buf, fieldnames=list(EXPORT_COLUMNS))
    w.writeheader()
    for r in rows:
        w.writerow(r)
    return PlainTextResponse(buf.getvalue(), media_type="text/csv; charset=utf-8")
