"""Сервис документооборота: метаданные в PostgreSQL, файлы в MinIO (S3)."""

import base64
import hashlib
import logging
import os
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from typing import Annotated
from urllib.parse import quote

import anyio.to_thread
import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError
from fastapi import FastAPI, File, Form, HTTPException, Query, Request, Response, UploadFile
from fastapi.responses import JSONResponse, RedirectResponse, StreamingResponse
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

DATABASE_URL = os.environ["DATABASE_URL"]
S3_ENDPOINT = os.environ["S3_ENDPOINT"]
S3_PUBLIC_ENDPOINT = os.environ.get("S3_PUBLIC_ENDPOINT", S3_ENDPOINT)
S3_ACCESS_KEY = os.environ["S3_ACCESS_KEY"]
S3_SECRET_KEY = os.environ["S3_SECRET_KEY"]
PRESIGN_TTL = int(os.environ.get("PRESIGN_TTL", "300"))
DB_POOL_SIZE = int(os.environ.get("DB_POOL_SIZE", "10"))
THREADS = int(os.environ.get("THREADS", "64"))

DOCS_BUCKET = "documents"
ARCHIVE_BUCKET = "archive"
PART_SIZE = 16 * 1024 * 1024        # файлы больше — составной загрузкой (multipart)
MAX_SIZE = 200 * 1024 * 1024
CHUNK = 1024 * 1024
DOC_TYPES = {"contract", "invoice", "act", "order", "memo", "scan"}

log = logging.getLogger("docflow")

LATENCY_BUCKETS = (0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30)
SIZE_BUCKETS = (16e3, 64e3, 256e3, 1e6, 4e6, 16e6, 64e6, 256e6)

HTTP_REQUESTS = Counter("docflow_http_requests_total", "HTTP requests", ["method", "route", "status"])
HTTP_LATENCY = Histogram("docflow_http_request_duration_seconds", "HTTP request latency",
                         ["method", "route"], buckets=LATENCY_BUCKETS)
UPLOAD_LATENCY = Histogram("docflow_upload_duration_seconds", "Upload latency by file size class",
                           ["size_class"], buckets=LATENCY_BUCKETS)
UPLOAD_SIZE = Histogram("docflow_upload_size_bytes", "Uploaded file size", buckets=SIZE_BUCKETS)
TRANSFER_BYTES = Counter("docflow_transfer_bytes_total", "Bytes passed through the service", ["direction"])
S3_LATENCY = Histogram("docflow_s3_request_duration_seconds", "S3 call latency seen by the service",
                       ["op"], buckets=LATENCY_BUCKETS)
S3_ERRORS = Counter("docflow_s3_errors_total", "S3 call errors", ["op", "code"])
DOC_EVENTS = Counter("docflow_document_events_total", "Document operations", ["event"])
ORPHANS = Counter("docflow_orphan_versions_total", "Object versions written without metadata")
INTEGRITY = Counter("docflow_integrity_checks_total", "Checksum verification results", ["result"])

s3 = boto3.client(
    "s3", endpoint_url=S3_ENDPOINT, aws_access_key_id=S3_ACCESS_KEY, aws_secret_access_key=S3_SECRET_KEY,
    region_name="us-east-1",
    config=Config(signature_version="s3v4", s3={"addressing_style": "path"}, max_pool_connections=THREADS,
                  connect_timeout=2, read_timeout=30, retries={"mode": "standard", "max_attempts": 3}),
)
# Ссылки подписываются локально, без обращения к MinIO, но под адресом, который видит клиент
presigner = boto3.client(
    "s3", endpoint_url=S3_PUBLIC_ENDPOINT, aws_access_key_id=S3_ACCESS_KEY, aws_secret_access_key=S3_SECRET_KEY,
    region_name="us-east-1", config=Config(signature_version="s3v4", s3={"addressing_style": "path"}),
)
pool = ConnectionPool(DATABASE_URL, min_size=2, max_size=DB_POOL_SIZE, timeout=5, open=False,
                      kwargs={"row_factory": dict_row, "autocommit": False})


