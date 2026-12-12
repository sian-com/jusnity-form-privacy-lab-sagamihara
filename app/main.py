"""教材用の架空の申込フォームアプリ（脆弱性のある構成：main ブランチ）。

実在のフォームサービスの実装を写したものではありません。公表された構造
（回答者に「それまでの回答」を見せる設定が有効で、送信後の画面から全員の入力内容が見えた）
を、教材として小さく作り直したものです。
"""
import hashlib
import html
import json
import os
import re
import secrets
from typing import Optional
from urllib.parse import parse_qs

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-form-privacy-lab"
VARIANT = "vulnerable-main"
CODE_RE = re.compile(r"^[a-z0-9-]{1,40}$")

app = FastAPI(title="Demo Application Form Lab")

# (列名, 表示名, 必須か)
FIELDS = [
    ("child_name", "児童氏名", True),
    ("school_name", "学校名", False),
    ("grade", "学年", False),
    ("guardian_name", "保護者氏名", True),
    ("address", "住所", False),
    ("email", "メールアドレス", True),
    ("phone", "電話番号", True),
    ("food_allergy", "食物アレルギーの有無", False),
    ("child_notes", "その他（お子さまについて）", False),
]
FIELD_NAMES = [f[0] for f in FIELDS]


def get_conn():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def page(title: str, body_html: str, status: int = 200) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><html lang='ja'><head><meta charset='utf-8'>"
        f"<title>{html.escape(title)}</title></head><body>{body_html}</body></html>",
        status_code=status,
    )


def check_code(code: str) -> None:
    if not CODE_RE.fullmatch(code):
        raise HTTPException(status_code=404, detail="not_found")


def get_form(conn, code: str) -> Optional[dict]:
    with conn.cursor() as cur:
        cur.execute("SELECT * FROM lab_forms WHERE form_code = %s", (code,))
        return cur.fetchone()


def find_organizer(conn, authorization: Optional[str]) -> Optional[dict]:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization.removeprefix("Bearer ").strip()
    if not token or len(token) > 128:
        return None
    with conn.cursor() as cur:
        cur.execute(
            "SELECT organizer_id, org_id, display_name FROM lab_organizers WHERE api_token_sha256 = %s",
            (sha256_hex(token),),
        )
        return cur.fetchone()


def find_respondent(conn, receipt: Optional[str]) -> Optional[dict]:
    if not receipt:
        return None
    receipt = receipt.strip()
    if not receipt or len(receipt) > 128:
        return None
    with conn.cursor() as cur:
        cur.execute(
            "SELECT response_id, form_code FROM lab_responses WHERE receipt_token_sha256 = %s",
            (sha256_hex(receipt),),
        )
        return cur.fetchone()


def fetch_responses(conn, code: str) -> list[dict]:
    with conn.cursor() as cur:
        cur.execute(
            f"SELECT response_id, {', '.join(FIELD_NAMES)}, submitted_at::text AS submitted_at "
            "FROM lab_responses WHERE form_code = %s ORDER BY response_id",
            (code,),
        )
        return cur.fetchall()


def form_view(form: dict) -> dict:
    return {
        "form_code": form["form_code"],
        "title": form["title"],
        "status": form["status"],
        "collects_personal_data": form["collects_personal_data"],
        "share_summary_with_respondents": form["share_summary_with_respondents"],
    }


async def read_json(request: Request) -> dict:
    raw = await request.body()
    if len(raw) > 4096:
        raise HTTPException(status_code=413, detail="payload_too_large")
    try:
        data = json.loads(raw or b"{}")
    except ValueError:
        raise HTTPException(status_code=400, detail="invalid_json")
    if not isinstance(data, dict):
        raise HTTPException(status_code=400, detail="invalid_json")
    return data


async def read_submission(request: Request) -> dict:
    raw = await request.body()
    if len(raw) > 16384:
        raise HTTPException(status_code=413, detail="payload_too_large")
    if request.headers.get("content-type", "").startswith("application/json"):
        try:
            data = json.loads(raw or b"{}")
        except ValueError:
            raise HTTPException(status_code=400, detail="invalid_json")
        if not isinstance(data, dict):
            raise HTTPException(status_code=400, detail="invalid_json")
    else:
        parsed = parse_qs(raw.decode("utf-8", "replace"), keep_blank_values=True)
        data = {k: v[0] for k, v in parsed.items()}
    out = {}
    for key, _label, required in FIELDS:
        val = data.get(key, "")
        if not isinstance(val, str):
            raise HTTPException(status_code=422, detail=f"invalid_field:{key}")
        val = val.strip()
        if required and not val:
            raise HTTPException(status_code=422, detail=f"missing_field:{key}")
        if len(val) > 200:
            raise HTTPException(status_code=422, detail=f"too_long:{key}")
        out[key] = val
    return out


