"""教材用の架空の申込フォームアプリ（多層修正済み：solution ブランチ）。

実在のフォームサービスの実装を写したものではありません。
1 設定：個人情報を集めるフォームでは、回答者へ他の回答を見せない
2 権限：全回答は同じ団体の主催者だけ。回答者は自分の回答だけ
3 運用：公開前の点検（共有設定・回答者目線）と、作成者以外の担当者の承認
4 記録：閲覧と操作の許可・拒否を、個人情報やトークンを含めずに記録する
"""
import hashlib
import html
import json
import os
import re
import secrets
from typing import Optional
from urllib.parse import parse_qs

import logging

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-form-privacy-lab"
VARIANT = "hardened-solution"
CODE_RE = re.compile(r"^[a-z0-9-]{1,40}$")

logger = logging.getLogger("lab_form_app")
app = FastAPI(title="Demo Application Form Lab", docs_url=None, redoc_url=None, openapi_url=None)


@app.middleware("http")
async def no_store_headers(request: Request, call_next):
    response = await call_next(request)
    # 回答や受付番号を含みうる応答を、ブラウザや中継のキャッシュに残さない
    response.headers["Cache-Control"] = "no-store"
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["Referrer-Policy"] = "no-referrer"
    return response


@app.exception_handler(psycopg.Error)
async def handle_db_error(_request: Request, exc: psycopg.Error):
    logger.error("database error: sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
    return JSONResponse(status_code=500, content={"detail": "internal_server_error"})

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


def audit(conn, actor_kind: str, actor_ref: Optional[str], endpoint_kind: str,
          form_code: Optional[str], decision: str, returned_count: int) -> None:
    """記録層：主体の種類と内部ID・対象・判定・件数だけを残す（氏名・連絡先・受付番号・トークンは入れない）。"""
    if form_code is not None and not CODE_RE.fullmatch(form_code):
        form_code = None
    with conn.cursor() as cur:
        cur.execute(
            "INSERT INTO access_audit_logs (actor_kind, actor_ref, endpoint_kind, form_code, decision, returned_count) "
            "VALUES (%s, %s, %s, %s, %s, %s)",
            (actor_kind, actor_ref, endpoint_kind, form_code, decision, returned_count),
        )
    conn.commit()


def resolve_actor(conn, authorization: Optional[str], receipt: Optional[str]):
    organizer = find_organizer(conn, authorization)
    if organizer:
        return "organizer", f"organizer:{organizer['organizer_id']}", organizer, None
    respondent = find_respondent(conn, receipt)
    if respondent:
        return "respondent", f"response:{respondent['response_id']}", None, respondent
    return "anonymous", None, None, None


def summary_allowed(form: dict) -> bool:
    """設定層：個人情報を集めるフォームでは、設定がオンでも回答者へ結果を見せない。"""
    return (
        form["status"] == "published"
        and bool(form["share_summary_with_respondents"])
        and not form["collects_personal_data"]
    )


def completion_body(form: dict, receipt: str) -> str:
    """送信完了の画面（回答者が見るもの）。"""
    link = ""
    if summary_allowed(form):
        link = f"<p><a id='summary-link' href='/f/{form['form_code']}/summary'>回答の集計を見る</a></p>"
    return (
        "<h1>回答を記録しました</h1>"
        "<p>自分の回答を確かめるときに使う受付番号："
        f"<code id='receipt-token'>{html.escape(receipt)}</code></p>"
        f"{link}"
    )


def render_summary(form: dict, rows: list[dict]) -> Optional[str]:
    """結果ページ（回答者・未ログインの人が見るもの）。見せないときは None（404 にする）。

    個人情報を集めないフォームでも、回答の中身ではなく学年ごとの件数だけを出す。
    """
    if not summary_allowed(form):
        return None
    counts: dict[str, int] = {}
    for r in rows:
        key = r.get("grade") or "未回答"
        counts[key] = counts.get(key, 0) + 1
    items = "".join(f"<li>{html.escape(k)}：{n}件</li>" for k, n in sorted(counts.items()))
    return f"<h1>回答の集計（{len(rows)}件）</h1><ul>{items}</ul>"


# 結果ページで件数の区分に使う欄（値そのものは他人の回答として扱わない）
AGGREGATED_FIELDS = {"grade"}


def respondent_view_findings(form: dict) -> list[str]:
    """運用層：未ログインの一般回答者の目線での確認（シークレットウィンドウでの確認に当たる）。

    公開したと仮定したフォームについて、回答者が見る完了画面と結果ページを、実際の応答と同じ
    描画の関数（completion_body・render_summary）で描く。先に回答した人の目印の値が1つでも出るか、
    個人情報を集めるフォームで結果ページへのリンクが出たら、公開を止める。
    """
    preview = dict(form, status="published")
    tag = secrets.token_hex(6)
    earlier = {n: f"preflight-{tag}-earlier-{n}" for n in FIELD_NAMES}
    viewer = {n: f"preflight-{tag}-viewer-{n}" for n in FIELD_NAMES}
    earlier["grade"] = viewer["grade"] = "1年"
    done = completion_body(preview, f"rcpt_preflight_{tag}")
    views = [done]
    summary = render_summary(preview, [earlier, viewer])
    if summary is not None:
        views.append(summary)
    exposed = [n for n in FIELD_NAMES if n not in AGGREGATED_FIELDS and any(earlier[n] in v for v in views)]
    linked = bool(form["collects_personal_data"]) and bool(re.search(r"href=['\"][^'\"]*/summary", done))
    return ["respondent_view_exposes_other_answers"] if (exposed or linked) else []


def preflight_findings(form: dict) -> list[str]:
    """運用層：公開前の点検。設定の点検と、未ログインの一般回答者の目線での画面の確認。"""
    findings = []
    if form["collects_personal_data"] and form["share_summary_with_respondents"]:
        findings.append("share_summary_with_respondents")
    findings.extend(respondent_view_findings(form))
    return findings


def organizer_form_or_deny(conn, code: str, authorization: Optional[str], endpoint_kind: str) -> tuple[dict, dict]:
    org = find_organizer(conn, authorization)
    if not org:
        audit(conn, "anonymous", None, endpoint_kind, code, "denied_unauthenticated", 0)
        raise HTTPException(status_code=401, detail="authentication_required")
    form = get_form(conn, code)
    if not form or form["org_id"] != org["org_id"]:
        audit(conn, "organizer", f"organizer:{org['organizer_id']}", endpoint_kind, code, "denied_forbidden", 0)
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
    return page("送信しました", completion_body(form, receipt))


@app.get("/f/{code}/summary", response_class=HTMLResponse)
def summary_page(
    code: str,
    authorization: Optional[str] = Header(default=None),
    x_receipt_token: Optional[str] = Header(default=None),
):
    check_code(code)
    with get_conn() as conn:
        kind, ref, _org, _resp = resolve_actor(conn, authorization, x_receipt_token)
        form = get_form(conn, code)
        if not form or form["status"] != "published":
            audit(conn, kind, ref, "form_summary", code, "denied_not_found", 0)
            return page("見つかりません", "<p>表示できる結果はありません。</p>", 404)
        if not summary_allowed(form):
            audit(conn, kind, ref, "form_summary", code, "denied_disabled", 0)
            return page("見つかりません", "<p>表示できる結果はありません。</p>", 404)
        with conn.cursor() as cur:
            cur.execute("SELECT grade FROM lab_responses WHERE form_code = %s", (code,))
            rows = cur.fetchall()
        body = render_summary(form, rows)
        audit(conn, kind, ref, "form_summary", code, "allowed", len(rows))
    return page("回答の集計", body)


# ---------- 回答データの API ----------

@app.get("/api/forms/{code}/responses")
def api_responses(
    code: str,
    authorization: Optional[str] = Header(default=None),
    x_receipt_token: Optional[str] = Header(default=None),
):
    check_code(code)
    with get_conn() as conn:
        kind, ref, organizer, respondent = resolve_actor(conn, authorization, x_receipt_token)
        if kind == "anonymous":
            audit(conn, kind, ref, "form_responses", code, "denied_unauthenticated", 0)
            raise HTTPException(status_code=401, detail="authentication_required")
        if respondent is not None:
            # 回答者は他人の回答を読めない（自分の回答は /api/my-response）
            audit(conn, kind, ref, "form_responses", code, "denied_forbidden", 0)
            raise HTTPException(status_code=403, detail="forbidden")
        form = get_form(conn, code)
        if not form or form["org_id"] != organizer["org_id"]:
            audit(conn, kind, ref, "form_responses", code, "denied_forbidden", 0)
            raise HTTPException(status_code=403, detail="forbidden")
        rows = fetch_responses(conn, code)
        audit(conn, kind, ref, "form_responses", code, "allowed", len(rows))
    return {"form_code": code, "count": len(rows), "responses": rows}


@app.get("/api/my-response")
def my_response(x_receipt_token: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        respondent = find_respondent(conn, x_receipt_token)
        if not respondent:
            audit(conn, "anonymous", None, "my_response", None, "denied_unauthenticated", 0)
            raise HTTPException(status_code=401, detail="authentication_required")
        with conn.cursor() as cur:
            cur.execute(
                f"SELECT response_id, form_code, {', '.join(FIELD_NAMES)}, submitted_at::text AS submitted_at "
                "FROM lab_responses WHERE response_id = %s",
                (respondent["response_id"],),
            )
            row = cur.fetchone()
        audit(conn, "respondent", f"response:{respondent['response_id']}", "my_response", row["form_code"], "allowed", 1)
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
        org, form = organizer_form_or_deny(conn, code, authorization, "form_settings")
        ref = f"organizer:{org['organizer_id']}"
        if share and form["collects_personal_data"] and form["status"] == "published":
            # 公開中の個人情報フォームでは、回答者への共有をオンにできない
            audit(conn, "organizer", ref, "form_settings", code, "denied_policy", 0)
            raise HTTPException(status_code=409, detail="share_not_allowed_for_personal_data")
        with conn.cursor() as cur:
            # 読んだあとに公開されても共有がオンにならないよう、条件を UPDATE の中でも確かめる
            cur.execute(
                "UPDATE lab_forms SET share_summary_with_respondents = %s WHERE form_code = %s "
                "AND NOT (%s AND collects_personal_data AND status = 'published')",
                (share, code, share),
            )
            changed = cur.rowcount
            # 設定を変えたら、それまでの承認は取り消す（確認し直す）
            if changed:
                cur.execute("DELETE FROM lab_form_approvals WHERE form_code = %s", (code,))
        conn.commit()
        if not changed:
            audit(conn, "organizer", ref, "form_settings", code, "denied_policy", 0)
            raise HTTPException(status_code=409, detail="share_not_allowed_for_personal_data")
        audit(conn, "organizer", ref, "form_settings", code, "allowed", 0)
        form = get_form(conn, code)
    return form_view(form)


@app.post("/api/admin/forms/{code}/approve")
def admin_approve(code: str, authorization: Optional[str] = Header(default=None)):
    check_code(code)
    with get_conn() as conn:
        org, form = organizer_form_or_deny(conn, code, authorization, "form_approve")
        ref = f"organizer:{org['organizer_id']}"
        if form["status"] != "draft":
            audit(conn, "organizer", ref, "form_approve", code, "denied_policy", 0)
            raise HTTPException(status_code=409, detail="not_draft")
        if org["organizer_id"] == form["owner_organizer_id"]:
            audit(conn, "organizer", ref, "form_approve", code, "denied_self_approval", 0)
            raise HTTPException(status_code=403, detail="self_approval_not_allowed")
        with conn.cursor() as cur:
            cur.execute(
                "INSERT INTO lab_form_approvals (form_code, approver_organizer_id) VALUES (%s, %s) "
                "ON CONFLICT (form_code, approver_organizer_id) DO NOTHING",
                (code, org["organizer_id"]),
            )
        conn.commit()
        audit(conn, "organizer", ref, "form_approve", code, "allowed", 0)
    return {"form_code": code, "approved_by": org["organizer_id"]}


@app.post("/api/admin/forms/{code}/publish")
def admin_publish(code: str, authorization: Optional[str] = Header(default=None)):
    check_code(code)
    with get_conn() as conn:
        org, form = organizer_form_or_deny(conn, code, authorization, "form_publish")
        ref = f"organizer:{org['organizer_id']}"
        if form["status"] != "draft":
            audit(conn, "organizer", ref, "form_publish", code, "denied_policy", 0)
            raise HTTPException(status_code=409, detail="not_draft")
        findings = preflight_findings(form)
        if findings:
            audit(conn, "organizer", ref, "form_publish", code, "denied_preflight", 0)
            return JSONResponse(status_code=409, content={"detail": "preflight_failed", "failed_checks": findings})
        with conn.cursor() as cur:
            # 2人目の確認：作成者でも、今公開しようとしている本人でもない担当者の承認が要る
            cur.execute(
                "SELECT count(*) AS cnt FROM lab_form_approvals "
                "WHERE form_code = %s AND approver_organizer_id <> %s AND approver_organizer_id <> %s",
                (code, org["organizer_id"], form["owner_organizer_id"]),
            )
            approvals = cur.fetchone()["cnt"]
        if approvals < 1:
            audit(conn, "organizer", ref, "form_publish", code, "denied_approval_required", 0)
            raise HTTPException(status_code=409, detail="second_approval_required")
        with conn.cursor() as cur:
            # 点検のあとに設定や承認が変わっていないかを、UPDATE の条件でもう一度確かめる
            cur.execute(
                "UPDATE lab_forms SET status = 'published', published_at = NOW(), published_by = %s "
                "WHERE form_code = %s AND status = 'draft' "
                "AND NOT (collects_personal_data AND share_summary_with_respondents) "
                "AND EXISTS (SELECT 1 FROM lab_form_approvals a WHERE a.form_code = lab_forms.form_code "
                "AND a.approver_organizer_id <> %s AND a.approver_organizer_id <> lab_forms.owner_organizer_id)",
                (org["organizer_id"], code, org["organizer_id"]),
            )
            published = cur.rowcount
        conn.commit()
        if not published:
            audit(conn, "organizer", ref, "form_publish", code, "denied_policy", 0)
            raise HTTPException(status_code=409, detail="state_changed")
        audit(conn, "organizer", ref, "form_publish", code, "allowed", 0)
        form = get_form(conn, code)
    return form_view(form)
