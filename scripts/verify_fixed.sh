#!/usr/bin/env bash
# solution（修正済み）で、4つの層の修正を別々に実機で確かめる。1層でも修正を戻すと失敗する。
# 1つでも期待と違えば終了コード 1 で止まる。最後に ALL FIXED VERIFICATION CHECKS PASSED を出す。
# 既知の状態から始めるため、最初に nursecall と registry を再起動する（ロックアウトと患者マスタを初期化）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21960}"
BASE_URL="http://127.0.0.1:${PORT}"

for cmd in docker curl python3; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: ${cmd} が見つかりません" >&2; exit 1; }
done

TMP_DIR="$(mktemp -d)"
MAINT_TOUCHED=0
cleanup() {
  if [[ "${MAINT_TOUCHED:-0}" -eq 1 ]]; then
    ./scripts/maint_window.sh close >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# 検査に使う目印は実行のたびに変える
MARK="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"

fail() { echo "FAIL: $*" >&2; exit 1; }

wait_ready() {
  local i gw nc_ready rg_ready
  for i in $(seq 1 60); do
    gw="$(curl -sS -m 2 "${BASE_URL}/gw/health" 2>/dev/null || true)"
    nc_ready="$(docker compose exec -T nursecall python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/ready", timeout=2).read().decode())' 2>/dev/null || true)"
    rg_ready="$(docker compose exec -T registry python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8100/ready", timeout=2).read().decode())' 2>/dev/null || true)"
    if python3 - "$gw" "$nc_ready" "$rg_ready" <<'PY' 2>/dev/null
import json, sys
gw, nc, rg = (json.loads(x) for x in sys.argv[1:4])
ok = (gw.get("service") == "jusnity-maint-gateway-lab" and gw.get("variant") == "hardened-solution"
      and nc.get("service") == "jusnity-nursecall-lab" and nc.get("variant") == "hardened-solution"
      and rg.get("service") == "jusnity-patient-registry-lab" and rg.get("variant") == "hardened-solution"
      and rg.get("initial_sync_done") is True)
sys.exit(0 if ok else 1)
PY
    then
      return 0
    fi
    sleep 1
  done
  return 1
}

dump_nursecall_db() {
  docker compose exec -T db pg_dumpall -U postgres --data-only > "$1"
}

echo "=== [0] Restart nursecall/registry to a known state and wait for readiness ==="
docker compose restart nursecall registry >/dev/null
wait_ready || fail "lab (hardened-solution) did not become ready on ${BASE_URL} and inside the containers"

echo "=== [1] Layer 1: data minimization (only inpatients, only 4 fields; removed on discharge; strict receiver) ==="
cols="$(docker compose exec -T db psql -U postgres -d lab_nursecall -t -A -c "SELECT string_agg(column_name, ',' ORDER BY column_name) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'nc_patients';")"
[[ "$cols" == "bed_code,display_name,patient_id,synced_at,ward_code" ]] || fail "nc_patients columns are not minimized: ${cols}"
dump_nursecall_db "$TMP_DIR/dump0.sql"

docker compose exec -T registry python3 - "$MARK" > "$TMP_DIR/upd.json" <<'PY'
import json, sys, urllib.error, urllib.request
mark = sys.argv[1]
def put(pid, data):
    req = urllib.request.Request(f"http://127.0.0.1:8100/api/patients/{pid}",
                                 data=json.dumps(data, ensure_ascii=False).encode(),
                                 headers={"Content-Type": "application/json"}, method="PUT")
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return [r.status, json.loads(r.read()).get("sync_status")]
    except urllib.error.HTTPError as e:
        return [e.code, None]
out = {
    "outpatient_addr": put("P-0005", {"address": f"東京都サンプル区検査町{mark}"}),
    "inpatient_addr": put("P-0001", {"address": f"東京都サンプル区入院町{mark}", "phone": "090-0000-0091"}),
    "admit": put("P-0006", {"admission_status": "inpatient", "ward_code": "W5", "bed_code": "W5-502B"}),
    "discharge": put("P-0002", {"admission_status": "discharged", "ward_code": None, "bed_code": None}),
    "outpatient_phone": put("P-0008", {"phone": "090-0000-0099"}),
}
print(json.dumps(out))
PY
dump_nursecall_db "$TMP_DIR/dump1.sql"
docker compose exec -T db psql -U postgres -d lab_nursecall -t -A \
  -c "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT patient_id, display_name, ward_code, bed_code FROM nc_patients ORDER BY patient_id) t;" \
  > "$TMP_DIR/rows.json"