def require_organizer_form(conn, code: str, authorization: Optional[str]) -> tuple[dict, dict]:
    org = find_organizer(conn, authorization)
    if not org:
        raise HTTPException(status_code=401, detail="authentication_required")
    form = get_form(conn, code)
    if not form:
        raise HTTPException(status_code=404, detail="not_found")
    if form["org_id"] != org["org_id"]:
        raise HTTPException(status_code=403, detail="forbidden")
    return org, form


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS cnt FROM lab_forms")
        cnt = cur.fetchone()["cnt"]
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT, "forms": cnt}


# ---------- 回答者側の画面 ----------

@app.get("/f/{code}", response_class=HTMLResponse)
def form_page(code: str):
    check_code(code)
    with get_conn() as conn:
        form = get_form(conn, code)
    if not form or form["status"] != "published":
        return page("見つかりません", "<p>フォームが見つかりません。</p>", 404)
    inputs = "".join(
        f"<p><label>{html.escape(label)}{'（必須）' if req else ''}<br>"
        f"<input name='{name}'{' required' if req else ''}></label></p>"
        for name, label, req in FIELDS
    )
    return page(
        form["title"],
        f"<h1>{html.escape(form['title'])}</h1>"
        f"<form method='post' action='/f/{code}/submit'>{inputs}<button>送信</button></form>",
    )


@app.post("/f/{code}/submit", response_class=HTMLResponse)
async def submit(code: str, request: Request):
    check_code(code)
    values = await read_submission(request)
    receipt = "rcpt_" + secrets.token_urlsafe(18)
    with get_conn() as conn:
        form = get_form(conn, code)
        if not form or form["status"] != "published":
            return page("見つかりません", "<p>フォームが見つかりません。</p>", 404)
        with conn.cursor() as cur:
            cur.execute(
                f"INSERT INTO lab_responses (form_code, receipt_token_sha256, {', '.join(FIELD_NAMES)}) "
                f"VALUES (%s, %s, {', '.join(['%s'] * len(FIELD_NAMES))})",
                (code, sha256_hex(receipt), *[values[n] for n in FIELD_NAMES]),
            )
        conn.commit()
    link = ""
    if form["share_summary_with_respondents"]:
        # 設定がオンだと、送信完了の画面に「それまでの回答」へのリンクが出る
        link = f"<p><a id='summary-link' href='/f/{code}/summary'>前の回答を表示</a></p>"
    return page(
        "送信しました",
        "<h1>回答を記録しました</h1>"
        "<p>自分の回答を確かめるときに使う受付番号："
        f"<code id='receipt-token'>{html.escape(receipt)}</code></p>"
        f"{link}",
    )


@app.get("/f/{code}/summary", response_class=HTMLResponse)
def summary_page(code: str):
    check_code(code)
    with get_conn() as conn:
        form = get_form(conn, code)
        if not form or form["status"] != "published" or not form["share_summary_with_respondents"]:
            return page("見つかりません", "<p>表示できる結果はありません。</p>", 404)
        # 回答者かどうか・作成者かどうかを確かめず、それまでの全員の回答をそのまま描画する
        rows = fetch_responses(conn, code)
    head = "".join(f"<th>{html.escape(label)}</th>" for _n, label, _r in FIELDS)
    body = "".join(
        "<tr>" + "".join(f"<td>{html.escape(str(r[n]))}</td>" for n in FIELD_NAMES) + "</tr>"
        for r in rows
    )
    return page(
        "これまでの回答",
        f"<h1>これまでの回答（{len(rows)}件）</h1><table><tr>{head}</tr>{body}</table>",
    )


# ---------- 回答データの API ----------