class S3Call:
    """Замер задержки и учёт ошибок одного вызова S3."""

    def __init__(self, op: str):
        self.op = op

    def __enter__(self):
        self.start = time.perf_counter()

    def __exit__(self, exc_type, exc, tb):
        S3_LATENCY.labels(self.op).observe(time.perf_counter() - self.start)
        if exc is None:
            return False
        if isinstance(exc, ClientError):
            code = exc.response.get("Error", {}).get("Code", "unknown")
            S3_ERRORS.labels(self.op, code).inc()
            if code in ("NoSuchKey", "NoSuchVersion"):
                raise HTTPException(404, "версия удалена из хранилища") from exc
            if exc.response.get("ResponseMetadata", {}).get("HTTPStatusCode", 500) < 500 and code != "SlowDown":
                log.warning("s3 %s rejected: %s", self.op, code)
                raise HTTPException(502, f"хранилище отклонило запрос: {code}") from exc
        elif isinstance(exc, BotoCoreError):
            S3_ERRORS.labels(self.op, type(exc).__name__).inc()
        else:
            return False
        log.warning("s3 %s failed: %r", self.op, exc)
        raise HTTPException(503, "хранилище недоступно") from exc


@asynccontextmanager
async def lifespan(_: FastAPI):
    anyio.to_thread.current_default_thread_limiter().total_tokens = THREADS
    pool.open(wait=True, timeout=30)
    yield
    pool.close()


app = FastAPI(title="Документооборот", lifespan=lifespan)


