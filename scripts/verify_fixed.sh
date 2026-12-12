#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層をそれぞれ別々に確かめる。
# どれか1層の修正を戻すと、その層の検査で終了コード 1 になる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20700}"
BASE_URL="http://127.0.0.1:${PORT}"
FORM="demo-kids-event"

TMP_DIR="$(mktemp -d)"
# 設定層の検査で DB の共有設定を一時的に TRUE にする。途中で失敗しても、終了時に必ず FALSE へ戻す
SHARE_TAMPERED=0
cleanup() {
  if [[ "$SHARE_TAMPERED" -eq 1 ]]; then
    docker compose exec -T db psql -U postgres -d lab_forms -t -A \
      -c "UPDATE lab_forms SET share_summary_with_respondents = FALSE WHERE form_code = 'demo-kids-event';" >/dev/null 2>&1 \
      || echo "WARN: could not restore the sharing setting of demo-kids-event; run 'docker compose down -v' before the next run" >&2
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 実行のたびに変わる目印（前回の残りを今回の結果と取り違えないため）
RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
MARK_GUARDIAN="検証 保護者${RUN_ID}"
MARK_EMAIL="verify-${RUN_ID}@example.invalid"
MARK_PHONE="090-0000-0098"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# req <method> <path> <outfile> <none|bearer|receipt> <value or -> <json body or ->
req() {
  if [[ $# -ne 6 ]]; then
    echo "req: expected 6 args, got $#" >&2
    exit 1
  fi
  local method="$1" path="$2" out="$3" kind="$4" val="$5" body="$6"
  local args=(-s -D "${out}.hdr" -o "$out" -w '%{http_code}' -m 5 -X "$method")
  case "$kind" in
    none) ;;
    bearer) args+=(-H "Authorization: Bearer ${val}") ;;
    receipt) args+=(-H "X-Receipt-Token: ${val}") ;;
    *) echo "req: unknown auth kind ${kind}" >&2; exit 1 ;;
  esac
  if [[ "$body" != "-" ]]; then
    args+=(-H "Content-Type: application/json" --data-binary "$body")
  fi
  curl "${args[@]}" "${BASE_URL}${path}" || true
}

