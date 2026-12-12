#!/usr/bin/env bash
# solution ブランチ（多層修正済み）で、4つの層がそれぞれ効いていることと正常系が壊れていないことを確かめる。
# どの層の修正を1つ戻しても、その層の検査で終了コード 1 になる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21120}"
BASE_URL="http://127.0.0.1:${PORT}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
export BASE_URL TMP_DIR PORT

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-portal-lab" and d.get("variant")=="hardened-solution" and d.get("seed_forms")==2 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-portal-lab (hardened-solution) did not become ready on ${BASE_URL}. This script checks only the solution branch implementation (variant=hardened-solution); it cannot grade your own fix on main. Otherwise, another service may be using this port." >&2
  exit 1
fi

start_max_id="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT coalesce(max(log_id), 0) FROM form_audit_logs;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read form_audit_logs (got '${start_max_id}')" >&2
  exit 1
fi

python3 - <<'PY'
import json, os, re, secrets, subprocess, sys, urllib.error, urllib.parse, urllib.request

BASE = os.environ["BASE_URL"]
TMP = os.environ["TMP_DIR"]
SEEDED_PII = ["山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "渡辺 健太", "中村 彩",
              "090-0000-0011", "090-0000-0012", "090-0000-0013", "090-0000-0016",
              "サンプル第一町内会", "サンプル見守り隊"]
expected = []


def exp(actor, action, target, decision, count=0):
    expected.append([actor, action, target, decision, count])


