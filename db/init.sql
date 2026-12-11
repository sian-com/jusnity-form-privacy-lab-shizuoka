-- 教材用の架空データのみ。実在の組織・人物・フォームとは関係ありません。

CREATE ROLE lab_form_app LOGIN PASSWORD 'lab_form_app_demo_pass';

CREATE TABLE staff_users (
    staff_id     INTEGER PRIMARY KEY,
    display_name TEXT NOT NULL,
    dept_code    TEXT NOT NULL,
    api_token    TEXT NOT NULL UNIQUE
);

CREATE TABLE forms (
    form_id        SERIAL PRIMARY KEY,
    form_code      TEXT NOT NULL UNIQUE,
    title          TEXT NOT NULL,
    owner_staff_id INTEGER NOT NULL REFERENCES staff_users(staff_id),
    -- 「結果の概要を表示する」に当たる表示設定。TRUE だと回答者全員が全回答を閲覧できる
    show_summary   BOOLEAN NOT NULL DEFAULT FALSE,
    is_published   BOOLEAN NOT NULL DEFAULT FALSE,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE form_editors (
    form_id  INTEGER NOT NULL REFERENCES forms(form_id),
    staff_id INTEGER NOT NULL REFERENCES staff_users(staff_id),
    PRIMARY KEY (form_id, staff_id)
);

CREATE TABLE form_fields (
    field_id    SERIAL PRIMARY KEY,
    form_id     INTEGER NOT NULL REFERENCES forms(form_id),
    field_key   TEXT NOT NULL,
    label       TEXT NOT NULL,
    is_personal BOOLEAN NOT NULL DEFAULT FALSE,
    sort_order  INTEGER NOT NULL,
    UNIQUE (form_id, field_key)
);

CREATE TABLE form_responses (
    response_id  SERIAL PRIMARY KEY,
    form_id      INTEGER NOT NULL REFERENCES forms(form_id),
    answers      JSONB NOT NULL,
    submitted_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 閲覧・設定変更の記録用（main ではアプリが一切書き込まない）
CREATE TABLE form_audit_logs (
    log_id       BIGSERIAL PRIMARY KEY,
    actor_ref    TEXT NOT NULL,
    action       TEXT NOT NULL,
    target_ref   TEXT NOT NULL,
    decision     TEXT NOT NULL,
    detail_count INTEGER NOT NULL DEFAULT 0,
    created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO staff_users (staff_id, display_name, dept_code, api_token) VALUES
  (1, '担当 一郎（主催課・フォーム所有者）', 'lab_dept_event', 'tok_staff_owner'),
  (2, '担当 二郎（主催課・共同編集者）',     'lab_dept_event', 'tok_staff_editor'),
  (3, '担当 三郎（別の課）',                 'lab_dept_other', 'tok_staff_other');

-- 個人情報を集める申込フォーム：設定不備で「結果の概要を表示する」が有効なまま公開されている
INSERT INTO forms (form_id, form_code, title, owner_staff_id, show_summary, is_published) VALUES
  (1, 'lab-training-2026', '地域活動リーダー研修会 参加申込（架空）', 1, TRUE, TRUE),
  (2, 'lab-survey-2026',   '研修会の感想アンケート（架空・個人情報なし）', 1, TRUE, TRUE);
SELECT setval('forms_form_id_seq', 100);

INSERT INTO form_editors (form_id, staff_id) VALUES (1, 2), (2, 2);

INSERT INTO form_fields (form_id, field_key, label, is_personal, sort_order) VALUES
  (1, 'full_name',    '氏名',           TRUE,  1),
  (1, 'phone',        '電話番号',       TRUE,  2),
  (1, 'city',         '居住市区町村',   TRUE,  3),
  (1, 'organization', '所属組織名',     TRUE,  4),
  (1, 'session',      '参加希望の回',   FALSE, 5),
  (2, 'satisfaction', '満足度',         FALSE, 1),
  (2, 'comment',      '感想',           FALSE, 2);

INSERT INTO form_responses (form_id, answers) VALUES
  (1, '{"full_name": "山田 太郎", "phone": "090-0000-0011", "city": "東京都サンプル区", "organization": "サンプル第一町内会", "session": "第1回"}'),
  (1, '{"full_name": "佐藤 花子", "phone": "090-0000-0012", "city": "東京都サンプル区", "organization": "サンプル第二町内会", "session": "第1回"}'),
  (1, '{"full_name": "鈴木 一郎", "phone": "090-0000-0013", "city": "東京都サンプル市", "organization": "サンプル地区連絡会", "session": "第2回"}'),
  (1, '{"full_name": "伊藤 美咲", "phone": "090-0000-0014", "city": "東京都サンプル町", "organization": "サンプル自治会", "session": "第2回"}'),
  (1, '{"full_name": "渡辺 健太", "phone": "090-0000-0015", "city": "東京都サンプル区", "organization": "サンプル見守り隊", "session": "第1回"}'),
  (1, '{"full_name": "中村 彩",   "phone": "090-0000-0016", "city": "東京都サンプル村", "organization": "サンプル婦人会",   "session": "第2回"}'),
  (2, '{"satisfaction": "満足",     "comment": "架空の感想コメントA"}'),
  (2, '{"satisfaction": "やや満足", "comment": "架空の感想コメントB"}');

-- 権限設定の不備：アプリ接続ロールが全テーブル（監査記録を含む）を更新・削除できる
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO lab_form_app;
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO lab_form_app;