@app.get("/api/forms/{code}/responses")
def api_responses(
    code: str,
    authorization: Optional[str] = Header(default=None),
    x_receipt_token: Optional[str] = Header(default=None),
):
    check_code(code)
    with get_conn() as conn:
        form = get_form(conn, code)
        if not form:
            raise HTTPException(status_code=404, detail="not_found")
        organizer = find_organizer(conn, authorization)
        respondent = find_respondent(conn, x_receipt_token)
        if not organizer and not respondent:
            raise HTTPException(status_code=401, detail="authentication_required")
        # 作成者（主催側）と回答者を区別せず、どのフォームの回答者・担当者にも全回答を返す
        rows = fetch_responses(conn, code)
    return {"form_code": code, "count": len(rows), "responses": rows}


@app.get("/api/my-response")
def my_response(x_receipt_token: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        respondent = find_respondent(conn, x_receipt_token)
        if not respondent:
            raise HTTPException(status_code=401, detail="authentication_required")
        with conn.cursor() as cur:
            cur.execute(
                f"SELECT response_id, form_code, {', '.join(FIELD_NAMES)}, submitted_at::text AS submitted_at "
                "FROM lab_responses WHERE response_id = %s",
                (respondent["response_id"],),
            )
            row = cur.fetchone()
    return {"response": row}


# ---------- 主催側（作成者・確認者）の API ----------

@app.get("/api/admin/forms")
def admin_list_forms(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        org = find_organizer(conn, authorization)
        if not org:
            raise HTTPException(status_code=401, detail="authentication_required")
        with conn.cursor() as cur:
            cur.execute("SELECT * FROM lab_forms WHERE org_id = %s ORDER BY form_code", (org["org_id"],))
            forms = [form_view(f) for f in cur.fetchall()]
    return {"forms": forms}


@app.post("/api/admin/forms")
async def admin_create_form(request: Request, authorization: Optional[str] = Header(default=None)):
    data = await read_json(request)
    title = data.get("title")
    collects = data.get("collects_personal_data", True)
    share = data.get("share_summary_with_respondents", False)
    if not isinstance(title, str) or not (1 <= len(title.strip()) <= 100):
        raise HTTPException(status_code=422, detail="invalid_field:title")
    if not isinstance(collects, bool) or not isinstance(share, bool):
        raise HTTPException(status_code=422, detail="invalid_field:flags")
    code = "form-" + secrets.token_hex(4)
    with get_conn() as conn:
        org = find_organizer(conn, authorization)
        if not org:
            raise HTTPException(status_code=401, detail="authentication_required")
        with conn.cursor() as cur:
            cur.execute(
                "INSERT INTO lab_forms (form_code, org_id, owner_organizer_id, title, status, "
                "collects_personal_data, share_summary_with_respondents) VALUES (%s, %s, %s, %s, 'draft', %s, %s)",
                (code, org["org_id"], org["organizer_id"], title.strip(), collects, share),
            )
        conn.commit()
        form = get_form(conn, code)
    return JSONResponse(status_code=201, content=form_view(form))


@app.patch("/api/admin/forms/{code}/settings")
async def admin_update_settings(code: str, request: Request, authorization: Optional[str] = Header(default=None)):
    check_code(code)
    data = await read_json(request)
    share = data.get("share_summary_with_respondents")
    if not isinstance(share, bool):
        raise HTTPException(status_code=422, detail="invalid_field:share_summary_with_respondents")
    with get_conn() as conn:
        _org, _form = require_organizer_form(conn, code, authorization)
        # 公開中かどうか、個人情報を集めるフォームかどうかを問わず、そのまま切り替わる
        with conn.cursor() as cur:
            cur.execute(
                "UPDATE lab_forms SET share_summary_with_respondents = %s WHERE form_code = %s",
                (share, code),
            )
        conn.commit()
        form = get_form(conn, code)
    return form_view(form)


@app.post("/api/admin/forms/{code}/publish")
def admin_publish(code: str, authorization: Optional[str] = Header(default=None)):
    check_code(code)
    with get_conn() as conn:
        org, _form = require_organizer_form(conn, code, authorization)
        # 公開前の確認（設定の点検・回答者目線の確認・2人目の確認）が無く、作成者1人で公開できる
        with conn.cursor() as cur:
            cur.execute(
                "UPDATE lab_forms SET status = 'published', published_at = NOW(), published_by = %s WHERE form_code = %s",
                (org["organizer_id"], code),
            )
        conn.commit()
        form = get_form(conn, code)
    return form_view(form)
