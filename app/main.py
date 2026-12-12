"""
教材用の模擬フォームアプリ（架空データのみ）。

公開フォームへの回答受付・回答後の「結果の概要」表示・担当者向けの管理 API を最小構成で持つ。
実在のフォームサービスの実装・画面を再現したものではない。
"""
import html
import json
import os
import re
import secrets
from typing import List, Optional
from urllib.parse import parse_qs

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE_ID = "jusnity-form-portal-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)

FIELD_KEY_RE = re.compile(r"^[a-z][a-z0-9_]{0,31}$")
TARGET_SAFE_RE = re.compile(r"[^A-Za-z0-9_-]")


def db():
    return psycopg.connect(DATABASE_URL, autocommit=True, row_factory=dict_row)


@app.middleware("http")
async def no_store(request: Request, call_next):
    resp = await call_next(request)
    resp.headers["Cache-Control"] = "no-store"
    resp.headers["X-Content-Type-Options"] = "nosniff"
    return resp


def esc(v) -> str:
    return html.escape("" if v is None else str(v), quote=True)


def page(title: str, body: str, status: int = 200) -> HTMLResponse:
    doc = (
        "<!doctype html><html lang=\"ja\"><head><meta charset=\"utf-8\">"
        f"<title>{esc(title)}</title></head><body>"
        "<p><small>教材用の模擬フォーム（架空データ）</small></p>"
        f"{body}</body></html>"
    )
    return HTMLResponse(doc, status_code=status)


def not_found_page() -> HTMLResponse:
    return page("見つかりません", "<h1>ページが見つかりません</h1>", status=404)


def audit(conn, actor_ref: str, action: str, target: str, decision: str, count: int = 0) -> None:
    """閲覧・公開・設定変更を記録する。回答の中身やトークンは書かない（フォームコードは安全な文字だけに丸める）。"""
    target_ref = TARGET_SAFE_RE.sub("?", target)[:64]
    conn.execute(
        "INSERT INTO form_audit_logs (actor_ref, action, target_ref, decision, detail_count) VALUES (%s, %s, %s, %s, %s)",
        (actor_ref, action, target_ref, decision, count),
    )


def actor_of(staff: Optional[dict]) -> str:
    return f"staff:{staff['staff_id']}" if staff else "anonymous"


def publish_violations(show_summary: bool, fields: list) -> List[str]:
    """公開前・設定変更時の確認。個人情報の項目があるフォームでは結果の概要を回答者へ見せない。"""
    violations = []
    if show_summary and any(f["is_personal"] for f in fields):
        violations.append("summary_visible_with_personal_fields")
    return violations


def load_form(conn, code: str):
    form = conn.execute("SELECT * FROM forms WHERE form_code = %s", (code,)).fetchone()
    if not form:
        return None, []
    fields = conn.execute(
        "SELECT field_key, label, is_personal FROM form_fields WHERE form_id = %s ORDER BY sort_order",
        (form["form_id"],),
    ).fetchall()
    return form, fields


# ---------------------------------------------------------------- 公開側（回答者）

@app.get("/ready")
def ready():
    with db() as conn:
        n = conn.execute(
            "SELECT count(*) AS n FROM forms WHERE form_code IN ('lab-training-2026', 'lab-survey-2026')"
        ).fetchone()["n"]
    return {"service": SERVICE_ID, "variant": VARIANT, "seed_forms": n}


@app.get("/", response_class=HTMLResponse)
def index():
    with db() as conn:
        rows = conn.execute(
            "SELECT form_code, title FROM forms WHERE is_published ORDER BY form_id"
        ).fetchall()
    items = "".join(f'<li><a href="/f/{esc(r["form_code"])}">{esc(r["title"])}</a></li>' for r in rows)
    return page("公開中のフォーム", f"<h1>公開中のフォーム</h1><ul>{items}</ul>")


@app.get("/f/{code}", response_class=HTMLResponse)
def show_form(code: str):
    with db() as conn:
        form, fields = load_form(conn, code)
    if not form or not form["is_published"]:
        return not_found_page()
    inputs = "".join(
        f'<p><label>{esc(f["label"])} <input name="{esc(f["field_key"])}"></label></p>' for f in fields
    )
    return page(
        form["title"],
        f'<h1>{esc(form["title"])}</h1><form method="post" action="/f/{esc(code)}">{inputs}'
        '<button type="submit">送信</button></form>',
    )


