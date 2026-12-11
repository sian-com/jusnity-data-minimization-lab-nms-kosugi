"""教材用の患者マスタ（架空。実在のシステム・製品の再現ではない）。

患者基本情報を持ち、更新のたびにナースコールサーバーへ自動で送る。
データは起動のたびに作り直す（SQLite、コンテナの中だけ）。
"""
import json
import os
import sqlite3
import threading
import time
import urllib.error
import urllib.request
from contextlib import asynccontextmanager
from typing import Literal, Optional

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, ConfigDict, Field

SERVICE = "jusnity-patient-registry-lab"
VARIANT = "hardened-solution"
DB_PATH = "/tmp/lab_registry.sqlite3"
NURSECALL_URL = os.environ.get("NURSECALL_URL", "http://nursecall:8000")
SYNC_KEY = os.environ.get("LAB_SYNC_KEY", "")

FIELDS = (
    "patient_id", "full_name", "sex", "birth_date", "address", "phone",
    "admission_status", "ward_code", "bed_code",
)

# 架空の患者（実在の人物とは関係ない）
SEED = [
    ("P-0001", "山田 太郎", "男", "1958-02-11", "東京都サンプル区さくら町1-1-1", "090-0000-0001", "inpatient", "W3", "W3-301A"),
    ("P-0002", "佐藤 花子", "女", "1972-07-23", "東京都サンプル区みどり町2-2-2", "090-0000-0002", "inpatient", "W3", "W3-302B"),
    ("P-0003", "鈴木 一郎", "男", "1985-11-30", "東京都サンプル区あおば町3-3-3", "090-0000-0003", "inpatient", "W5", "W5-501A"),
    ("P-0004", "高橋 美咲", "女", "1990-03-15", "東京都サンプル区ひかり町4-4-4", "090-0000-0004", "outpatient", None, None),
    ("P-0005", "田中 健太", "男", "1966-09-08", "東京都サンプル区かえで町5-5-5", "090-0000-0005", "outpatient", None, None),
    ("P-0006", "伊藤 彩", "女", "1979-12-24", "東京都サンプル区すずらん町6-6-6", "090-0000-0006", "outpatient", None, None),
    ("P-0007", "渡辺 次郎", "男", "1949-05-05", "東京都サンプル区もみじ町7-7-7", "090-0000-0007", "discharged", None, None),
    ("P-0008", "中村 優子", "女", "2001-01-17", "東京都サンプル区つばき町8-8-8", "090-0000-0008", "outpatient", None, None),
]

_state = {"initial_sync_done": False}


def db():
    conn = sqlite3.connect(DB_PATH)
    conn.row_factory = sqlite3.Row
    return conn


def init_db() -> None:
    if os.path.exists(DB_PATH):
        os.remove(DB_PATH)
    with db() as conn:
        conn.execute(
            "CREATE TABLE patients (patient_id TEXT PRIMARY KEY, full_name TEXT NOT NULL, sex TEXT, "
            "birth_date TEXT, address TEXT, phone TEXT, admission_status TEXT NOT NULL, ward_code TEXT, bed_code TEXT)"
        )
        conn.executemany(f"INSERT INTO patients ({', '.join(FIELDS)}) VALUES ({', '.join(['?'] * len(FIELDS))})", SEED)


def load_patient(pid: str) -> Optional[dict]:
    with db() as conn:
        row = conn.execute("SELECT * FROM patients WHERE patient_id = ?", (pid,)).fetchone()
    return dict(row) if row else None


def all_patients() -> list[dict]:
    with db() as conn:
        return [dict(r) for r in conn.execute("SELECT * FROM patients ORDER BY patient_id")]


def build_sync_message(patient: dict) -> Optional[dict]:
    # 修正（データ最小化）：ナースコールの業務に要る範囲と項目だけを送る（教材の仮定）。
    # 入院中でベッドが決まっている患者だけを、患者ID・表示名・病棟・ベッドの4項目で送る。
    # それ以外（外来・退院・ベッド未定）は、ナースコール側に残っていれば消すよう remove だけを送る。
    # 住所・電話番号・生年月日・性別は送らない。
    if patient.get("admission_status") == "inpatient" and patient.get("ward_code") and patient.get("bed_code"):
        return {
            "op": "upsert",
            "patient_id": patient["patient_id"],
            "display_name": patient["full_name"],
            "ward_code": patient["ward_code"],
            "bed_code": patient["bed_code"],
        }
    return {"op": "remove", "patient_id": patient["patient_id"]}


def push(msg: Optional[dict]) -> int:
    if msg is None:
        return 0
    req = urllib.request.Request(
        f"{NURSECALL_URL}/internal/patient-sync",
        data=json.dumps(msg, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json", "X-Lab-Sync-Key": SYNC_KEY},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception:
        return -1


def initial_sync() -> None:
    # 起動時に全患者の連携の状態をそろえる（入院中は upsert、それ以外は remove）
    pending = all_patients()
    while pending:
        pending = [p for p in pending if push(build_sync_message(p)) not in (0, 200)]
        if pending:
            time.sleep(1)
    _state["initial_sync_done"] = True


@asynccontextmanager
async def lifespan(_app):
    init_db()
    threading.Thread(target=initial_sync, daemon=True).start()
    yield


app = FastAPI(title="Lab Patient Registry", docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)


class PatientUpdate(BaseModel):
    model_config = ConfigDict(extra="forbid")
    full_name: Optional[str] = Field(default=None, min_length=1, max_length=64)
    address: Optional[str] = Field(default=None, max_length=128)
    phone: Optional[str] = Field(default=None, max_length=32)
    admission_status: Optional[Literal["inpatient", "outpatient", "discharged"]] = None
    ward_code: Optional[str] = Field(default=None, max_length=16)
    bed_code: Optional[str] = Field(default=None, max_length=32)


@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute("SELECT count(*) FROM patients").fetchone()[0]
    return {"status": "ok", "service": SERVICE, "variant": VARIANT, "patients": n,
            "initial_sync_done": _state["initial_sync_done"]}


@app.get("/api/patients/{patient_id}")
def get_patient(patient_id: str):
    p = load_patient(patient_id)
    if not p:
        raise HTTPException(status_code=404, detail="not_found")
    return p


@app.put("/api/patients/{patient_id}")
def update_patient(patient_id: str, body: PatientUpdate):
    if not load_patient(patient_id):
        raise HTTPException(status_code=404, detail="not_found")
    changes = {k: getattr(body, k) for k in body.model_fields_set}
    if not changes:
        raise HTTPException(status_code=422, detail="no_changes")
    with db() as conn:
        conn.execute(
            f"UPDATE patients SET {', '.join(f'{k} = ?' for k in changes)} WHERE patient_id = ?",
            (*changes.values(), patient_id),
        )
    patient = load_patient(patient_id)
    # 患者基本情報が更新されるたびに、ナースコールサーバーへ自動で送る
    status = push(build_sync_message(patient))
    return {"patient_id": patient_id, "sync_status": status}
