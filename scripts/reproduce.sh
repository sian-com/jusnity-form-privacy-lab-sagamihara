#!/usr/bin/env bash
# main（脆弱性のある構成）で、公表された構造が再現できることを確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-20700}"
BASE_URL="http://127.0.0.1:${PORT}"
FORM="demo-kids-event"

TMP_DIR="$(mktemp -d)"
# [3] で demo-kids-event の共有をいったんオフにする。途中で止まっても次の実行が [1] で失敗しないよう、終了時に TRUE へ戻す
SHARE_TOGGLED=0
cleanup() {
  if [[ "$SHARE_TOGGLED" -eq 1 ]]; then
    docker compose exec -T db psql -U postgres -d lab_forms -t -A -c \
      "UPDATE lab_forms SET share_summary_with_respondents = TRUE WHERE form_code = '${FORM}';" >/dev/null 2>&1 \
      || echo "WARN: could not restore the sharing setting of ${FORM}; run 'docker compose down -v' and start again" >&2
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 実行のたびに変わる目印（前回の残りを今回の結果と取り違えないため）
RUN_ID="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
MARK_GUARDIAN="検証 保護者${RUN_ID}"
MARK_PHONE="090-0000-0099"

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
  local args=(-s -o "$out" -w '%{http_code}' -m 5 -X "$method")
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

# submit <form_code> <outfile> <guardian_name> <phone>（ブラウザのフォーム送信と同じ形式）
submit() {
  if [[ $# -ne 4 ]]; then
    echo "submit: expected 4 args, got $#" >&2
    exit 1
  fi
  curl -s -o "$2" -w '%{http_code}' -m 5 -X POST \
    --data-urlencode "child_name=検証 次郎" \
    --data-urlencode "school_name=検証用小学校" \
    --data-urlencode "grade=3年" \
    --data-urlencode "guardian_name=$3" \
    --data-urlencode "address=東京都サンプル区検証町1-1" \
    --data-urlencode "email=verify-${RUN_ID}@example.invalid" \
    --data-urlencode "phone=$4" \
    --data-urlencode "food_allergy=なし" \
    --data-urlencode "child_notes=検証用の回答" \
    "${BASE_URL}/f/$1/submit" || true
}

receipt_of() {
  python3 - "$1" <<'PY'
import pathlib, re, sys
m = re.search(r"id=['\"]receipt-token['\"][^>]*>([^<]+)<", pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
print(m.group(1).strip() if m else "")
PY
}

summary_href_of() {
  python3 - "$1" <<'PY'
import pathlib, re, sys
m = re.search(r"<a[^>]*id=['\"]summary-link['\"][^>]*href=['\"]([^'\"]+)['\"][^>]*>前の回答を表示</a>", pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
print(m.group(1) if m else "")
PY
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-privacy-lab" and d.get("variant")=="vulnerable-main" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-privacy-lab (vulnerable-main) did not become ready on ${BASE_URL} (if the solution containers are still running, run 'docker compose down -v' on that branch first)" >&2
  exit 1
fi

pre_logs="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT count(*) FROM access_audit_logs;")"
[[ "$pre_logs" =~ ^[0-9]+$ ]] || fail "could not read access_audit_logs count (got '${pre_logs}')"

echo "=== [1] Setting layer: completion page links to everyone's answers ==="
code="$(submit "$FORM" "$TMP_DIR/done.html" "$MARK_GUARDIAN" "$MARK_PHONE")"
[[ "$code" == "200" ]] || fail "submit expected 200, got ${code}"
RECEIPT="$(receipt_of "$TMP_DIR/done.html")"
[[ -n "$RECEIPT" ]] || fail "receipt token not found on completion page"
href="$(summary_href_of "$TMP_DIR/done.html")"
[[ -n "$href" ]] || fail "completion page has no summary link on vulnerable main"
# 回答者が受け取ったリンクを、ログインも受付番号も無いまま開く
code="$(req GET "$href" "$TMP_DIR/summary.html" none - -)"
[[ "$code" == "200" ]] || fail "summary page expected 200, got ${code}"
python3 - "$TMP_DIR/summary.html" "$MARK_GUARDIAN" <<'PY'
import pathlib, sys
body = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
need = ["山田 太郎", "東京都サンプル区一丁目1-1", "090-0000-0011", "taro.yamada@example.invalid",
        "あり（卵）", "佐藤 花子", "090-0000-0015", sys.argv[2]]
missing = [m for m in need if m not in body]
if missing:
    sys.exit(f"FAIL: summary page did not show other respondents' data: missing {missing}")
if "中村 彩" in body:
    sys.exit("FAIL: summary page unexpectedly mixed another form's answers")
print("REPRODUCED [1]: the completion page linked to '前の回答を表示', and the link showed every earlier respondent's name, address, phone, email and allergy field without any login.")
PY

echo "=== [2] Authorization layer: a respondent (or another org) gets every answer from the API ==="
code="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/as_respondent.json" receipt "$RECEIPT" -)"
[[ "$code" == "200" ]] || fail "respondent read of all responses expected 200, got ${code}"
code="$(req GET "/api/forms/${FORM}/responses" "$TMP_DIR/as_other_org.json" bearer tok_organizer_gamma -)"
[[ "$code" == "200" ]] || fail "other-org organizer read expected 200, got ${code}"
python3 - "$TMP_DIR/as_respondent.json" "$TMP_DIR/as_other_org.json" "$MARK_GUARDIAN" <<'PY'
import json, pathlib, sys
for path in sys.argv[1:3]:
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
    rows = d.get("responses") or []
    names = {r.get("child_name") for r in rows}
    if not {"山田 太郎", "佐藤 花子", "鈴木 一郎", "伊藤 美咲", "渡辺 健太"} <= names:
        sys.exit(f"FAIL: {path} did not include the seeded respondents: {names}")
    if not any(r.get("guardian_name") == sys.argv[3] for r in rows):
        sys.exit(f"FAIL: {path} did not include this run's answer")
    if d.get("count") != len(rows) or len(rows) < 6:
        sys.exit(f"FAIL: unexpected count in {path}: {d.get('count')} / {len(rows)}")
print(f"REPRODUCED [2]: a respondent's receipt token and another organization's organizer token both read all {len(rows)} answers, including other people's phone numbers.")
PY

echo "=== [3] Operation layer: one organizer publishes a form with sharing on, with no pre-publish check ==="
body='{"title":"検証用の申込フォーム","collects_personal_data":true,"share_summary_with_respondents":true}'
code="$(req POST /api/admin/forms "$TMP_DIR/created.json" bearer tok_organizer_alpha "$body")"
[[ "$code" == "201" ]] || fail "create draft expected 201, got ${code}"
NEW_FORM="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["form_code"])' "$TMP_DIR/created.json")"
code="$(req GET "/f/${NEW_FORM}" "$TMP_DIR/draft_page.html" none - -)"
[[ "$code" == "404" ]] || fail "draft form should not be public before publishing, got ${code}"
code="$(req POST "/api/admin/forms/${NEW_FORM}/publish" "$TMP_DIR/published.json" bearer tok_organizer_alpha -)"
[[ "$code" == "200" ]] || fail "single-person publish expected 200 on vulnerable main, got ${code}"
python3 - "$TMP_DIR/published.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("status") != "published" or d.get("share_summary_with_respondents") is not True or d.get("collects_personal_data") is not True:
    sys.exit(f"FAIL: unexpected publish result {d}")
PY
code="$(submit "$NEW_FORM" "$TMP_DIR/new_done.html" "$MARK_GUARDIAN" "$MARK_PHONE")"
[[ "$code" == "200" ]] || fail "submit to the newly published form expected 200, got ${code}"
grep -q "id='summary-link'" "$TMP_DIR/new_done.html" || fail "newly published form did not show the summary link"
# 公開中の個人情報フォームで、共有をいったんオフにしてから、もう一度オンにできてしまうこと（実際の切り替えとして確かめる）
SHARE_TOGGLED=1
code="$(req PATCH "/api/admin/forms/${FORM}/settings" "$TMP_DIR/patch_off.json" bearer tok_organizer_alpha '{"share_summary_with_respondents":false}')"
[[ "$code" == "200" ]] || fail "turning sharing off expected 200, got ${code}"
code="$(req PATCH "/api/admin/forms/${FORM}/settings" "$TMP_DIR/patch_on.json" bearer tok_organizer_alpha '{"share_summary_with_respondents":true}')"
[[ "$code" == "200" ]] || fail "turning sharing on for a live personal-data form expected 200 on vulnerable main, got ${code}"
python3 - "$TMP_DIR/patch_off.json" "$TMP_DIR/patch_on.json" <<'PY2'
import json, pathlib, sys
off, on = (json.loads(pathlib.Path(p).read_text(encoding="utf-8")) for p in sys.argv[1:3])
if off.get("share_summary_with_respondents") is not False:
    sys.exit(f"FAIL: sharing did not turn off: {off}")
if on.get("status") != "published" or on.get("collects_personal_data") is not True or on.get("share_summary_with_respondents") is not True:
    sys.exit(f"FAIL: sharing was not switched back on for the live personal-data form: {on}")
PY2
SHARE_TOGGLED=0
echo "REPRODUCED [3]: the form creator alone published a personal-data form with sharing on (no settings check, no respondent-view check, no second reviewer), and could keep sharing on while live."

echo "=== [4] Record layer: none of the above left an access record ==="
post_logs="$(docker compose exec -T db psql -U postgres -d lab_forms -t -A -c "SELECT count(*) FROM access_audit_logs;")"
[[ "$post_logs" =~ ^[0-9]+$ ]] || fail "could not read access_audit_logs count (got '${post_logs}')"
if [[ "$post_logs" != "$pre_logs" ]]; then
  fail "expected no new access records on vulnerable main (pre=${pre_logs}, post=${post_logs})"
fi
echo "REPRODUCED [4]: access_audit_logs gained 0 rows (pre=${pre_logs}, post=${post_logs}); who opened the answers cannot be checked afterwards."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