@app.middleware("http")
async def metrics_middleware(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        path = route.path if route else "other"
        if path not in ("/metrics", "/health"):
            HTTP_REQUESTS.labels(request.method, path, str(status)).inc()
            HTTP_LATENCY.labels(request.method, path).observe(time.perf_counter() - start)


def size_class(size: int) -> str:
    if size < 1024 * 1024:
        return "small"
    if size < PART_SIZE:
        return "medium"
    return "large"


def hash_upload(file: UploadFile) -> tuple[int, bytes]:
    digest, size = hashlib.sha256(), 0
    f = file.file
    f.seek(0)
    while chunk := f.read(CHUNK):
        digest.update(chunk)
        size += len(chunk)
    f.seek(0)
    return size, digest.digest()


def put_object(key: str, file: UploadFile, size: int, sha256: bytes, metadata: dict) -> str:
    """Записывает файл в бакет documents, возвращает VersionId.

    MinIO сверяет контрольную сумму SHA-256 и отклоняет запись, если файл повреждён по дороге.
    Большие файлы загружаются частями по 16 МиБ: часть можно повторить, не начиная заново.
    """
    content_type = file.content_type or "application/octet-stream"
    if size < PART_SIZE:
        with S3Call("PutObject"):
            r = s3.put_object(Bucket=DOCS_BUCKET, Key=key, Body=file.file, ContentLength=size,
                              ContentType=content_type, Metadata=metadata,
                              ChecksumSHA256=base64.b64encode(sha256).decode())
        return r["VersionId"]

    with S3Call("CreateMultipartUpload"):
        mpu = s3.create_multipart_upload(Bucket=DOCS_BUCKET, Key=key, ContentType=content_type,
                                         Metadata=metadata, ChecksumAlgorithm="SHA256")
    upload_id, parts = mpu["UploadId"], []
    try:
        for number in range(1, (size + PART_SIZE - 1) // PART_SIZE + 1):
            body = file.file.read(PART_SIZE)
            with S3Call("UploadPart"):
                r = s3.upload_part(Bucket=DOCS_BUCKET, Key=key, UploadId=upload_id, PartNumber=number,
                                   Body=body, ChecksumAlgorithm="SHA256")
            parts.append({"PartNumber": number, "ETag": r["ETag"], "ChecksumSHA256": r["ChecksumSHA256"]})
        with S3Call("CompleteMultipartUpload"):
            r = s3.complete_multipart_upload(Bucket=DOCS_BUCKET, Key=key, UploadId=upload_id,
                                             MultipartUpload={"Parts": parts})
        return r["VersionId"]
    except BaseException:
        try:
            s3.abort_multipart_upload(Bucket=DOCS_BUCKET, Key=key, UploadId=upload_id)
        except (BotoCoreError, ClientError):
            pass  # незавершённые загрузки удалит правило жизненного цикла
        raise


def discard_version(key: str, version_id: str, new_document: bool) -> None:
    """Компенсация: файл записан, а метаданные — нет.

    Удалять версии безвозвратно сервису запрещено. Новый документ скрывается маркером удаления,
    лишняя версия существующего документа остаётся в истории: БД ссылается на версии по VersionId.
    """
    ORPHANS.inc()
    log.error("metadata not saved, orphan version %s %s", key, version_id)
    if new_document:
        try:
            with S3Call("DeleteObject"):
                s3.delete_object(Bucket=DOCS_BUCKET, Key=key)
        except HTTPException:
            pass


def store_file(key: str, file: UploadFile, doc_id: uuid.UUID, version: int) -> dict:
    start = time.perf_counter()
    size, sha256 = hash_upload(file)
    if size == 0:
        raise HTTPException(400, "пустой файл")
    if size > MAX_SIZE:
        raise HTTPException(413, "файл больше 200 МиБ")
    filename = file.filename or "document"
    metadata = {"document-id": str(doc_id), "version": str(version), "sha256": sha256.hex(),
                "filename": quote(filename)}
    version_id = put_object(key, file, size, sha256, metadata)
    UPLOAD_LATENCY.labels(size_class(size)).observe(time.perf_counter() - start)
    UPLOAD_SIZE.observe(size)
    TRANSFER_BYTES.labels("upload").inc(size)
    return {"bucket": DOCS_BUCKET, "s3_version_id": version_id, "size_bytes": size, "sha256": sha256.hex(),
            "content_type": file.content_type or "application/octet-stream", "filename": filename}


def insert_version(cur, doc_id, version: int, f: dict, actor: str) -> None:
    cur.execute(
        """INSERT INTO document_versions (document_id, version, bucket, s3_version_id, size_bytes, sha256,
                                          content_type, filename, uploaded_by)
           VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)""",
        (doc_id, version, f["bucket"], f["s3_version_id"], f["size_bytes"], f["sha256"],
         f["content_type"], f["filename"], actor))


def audit(cur, doc_id, action: str, actor: str, details: str | None = None) -> None:
    cur.execute("INSERT INTO audit_log (document_id, action, actor, details) VALUES (%s, %s, %s, %s)",
                (doc_id, action, actor, details))


def get_document(cur, doc_id: uuid.UUID, lock: bool = False) -> dict:
    cur.execute("SELECT * FROM documents WHERE id = %s" + (" FOR UPDATE" if lock else ""), (doc_id,))
    doc = cur.fetchone()
    if doc is None or doc["status"] == "deleted" and not lock:
        raise HTTPException(404, "документ не найден")
    return doc


@app.post("/documents", status_code=201)
def create_document(file: Annotated[UploadFile, File()], title: Annotated[str, Form(max_length=300)],
                    doc_type: Annotated[str, Form()], department: Annotated[str, Form(pattern=r"^[a-z0-9-]{2,32}$")],
                    author: Annotated[str, Form(max_length=100)]):
    if doc_type not in DOC_TYPES:
        raise HTTPException(422, f"doc_type: одно из {sorted(DOC_TYPES)}")
    doc_id = uuid.uuid7()
    now = datetime.now(timezone.utc)
    key = f"{department}/{now:%Y/%m}/{doc_id}"
    stored = store_file(key, file, doc_id, 1)
    try:
        with pool.connection() as conn, conn.cursor() as cur:
            cur.execute(
                """INSERT INTO documents (id, title, doc_type, department, author, s3_key, created_at, updated_at)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s)""",
                (doc_id, title, doc_type, department, author, key, now, now))
            insert_version(cur, doc_id, 1, stored, author)
            audit(cur, doc_id, "create", author)
    except Exception:
        discard_version(key, stored["s3_version_id"], new_document=True)
        raise
    DOC_EVENTS.labels("created").inc()
    return {"id": str(doc_id), "version": 1, "key": key, "size_bytes": stored["size_bytes"],
            "sha256": stored["sha256"]}


@app.post("/documents/{doc_id}/versions", status_code=201)
def add_version(doc_id: uuid.UUID, file: Annotated[UploadFile, File()], author: Annotated[str, Form(max_length=100)]):
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id)
    if doc["status"] == "signed":
        raise HTTPException(409, "документ подписан, изменения запрещены")
    stored = store_file(doc["s3_key"], file, doc_id, doc["current_version"] + 1)
    try:
        with pool.connection() as conn, conn.cursor() as cur:
            doc = get_document(cur, doc_id, lock=True)
            if doc["status"] != "draft":
                raise HTTPException(409, "документ подписан или удалён")
            version = doc["current_version"] + 1
            insert_version(cur, doc_id, version, stored, author)
            cur.execute("UPDATE documents SET current_version = %s, updated_at = now() WHERE id = %s",
                        (version, doc_id))
            audit(cur, doc_id, "new_version", author, f'{{"version": {version}}}')
    except Exception:
        discard_version(doc["s3_key"], stored["s3_version_id"], new_document=False)
        raise
    DOC_EVENTS.labels("version").inc()
    return {"id": str(doc_id), "version": version, "size_bytes": stored["size_bytes"], "sha256": stored["sha256"]}


@app.get("/documents")
def list_documents(department: str | None = None, doc_type: str | None = None, status: str | None = None,
                   q: Annotated[str | None, Query(max_length=100)] = None,
                   limit: Annotated[int, Query(ge=1, le=1000)] = 50, offset: Annotated[int, Query(ge=0)] = 0):
    where, args = ["status <> 'deleted'"], []
    for column, value in (("department", department), ("doc_type", doc_type), ("status", status)):
        if value:
            where.append(f"{column} = %s")
            args.append(value)
    if q:
        where.append("lower(title) LIKE %s")
        args.append(f"%{q.lower()}%")
    with pool.connection() as conn, conn.cursor() as cur:
        cur.execute(
            f"""SELECT id, title, doc_type, department, author, status, current_version, created_at, updated_at
                  FROM documents WHERE {' AND '.join(where)}
                 ORDER BY created_at DESC LIMIT %s OFFSET %s""", (*args, limit, offset))
        return cur.fetchall()


@app.get("/documents/{doc_id}")
def document_card(doc_id: uuid.UUID):
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id)
        cur.execute("""SELECT version, bucket, s3_version_id, size_bytes, sha256, content_type, filename,
                              uploaded_by, created_at
                         FROM document_versions WHERE document_id = %s ORDER BY version""", (doc_id,))
        doc["versions"] = cur.fetchall()
    return doc


