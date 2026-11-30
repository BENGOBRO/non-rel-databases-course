CREATE EXTENSION IF NOT EXISTS pg_trgm;

-- Метаданные документов. Содержимое файлов хранится в MinIO, здесь — ссылки на объекты.
CREATE TABLE documents (
    id              uuid PRIMARY KEY,
    title           text        NOT NULL,
    doc_type        text        NOT NULL CHECK (doc_type IN ('contract', 'invoice', 'act', 'order', 'memo', 'scan')),
    department      text        NOT NULL,
    author          text        NOT NULL,
    status          text        NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'signed', 'deleted')),
    current_version int         NOT NULL DEFAULT 1,
    s3_key          text        NOT NULL UNIQUE,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    signed_at       timestamptz,
    retain_until    timestamptz
);

CREATE TABLE document_versions (
    document_id   uuid        NOT NULL REFERENCES documents (id),
    version       int         NOT NULL,
    bucket        text        NOT NULL,
    s3_version_id text        NOT NULL,
    size_bytes    bigint      NOT NULL,
    sha256        char(64)    NOT NULL,
    content_type  text        NOT NULL,
    filename      text        NOT NULL,
    uploaded_by   text        NOT NULL,
    created_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (document_id, version)
);

-- Журнал действий с документами: кто, что и когда сделал
CREATE TABLE audit_log (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    document_id uuid        NOT NULL,
    action      text        NOT NULL,
    actor       text        NOT NULL,
    details     jsonb,
    at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX documents_dept_type_idx ON documents (department, doc_type, created_at DESC) WHERE status <> 'deleted';
CREATE INDEX documents_created_idx   ON documents (created_at DESC) WHERE status <> 'deleted';
CREATE INDEX documents_title_trgm    ON documents USING gin (lower(title) gin_trgm_ops);
CREATE INDEX audit_document_idx      ON audit_log (document_id, at);