python3 - "$TMP_DIR/dump0.sql" "$TMP_DIR/upd.json" "$TMP_DIR/dump1.sql" "$TMP_DIR/rows.json" "$MARK" <<'PY'
import json, pathlib, sys
dump0 = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
upd = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
dump1 = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
rows = json.loads(pathlib.Path(sys.argv[4]).read_text(encoding="utf-8").strip() or "[]")
mark = sys.argv[5]
births = ["1958-02-11", "1972-07-23", "1985-11-30", "1990-03-15", "1966-09-08", "1979-12-24", "1949-05-05", "2001-01-17"]

# 起動直後：入院中の3人だけ、氏名以外の個人情報なし
for n in ("山田 太郎", "佐藤 花子", "鈴木 一郎"):
    if n not in dump0:
        sys.exit(f"FAIL: inpatient {n} missing after initial sync (normal function broken)")
for m in ["高橋 美咲", "田中 健太", "伊藤 彩", "渡辺 次郎", "中村 優子", "サンプル区", "090-0000-"] + births:
    if m in dump0:
        sys.exit(f"FAIL: '{m}' is stored in the nurse-call DB right after initial sync")

for k, v in upd.items():
    if v != [200, 200]:
        sys.exit(f"FAIL: registry update/sync {k} returned {v}, expected [200, 200]")

forbidden = [f"検査町{mark}", f"入院町{mark}", "サンプル区", "090-0000-", "高橋 美咲", "田中 健太",
             "渡辺 次郎", "中村 優子", "佐藤 花子"] + births
leaked = [m for m in forbidden if m in dump1]
if leaked:
    sys.exit(f"FAIL: nurse-call DB still holds data it does not need: {leaked}")
expected = [
    {"patient_id": "P-0001", "display_name": "山田 太郎", "ward_code": "W3", "bed_code": "W3-301A"},
    {"patient_id": "P-0003", "display_name": "鈴木 一郎", "ward_code": "W5", "bed_code": "W5-501A"},
    {"patient_id": "P-0006", "display_name": "伊藤 彩", "ward_code": "W5", "bed_code": "W5-502B"},
]
if rows != expected:
    sys.exit(f"FAIL: nc_patients rows mismatch\nexpected={expected}\nactual={rows}")
print("PASS [1a]: initial sync, outpatient/inpatient updates, admission and discharge keep only 3 inpatients x 4 fields.")
PY

docker compose exec -T nursecall python3 - > "$TMP_DIR/board.json" <<'PY'
import json, urllib.request
def call(bed):
    req = urllib.request.Request("http://127.0.0.1:8000/api/ward/calls",
                                 data=json.dumps({"bed_code": bed, "call_kind": "normal"}).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=5) as r:
        return r.status, json.loads(r.read())["call_id"]
ids = {bed: call(bed) for bed in ("W3-301A", "W5-502B", "W3-302B")}
with urllib.request.urlopen("http://127.0.0.1:8000/api/ward/board", timeout=5) as r:
    board = json.loads(r.read())
print(json.dumps({"ids": ids, "board": board}, ensure_ascii=False))
PY
python3 - "$TMP_DIR/board.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
want = {"W3-301A": "山田 太郎", "W5-502B": "伊藤 彩", "W3-302B": None}
by_id = {c["call_id"]: c for c in d["board"]["calls"]}
for bed, (status, cid) in d["ids"].items():
    if status != 201 or cid not in by_id:
        sys.exit(f"FAIL: call for {bed} not created/listed")
    if by_id[cid].get("patient_name") != want[bed]:
        sys.exit(f"FAIL: board shows {by_id[cid].get('patient_name')!r} for {bed}, expected {want[bed]!r}")
print("PASS [1b]: ward board shows inpatient names for their beds and no name for the discharged bed.")
PY