def resolve_version(doc_id: uuid.UUID, version: int | None, action: str) -> dict:
    """Находит объект нужной версии и пишет обращение в журнал."""
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id)
        version = version or doc["current_version"]
        cur.execute("SELECT * FROM document_versions WHERE document_id = %s AND version = %s", (doc_id, version))
        v = cur.fetchone()
        if v is None:
            raise HTTPException(404, "версия не найдена")
        audit(cur, doc_id, action, "api", f'{{"version": {version}}}')
    v["key"] = doc["s3_key"]
    return v


def content_disposition(filename: str) -> str:
    return f"attachment; filename*=UTF-8''{quote(filename)}"


@app.get("/documents/{doc_id}/download")
def download_link(doc_id: uuid.UUID, version: int | None = None):
    """Временная подписанная ссылка: файл идёт клиенту напрямую из MinIO, минуя сервис."""
    v = resolve_version(doc_id, version, "download")
    url = presigner.generate_presigned_url(
        "get_object", ExpiresIn=PRESIGN_TTL,
        Params={"Bucket": v["bucket"], "Key": v["key"], "VersionId": v["s3_version_id"],
                "ResponseContentDisposition": content_disposition(v["filename"])})
    DOC_EVENTS.labels("download_link").inc()
    return RedirectResponse(url, status_code=307)