def fail(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


def call(method, path, token=None, json_body=None, form=None, raw_auth=None):
    headers, data = {}, None
    if json_body is not None:
        data = json.dumps(json_body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if form is not None:
        data = urllib.parse.urlencode(form).encode("utf-8")
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    if token:
        headers["Authorization"] = "Bearer " + token
    if raw_auth:
        headers["Authorization"] = raw_auth
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace"), {k.lower(): v for k, v in r.headers.items()}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), {k.lower(): v for k, v in e.headers.items()}


def jload(body, what):
    try:
        return json.loads(body)
    except ValueError:
        fail(f"{what}: response is not JSON: {body[:200]}")


def no_pii(body, what, extra=()):
    for v in list(SEEDED_PII) + list(extra):
        if v in body:
            fail(f"{what}: leaked '{v}'")


def psql(sql):
    p = subprocess.run(["docker", "compose", "exec", "-T", "db", "psql", "-U", "postgres", "-d", "lab_forms",
                        "-v", "ON_ERROR_STOP=1", "-t", "-A", "-c", sql],
                       capture_output=True, text=True, timeout=60)
    if p.returncode != 0:
        fail(f"psql failed: {p.stderr.strip()[-300:]}")
    return p.stdout.strip()


def create(title, show_summary, fields):
    st, body, _ = call("POST", "/api/admin/forms", token="tok_staff_owner",
                       json_body={"title": title, "show_summary": show_summary, "fields": fields})
    if st != 201:
        fail(f"form create expected 201, got {st}: {body[:200]}")
    return jload(body, "create")["form_code"]


marker = "検証 花子 " + secrets.token_hex(3)
marker_b = marker + "-B"

# ------------------------------------------------------------------ [1]
print("=== [1] Layer 1 (setting): personal-data form never exposes the result summary; survey summary still works ===")
st, body, _ = call("GET", "/f/lab-training-2026")
if st != 200 or 'name="full_name"' not in body:
    fail(f"application form should still be open (got {st})")
st, body, _ = call("POST", "/f/lab-training-2026",
                   form={"full_name": marker, "phone": "090-0000-0099", "city": "東京都サンプル区",
                         "organization": "サンプル検証会", "session": "第1回"})
if st != 200 or 'id="ack"' not in body:
    fail(f"submission should be accepted with an ack page (got {st})")
if "summary-link" in body or "/summary" in body:
    fail("thank-you page still links to the result summary")
no_pii(body, "thank-you page")

for path in ("/f/lab-training-2026/summary", "/f/lab-training-2026/summary?view=full", "/f/%6Cab-training-2026/summary"):
    st, body, _ = call("GET", path)
    if st not in (403, 404):
        fail(f"{path}: expected 403/404, got {st}")
    no_pii(body, path, extra=(marker,))
    exp("anonymous", "summary_view", "lab-training-2026", "denied")

if psql("SELECT show_summary FROM forms WHERE form_code = 'lab-training-2026';") != "f":
    fail("forms.show_summary for lab-training-2026 is not FALSE")

# 設定が誤って有効にされても（DB を直接書き換えても）、個人情報の項目があるフォームの概要は出ない
psql("UPDATE forms SET show_summary = TRUE WHERE form_code = 'lab-training-2026';")
try:
    st_ack, body_ack, _ = call("POST", "/f/lab-training-2026",
                               form={"full_name": marker, "phone": "090-0000-0099", "city": "東京都サンプル区",
                                     "organization": "サンプル検証会", "session": "第2回"})
    st, body, _ = call("GET", "/f/lab-training-2026/summary")
    exp("anonymous", "summary_view", "lab-training-2026", "denied")
finally:
    psql("UPDATE forms SET show_summary = FALSE WHERE form_code = 'lab-training-2026';")
if st_ack != 200 or 'id="ack"' not in body_ack:
    fail(f"submission should be accepted even if show_summary is TRUE (got {st_ack})")
if "summary-link" in body_ack or "/summary" in body_ack:
    fail("thank-you page links to the result summary when show_summary is forced TRUE on a personal-data form")
no_pii(body_ack, "thank-you page with forced setting")
if st not in (403, 404):
    fail(f"summary must stay closed for a personal-data form even if show_summary is TRUE (got {st})")
no_pii(body, "summary with forced setting", extra=(marker,))

st, body, _ = call("GET", "/f/lab-survey-2026/summary")
m = re.search(r'id="count">(\d+)<', body)
if st != 200 or "架空の感想コメントA" not in body or not m:
    fail(f"survey (no personal fields) summary should still be shown (got {st})")
exp("anonymous", "summary_view", "lab-survey-2026", "allowed", int(m.group(1)))

st, body, _ = call("GET", "/api/admin/forms/lab-training-2026/responses", token="tok_staff_owner")
obj = jload(body, "owner results")
if st != 200 or marker not in body or obj.get("count") != len(obj.get("responses", [])):
    fail(f"owner should read all responses including the new one (got {st})")
exp("staff:1", "results_read", "lab-training-2026", "allowed", obj["count"])
print("PASS [1]: no summary link/page for the personal-data form (3 URL forms + forced setting), survey summary and owner results intact.")

# ------------------------------------------------------------------ [2]
print("=== [2] Layer 2 (publish check): unsafe publish and unsafe settings change are blocked; safe ones still work ===")
code_a = create("検証用A（個人情報＋概要あり）", True,
                [{"key": "full_name", "label": "氏名", "personal": True},
                 {"key": "phone", "label": "電話番号", "personal": True}])
st, body, _ = call("POST", f"/api/admin/forms/{code_a}/publish", token="tok_staff_owner")
d = jload(body, "publish A")
if st != 422 or d.get("detail") != "publish_blocked" or "summary_visible_with_personal_fields" not in d.get("violations", []):
    fail(f"publish of {code_a} should be blocked with 422 publish_blocked (got {st} {d})")
exp("staff:1", "form_publish", code_a, "blocked")
st, _, _ = call("GET", f"/f/{code_a}")
if st != 404:
    fail(f"blocked form {code_a} must not be reachable (got {st})")
st, body, _ = call("GET", f"/api/admin/forms/{code_a}", token="tok_staff_owner")
if st != 200 or jload(body, "get A").get("is_published") is not False:
    fail(f"blocked form {code_a} must stay unpublished")
st, _, _ = call("GET", f"/f/{code_a}/summary")
if st not in (403, 404):
    fail(f"summary of blocked form must be closed (got {st})")
exp("anonymous", "summary_view", code_a, "denied")

code_d = create("検証用D（混在＋概要あり）", True,
                [{"key": "session", "label": "参加希望の回", "personal": False},
                 {"key": "organization", "label": "所属組織名", "personal": True}])
st, body, _ = call("POST", f"/api/admin/forms/{code_d}/publish", token="tok_staff_owner")
if st != 422:
    fail(f"publish of mixed form {code_d} with summary ON should be blocked (got {st})")
exp("staff:1", "form_publish", code_d, "blocked")
st, _, _ = call("GET", f"/f/{code_d}")
if st != 404:
    fail(f"blocked mixed form {code_d} must not be reachable (got {st})")
st, body, _ = call("GET", f"/api/admin/forms/{code_d}", token="tok_staff_owner")
if st != 200 or jload(body, "get D").get("is_published") is not False:
    fail(f"blocked mixed form {code_d} must stay unpublished")
st, body, _ = call("PATCH", f"/api/admin/forms/{code_d}/settings", token="tok_staff_owner", json_body={"show_summary": False})
if st != 200 or jload(body, "patch D").get("show_summary") is not False:
    fail(f"turning summary OFF must be allowed (got {st})")
exp("staff:1", "settings_change", code_d, "allowed")
st, body, _ = call("POST", f"/api/admin/forms/{code_d}/publish", token="tok_staff_owner")
if st != 200 or jload(body, "publish D").get("is_published") is not True:
    fail(f"after fixing the setting, {code_d} should publish (got {st})")
exp("staff:1", "form_publish", code_d, "allowed")

code_b = create("検証用B（個人情報＋概要なし）", False, [{"key": "full_name", "label": "氏名", "personal": True}])
# 公開前の設定変更で概要を有効にしてから公開する抜け道も止まること（公開状態を問わず設定変更を確かめる）
st, body, _ = call("PATCH", f"/api/admin/forms/{code_b}/settings", token="tok_staff_owner", json_body={"show_summary": True})
d = jload(body, "patch B before publish")
if st != 422 or d.get("detail") != "settings_blocked":
    fail(f"enabling summary on unpublished personal form {code_b} should be blocked (got {st} {d})")
exp("staff:1", "settings_change", code_b, "blocked")
st, body, _ = call("POST", f"/api/admin/forms/{code_b}/publish", token="tok_staff_owner")
if st != 200 or jload(body, "publish B").get("is_published") is not True:
    fail(f"safe personal form {code_b} should publish (got {st})")
exp("staff:1", "form_publish", code_b, "allowed")
st, _, _ = call("GET", f"/f/{code_b}")
if st != 200:
    fail(f"published form {code_b} should be reachable (got {st})")
st, body, _ = call("PATCH", f"/api/admin/forms/{code_b}/settings", token="tok_staff_owner", json_body={"show_summary": True})
d = jload(body, "patch B")
if st != 422 or d.get("detail") != "settings_blocked":
    fail(f"enabling summary on published personal form {code_b} should be blocked (got {st} {d})")
exp("staff:1", "settings_change", code_b, "blocked")
st, body, _ = call("GET", f"/api/admin/forms/{code_b}", token="tok_staff_owner")
if jload(body, "get B").get("show_summary") is not False:
    fail(f"{code_b} show_summary must remain FALSE")
call("POST", f"/f/{code_b}", form={"full_name": marker_b})
st, body, _ = call("GET", f"/f/{code_b}/summary")
if st not in (403, 404) or marker_b in body:
    fail(f"summary of {code_b} must stay closed (got {st})")
exp("anonymous", "summary_view", code_b, "denied")

code_c = create("検証用C（個人情報なし＋概要あり）", True, [{"key": "rating", "label": "評価", "personal": False}])
st, body, _ = call("POST", f"/api/admin/forms/{code_c}/publish", token="tok_staff_owner")
if st != 200:
    fail(f"non-personal form {code_c} with summary should publish (got {st})")
exp("staff:1", "form_publish", code_c, "allowed")
call("POST", f"/f/{code_c}", form={"rating": "とてもよい"})
st, body, _ = call("GET", f"/f/{code_c}/summary")
if st != 200 or "とてもよい" not in body or 'id="count">1<' not in body:
    fail(f"summary of non-personal form {code_c} should be shown (got {st})")
exp("anonymous", "summary_view", code_c, "allowed", 1)

st, _, _ = call("POST", f"/api/admin/forms/{code_b}/publish")
if st != 401:
    fail(f"unauthenticated publish should be 401 (got {st})")
exp("anonymous", "form_publish", code_b, "denied_unauthenticated")
st, _, _ = call("POST", f"/api/admin/forms/{code_b}/publish", token="tok_staff_other")
if st != 403:
    fail(f"other-department publish should be 403 (got {st})")
exp("staff:3", "form_publish", code_b, "denied_forbidden")
print(f"PASS [2]: unsafe publish ({code_a}, {code_d}) and unsafe settings change before/after publish ({code_b}) blocked; safe publish/settings and non-personal summary work.")

# ------------------------------------------------------------------ [3]
print("=== [3] Layer 3 (results authz): only the owner/editor of the form can read its responses ===")
cases_401 = [("none", None, None), ("invalid token", "invalid_token_xyz", None), ("non-bearer scheme", None, "Basic ZGVtbzpkZW1v")]
for label, tok, raw in cases_401:
    st, body, _ = call("GET", "/api/admin/forms/lab-training-2026/responses", token=tok, raw_auth=raw)
    if st != 401 or jload(body, label) != {"detail": "authentication_required"}:
        fail(f"results ({label}) expected 401 authentication_required, got {st} {body[:120]}")
    no_pii(body, f"results ({label})", extra=(marker,))
    exp("anonymous", "results_read", "lab-training-2026", "denied_unauthenticated")

for tok, code, actor in (("tok_staff_other", "lab-training-2026", "staff:3"),
                         ("tok_staff_other", "lab-nope-0000", "staff:3"),
                         ("tok_staff_editor", code_c, "staff:2")):
    st, body, _ = call("GET", f"/api/admin/forms/{code}/responses", token=tok)
    if st != 403 or jload(body, "forbidden") != {"detail": "forbidden"}:
        fail(f"results {code} by {actor} expected 403 forbidden, got {st} {body[:120]}")
    no_pii(body, f"results {code} by {actor}", extra=(marker,))
    exp(actor, "results_read", code, "denied_forbidden")

for tok, actor in (("tok_staff_editor", "staff:2"), ("tok_staff_owner", "staff:1")):
    st, body, hdr = call("GET", "/api/admin/forms/lab-training-2026/responses", token=tok)
    obj = jload(body, "results")
    if st != 200 or marker not in body or "山田 太郎" not in body:
        fail(f"results by {actor} should succeed (got {st})")
    if hdr.get("cache-control") != "no-store":
        fail(f"results by {actor} missing Cache-Control: no-store")
    exp(actor, "results_read", "lab-training-2026", "allowed", obj["count"])
print("PASS [3]: 3 unauthenticated forms -> 401, other dept / unknown form / editor of another form -> 403, owner and editor -> 200.")

with open(os.path.join(TMP, "expected_audit.json"), "w", encoding="utf-8") as f:
    json.dump({"rows": expected, "markers": [marker, marker_b]}, f, ensure_ascii=False)
PY

echo "=== [4] Layer 4 (audit): exact 1-to-1 records without PII/tokens, and the app DB role cannot read/alter them ==="
docker compose exec -T db psql -U postgres -d lab_forms -t -A \
  -c "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor_ref, action, target_ref, decision, detail_count FROM form_audit_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" \
  > "$TMP_DIR/actual_audit.json"

python3 - "$TMP_DIR/actual_audit.json" "$TMP_DIR/expected_audit.json" <<'PY'
import json, pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").strip() or "[]"
try:
    rows = json.loads(raw)
except ValueError:
    sys.exit("FAIL: could not parse audit rows")
exp = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
expected = [tuple(r) for r in exp["rows"]]
actual = [(r["actor_ref"], r["action"], r["target_ref"], r["decision"], r["detail_count"]) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in ["山田 太郎", "佐藤 花子", "090-0000-", "東京都サンプル", "tok_", "invalid_token", "Basic"] + exp["markers"]:
    if secret in raw:
        sys.exit(f"FAIL: sensitive value '{secret}' leaked into form_audit_logs")
print(f"PASS [4a]: all {len(actual)} audited requests matched 1-to-1 with no PII or tokens.")
PY

docker compose exec -T app python3 - <<'PY'
import os, sys, psycopg

denied = [
    ("audit_update", "UPDATE form_audit_logs SET decision = 'allowed'"),
    ("audit_delete", "DELETE FROM form_audit_logs"),
    ("audit_select", "SELECT * FROM form_audit_logs LIMIT 1"),
    ("audit_truncate", "TRUNCATE form_audit_logs"),
    ("responses_delete", "DELETE FROM form_responses"),
    ("responses_update", "UPDATE form_responses SET answers = '{}'::jsonb"),
    ("forms_owner_update", "UPDATE forms SET owner_staff_id = 3"),
    ("forms_delete", "DELETE FROM forms WHERE form_code = 'lab-survey-2026'"),
    ("staff_update", "UPDATE staff_users SET dept_code = 'x'"),
    ("create_table", "CREATE TABLE public.lab_probe (x int)"),
]
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    if conn.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()[0] is not False:
        sys.exit("FAIL: app DB role is superuser")
    conn.rollback()
    # 正の対照：記録の追加はできる（巻き戻す）
    conn.execute("INSERT INTO form_audit_logs (actor_ref, action, target_ref, decision) VALUES ('probe', 'probe', 'probe', 'probe')")
    conn.rollback()
    for label, sql in denied:
        try:
            conn.execute(sql)
            conn.rollback()
            sys.exit(f"FAIL: {label} unexpectedly succeeded for the app DB role")
        except psycopg.Error as exc:
            conn.rollback()
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
print(f"PASS [4b]: app DB role is non-superuser, can INSERT audit rows, and {len(denied)} read/alter operations are denied with 42501.")
PY

echo "=== [5] Container hardening and host bindings (supplementary) ==="
app_cid="$(docker compose ps -q app)"
db_cid="$(docker compose ps -q db)"
if [[ -z "$app_cid" || -z "$db_cid" ]]; then
  echo "FAIL: app or db container not found in this compose project" >&2
  exit 1
fi
python3 - "$app_cid" "$db_cid" "$PORT" <<'PY'
import json, subprocess, sys

app_cid, db_cid, port = sys.argv[1:4]
def inspect(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", cid], text=True))[0]

a, d = inspect(app_cid), inspect(db_cid)
ap = a["NetworkSettings"]["Ports"] or {}
if [k for k, v in ap.items() if v and k != "8000/tcp"]:
    sys.exit(f"FAIL: unexpected app port bindings {ap}")
b = ap.get("8000/tcp") or []
if len(b) != 1 or b[0].get("HostIp") != "127.0.0.1" or b[0].get("HostPort") != port:
    sys.exit(f"FAIL: app must bind only 127.0.0.1:{port}, got {b}")
if any(v for v in (d["NetworkSettings"]["Ports"] or {}).values()):
    sys.exit("FAIL: db has published host ports")
hc = a["HostConfig"]
if hc.get("ReadonlyRootfs") is not True or "ALL" not in (hc.get("CapDrop") or []) \
        or not any(s.startswith("no-new-privileges") for s in (hc.get("SecurityOpt") or [])):
    sys.exit(f"FAIL: app hardening missing (ReadonlyRootfs={hc.get('ReadonlyRootfs')}, CapDrop={hc.get('CapDrop')}, SecurityOpt={hc.get('SecurityOpt')})")
PY
pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: app PID 1 runs as root (uid=${pid1_uid})" >&2
  exit 1
fi
echo "PASS [5]: app binds only 127.0.0.1:${PORT}, db is not published, read-only rootfs + cap_drop ALL + no-new-privileges, PID 1 uid=${pid1_uid}."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