@app.post("/f/{code}", response_class=HTMLResponse)
async def submit_form(code: str, request: Request):
    raw = (await request.body())[:16384].decode("utf-8", "replace")
    posted = parse_qs(raw, keep_blank_values=True)
    with db() as conn:
        form, fields = load_form(conn, code)
        if not form or not form["is_published"]:
            return not_found_page()
        answers = {f["field_key"]: (posted.get(f["field_key"]) or [""])[0][:200] for f in fields}
        conn.execute(
            "INSERT INTO form_responses (form_id, answers) VALUES (%s, %s::jsonb)",
            (form["form_id"], json.dumps(answers, ensure_ascii=False)),
        )
    body = f'<h1>{esc(form["title"])}</h1><p id="ack">回答を記録しました。</p>'
    if form["show_summary"] and not publish_violations(True, fields):
        # 概要へのリンクは、概要を実際に見せてよいフォーム（個人情報の項目なし）だけに出す。
        # 個人情報の項目があるフォームでは、設定値にかかわらずリンクも出さない（概要の画面と同じ判定）
        body += f'<p><a id="summary-link" href="/f/{esc(code)}/summary">前の回答を表示</a></p>'
    return page(form["title"], body)


@app.get("/f/{code}/summary", response_class=HTMLResponse)
def summary(code: str):
    with db() as conn:
        form, fields = load_form(conn, code)
        if not form or not form["is_published"] or not form["show_summary"] or publish_violations(True, fields):
            audit(conn, "anonymous", "summary_view", code, "denied")
            return not_found_page()
        rows = conn.execute(
            "SELECT answers FROM form_responses WHERE form_id = %s ORDER BY response_id", (form["form_id"],)
        ).fetchall()
        audit(conn, "anonymous", "summary_view", code, "allowed", len(rows))
    head = "".join(f"<th>{esc(f['label'])}</th>" for f in fields)
    trs = "".join(
        "<tr>" + "".join(f"<td>{esc(r['answers'].get(f['field_key'], ''))}</td>" for f in fields) + "</tr>"
        for r in rows
    )
    return page(
        f"{form['title']} 結果の概要",
        f'<h1>{esc(form["title"])} 結果の概要</h1><p>回答数：<span id="count">{len(rows)}</span></p>'
        f'<table id="summary"><tr>{head}</tr>{trs}</table>',
    )


# ---------------------------------------------------------------- 管理側（担当者）

class FieldIn(BaseModel):
    key: str = Field(min_length=1, max_length=32)
    label: str = Field(min_length=1, max_length=64)
    personal: bool = False


class FormIn(BaseModel):
    title: str = Field(min_length=1, max_length=100)
    show_summary: bool = False
    fields: List[FieldIn] = Field(min_length=1, max_length=20)


class SettingsIn(BaseModel):
    show_summary: bool


def err(status: int, detail: str) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status)


def current_staff(conn, request: Request) -> Optional[dict]:
    auth = request.headers.get("authorization", "")
    if not auth.lower().startswith("bearer "):
        return None
    token = auth[7:].strip()
    if not token:
        return None
    return conn.execute(
        "SELECT staff_id, display_name, dept_code FROM staff_users WHERE api_token = %s", (token,)
    ).fetchone()


def can_manage(conn, staff: dict, form: dict) -> bool:
    if form["owner_staff_id"] == staff["staff_id"]:
        return True
    row = conn.execute(
        "SELECT 1 FROM form_editors WHERE form_id = %s AND staff_id = %s", (form["form_id"], staff["staff_id"])
    ).fetchone()
    return row is not None


def form_view(form: dict, fields: list) -> dict:
    return {
        "form_code": form["form_code"],
        "title": form["title"],
        "show_summary": form["show_summary"],
        "is_published": form["is_published"],
        "fields": [{"key": f["field_key"], "label": f["label"], "personal": f["is_personal"]} for f in fields],
    }