@app.get("/documents/{doc_id}/content")
def download_proxy(doc_id: uuid.UUID, version: int | None = None):
    """Выдача файла через сервис — для сравнения со ссылками."""
    v = resolve_version(doc_id, version, "download")
    with S3Call("GetObject"):
        obj = s3.get_object(Bucket=v["bucket"], Key=v["key"], VersionId=v["s3_version_id"])

    def stream():
        try:
            for chunk in obj["Body"].iter_chunks(CHUNK):
                TRANSFER_BYTES.labels("download_proxy").inc(len(chunk))
                yield chunk
        finally:
            obj["Body"].close()

    DOC_EVENTS.labels("download_proxy").inc()
    return StreamingResponse(stream(), media_type=v["content_type"],
                             headers={"Content-Length": str(v["size_bytes"]),
                                      "Content-Disposition": content_disposition(v["filename"])})


@app.post("/documents/{doc_id}/sign")
def sign_document(doc_id: uuid.UUID, actor: Annotated[str, Form(max_length=100)] = "api"):
    """Подписанный документ копируется в архив с Object Lock и больше не меняется."""
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id)
        if doc["status"] != "draft":
            raise HTTPException(409, "документ уже подписан")
        cur.execute("SELECT * FROM document_versions WHERE document_id = %s AND version = %s",
                    (doc_id, doc["current_version"]))
        v = cur.fetchone()
    with S3Call("CopyObject"):
        r = s3.copy_object(Bucket=ARCHIVE_BUCKET, Key=doc["s3_key"],
                           CopySource={"Bucket": DOCS_BUCKET, "Key": doc["s3_key"], "VersionId": v["s3_version_id"]},
                           MetadataDirective="COPY")
    archive_version = r["VersionId"]
    with S3Call("GetObjectRetention"):
        retain_until = s3.get_object_retention(Bucket=ARCHIVE_BUCKET, Key=doc["s3_key"],
                                               VersionId=archive_version)["Retention"]["RetainUntilDate"]
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id, lock=True)
        if doc["status"] != "draft":
            raise HTTPException(409, "документ уже подписан")
        version = doc["current_version"] + 1
        insert_version(cur, doc_id, version, {**v, "bucket": ARCHIVE_BUCKET, "s3_version_id": archive_version}, actor)
        cur.execute("""UPDATE documents SET status = 'signed', current_version = %s, signed_at = now(),
                              retain_until = %s, updated_at = now() WHERE id = %s""", (version, retain_until, doc_id))
        audit(cur, doc_id, "sign", actor, f'{{"retain_until": "{retain_until.isoformat()}"}}')
    DOC_EVENTS.labels("signed").inc()
    return {"id": str(doc_id), "status": "signed", "version": version, "retain_until": retain_until}


