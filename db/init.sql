-- 教材用のナースコールサーバーの DB（架空データのみ）
-- 患者の行はここには入れない。患者マスタ（registry）からの自動連携で入る。

CREATE ROLE nc_app LOGIN PASSWORD 'nc_app_demo_pass';

-- 問題（データ最小化）：連携元から届いた患者基本情報を、入院の有無も項目も問わずそのまま保存する表
CREATE TABLE nc_patients (
    patient_id       text PRIMARY KEY,
    full_name        text NOT NULL,
    sex              text,
    birth_date       date,
    address          text,
    phone            text,
    admission_status text,
    ward_code        text,
    bed_code         text,
    synced_at        timestamptz NOT NULL DEFAULT now()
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