def managed_form(conn, request: Request, code: str, action: Optional[str] = None):
    """担当者の認証と、フォームの所有者・共同編集者であることを確かめる（action を渡すと拒否も記録する）。"""
    staff = current_staff(conn, request)
    if not staff:
        if action:
            audit(conn, "anonymous", action, code, "denied_unauthenticated")
        return None, None, None, err(401, "authentication_required")
    form, fields = load_form(conn, code)
    if not form or not can_manage(conn, staff, form):
        if action:
            audit(conn, actor_of(staff), action, code, "denied_forbidden")
        return staff, None, None, err(403, "forbidden")
    return staff, form, fields, None


@app.post("/api/admin/forms")
def create_form(body: FormIn, request: Request):
    with db() as conn:
        staff = current_staff(conn, request)
        if not staff:
            return err(401, "authentication_required")
        keys = [f.key for f in body.fields]
        if len(set(keys)) != len(keys) or not all(FIELD_KEY_RE.match(k) for k in keys):
            return err(422, "invalid_fields")
        code = "lab-f-" + secrets.token_hex(4)
        form = conn.execute(
            "INSERT INTO forms (form_code, title, owner_staff_id, show_summary, is_published) "
            "VALUES (%s, %s, %s, %s, FALSE) RETURNING *",
            (code, body.title, staff["staff_id"], body.show_summary),
        ).fetchone()
        for i, f in enumerate(body.fields, start=1):
            conn.execute(
                "INSERT INTO form_fields (form_id, field_key, label, is_personal, sort_order) VALUES (%s, %s, %s, %s, %s)",
                (form["form_id"], f.key, f.label, f.personal, i),
            )
        _, fields = load_form(conn, code)
    return JSONResponse(form_view(form, fields), status_code=201)


@app.get("/api/admin/forms/{code}")
def get_form(code: str, request: Request):
    with db() as conn:
        _, form, fields, e = managed_form(conn, request, code)
        if e:
            return e
    return form_view(form, fields)


@app.post("/api/admin/forms/{code}/publish")
def publish_form(code: str, request: Request):
    with db() as conn:
        staff, form, fields, e = managed_form(conn, request, code, action="form_publish")
        if e:
            return e
        # 公開前の確認：個人情報の項目があるフォームで結果の概要が有効なら公開を止める
        violations = publish_violations(form["show_summary"], fields)
        if violations:
            audit(conn, actor_of(staff), "form_publish", code, "blocked")
            return JSONResponse({"detail": "publish_blocked", "violations": violations}, status_code=422)
        form = conn.execute(
            "UPDATE forms SET is_published = TRUE WHERE form_id = %s RETURNING *", (form["form_id"],)
        ).fetchone()
        audit(conn, actor_of(staff), "form_publish", code, "allowed")
    return form_view(form, fields)


@app.patch("/api/admin/forms/{code}/settings")
def update_settings(code: str, body: SettingsIn, request: Request):
    with db() as conn:
        staff, form, fields, e = managed_form(conn, request, code, action="settings_change")
        if e:
            return e
        # 設定変更時も公開前と同じ確認をする（公開後に結果の概要を有効にする抜け道をふさぐ）
        violations = publish_violations(body.show_summary, fields)
        if violations:
            audit(conn, actor_of(staff), "settings_change", code, "blocked")
            return JSONResponse({"detail": "settings_blocked", "violations": violations}, status_code=422)
        form = conn.execute(
            "UPDATE forms SET show_summary = %s WHERE form_id = %s RETURNING *", (body.show_summary, form["form_id"])
        ).fetchone()
        audit(conn, actor_of(staff), "settings_change", code, "allowed")
    return form_view(form, fields)


@app.get("/api/admin/forms/{code}/responses")
def list_responses(code: str, request: Request):
    with db() as conn:
        # 結果の閲覧は、そのフォームの所有者・共同編集者の担当者だけに限る（存在しないフォームも同じ 403）
        staff, form, _, e = managed_form(conn, request, code, action="results_read")
        if e:
            return e
        rows = conn.execute(
            "SELECT response_id, answers, submitted_at FROM form_responses WHERE form_id = %s ORDER BY response_id",
            (form["form_id"],),
        ).fetchall()
        audit(conn, actor_of(staff), "results_read", code, "allowed", len(rows))
    return {
        "form_code": code,
        "count": len(rows),
        "responses": [
            {"response_id": r["response_id"], "answers": r["answers"], "submitted_at": r["submitted_at"].isoformat()}
            for r in rows
        ],
    }