@app.delete("/documents/{doc_id}", status_code=204)
def delete_document(doc_id: uuid.UUID, actor: str = "api"):
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id, lock=True)
        if doc["status"] == "signed":
            raise HTTPException(409, f"документ подписан и хранится до {doc['retain_until']:%Y-%m-%d}")
        if doc["status"] == "deleted":
            raise HTTPException(404, "документ не найден")
        # без VersionId MinIO ставит маркер удаления, все версии остаются и документ можно восстановить
        with S3Call("DeleteObject"):
            s3.delete_object(Bucket=DOCS_BUCKET, Key=doc["s3_key"])
        cur.execute("UPDATE documents SET status = 'deleted', updated_at = now() WHERE id = %s", (doc_id,))
        audit(cur, doc_id, "delete", actor)
    DOC_EVENTS.labels("deleted").inc()
    return Response(status_code=204)


@app.post("/documents/{doc_id}/restore")
def restore_document(doc_id: uuid.UUID, actor: Annotated[str, Form(max_length=100)] = "api"):
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id, lock=True)
        if doc["status"] != "deleted":
            raise HTTPException(409, "документ не удалён")
        cur.execute("SELECT * FROM document_versions WHERE document_id = %s AND version = %s",
                    (doc_id, doc["current_version"]))
        v = cur.fetchone()
        # последняя версия копируется поверх маркера удаления и становится текущей;
        # маркер и прежние версии остаются в истории
        with S3Call("CopyObject"):
            r = s3.copy_object(Bucket=DOCS_BUCKET, Key=doc["s3_key"], MetadataDirective="COPY",
                               CopySource={"Bucket": DOCS_BUCKET, "Key": doc["s3_key"], "VersionId": v["s3_version_id"]})
        version = doc["current_version"] + 1
        insert_version(cur, doc_id, version, {**v, "s3_version_id": r["VersionId"]}, actor)
        cur.execute("""UPDATE documents SET status = 'draft', current_version = %s, updated_at = now()
                        WHERE id = %s""", (version, doc_id))
        audit(cur, doc_id, "restore", actor, f'{{"from_version": {v["version"]}}}')
    DOC_EVENTS.labels("restored").inc()
    return {"id": str(doc_id), "status": "draft", "version": version}


@app.post("/documents/{doc_id}/verify")
def verify_document(doc_id: uuid.UUID):
    """Читает все версии из хранилища и сверяет SHA-256 с метаданными."""
    with pool.connection() as conn, conn.cursor() as cur:
        doc = get_document(cur, doc_id)
        cur.execute("SELECT * FROM document_versions WHERE document_id = %s ORDER BY version", (doc_id,))
        versions = cur.fetchall()
    result = []
    for v in versions:
        digest = hashlib.sha256()
        with S3Call("GetObject"):
            obj = s3.get_object(Bucket=v["bucket"], Key=doc["s3_key"], VersionId=v["s3_version_id"])
            for chunk in obj["Body"].iter_chunks(CHUNK):
                digest.update(chunk)
        ok = digest.hexdigest() == v["sha256"]
        INTEGRITY.labels("ok" if ok else "mismatch").inc()
        result.append({"version": v["version"], "bucket": v["bucket"], "ok": ok})
    return {"id": str(doc_id), "ok": all(r["ok"] for r in result), "versions": result}


@app.get("/stats")
def stats():
    with pool.connection() as conn, conn.cursor() as cur:
        cur.execute("""SELECT d.status, count(DISTINCT d.id) AS documents, count(*) AS versions,
                              sum(v.size_bytes) AS bytes
                         FROM documents d JOIN document_versions v ON v.document_id = d.id
                        GROUP BY d.status ORDER BY d.status""")
        return cur.fetchall()


@app.get("/health")
def health():
    state = {}
    try:
        with pool.connection() as conn:
            conn.execute("SELECT 1")
        state["db"] = "ok"
    except Exception as exc:  # noqa: BLE001
        state["db"] = type(exc).__name__
    try:
        s3.head_bucket(Bucket=DOCS_BUCKET)
        state["s3"] = "ok"
    except (BotoCoreError, ClientError) as exc:
        state["s3"] = type(exc).__name__
    code = 200 if all(v == "ok" for v in state.values()) else 503
    return JSONResponse(state, status_code=code)


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
