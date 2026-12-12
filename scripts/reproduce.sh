#!/usr/bin/env bash
# main ブランチ（脆弱性のある構成）で、4つの層の不備が再現できることを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21120}"
BASE_URL="http://127.0.0.1:${PORT}"
export BASE_URL

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-portal-lab" and d.get("seed_forms")==2 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-portal-lab did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi
variant="$(printf '%s' "$resp" | python3 -c 'import sys,json; print(json.load(sys.stdin).get("variant",""))' 2>/dev/null || true)"
if [[ "$variant" != "vulnerable-main" ]]; then
  # 自分で直した main や solution に当てたときは、下の検査が失敗するのが正しい結果。
  # 別ブランチのコンテナが残っていないかだけ注意を促し、判定は実際の振る舞いで行う。
  echo "WARN: the running app reports variant='${variant}', not 'vulnerable-main'. If you did not intend to test a fixed build, run 'docker compose down -v' on the other branch and start main again." >&2
fi

pre_logs="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT count(*) FROM form_audit_logs;")"
if ! [[ "$pre_logs" =~ ^[0-9]+$ ]]; then
  echo "ERROR: could not read form_audit_logs count (got '${pre_logs}')" >&2
  exit 1
fi

python3 - <<'PY'
import json, os, secrets, sys, urllib.error, urllib.parse, urllib.request

BASE = os.environ["BASE_URL"]


def call(method, path, token=None, json_body=None, form=None):
    headers, data = {}, None
    if json_body is not None:
        data = json.dumps(json_body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if form is not None:
        data = urllib.parse.urlencode(form).encode("utf-8")
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    if token:
        headers["Authorization"] = "Bearer " + token
    req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def fail(msg):
    print("FAIL: " + msg, file=sys.stderr)
    sys.exit(1)


marker = "検証 太郎 " + secrets.token_hex(3)

print("=== [1] Setting layer: a respondent can read every other applicant's answers via the result summary ===")
st, body = call("POST", "/f/lab-training-2026",
                form={"full_name": marker, "phone": "090-0000-0099", "city": "東京都サンプル区",
                      "organization": "サンプル検証会", "session": "第1回"})
if st != 200 or 'id="summary-link"' not in body:
    fail(f"expected thank-you page with summary link, got {st}")
st, body = call("GET", "/f/lab-training-2026/summary")
for v in ("山田 太郎", "090-0000-0011", "佐藤 花子", "サンプル第二町内会", marker):
    if v not in body:
        fail(f"expected summary to expose '{v}' (status={st})")
if st != 200:
    fail(f"expected summary 200, got {st}")
print("REPRODUCED [1]: after submitting, an anonymous respondent read all applicants' name/phone/city/organization.")

print("=== [2] Publish-check layer: a form with personal fields and summary ON is published without any check ===")
st, body = call("POST", "/api/admin/forms", token="tok_staff_owner",
                json_body={"title": "検証用 申込フォーム（架空）", "show_summary": True,
                           "fields": [{"key": "full_name", "label": "氏名", "personal": True},
                                      {"key": "phone", "label": "電話番号", "personal": True}]})
if st != 201:
    fail(f"form create expected 201, got {st}: {body[:200]}")
code_a = json.loads(body)["form_code"]
st, body = call("POST", f"/api/admin/forms/{code_a}/publish", token="tok_staff_owner")
if st != 200 or json.loads(body).get("is_published") is not True:
    fail(f"expected unchecked publish to succeed, got {st}: {body[:200]}")
call("POST", f"/f/{code_a}", form={"full_name": marker + "-A", "phone": "090-0000-0098"})
st, body = call("GET", f"/f/{code_a}/summary")
if st != 200 or (marker + "-A") not in body:
    fail(f"expected summary of newly published form to expose answers, got {st}")

st, body = call("POST", "/api/admin/forms", token="tok_staff_owner",
                json_body={"title": "検証用 申込フォーム2（架空）", "show_summary": False,
                           "fields": [{"key": "full_name", "label": "氏名", "personal": True}]})
code_b = json.loads(body)["form_code"]
call("POST", f"/api/admin/forms/{code_b}/publish", token="tok_staff_owner")
st, body = call("PATCH", f"/api/admin/forms/{code_b}/settings", token="tok_staff_owner",
                json_body={"show_summary": True})
if st != 200 or json.loads(body).get("show_summary") is not True:
    fail(f"expected unchecked settings change on a published personal form, got {st}")
st, _ = call("GET", f"/f/{code_b}/summary")
if st != 200:
    fail(f"expected summary of form B to become public after settings change, got {st}")
print(f"REPRODUCED [2]: {code_a} published with summary ON, and {code_b} switched summary ON after publishing, both unchecked.")

print("=== [3] Results authorization layer: the staff results API returns all answers without authorization ===")
st, body = call("GET", "/api/admin/forms/lab-training-2026/responses")
if st != 200 or "090-0000-0013" not in body:
    fail(f"expected anonymous results read to succeed, got {st}")
st, body = call("GET", "/api/admin/forms/lab-training-2026/responses", token="tok_staff_other")
if st != 200 or "鈴木 一郎" not in body:
    fail(f"expected other-department staff results read to succeed, got {st}")
print(f"REPRODUCED [3]: anonymous and other-department requests read {json.loads(body)['count']} responses.")
PY

echo "=== [4] Audit layer: no access/setting records, and the app DB role can erase the audit table ==="
post_logs="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT count(*) FROM form_audit_logs;")"
if [[ "$post_logs" != "$pre_logs" ]]; then
  echo "FAIL: expected no new audit rows on vulnerable main (pre=${pre_logs}, post=${post_logs})" >&2
  exit 1
fi
tamper="$(docker compose exec -T app python3 -c '
import os, psycopg
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    conn.execute("DELETE FROM form_audit_logs")
    conn.rollback()
    conn.execute("TRUNCATE form_audit_logs")
    conn.rollback()
print("TAMPER_OK")
')"
if [[ "$tamper" != "TAMPER_OK" ]]; then
  echo "FAIL: expected app DB role to be able to DELETE/TRUNCATE audit rows on vulnerable main (got '${tamper}')" >&2
  exit 1
fi
echo "REPRODUCED [4]: new audit rows = 0 and the app DB role can DELETE and TRUNCATE form_audit_logs (rolled back)."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
