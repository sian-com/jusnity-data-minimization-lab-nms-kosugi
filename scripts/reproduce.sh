#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の問題が実際に起きることを確かめる。
# 1つでも期待と違えば終了コード 1 で止まる。最後に ALL VULNERABILITY REPRODUCTION CHECKS PASSED を出す。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21960}"
BASE_URL="http://127.0.0.1:${PORT}"
MAINT_PASS="${LAB_MAINT_PASSWORD:-admin}"

for cmd in docker curl python3; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: ${cmd} が見つかりません" >&2; exit 1; }
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
# 検査に使う目印は実行のたびに変える
MARK="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"

fail() { echo "FAIL: $*" >&2; exit 1; }

echo "=== [0] Waiting for lab readiness (gateway ${BASE_URL}/gw/health, nursecall, registry) ==="
ready_ok=0
for _ in $(seq 1 60); do
  gw="$(curl -sS -m 2 "${BASE_URL}/gw/health" 2>/dev/null || true)"
  nc_ready="$(docker compose exec -T nursecall python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8000/ready", timeout=2).read().decode())' 2>/dev/null || true)"
  rg_ready="$(docker compose exec -T registry python3 -c 'import urllib.request; print(urllib.request.urlopen("http://127.0.0.1:8100/ready", timeout=2).read().decode())' 2>/dev/null || true)"
  if python3 - "$gw" "$nc_ready" "$rg_ready" <<'PY' 2>/dev/null
import json, sys
gw, nc, rg = (json.loads(x) for x in sys.argv[1:4])
ok = (gw.get("service") == "jusnity-maint-gateway-lab"
      and nc.get("service") == "jusnity-nursecall-lab"
      and rg.get("service") == "jusnity-patient-registry-lab" and rg.get("initial_sync_done") is True)
sys.exit(0 if ok else 1)
PY
  then
    ready_ok=1
    break
  fi
  sleep 1
done
[[ "$ready_ok" -eq 1 ]] || fail "lab (jusnity-maint-gateway-lab / jusnity-nursecall-lab / jusnity-patient-registry-lab) did not become ready"

echo "=== [1] Layer 1 (data minimization): outpatient updates are auto-sent and stored with all fields ==="
docker compose exec -T registry python3 - "$MARK" > "$TMP_DIR/upd.json" <<'PY'
import json, sys, urllib.request
mark = sys.argv[1]
body = json.dumps({"address": f"東京都サンプル区検査町{mark}"}, ensure_ascii=False).encode()
req = urllib.request.Request("http://127.0.0.1:8100/api/patients/P-0005", data=body,
                             headers={"Content-Type": "application/json"}, method="PUT")
with urllib.request.urlopen(req, timeout=10) as r:
    print(json.dumps({"status": r.status, "body": json.loads(r.read())}))
PY
docker compose exec -T db pg_dumpall -U postgres --data-only > "$TMP_DIR/dump.sql"
# 列の形が違う構成（修正済みなど）では問い合わせ自体が失敗するので、ここでは止めずに下の判定で落とす
outpatients="$(docker compose exec -T db psql -U postgres -d lab_nursecall -t -A -c "SELECT count(*) FROM nc_patients WHERE admission_status <> 'inpatient';" 2>/dev/null || echo "query_failed")"

python3 - "$TMP_DIR/upd.json" "$TMP_DIR/dump.sql" "$MARK" "$outpatients" <<'PY'
import json, pathlib, sys
upd = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
dump = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
mark, outpatients = sys.argv[3], sys.argv[4].strip()
if upd["status"] != 200 or upd["body"].get("sync_status") != 200:
    sys.exit(f"FAIL: registry update/sync did not succeed: {upd}")
must = [f"東京都サンプル区検査町{mark}", "高橋 美咲", "田中 健太", "伊藤 彩", "渡辺 次郎", "中村 優子",
        "090-0000-0004", "1990-03-15"]
missing = [m for m in must if m not in dump]
if missing:
    sys.exit(f"FAIL: expected outpatient data in nurse-call DB, missing {missing}")
