-- 教材用のナースコールサーバーの DB（架空データのみ）
-- 患者の行はここには入れない。患者マスタ（registry）からの自動連携で入る。

CREATE ROLE nc_app LOGIN PASSWORD 'nc_app_demo_pass';

-- 修正（データ最小化）：ナースコールの業務に要る項目だけを持つ（教材の仮定：入院中の患者の患者ID・表示名・病棟・ベッド）。
-- 住所・電話番号・生年月日・性別の列は作らない。退院した患者の行は連携の remove で消す。
CREATE TABLE nc_patients (
    patient_id   text PRIMARY KEY CHECK (patient_id ~ '^P-[0-9]{4}$'),
    display_name text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 64),
    ward_code    text NOT NULL CHECK (ward_code ~ '^W[0-9]{1,2}$'),
    bed_code     text NOT NULL UNIQUE CHECK (bed_code ~ '^W[0-9]{1,2}-[0-9]{3}[A-D]$'),
    synced_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE nc_calls (
    call_id      serial PRIMARY KEY,
    bed_code     text NOT NULL,
    call_kind    text NOT NULL CHECK (call_kind IN ('normal', 'toilet', 'emergency')),
    acknowledged boolean NOT NULL DEFAULT false,
    created_at   timestamptz NOT NULL DEFAULT now()
);

GRANT SELECT, INSERT, UPDATE, DELETE ON nc_patients, nc_calls TO nc_app;
GRANT USAGE, SELECT ON SEQUENCE nc_calls_call_id_seq TO nc_app;