docker compose exec -T registry python3 - "$MARK" > "$TMP_DIR/recv.json" <<'PY'
import json, os, sys, urllib.error, urllib.request
mark = sys.argv[1]
key = os.environ["LAB_SYNC_KEY"]
def post(msg, with_key=True):
    headers = {"Content-Type": "application/json"}
    if with_key:
        headers["X-Lab-Sync-Key"] = key
    req = urllib.request.Request("http://nursecall:8000/internal/patient-sync",
                                 data=json.dumps(msg, ensure_ascii=False).encode(), headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
base = {"op": "upsert", "patient_id": "P-0009", "display_name": f"受信検査{mark}", "ward_code": "W7", "bed_code": "W7-701A"}
print(json.dumps({
    "extra_address": post({**base, "address": f"東京都サンプル区受信町{mark}"}),
    "extra_birth": post({**base, "birth_date": "1990-01-01"}),
    "full_record": post({"op": "upsert", "patient_id": "P-0009", "full_name": f"受信検査{mark}", "sex": "女",
                         "birth_date": "1990-01-01", "address": f"東京都サンプル区受信町{mark}", "phone": "090-0000-0098",
                         "admission_status": "outpatient", "ward_code": None, "bed_code": None}),
    "no_key": post(base, with_key=False),
}))
PY
dump_nursecall_db "$TMP_DIR/dump2.sql"
python3 - "$TMP_DIR/recv.json" "$TMP_DIR/dump2.sql" "$MARK" <<'PY'
import json, pathlib, sys
r = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
dump = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
want = {"extra_address": 422, "extra_birth": 422, "full_record": 422, "no_key": 401}
if r != want:
    sys.exit(f"FAIL: receiver did not reject extra fields / missing key: {r} (expected {want})")
if f"受信検査{sys.argv[3]}" in dump or f"受信町{sys.argv[3]}" in dump:
    sys.exit("FAIL: rejected sync message was stored")
print("PASS [1c]: receiver rejects messages with address/birth date/full records (422) and without sync key (401).")
PY

echo "=== [2] Layer 2: maintenance entry closed by default, opened per session, source-restricted ==="
# probe_all <期待する状態> : 院外（ホスト）から、パスの書き方を変えて nursecall の機能に届かないことを確かめる
probe_all() {
  local want="$1" spec method path code
  for spec in "GET /ready" "GET /api/ward/board" "POST /maint/login" "GET /%6Daint/status" "GET //maint/status" "GET /gw/../ready"; do
    method="${spec%% *}"
    path="${spec#* }"
    if [[ "$method" == "POST" ]]; then
      code="$(curl -sS --path-as-is -o "$TMP_DIR/probe.txt" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary '{"username":"lab_maint_admin","password":"x"}' "${BASE_URL}${path}")"
    else
      code="$(curl -sS --path-as-is -o "$TMP_DIR/probe.txt" -w '%{http_code}' -m 5 "${BASE_URL}${path}")"
    fi
    if [[ "$code" != "$want" ]]; then
      fail "expected ${want} for ${spec} from outside, got ${code}"
    fi
    if grep -q -e 'jusnity-nursecall-lab' -e '"token"' -e '"calls"' "$TMP_DIR/probe.txt"; then
      fail "nurse-call content leaked through gateway for ${spec}"
    fi
  done
}
probe_all 403
echo "PASS [2a]: default state: 6 path variants from outside -> 403 with no nurse-call content."

MAINT_TOUCHED=1
./scripts/maint_window.sh _set 0.0.0.0/0 closed >/dev/null
probe_all 403
echo "PASS [2b]: source allowed but window closed (per-session connection) -> 403."

./scripts/maint_window.sh _set 192.0.2.10/32 open >/dev/null
probe_all 403
echo "PASS [2c]: window open but source not in allowlist (192.0.2.10/32) -> 403."

./scripts/maint_window.sh open 0.0.0.0/0 >/dev/null
code="$(curl -sS -o "$TMP_DIR/open_ready.json" -w '%{http_code}' -m 5 "${BASE_URL}/ready")"
[[ "$code" == "200" ]] || fail "expected /ready through opened gateway = 200, got ${code}"
python3 - "$TMP_DIR/open_ready.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("service") != "jusnity-nursecall-lab" or d.get("variant") != "hardened-solution":
    sys.exit(f"FAIL: opened gateway did not forward to nurse-call: {d}")
PY
maint_code="$(curl -sS -o "$TMP_DIR/open_maint.json" -w '%{http_code}' -m 5 "${BASE_URL}/maint/status")"
[[ "$maint_code" == "401" ]] || fail "expected /maint/status through opened gateway = 401 (forwarded to nursecall), got ${maint_code}"
ward_code="$(curl -sS -o "$TMP_DIR/open_ward.txt" -w '%{http_code}' -m 5 "${BASE_URL}/api/ward/board")"
[[ "$ward_code" == "403" ]] || fail "expected /api/ward/board to remain 403 even while window is open, got ${ward_code}"
sync_code="$(curl -sS -o "$TMP_DIR/open_sync.txt" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary '{"op":"remove","patient_id":"P-0001"}' "${BASE_URL}/internal/patient-sync")"
[[ "$sync_code" == "403" ]] || fail "expected /internal/patient-sync to remain 403 even while window is open, got ${sync_code}"
./scripts/maint_window.sh close >/dev/null
MAINT_TOUCHED=0
probe_all 403
echo "PASS [2d]: window open + allowed source forwards only /ready (200) and /maint/* (401), keeping /api/ward/* and /internal/* at 403; after close -> 403 again."

python3 - "$(docker compose ps -q gateway)" "$(docker compose ps -q nursecall)" "$(docker compose ps -q registry)" "$(docker compose ps -q db)" "$PORT" <<'PY'
import json, subprocess, sys
gw, nc, rg, db, port = sys.argv[1:6]
if not all((gw, nc, rg, db)):
    sys.exit("FAIL: a service container is missing")
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)) or {}
for name, cid in (("nursecall", nc), ("registry", rg), ("db", db)):
    if any(v for v in ports(cid).values()):
        sys.exit(f"FAIL: {name} publishes host ports: {ports(cid)}")