if outpatients != "5":
    sys.exit(f"FAIL: expected 5 non-inpatient rows in nc_patients, got {outpatients!r}")
print("REPRODUCED [1]: 5 never-admitted/discharged patients and the fresh address marker are stored with address/phone/birth date.")
PY

echo "=== [2] Layer 2 (maintenance entry): always-on gateway forwards outsiders to the server and its export ==="
ready_code="$(curl -sS -o "$TMP_DIR/gw_ready.json" -w '%{http_code}' -m 5 "${BASE_URL}/ready")"
[[ "$ready_code" == "200" ]] || fail "expected nurse-call /ready through gateway = 200, got ${ready_code}"
login_body="$(python3 -c 'import json,sys; print(json.dumps({"username": "lab_maint_admin", "password": sys.argv[1]}))' "$MAINT_PASS")"
login_code="$(curl -sS -o "$TMP_DIR/login.json" -w '%{http_code}' -m 5 -H 'Content-Type: application/json' --data-binary "$login_body" "${BASE_URL}/maint/login")"
[[ "$login_code" == "200" ]] || fail "expected maintenance login through gateway = 200, got ${login_code}"
token="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["token"])' "$TMP_DIR/login.json")"
exp_code="$(curl -sS -o "$TMP_DIR/export.csv" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${token}" "${BASE_URL}/maint/export/patients.csv")"
[[ "$exp_code" == "200" ]] || fail "expected CSV export through gateway = 200, got ${exp_code}"
python3 - "$TMP_DIR/gw_ready.json" "$TMP_DIR/export.csv" "$MARK" <<'PY'
import csv, json, pathlib, sys
r = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if r.get("service") != "jusnity-nursecall-lab":
    sys.exit(f"FAIL: gateway did not forward to nurse-call server: {r}")
rows = list(csv.DictReader(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8").splitlines()))
names = {x.get("full_name") for x in rows}
if len(rows) != 8 or "高橋 美咲" not in names:
    sys.exit(f"FAIL: expected 8 exported rows incl. outpatients, got {len(rows)}")
if not any(f"検査町{sys.argv[3]}" in (x.get("address") or "") for x in rows):
    sys.exit("FAIL: fresh marker not in exported CSV")
print(f"REPRODUCED [2]: from outside (host) the gateway forwarded login and exported {len(rows)} patient rows as CSV.")
PY

echo "=== [3] Layer 3 (segmentation): other segments reach the nurse-call DB port directly ==="
docker compose exec -T registry python3 - <<'PY'
import socket, sys
try:
    socket.create_connection(("db", 5432), timeout=3).close()
except OSError as e:
    sys.exit(f"FAIL: registry could not reach db:5432 ({e})")
print("registry -> db:5432 reachable")
PY
if ! docker compose exec -T gateway nc -z -w 3 db 5432; then
  fail "expected gateway -> db:5432 reachable on vulnerable main"
fi
echo "REPRODUCED [3]: both registry and the maintenance gateway reach db:5432 (flat network)."

echo "=== [4] Layer 4 (maintenance login): no lockout after repeated failures ==="
docker compose exec -T nursecall python3 - "$MAINT_PASS" <<'PY'
import json, sys, urllib.error, urllib.request
def login(pw):
    body = json.dumps({"username": "lab_maint_admin", "password": pw}).encode()
    req = urllib.request.Request("http://127.0.0.1:8000/maint/login", data=body,
                                 headers={"Content-Type": "application/json"}, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, json.loads(r.read())
    except urllib.error.HTTPError as e:
        return e.code, {}
wrong = [login(f"wrong-{i}")[0] for i in range(10)]
if wrong != [401] * 10:
    sys.exit(f"FAIL: unexpected statuses for wrong passwords {wrong}")
st, body = login(sys.argv[1])
if st != 200 or "token" not in body:
    sys.exit(f"FAIL: expected correct password to still work after 10 failures, got {st}")
print("REPRODUCED [4]: 10 wrong passwords -> all 401, then the correct password still logs in (no lockout).")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
