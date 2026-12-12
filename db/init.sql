-- 教材用の架空データだけを入れる（実在の人・団体・サービスとは関係ありません）
CREATE ROLE form_app LOGIN PASSWORD 'form_app_demo_pass';

CREATE TABLE lab_organizations (
    org_id INTEGER PRIMARY KEY,
    org_name TEXT NOT NULL
);

INSERT INTO lab_organizations (org_id, org_name) VALUES
    (1, 'デモ地域団体A'),
    (2, 'デモ地域団体B');

-- 主催側の担当者（フォームの作成者・確認者）。トークンは SHA-256 で保存する
CREATE TABLE lab_organizers (
    organizer_id INTEGER PRIMARY KEY,
    org_id INTEGER NOT NULL REFERENCES lab_organizations(org_id),
    display_name TEXT NOT NULL,
    api_token_sha256 TEXT NOT NULL UNIQUE
);

INSERT INTO lab_organizers (organizer_id, org_id, display_name, api_token_sha256) VALUES
    (1, 1, 'デモ担当 一郎（作成者）', encode(sha256(convert_to('tok_organizer_alpha', 'UTF8')), 'hex')),
    (2, 1, 'デモ確認 二郎（確認者）', encode(sha256(convert_to('tok_organizer_beta', 'UTF8')), 'hex')),
    (3, 2, 'デモ別団体 三郎', encode(sha256(convert_to('tok_organizer_gamma', 'UTF8')), 'hex'));

CREATE TABLE lab_forms (
    form_code TEXT PRIMARY KEY CHECK (form_code ~ '^[a-z0-9-]{1,40}$'),
    org_id INTEGER NOT NULL REFERENCES lab_organizations(org_id),
    owner_organizer_id INTEGER NOT NULL REFERENCES lab_organizers(organizer_id),
    title TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('draft', 'published', 'closed')),
    collects_personal_data BOOLEAN NOT NULL DEFAULT TRUE,
    -- 回答者に「それまでの回答」を見せる設定
    share_summary_with_respondents BOOLEAN NOT NULL DEFAULT FALSE,
    published_at TIMESTAMPTZ,
    published_by INTEGER REFERENCES lab_organizers(organizer_id)
);

-- 修正：個人情報を集める公開中のフォームでは、回答者への共有をオフにする
-- demo-draft-form は「作成中に共有をオンにしてしまった下書き」の教材（公開前の点検で止まる）
INSERT INTO lab_forms (form_code, org_id, owner_organizer_id, title, status, collects_personal_data, share_summary_with_respondents, published_at, published_by) VALUES
    ('demo-kids-event', 1, 1, '子ども向け体験イベント（デモ）申込フォーム', 'published', TRUE, FALSE, '2026-01-10T09:00:00+09:00', 1),
    ('demo-draft-form', 1, 1, '親子工作教室（デモ）申込フォーム', 'draft', TRUE, TRUE, NULL, NULL),
    ('demo-other-form', 2, 3, '別団体の見学会（デモ）申込フォーム', 'published', TRUE, FALSE, '2026-01-12T09:00:00+09:00', 3);