p = ports(gw)
b = p.get("8080/tcp") or []
others = {k: v for k, v in p.items() if k != "8080/tcp" and v}
if others or len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway binding is not strictly 127.0.0.1:{port}: {p}")
print(f"PASS [2e]: only gateway is published, on 127.0.0.1:{port}.")
PY

echo "=== [3] Layer 3: segmentation (no path to the DB port except from nursecall; nursecall has no egress) ==="
python3 - "$(docker compose ps -q db)" "$(docker compose ps -q nursecall)" "$(docker compose ps -q registry)" > "$TMP_DIR/ips.txt" <<'PY'
import json, subprocess, sys
def ips(cid):
    nets = json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], text=True))
    return [n["IPAddress"] for n in nets.values() if n.get("IPAddress")]
db, nc, rg = (ips(c) for c in sys.argv[1:4])
if not db or not nc or not rg:
    sys.exit("FAIL: could not read container IPs")
print(" ".join(db))
print(" ".join(nc))
print(" ".join(rg))
PY
DB_IPS="$(sed -n 1p "$TMP_DIR/ips.txt")"
NC_IPS="$(sed -n 2p "$TMP_DIR/ips.txt")"
RG_IPS="$(sed -n 3p "$TMP_DIR/ips.txt")"

# registry から：DB（名前と全IP）には届かない。nursecall の連携口には届く（正の対照）
docker compose exec -T registry python3 - $DB_IPS <<'PY'
import socket, sys
def reach(host, port):
    try:
        socket.create_connection((host, port), timeout=2).close()
        return True
    except OSError:
        return False
if not reach("nursecall", 8000):
    sys.exit("FAIL: positive control registry -> nursecall:8000 failed")
for h in ["db", *sys.argv[1:]]:
    if reach(h, 5432):
        sys.exit(f"FAIL: registry reached {h}:5432")
print(f"registry: nursecall:8000 reachable; db and {sys.argv[1:]} on 5432 unreachable")
PY

# gateway（保守用の入口）から：nursecall には届く（正の対照）。DB・registry には届かない
docker compose exec -T gateway nc -z -w 2 nursecall 8000 || fail "positive control gateway -> nursecall:8000 failed"
for ip in $DB_IPS; do
  if docker compose exec -T gateway nc -z -w 2 -n "$ip" 5432; then
    fail "gateway reached db ${ip}:5432"
  fi
done
for ip in $RG_IPS; do
  if docker compose exec -T gateway nc -z -w 2 -n "$ip" 8100; then
    fail "gateway reached registry ${ip}:8100"
  fi
done
echo "gateway: nursecall:8000 reachable; db (${DB_IPS}) and registry (${RG_IPS}) unreachable"