# expect <label> <expected code> <actual code>
expect() {
  if [[ $# -ne 3 ]]; then
    echo "expect: expected 3 args, got $#" >&2
    exit 1
  fi
  [[ "$3" == "$2" ]] || fail "$1: expected HTTP $2, got $3"
}

# expect_detail <file> <detail>
expect_detail() {
  python3 - "$1" "$2" <<'PY'
import json, pathlib, sys
try:
    d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except ValueError:
    sys.exit(f"FAIL: response is not JSON: {pathlib.Path(sys.argv[1]).read_text(encoding='utf-8')[:200]}")
if not isinstance(d, dict) or d.get("detail") != sys.argv[2]:
    sys.exit(f"FAIL: expected detail={sys.argv[2]!r}, got {d}")
PY
}

# no_pii <file>...：他の回答者の値と今回の目印が1つも含まれないこと
no_pii() {
  python3 - "$MARK_GUARDIAN" "$MARK_EMAIL" "$@" <<'PY'
import pathlib, sys
markers = ["山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "渡辺 健太", "中村 彩", "山田 一郎",
           "東京都サンプル区一丁目1-1", "090-0000-0011", "090-0000-0012", "090-0000-0021",
           "taro.yamada@example.invalid", "あり（卵）", "集団行動", sys.argv[1], sys.argv[2]]
for path in sys.argv[3:]:
    body = pathlib.Path(path).read_text(encoding="utf-8")
    leaked = [m for m in markers if m in body]
    if leaked:
        sys.exit(f"FAIL: {path} leaked {leaked}")
PY
}

# submit <form_code> <outfile>（ブラウザのフォーム送信と同じ形式）
submit() {
  if [[ $# -ne 2 ]]; then
    echo "submit: expected 2 args, got $#" >&2
    exit 1
  fi
  curl -s -o "$2" -w '%{http_code}' -m 5 -X POST \
    --data-urlencode "child_name=検証 次郎" \
    --data-urlencode "school_name=検証用小学校" \
    --data-urlencode "grade=3年" \
    --data-urlencode "guardian_name=${MARK_GUARDIAN}" \
    --data-urlencode "address=東京都サンプル区検証町1-1" \
    --data-urlencode "email=${MARK_EMAIL}" \
    --data-urlencode "phone=${MARK_PHONE}" \
    --data-urlencode "food_allergy=なし" \
    --data-urlencode "child_notes=検証用の回答" \
    "${BASE_URL}/f/$1/submit" || true
}

# no_summary_link <completion html>
no_summary_link() {
  python3 - "$1" <<'PY'
import pathlib, re, sys
body = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
if not re.search(r"id=['\"]receipt-token['\"][^>]*>rcpt_[A-Za-z0-9_-]{10,}<", body):
    sys.exit("FAIL: completion page has no receipt token (normal flow broken)")
if re.search(r"href=['\"][^'\"]*summary", body) or "前の回答を表示" in body or "summary-link" in body:
    sys.exit("FAIL: completion page still links to the answers summary")
PY
}

receipt_of() {
  python3 - "$1" <<'PY'
import pathlib, re, sys
m = re.search(r"id=['\"]receipt-token['\"][^>]*>([^<]+)<", pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
print(m.group(1).strip() if m else "")
PY
}

json_field() {
  python3 - "$1" "$2" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
for key in sys.argv[2].split("."):
    d = d[key]
print(d)
PY
}

# check_reads <owner> <reviewer> <other-org own> <mine>：正常系の読み取りを確かめ、「件数 自分の回答ID」を出す
check_reads() {
  python3 - "$1" "$2" "$3" "$4" "$MARK_GUARDIAN" "$MARK_EMAIL" <<'PY'
import json, pathlib, sys
alpha, beta, gamma_own, mine = (json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in sys.argv[1:5])
mark_guardian, mark_email = sys.argv[5], sys.argv[6]
for label, d in (("owner", alpha), ("reviewer", beta)):
    rows = d.get("responses") or []
    names = {r.get("child_name") for r in rows}
    if not {"山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "渡辺 健太"} <= names or "中村 彩" in names:
        sys.exit(f"FAIL: {label} did not get exactly this form's answers: {names}")
    if not any(r.get("guardian_name") == mark_guardian and r.get("email") == mark_email for r in rows):
        sys.exit(f"FAIL: {label} did not see this run's answer")
    if d.get("count") != len(rows):
        sys.exit(f"FAIL: {label} count mismatch")
if alpha["count"] != beta["count"]:
    sys.exit("FAIL: owner and reviewer saw different counts")
g_names = [r.get("child_name") for r in gamma_own.get("responses") or []]
if g_names != ["中村 彩"]:
    sys.exit(f"FAIL: other org's own form answers unexpected: {g_names}")
r = mine.get("response") or {}
if r.get("guardian_name") != mark_guardian or r.get("email") != mark_email or r.get("form_code") != "demo-kids-event":
    sys.exit(f"FAIL: my-response did not return my own answer: {r}")
text = json.dumps(mine, ensure_ascii=False)
for other in ("山田 太郎", "佐藤 花子", "090-0000-0011", "中村 彩"):
    if other in text:
        sys.exit(f"FAIL: my-response leaked another respondent's value {other!r}")
print(alpha["count"], r["response_id"])
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-privacy-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-privacy-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

start_max_id="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT coalesce(max(log_id), 0) FROM access_audit_logs;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read access_audit_logs max id (got '${start_max_id}')"

echo "=== [1] Setting layer: no link to other answers, summary disabled, normal submit still works ==="
expect "form page" 200 "$(req GET "/f/${FORM}" "$TMP_DIR/form.html" none - -)"
grep -q "<form method='post' action='/f/${FORM}/submit'>" "$TMP_DIR/form.html" || fail "form page does not render the form"
expect "submit" 200 "$(submit "$FORM" "$TMP_DIR/done.html")"
no_summary_link "$TMP_DIR/done.html"
RECEIPT="$(receipt_of "$TMP_DIR/done.html")"
[[ -n "$RECEIPT" ]] || fail "receipt token not found"
expect "summary (anonymous)" 404 "$(req GET "/f/${FORM}/summary" "$TMP_DIR/sum_anon.html" none - -)"
expect "summary (respondent)" 404 "$(req GET "/f/${FORM}/summary" "$TMP_DIR/sum_resp.html" receipt "$RECEIPT" -)"
no_pii "$TMP_DIR/done.html" "$TMP_DIR/sum_anon.html" "$TMP_DIR/sum_resp.html"
# 書き換える前に、起動時の値（DB の初期値）で共有が無効であることを DB と主催者 API の両方で確かめる
# （コードのガードだけ足して初期データの TRUE を残した直し方を、ここで見つける）
initial_share="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT share_summary_with_respondents FROM lab_forms WHERE form_code = '${FORM}';")"
[[ "$initial_share" == "f" ]] || fail "stored sharing setting of ${FORM} is not FALSE before the guard check (got '${initial_share}'); the setting-layer fix (initial data) is missing"
expect "admin list" 200 "$(req GET /api/admin/forms "$TMP_DIR/admin_forms.json" bearer tok_organizer_alpha -)"
python3 - "$TMP_DIR/admin_forms.json" "$FORM" <<'PY'
import json, pathlib, sys
forms = {f["form_code"]: f for f in json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))["forms"]}
f = forms.get(sys.argv[2])
if not f or f.get("status") != "published" or f.get("collects_personal_data") is not True:
    sys.exit(f"FAIL: unexpected live form state {f}")
if f.get("share_summary_with_respondents") is not False:
    sys.exit(f"FAIL: live personal-data form still shares answers with respondents: {f}")
PY
# 設定が残っていても出さないこと：DB の管理者権限で共有を直接 TRUE に戻し、アプリの承認や API の制限を通らずに確かめる
SHARE_TAMPERED=1
tamper="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "UPDATE lab_forms SET share_summary_with_respondents = TRUE WHERE form_code = '${FORM}';")"
[[ "$tamper" == "UPDATE 1" ]] || fail "could not force the sharing setting on for the guard check (got '${tamper}')"
expect "submit (setting forced on)" 200 "$(submit "$FORM" "$TMP_DIR/done_forced.html")"
no_summary_link "$TMP_DIR/done_forced.html"
expect "summary (anonymous, setting forced on)" 404 "$(req GET "/f/${FORM}/summary" "$TMP_DIR/sum_anon_forced.html" none - -)"
expect "summary (respondent, setting forced on)" 404 "$(req GET "/f/${FORM}/summary" "$TMP_DIR/sum_resp_forced.html" receipt "$RECEIPT" -)"
no_pii "$TMP_DIR/done_forced.html" "$TMP_DIR/sum_anon_forced.html" "$TMP_DIR/sum_resp_forced.html"
restore="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "UPDATE lab_forms SET share_summary_with_respondents = FALSE WHERE form_code = '${FORM}';")"
[[ "$restore" == "UPDATE 1" ]] || fail "could not restore the sharing setting (got '${restore}')"
SHARE_TAMPERED=0
echo "PASS [1]: the live form's stored sharing setting is off (DB and organizer API, checked before the guard check), completion page shows only the receipt token, and summary is 404 for anonymous and respondent (also with the stored setting forced on)."

echo "=== [2] Authorization layer: only the owning organization's organizers read all answers ==="
expect "responses (respondent)" 403 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_resp.json" receipt "$RECEIPT" -)"
expect_detail "$TMP_DIR/r_resp.json" forbidden
expect "responses (anonymous)" 401 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_anon.json" none - -)"
expect_detail "$TMP_DIR/r_anon.json" authentication_required
expect "responses (bad bearer)" 401 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_badtok.json" bearer tok_invalid_xyz -)"
expect_detail "$TMP_DIR/r_badtok.json" authentication_required
expect "responses (bad receipt)" 401 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_badrcpt.json" receipt rcpt_invalid_xyz -)"
expect_detail "$TMP_DIR/r_badrcpt.json" authentication_required
expect "responses (other org)" 403 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_gamma.json" bearer tok_organizer_gamma -)"
expect_detail "$TMP_DIR/r_gamma.json" forbidden
no_pii "$TMP_DIR/r_resp.json" "$TMP_DIR/r_anon.json" "$TMP_DIR/r_badtok.json" "$TMP_DIR/r_badrcpt.json" "$TMP_DIR/r_gamma.json"
expect "responses (owner)" 200 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_alpha.json" bearer tok_organizer_alpha -)"
expect "responses (same-org reviewer)" 200 "$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/r_beta.json" bearer tok_organizer_beta -)"
expect "responses (other org, own form)" 200 "$(req GET "/api/forms/demo-other-form/responses" "$TMP_DIR/r_gamma_own.json" bearer tok_organizer_gamma -)"
expect "my response" 200 "$(req GET /api/my-response "$TMP_DIR/mine.json" receipt "$RECEIPT" -)"
expect "my response (anonymous)" 401 "$(req GET /api/my-response "$TMP_DIR/mine_anon.json" none - -)"
expect_detail "$TMP_DIR/mine_anon.json" authentication_required
grep -qi '^cache-control: no-store' "$TMP_DIR/r_alpha.json.hdr" || fail "responses API lacks Cache-Control: no-store"
grep -qi '^cache-control: no-store' "$TMP_DIR/mine.json.hdr" || fail "my-response lacks Cache-Control: no-store"
reads="$(check_reads "$TMP_DIR/r_alpha.json" "$TMP_DIR/r_beta.json" "$TMP_DIR/r_gamma_own.json" "$TMP_DIR/mine.json")"
N_ANSWERS="${reads%% *}"
MY_RESPONSE_ID="${reads##* }"
[[ "$N_ANSWERS" =~ ^[0-9]+$ && "$MY_RESPONSE_ID" =~ ^[0-9]+$ ]] || fail "could not read answer count / own response id (got '${reads}')"
echo "PASS [2]: respondent 403, anonymous/bad token/bad receipt 401, other org 403 (error body only); both same-org organizers read all ${N_ANSWERS} answers; the respondent reads only their own answer."

echo "=== [3] Operation layer: pre-publish check, respondent-view check and a second reviewer ==="
# 回答者目線の確認が「何もしないコード」でないこと：描画の関数を差し替えて、回答やリンクが出るときに止まるかを確かめる
docker compose exec -T app python3 - <<'PY'
import sys
import main

RV = "respondent_view_exposes_other_answers"
base = {"form_code": "demo-preflight-probe", "title": "probe", "status": "draft",
        "collects_personal_data": True, "share_summary_with_respondents": False}
non_pii = dict(base, collects_personal_data=False, share_summary_with_respondents=True)
got = main.preflight_findings(base)
if got != []:
    sys.exit(f"FAIL: preflight flagged a safe personal-data draft: {got}")
got = main.preflight_findings(dict(base, share_summary_with_respondents=True))
if got != ["share_summary_with_respondents"]:
    sys.exit(f"FAIL: unexpected preflight result for sharing on: {got}")
got = main.preflight_findings(non_pii)
if got != []:
    sys.exit(f"FAIL: preflight flagged a count-only summary of a form without personal data: {got}")

# (a) 結果ページの描画が全回答を出すように変わった場合（設定の点検では止まらない形）
real_render = main.render_summary
def leaky_render(form, rows):
    if not main.summary_allowed(form):
        return None
    return "".join(str(r.get(n, "")) for r in rows for n in main.FIELD_NAMES)
main.render_summary = leaky_render
got = main.preflight_findings(non_pii)
main.render_summary = real_render
if got != [RV]:
    sys.exit(f"FAIL: respondent-view check did not catch a summary that shows every answer: {got}")

# (b) 個人情報フォームのガードが外れ、完了画面に結果ページへのリンクが出る場合
real_allowed = main.summary_allowed
main.summary_allowed = lambda form: form["status"] == "published" and bool(form["share_summary_with_respondents"])
got = main.preflight_findings(dict(base, share_summary_with_respondents=True))
main.summary_allowed = real_allowed
if RV not in got:
    sys.exit(f"FAIL: respondent-view check did not catch a summary link on a personal-data form: {got}")
print("PASS [3a]: the respondent-view check renders the completion and summary views and stops leaky rendering or a summary link.")
PY
body='{"title":"検証用の申込フォーム","collects_personal_data":true,"share_summary_with_respondents":true}'
expect "create draft" 201 "$(req POST /api/admin/forms "$TMP_DIR/created.json" bearer tok_organizer_alpha "$body")"
NEW_FORM="$(json_field "$TMP_DIR/created.json" form_code)"
[[ "$NEW_FORM" =~ ^[a-z0-9-]{1,40}$ ]] || fail "unexpected new form code '${NEW_FORM}'"
share_on='{"share_summary_with_respondents":true}'
share_off='{"share_summary_with_respondents":false}'
expect "draft is not public" 404 "$(req GET "/f/${NEW_FORM}" "$TMP_DIR/draft.html" none - -)"
expect "publish (anonymous)" 401 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p0.json" none - -)"
expect "publish with sharing on" 409 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p1.json" bearer tok_organizer_alpha -)"
python3 - "$TMP_DIR/p1.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("detail") != "preflight_failed" or "share_summary_with_respondents" not in (d.get("failed_checks") or []):
    sys.exit(f"FAIL: unexpected preflight result {d}")
PY
expect "turn sharing off" 200 "$(req PATCH "/api/admin/forms/${NEW_FORM}/settings" "$TMP_DIR/s1.json" bearer tok_organizer_alpha "$share_off")"
expect "publish without approval" 409 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p2.json" bearer tok_organizer_alpha -)"
expect_detail "$TMP_DIR/p2.json" second_approval_required
expect "self approval" 403 "$(req POST "/api/admin/forms/${NEW_FORM}/approve" "$TMP_DIR/a1.json" bearer tok_organizer_alpha -)"
expect_detail "$TMP_DIR/a1.json" self_approval_not_allowed
expect "other-org approval" 403 "$(req POST "/api/admin/forms/${NEW_FORM}/approve" "$TMP_DIR/a2.json" bearer tok_organizer_gamma -)"
expect_detail "$TMP_DIR/a2.json" forbidden
expect "reviewer approval" 200 "$(req POST "/api/admin/forms/${NEW_FORM}/approve" "$TMP_DIR/a3.json" bearer tok_organizer_beta -)"
# 承認のあとに設定を変えると、承認は取り消される
expect "turn sharing on again (draft)" 200 "$(req PATCH "/api/admin/forms/${NEW_FORM}/settings" "$TMP_DIR/s2.json" bearer tok_organizer_alpha "$share_on")"
expect "publish after setting change" 409 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p3.json" bearer tok_organizer_alpha -)"
expect_detail "$TMP_DIR/p3.json" preflight_failed
expect "turn sharing off again" 200 "$(req PATCH "/api/admin/forms/${NEW_FORM}/settings" "$TMP_DIR/s3.json" bearer tok_organizer_alpha "$share_off")"
expect "publish after approval was reset" 409 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p4.json" bearer tok_organizer_alpha -)"
expect_detail "$TMP_DIR/p4.json" second_approval_required
expect "reviewer approval again" 200 "$(req POST "/api/admin/forms/${NEW_FORM}/approve" "$TMP_DIR/a4.json" bearer tok_organizer_beta -)"
expect "approver publishing alone" 409 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p5.json" bearer tok_organizer_beta -)"
expect_detail "$TMP_DIR/p5.json" second_approval_required
expect "publish after checks" 200 "$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/p6.json" bearer tok_organizer_alpha -)"
python3 - "$TMP_DIR/p6.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("status") != "published" or d.get("share_summary_with_respondents") is not False:
    sys.exit(f"FAIL: unexpected publish result {d}")
PY
expect "published form is public" 200 "$(req GET "/f/${NEW_FORM}" "$TMP_DIR/new_form.html" none - -)"
expect "sharing on while live" 409 "$(req PATCH "/api/admin/forms/${NEW_FORM}/settings" "$TMP_DIR/s4.json" bearer tok_organizer_alpha "$share_on")"
expect_detail "$TMP_DIR/s4.json" share_not_allowed_for_personal_data
expect "submit to new form" 200 "$(submit "$NEW_FORM" "$TMP_DIR/new_done.html")"
no_summary_link "$TMP_DIR/new_done.html"
expect "new form summary" 404 "$(req GET "/f/${NEW_FORM}/summary" "$TMP_DIR/new_sum.html" none - -)"
no_pii "$TMP_DIR/new_done.html" "$TMP_DIR/new_sum.html"
echo "PASS [3]: sharing-on blocked by pre-publish check, publish needs approval from someone other than the creator and the publisher, approvals reset on setting change, live personal-data form cannot turn sharing on."

echo "=== [4] Record layer: every request above is recorded 1-to-1 without personal data or tokens ==="
docker compose exec -T db psql -U postgres -d lab_forms -t -A \
  -c "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT actor_kind, actor_ref, endpoint_kind, form_code, decision, returned_count FROM access_audit_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" \
  > "$TMP_DIR/new_audits.json"
python3 - "$TMP_DIR/new_audits.json" "$FORM" "$NEW_FORM" "$N_ANSWERS" "$MY_RESPONSE_ID" "$RECEIPT" "$MARK_GUARDIAN" "$MARK_EMAIL" <<'PY'
import json, pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
form, new_form, n_answers, my_id, receipt, mark_guardian, mark_email = sys.argv[2:9]
rows = json.loads(raw.strip() or "[]")
me = f"response:{my_id}"
A, B, G = "organizer:1", "organizer:2", "organizer:3"
expected = [
    ("anonymous", None, "form_summary", form, "denied_disabled", 0),
    ("respondent", me, "form_summary", form, "denied_disabled", 0),
    ("anonymous", None, "form_summary", form, "denied_disabled", 0),
    ("respondent", me, "form_summary", form, "denied_disabled", 0),
    ("respondent", me, "form_responses", form, "denied_forbidden", 0),
    ("anonymous", None, "form_responses", form, "denied_unauthenticated", 0),
    ("anonymous", None, "form_responses", form, "denied_unauthenticated", 0),
    ("anonymous", None, "form_responses", form, "denied_unauthenticated", 0),
    ("organizer", G, "form_responses", form, "denied_forbidden", 0),
    ("organizer", A, "form_responses", form, "allowed", int(n_answers)),
    ("organizer", B, "form_responses", form, "allowed", int(n_answers)),
    ("organizer", G, "form_responses", "demo-other-form", "allowed", 1),
    ("respondent", me, "my_response", form, "allowed", 1),
    ("anonymous", None, "my_response", None, "denied_unauthenticated", 0),
    ("anonymous", None, "form_publish", new_form, "denied_unauthenticated", 0),
    ("organizer", A, "form_publish", new_form, "denied_preflight", 0),
    ("organizer", A, "form_settings", new_form, "allowed", 0),
    ("organizer", A, "form_publish", new_form, "denied_approval_required", 0),
    ("organizer", A, "form_approve", new_form, "denied_self_approval", 0),
    ("organizer", G, "form_approve", new_form, "denied_forbidden", 0),
    ("organizer", B, "form_approve", new_form, "allowed", 0),
    ("organizer", A, "form_settings", new_form, "allowed", 0),
    ("organizer", A, "form_publish", new_form, "denied_preflight", 0),
    ("organizer", A, "form_settings", new_form, "allowed", 0),
    ("organizer", A, "form_publish", new_form, "denied_approval_required", 0),
    ("organizer", B, "form_approve", new_form, "allowed", 0),
    ("organizer", B, "form_publish", new_form, "denied_approval_required", 0),
    ("organizer", A, "form_publish", new_form, "allowed", 0),
    ("organizer", A, "form_settings", new_form, "denied_policy", 0),
    ("anonymous", None, "form_summary", new_form, "denied_disabled", 0),
]
actual = [(r["actor_kind"], r["actor_ref"], r["endpoint_kind"], r["form_code"], r["decision"], r["returned_count"]) for r in rows]
if actual != expected:
    lines = [f"  exp {e}\n  got {a}" for e, a in zip(expected, actual) if e != a]
    sys.exit(f"FAIL: audit rows mismatch (expected {len(expected)}, got {len(actual)})\n" + "\n".join(lines[:5]))
for secret in ("山田 太郎", "佐藤 花子", "中村 彩", "090-0000-0011", "090-0000-0098", "example.invalid",
               "tok_", "rcpt_", receipt, mark_guardian, mark_email):
    if secret in raw:
        sys.exit(f"FAIL: sensitive value {secret!r} leaked into access_audit_logs")
print(f"PASS [4a]: all {len(actual)} recorded requests matched 1-to-1 with no personal data, receipt or token.")
PY
docker compose exec -T app python3 - <<'PY'
import os, sys, psycopg
from psycopg import sql

T = sql.Identifier("access_audit_logs")
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    cols = [r[0] for r in conn.execute(
        "SELECT attname FROM pg_attribute WHERE attrelid = 'access_audit_logs'::regclass "
        "AND attnum > 0 AND NOT attisdropped ORDER BY attnum").fetchall()]
    if not cols:
        sys.exit("FAIL: could not list the columns of access_audit_logs")
    # 列ごとに SELECT と UPDATE を試す（ある列にだけ権限を付けた直し方も見落とさない）。
    # UPDATE は右辺で列を読まない形（DEFAULT・WHERE FALSE）にして、SELECT 権限が無いことで拒否されたように見えるのを避ける
    for c in cols:
        for kind in ("SELECT", "UPDATE"):
            if conn.execute("SELECT has_column_privilege(current_user, 'access_audit_logs', %s, %s)", (c, kind)).fetchone()[0]:
                sys.exit(f"FAIL: the app role has {kind} privilege on access_audit_logs.{c}")
    for kind in ("SELECT", "UPDATE", "DELETE", "TRUNCATE"):
        if conn.execute("SELECT has_table_privilege(current_user, 'access_audit_logs', %s)", (kind,)).fetchone()[0]:
            sys.exit(f"FAIL: the app role has table-level {kind} privilege on access_audit_logs")
    checks = []
    for c in cols:
        col = sql.Identifier(c)
        checks.append((f"select_audit.{c}", sql.SQL("SELECT {} FROM {} LIMIT 1").format(col, T)))
        checks.append((f"update_audit.{c}", sql.SQL("UPDATE {} SET {} = DEFAULT WHERE FALSE").format(T, col)))
    checks.append(("delete_audit", sql.SQL("DELETE FROM {}").format(T)))
    checks.append(("truncate_audit", sql.SQL("TRUNCATE {}").format(T)))
    for label, stmt in checks:
        try:
            with conn.transaction(force_rollback=True):
                conn.execute(stmt)
        except psycopg.Error as exc:
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
            continue
        sys.exit(f"FAIL: {label} unexpectedly succeeded for the app role")
print(f"PASS [4b]: the app role cannot SELECT or UPDATE any of the {len(cols)} columns of access_audit_logs, nor DELETE or TRUNCATE it (42501).")
PY

echo "=== [5] Reference: host port bindings and non-root app ==="
python3 - "$(docker compose ps -q app)" "$(docker compose ps -q db)" "$(docker compose ps -q gateway)" "$PORT" <<'PY'
import json, subprocess, sys
app_cid, db_cid, gw_cid, port = sys.argv[1:5]
if not (app_cid and db_cid and gw_cid):
    sys.exit("FAIL: could not find all three containers of this project")
def ports(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True))
if any(v for v in ports(app_cid).values()) or any(v for v in ports(db_cid).values()):
    sys.exit(f"FAIL: app or db publishes host ports: {ports(app_cid)} {ports(db_cid)}")
gw = ports(gw_cid).get("8080/tcp") or []
if len(gw) != 1 or gw[0].get("HostIp") != "127.0.0.1" or gw[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway is not bound strictly to 127.0.0.1:{port}: {ports(gw_cid)}")
PY
pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  fail "app PID 1 runs as root (uid=${pid1_uid})"
fi
host_code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -H 'Host: rebind.example.invalid' "${BASE_URL}/ready" || true)"
[[ "$host_code" == "421" ]] || fail "gateway accepted a non-local Host header (HTTP ${host_code})"
echo "PASS [5]: only the gateway is published on 127.0.0.1:${PORT}; non-local Host gets 421; app PID 1 uid=${pid1_uid}."

echo "ALL FIXED VERIFICATION CHECKS PASSED"