CREATE TABLE lab_responses (
    response_id SERIAL PRIMARY KEY,
    form_code TEXT NOT NULL REFERENCES lab_forms(form_code),
    receipt_token_sha256 TEXT NOT NULL UNIQUE,
    child_name TEXT NOT NULL,
    school_name TEXT NOT NULL DEFAULT '',
    grade TEXT NOT NULL DEFAULT '',
    guardian_name TEXT NOT NULL,
    address TEXT NOT NULL DEFAULT '',
    email TEXT NOT NULL,
    phone TEXT NOT NULL,
    food_allergy TEXT NOT NULL DEFAULT '',
    child_notes TEXT NOT NULL DEFAULT '',
    submitted_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

INSERT INTO lab_responses (form_code, receipt_token_sha256, child_name, school_name, grade, guardian_name, address, email, phone, food_allergy, child_notes, submitted_at) VALUES
    ('demo-kids-event', encode(sha256(convert_to('rcpt_seed_01', 'UTF8')), 'hex'), '山田 太郎', 'サンプル第一小学校', '3年', '山田 一郎', '東京都サンプル区一丁目1-1', 'taro.yamada@example.invalid', '090-0000-0011', 'あり（卵）', '集団行動が少し苦手です', '2026-01-10T10:00:00+09:00'),
    ('demo-kids-event', encode(sha256(convert_to('rcpt_seed_02', 'UTF8')), 'hex'), '佐藤 花子', 'サンプル第一小学校', '2年', '佐藤 美和', '東京都サンプル区二丁目2-2', 'hanako.sato@example.invalid', '090-0000-0012', 'なし', '', '2026-01-10T11:00:00+09:00'),
    ('demo-kids-event', encode(sha256(convert_to('rcpt_seed_03', 'UTF8')), 'hex'), '鈴木 一郎', 'サンプル第二小学校', '4年', '鈴木 京子', '東京都サンプル区三丁目3-3', 'ichiro.suzuki@example.invalid', '090-0000-0013', 'あり（小麦）', '', '2026-01-10T12:00:00+09:00'),
    ('demo-kids-event', encode(sha256(convert_to('rcpt_seed_04', 'UTF8')), 'hex'), '伊藤 美咲', 'サンプル第二小学校', '1年', '伊藤 健', '東京都サンプル区四丁目4-4', 'misaki.ito@example.invalid', '090-0000-0014', 'なし', '', '2026-01-11T09:30:00+09:00'),
    ('demo-kids-event', encode(sha256(convert_to('rcpt_seed_05', 'UTF8')), 'hex'), '渡辺 健太', 'サンプル第三小学校', '5年', '渡辺 真理', '東京都サンプル区五丁目5-5', 'kenta.watanabe@example.invalid', '090-0000-0015', 'なし', '', '2026-01-11T10:30:00+09:00'),
    ('demo-other-form', encode(sha256(convert_to('rcpt_seed_21', 'UTF8')), 'hex'), '中村 彩', 'サンプル第四小学校', '6年', '中村 修', '東京都サンプル区六丁目6-6', 'aya.nakamura@example.invalid', '090-0000-0021', 'なし', '', '2026-01-12T10:00:00+09:00');

-- 公開前の確認（作成者以外の担当者による承認）
CREATE TABLE lab_form_approvals (
    form_code TEXT NOT NULL REFERENCES lab_forms(form_code),
    approver_organizer_id INTEGER NOT NULL REFERENCES lab_organizers(organizer_id),
    approved_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (form_code, approver_organizer_id)
);

-- 閲覧・操作の記録（氏名・連絡先・受付番号・トークンは入れない）
CREATE TABLE access_audit_logs (
    log_id SERIAL PRIMARY KEY,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    actor_kind TEXT NOT NULL CHECK (actor_kind IN ('anonymous', 'respondent', 'organizer')),
    actor_ref TEXT CHECK (actor_ref IS NULL OR actor_ref ~ '^(organizer|response):[0-9]{1,10}$'),
    endpoint_kind TEXT NOT NULL CHECK (endpoint_kind IN ('form_summary', 'form_responses', 'my_response', 'form_settings', 'form_approve', 'form_publish')),
    form_code TEXT CHECK (form_code IS NULL OR form_code ~ '^[a-z0-9-]{1,40}$'),
    decision TEXT NOT NULL CHECK (decision IN ('allowed', 'denied_unauthenticated', 'denied_forbidden', 'denied_not_found', 'denied_disabled', 'denied_policy', 'denied_preflight', 'denied_approval_required', 'denied_self_approval')),
    returned_count INTEGER NOT NULL DEFAULT 0 CHECK (returned_count >= 0)
);

-- アプリのロールは、使う列と操作だけに絞る
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

GRANT SELECT (organizer_id, org_id, display_name, api_token_sha256) ON lab_organizers TO form_app;
GRANT SELECT ON lab_forms TO form_app;
GRANT INSERT (form_code, org_id, owner_organizer_id, title, status, collects_personal_data, share_summary_with_respondents) ON lab_forms TO form_app;
GRANT UPDATE (status, share_summary_with_respondents, published_at, published_by) ON lab_forms TO form_app;
GRANT SELECT (response_id, form_code, receipt_token_sha256, child_name, school_name, grade, guardian_name, address, email, phone, food_allergy, child_notes, submitted_at) ON lab_responses TO form_app;
GRANT INSERT (form_code, receipt_token_sha256, child_name, school_name, grade, guardian_name, address, email, phone, food_allergy, child_notes) ON lab_responses TO form_app;
GRANT USAGE ON SEQUENCE lab_responses_response_id_seq TO form_app;
GRANT SELECT, INSERT, DELETE ON lab_form_approvals TO form_app;
-- 記録は追記だけ。アプリからは読めず、書き換え・削除もできない
GRANT INSERT (actor_kind, actor_ref, endpoint_kind, form_code, decision, returned_count) ON access_audit_logs TO form_app;
GRANT USAGE ON SEQUENCE access_audit_logs_log_id_seq TO form_app;