# nursecall は既定経路を持たない（院外への通信経路がない）。gateway は持つ（正の対照）
route_check='import sys
rows = open("/proc/net/route").read().splitlines()[1:]
print("yes" if any(r.split()[1] == "00000000" for r in rows if r.split()) else "no")'
nc_route="$(docker compose exec -T nursecall python3 -c "$route_check")"
gw_route="$(docker compose exec -T gateway sh -c 'awk "NR>1 && \$2==\"00000000\"{f=1} END{print f?\"yes\":\"no\"}" /proc/net/route')"
[[ "$nc_route" == "no" ]] || fail "nursecall has a default route (egress possible): ${nc_route}"
[[ "$gw_route" == "yes" ]] || fail "positive control: gateway should have a default route, got ${gw_route}"

pid1_uid="$(docker compose exec -T nursecall python3 -c 'print([l.split()[1] for l in open("/proc/1/status") if l.startswith("Uid:")][0])')"
[[ -n "$pid1_uid" && "$pid1_uid" != "0" ]] || fail "nursecall PID 1 runs as root (uid=${pid1_uid})"
echo "PASS [3]: DB reachable only from nursecall; nursecall (${NC_IPS}) has no default route and runs as uid ${pid1_uid}."

echo "=== [4] Layer 4: maintenance login (no weak password, lockout after 5 failures) ==="
MAINT_PASS="$(docker compose exec -T nursecall cat /run/lab_maint/admin_password 2>/dev/null || true)"
MAINT_PASS="$(printf '%s' "$MAINT_PASS" | tr -d '\r\n')"
if [[ -z "$MAINT_PASS" ]]; then
  MAINT_PASS="${LAB_MAINT_PASSWORD:-}"
fi
[[ "${#MAINT_PASS}" -ge 16 ]] || fail "could not obtain the maintenance password (set LAB_MAINT_PASSWORD of 16+ chars, or let the app generate one)"

docker compose exec -T nursecall python3 - "$MAINT_PASS" <<'PY'
import json, secrets, sys, urllib.error, urllib.request
from nursecall import resolve_maint_password

for weak in (
    "", "admin", "short-pass", "Password", "12345678",
    "                ", "aaaaaaaaaaaaaaaa", "passwordpassword", "1234567890123456", "admin-1234567890",
):
    pw, generated = resolve_maint_password(weak)
    if not generated or pw == weak or len(pw) < 16:
        sys.exit(f"FAIL: weak password {weak!r} was accepted")
strong = secrets.token_urlsafe(24)
if resolve_maint_password(strong) != (strong, False):
    sys.exit("FAIL: strong password from env was not used")

def req(path, body=None, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    r = urllib.request.Request(f"http://127.0.0.1:8000{path}", data=json.dumps(body).encode() if body is not None else None,
                               headers=headers, method="POST" if body is not None else "GET")
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            return resp.status, resp.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()

def login(pw):
    return req("/maint/login", {"username": "lab_maint_admin", "password": pw})

st, _ = login("admin")
if st != 401:
    sys.exit(f"FAIL: default 'admin' login returned {st}, expected 401")
st, body = login(sys.argv[1])
if st != 200 or "token" not in json.loads(body):
    sys.exit(f"FAIL: correct password login returned {st}")
token = json.loads(body)["token"]
st, body = req("/maint/status", token=token)
if st != 200 or json.loads(body).get("maint") != "ok":
    sys.exit(f"FAIL: /maint/status with token returned {st}")
st, body = req("/maint/export/patients.csv", token=token)
if st != 200 or body.splitlines()[0].strip() != "patient_id,display_name,ward_code,bed_code":
    sys.exit(f"FAIL: export header unexpected: {st} {body[:80]!r}")
wrong = [login(f"wrong-{i}")[0] for i in range(5)]
if wrong != [401] * 5:
    sys.exit(f"FAIL: first 5 wrong attempts expected 401, got {wrong}")
st6, _ = login("wrong-6")
st_ok, body_ok = login(sys.argv[1])
if st6 != 423 or st_ok != 423 or "token" in body_ok:
    sys.exit(f"FAIL: expected lockout (423) after 5 failures, got 6th={st6} correct={st_ok}")
print("PASS [4]: weak passwords rejected, correct login works, 6th attempt and correct password are locked out (423).")
PY

# ロックアウトを解いておく（再起動で初期化。生成したパスワードはファイルから使い回す）
docker compose restart nursecall >/dev/null
wait_ready || fail "nursecall did not come back after restart"

echo "ALL FIXED VERIFICATION CHECKS PASSED"
