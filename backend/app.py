from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import sqlite3
import time
import uuid
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

from fastapi import (
    Depends,
    FastAPI,
    Header,
    HTTPException,
    Query,
    WebSocket,
    WebSocketDisconnect,
)
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, Field

ALLOWED_MIME_PREFIXES = (
    "image/",
    "application/pdf",
    "text/plain",
    "application/zip",
    "application/octet-stream",
)
MAX_ATTACHMENT_BYTES = 5 * 1024 * 1024  # 5 MB
HEARTBEAT_TTL_SECONDS = 65
MIN_AUTH_SECRET_LENGTH = 32
_KNOWN_WEAK_SECRETS = frozenset(
    {
        "local-dev-only-secret-change-in-prod",
        "changeme",
        "secret",
        "dev-secret",
        "default",
        "test-secret",
    }
)
_DEFAULT_DEV_ORIGINS = (
    "http://localhost",
    "http://127.0.0.1",
    "http://localhost:8080",
    "http://127.0.0.1:8080",
    "http://10.0.2.2",
)


def validate_auth_secret(raw_secret: str | None) -> str:
    secret = (raw_secret or "").strip()
    if len(secret) < MIN_AUTH_SECRET_LENGTH:
        raise RuntimeError(
            "CHAT_AUTH_SECRET no configurado o demasiado corto: "
            f"se requieren al menos {MIN_AUTH_SECRET_LENGTH} caracteres."
        )
    if secret.lower() in _KNOWN_WEAK_SECRETS or len(set(secret)) < 8:
        raise RuntimeError(
            "CHAT_AUTH_SECRET inválido o con entropía insuficiente."
        )
    return secret


def resolve_cors_origins(
    raw_origins: str | None,
    *,
    app_env: str,
) -> list[str]:
    env_norm = app_env.strip().lower()
    parsed = [
        item.strip()
        for item in (raw_origins or "").split(",")
        if item.strip()
    ]
    if any(origin == "*" for origin in parsed):
        raise RuntimeError(
            "CHAT_ALLOWED_ORIGINS no debe incluir el comodín '*'."
        )
    if env_norm == "production":
        if not parsed:
            raise RuntimeError(
                "CHAT_ALLOWED_ORIGINS es obligatorio en producción."
            )
        return parsed
    return parsed or list(_DEFAULT_DEV_ORIGINS)


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def _b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _b64url_decode(data: str) -> bytes:
    padding = "=" * (-len(data) % 4)
    return base64.urlsafe_b64decode(data + padding)


def hash_password(password: str, salt_hex: str | None = None) -> str:
    salt = bytes.fromhex(salt_hex) if salt_hex else secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, 120_000)
    return f"{salt.hex()}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    parts = stored.split("$", 1)
    if len(parts) != 2:
        return False
    candidate = hash_password(password, salt_hex=parts[0])
    return hmac.compare_digest(candidate, stored)


def create_access_token(
    user_id: str,
    email: str,
    name: str,
    secret: str,
    ttl_seconds: int = 86_400 * 7,
) -> str:
    payload = {
        "sub": user_id,
        "email": email,
        "name": name,
        "iat": int(time.time()),
        "exp": int(time.time()) + ttl_seconds,
    }
    body = _b64url_encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    sig = _b64url_encode(
        hmac.new(secret.encode("utf-8"), body.encode("ascii"), hashlib.sha256).digest()
    )
    return f"{body}.{sig}"


def decode_access_token(token: str, secret: str) -> dict[str, Any]:
    parts = token.split(".")
    if len(parts) != 2:
        raise HTTPException(status_code=401, detail="Token con formato inválido.")
    body, sig = parts
    expected_sig = _b64url_encode(
        hmac.new(secret.encode("utf-8"), body.encode("ascii"), hashlib.sha256).digest()
    )
    if not hmac.compare_digest(sig, expected_sig):
        raise HTTPException(status_code=401, detail="Firma de token inválida.")
    try:
        payload = json.loads(_b64url_decode(body).decode("utf-8"))
    except Exception as exc:
        raise HTTPException(status_code=401, detail="Payload de token corrupto.") from exc
    if int(payload.get("exp", 0)) < int(time.time()):
        raise HTTPException(status_code=401, detail="Token expirado.")
    return payload


class RegisterPayload(BaseModel):
    nombre: str = Field(min_length=2, max_length=80)
    correo: str = Field(min_length=5, max_length=120)
    password: str = Field(min_length=6, max_length=128)
    foto_perfil: str | None = None


class LoginPayload(BaseModel):
    correo: str
    password: str


class DirectConversationPayload(BaseModel):
    other_user_id: str


class GroupConversationPayload(BaseModel):
    nombre: str = Field(min_length=2, max_length=80)
    participant_ids: list[str] = Field(default_factory=list)


class AddParticipantPayload(BaseModel):
    user_id: str


class AttachmentUploadPayload(BaseModel):
    conversacion_id: str
    nombre: str = Field(min_length=1, max_length=180)
    mime_type: str = Field(default="application/octet-stream", max_length=100)
    datos_base64: str


class CreateInvitePayload(BaseModel):
    expires_in_minutes: int = Field(default=1440, ge=1, le=43200)
    requiere_aprobacion: bool = False


class EditMessageRestPayload(BaseModel):
    contenido: str = Field(min_length=1, max_length=4000)


class ConnectionEntry:
    def __init__(self, websocket: WebSocket, user_id: str) -> None:
        self.websocket = websocket
        self.user_id = user_id
        self.last_seen = time.monotonic()


class RealtimeConnectionManager:
    def __init__(self, heartbeat_ttl_seconds: float = HEARTBEAT_TTL_SECONDS) -> None:
        self._connections: dict[str, list[ConnectionEntry]] = {}
        self._heartbeat_ttl_seconds = heartbeat_ttl_seconds

    def register(self, user_id: str, websocket: WebSocket) -> ConnectionEntry:
        entry = ConnectionEntry(websocket=websocket, user_id=user_id)
        self._connections.setdefault(user_id, []).append(entry)
        return entry

    def unregister(self, entry: ConnectionEntry) -> bool:
        bucket = self._connections.get(entry.user_id)
        if not bucket:
            return False
        if entry in bucket:
            bucket.remove(entry)
        if not bucket:
            self._connections.pop(entry.user_id, None)
            return True
        return False

    def touch(self, entry: ConnectionEntry) -> None:
        entry.last_seen = time.monotonic()

    def is_online(self, user_id: str) -> bool:
        bucket = self._connections.get(user_id, [])
        now = time.monotonic()
        return any(
            (now - item.last_seen) <= self._heartbeat_ttl_seconds for item in bucket
        )

    async def send_to_user(self, user_id: str, event: dict[str, Any]) -> bool:
        bucket = list(self._connections.get(user_id, []))
        delivered_any = False
        for entry in bucket:
            try:
                await entry.websocket.send_json(event)
                delivered_any = True
            except Exception:
                self.unregister(entry)
        return delivered_any

    async def broadcast_users(
        self,
        user_ids: list[str],
        event: dict[str, Any],
        exclude_user_id: str | None = None,
    ) -> None:
        for uid in set(user_ids):
            if exclude_user_id and uid == exclude_user_id:
                continue
            await self.send_to_user(uid, event)


def create_app(
    db_path: str | Path | None = None,
    media_dir: str | Path | None = None,
    auth_secret: str | None = None,
    heartbeat_ttl_seconds: float = HEARTBEAT_TTL_SECONDS,
    allowed_origins: list[str] | None = None,
    app_env: str | None = None,
) -> FastAPI:
    base_dir = Path(__file__).resolve().parent
    resolved_db = Path(
        db_path or os.environ.get("CHAT_DB_PATH", str(base_dir / "chat.sqlite3"))
    )
    resolved_media = Path(
        media_dir or os.environ.get("CHAT_MEDIA_DIR", str(base_dir / "media"))
    )
    resolved_media.mkdir(parents=True, exist_ok=True)
    resolved_env = (app_env or os.environ.get("APP_ENV", "development")).strip()
    secret = validate_auth_secret(
        auth_secret if auth_secret is not None else os.environ.get("CHAT_AUTH_SECRET")
    )
    cors_origins = (
        resolve_cors_origins(",".join(allowed_origins), app_env=resolved_env)
        if allowed_origins is not None
        else resolve_cors_origins(
            os.environ.get("CHAT_ALLOWED_ORIGINS"), app_env=resolved_env
        )
    )

    manager = RealtimeConnectionManager(heartbeat_ttl_seconds=heartbeat_ttl_seconds)

    def connect_db() -> sqlite3.Connection:
        conn = sqlite3.connect(resolved_db, check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA foreign_keys = ON")
        return conn

    with connect_db() as init_conn:
        init_conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS users (
                id TEXT PRIMARY KEY,
                nombre TEXT NOT NULL,
                correo TEXT NOT NULL UNIQUE,
                password_hash TEXT NOT NULL,
                foto_perfil TEXT,
                fecha_registro TEXT NOT NULL,
                ultimo_acceso TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS conversations (
                id TEXT PRIMARY KEY,
                tipo TEXT NOT NULL CHECK (tipo IN ('individual', 'grupal')),
                nombre TEXT,
                fecha_creacion TEXT NOT NULL,
                ultimo_mensaje TEXT NOT NULL,
                activo INTEGER NOT NULL DEFAULT 1
            );

            CREATE TABLE IF NOT EXISTS participants (
                id TEXT PRIMARY KEY,
                conversacion_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                usuario_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                rol TEXT NOT NULL DEFAULT 'member',
                fecha_ingreso TEXT NOT NULL,
                ultimo_mensaje_leido TEXT,
                UNIQUE(conversacion_id, usuario_id)
            );

            CREATE TABLE IF NOT EXISTS messages (
                id TEXT PRIMARY KEY,
                id_cliente TEXT NOT NULL,
                conversacion_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                remitente_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                contenido TEXT NOT NULL,
                tipo TEXT NOT NULL DEFAULT 'texto',
                archivo_url TEXT,
                archivo_nombre TEXT,
                fecha_creacion TEXT NOT NULL,
                fecha_actualizacion TEXT NOT NULL,
                eliminado INTEGER NOT NULL DEFAULT 0,
                UNIQUE(remitente_id, id_cliente)
            );

            CREATE TABLE IF NOT EXISTS message_receipts (
                mensaje_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
                usuario_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                entregado TEXT,
                leido TEXT,
                PRIMARY KEY (mensaje_id, usuario_id)
            );

            CREATE TABLE IF NOT EXISTS attachments (
                id TEXT PRIMARY KEY,
                conversacion_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                subido_por TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                nombre TEXT NOT NULL,
                mime_type TEXT NOT NULL,
                ruta_disco TEXT NOT NULL,
                tamano INTEGER NOT NULL,
                fecha_creacion TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS group_invites (
                id TEXT PRIMARY KEY,
                conversacion_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                token TEXT NOT NULL UNIQUE,
                creado_por TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                fecha_expiracion TEXT NOT NULL,
                revocada INTEGER NOT NULL DEFAULT 0,
                requiere_aprobacion INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS join_requests (
                conversacion_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                usuario_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                invite_id TEXT NOT NULL REFERENCES group_invites(id) ON DELETE CASCADE,
                estado TEXT NOT NULL DEFAULT 'pending',
                fecha_solicitud TEXT NOT NULL,
                PRIMARY KEY (conversacion_id, usuario_id)
            );
            """
        )

    app = FastAPI(
        title="App 06 — Mensajería WebSocket y Deep Links API",
        version="1.0.0",
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=cors_origins,
        allow_credentials=False,
        allow_methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"],
        allow_headers=["Authorization", "Content-Type", "Accept"],
    )

    def extract_bearer_token(
        authorization: str | None = Header(default=None),
    ) -> str:
        if authorization and authorization.lower().startswith("bearer "):
            token = authorization[7:].strip()
            if token:
                return token
        raise HTTPException(status_code=401, detail="Autenticación requerida.")

    def get_current_user(raw_token: str = Depends(extract_bearer_token)) -> dict[str, Any]:
        claims = decode_access_token(raw_token, secret)
        with connect_db() as conn:
            row = conn.execute(
                "SELECT id, nombre, correo, foto_perfil, fecha_registro, ultimo_acceso FROM users WHERE id = ?",
                (claims["sub"],),
            ).fetchone()
        if not row:
            raise HTTPException(status_code=401, detail="Usuario no encontrado.")
        result = dict(row)
        result["online"] = manager.is_online(result["id"])
        return result

    def get_participant_ids(conn: sqlite3.Connection, conversation_id: str) -> list[str]:
        rows = conn.execute(
            "SELECT usuario_id FROM participants WHERE conversacion_id = ?",
            (conversation_id,),
        ).fetchall()
        return [r["usuario_id"] for r in rows]

    def require_participant(
        conn: sqlite3.Connection, conversation_id: str, user_id: str
    ) -> sqlite3.Row:
        conv = conn.execute(
            "SELECT * FROM conversations WHERE id = ? AND activo = 1",
            (conversation_id,),
        ).fetchone()
        if not conv:
            raise HTTPException(status_code=404, detail="La conversación no existe.")
        member = conn.execute(
            "SELECT * FROM participants WHERE conversacion_id = ? AND usuario_id = ?",
            (conversation_id, user_id),
        ).fetchone()
        if not member:
            raise HTTPException(
                status_code=403,
                detail="Acceso denegado: no perteneces a esta conversación privada.",
            )
        return member

    def compute_unread_count(
        conn: sqlite3.Connection, conversation_id: str, user_id: str
    ) -> int:
        row = conn.execute(
            """
            SELECT COUNT(*) AS total
            FROM messages m
            LEFT JOIN message_receipts r
              ON r.mensaje_id = m.id AND r.usuario_id = ?
            WHERE m.conversacion_id = ?
              AND m.remitente_id != ?
              AND m.eliminado = 0
              AND (r.leido IS NULL)
            """,
            (user_id, conversation_id, user_id),
        ).fetchone()
        return int(row["total"]) if row else 0

    def serialize_message(conn: sqlite3.Connection, msg_row: sqlite3.Row) -> dict[str, Any]:
        sender = conn.execute(
            "SELECT nombre FROM users WHERE id = ?", (msg_row["remitente_id"],)
        ).fetchone()
        receipts = conn.execute(
            "SELECT usuario_id, entregado, leido FROM message_receipts WHERE mensaje_id = ?",
            (msg_row["id"],),
        ).fetchall()
        delivered_by = [r["usuario_id"] for r in receipts if r["entregado"] is not None]
        read_by = [r["usuario_id"] for r in receipts if r["leido"] is not None]
        if read_by:
            overall_status = "read"
        elif delivered_by:
            overall_status = "delivered"
        else:
            overall_status = "sent"
        return {
            "id": msg_row["id"],
            "id_cliente": msg_row["id_cliente"],
            "conversacion_id": msg_row["conversacion_id"],
            "remitente_id": msg_row["remitente_id"],
            "remitente_nombre": sender["nombre"] if sender else "Usuario",
            "contenido": (
                "Mensaje eliminado"
                if int(msg_row["eliminado"]) == 1
                else msg_row["contenido"]
            ),
            "tipo": msg_row["tipo"],
            "archivo_url": (
                None if int(msg_row["eliminado"]) == 1 else msg_row["archivo_url"]
            ),
            "archivo_nombre": (
                None if int(msg_row["eliminado"]) == 1 else msg_row["archivo_nombre"]
            ),
            "fecha_creacion": msg_row["fecha_creacion"],
            "fecha_actualizacion": msg_row["fecha_actualizacion"],
            "eliminado": bool(msg_row["eliminado"]),
            "status": overall_status,
            "delivered_by": delivered_by,
            "read_by": read_by,
        }

    def serialize_conversation(
        conn: sqlite3.Connection, conv_row: sqlite3.Row, viewer_id: str
    ) -> dict[str, Any]:
        participants = conn.execute(
            """
            SELECT u.id, u.nombre, u.correo, u.foto_perfil, p.rol
            FROM participants p
            JOIN users u ON u.id = p.usuario_id
            WHERE p.conversacion_id = ?
            ORDER BY u.nombre ASC
            """,
            (conv_row["id"],),
        ).fetchall()
        participant_list = [
            {
                "id": p["id"],
                "nombre": p["nombre"],
                "correo": p["correo"],
                "foto_perfil": p["foto_perfil"],
                "rol": p["rol"],
                "online": manager.is_online(p["id"]),
            }
            for p in participants
        ]
        last_msg = conn.execute(
            """
            SELECT * FROM messages
            WHERE conversacion_id = ?
            ORDER BY fecha_creacion DESC
            LIMIT 1
            """,
            (conv_row["id"],),
        ).fetchone()

        display_name = conv_row["nombre"]
        if conv_row["tipo"] == "individual":
            peers = [p["nombre"] for p in participant_list if p["id"] != viewer_id]
            display_name = peers[0] if peers else "Chat personal"

        return {
            "id": conv_row["id"],
            "tipo": conv_row["tipo"],
            "nombre": display_name or "Conversación",
            "fecha_creacion": conv_row["fecha_creacion"],
            "ultimo_mensaje": conv_row["ultimo_mensaje"],
            "participants": participant_list,
            "last_message": serialize_message(conn, last_msg) if last_msg else None,
            "unread_count": compute_unread_count(conn, conv_row["id"], viewer_id),
        }

    _SHA256_FINGERPRINT_RE = re.compile(r"^([0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}$")

    def parse_android_sha256_fingerprints(raw: str) -> list[str]:
        fingerprints: list[str] = []
        for item in raw.split(","):
            candidate = item.strip().upper()
            if candidate and _SHA256_FINGERPRINT_RE.match(candidate):
                if candidate not in fingerprints:
                    fingerprints.append(candidate)
        return fingerprints

    @app.get("/health")
    def health() -> dict[str, Any]:
        return {"status": "ok", "timestamp": utc_now_iso()}

    @app.get("/.well-known/assetlinks.json")
    def android_assetlinks() -> JSONResponse:
        package_name = (
            os.environ.get("ANDROID_APP_PACKAGE", "com.edgar.realtimechat").strip()
            or "com.edgar.realtimechat"
        )
        raw_prints = os.environ.get("ANDROID_SHA256_CERT_FINGERPRINTS", "")
        fingerprints = parse_android_sha256_fingerprints(raw_prints)
        payload = [
            {
                "relation": ["delegate_permission/common.handle_all_urls"],
                "target": {
                    "namespace": "android_app",
                    "package_name": package_name,
                    "sha256_cert_fingerprints": fingerprints,
                },
            }
        ]
        return JSONResponse(content=payload, media_type="application/json")

    @app.get("/.well-known/apple-app-site-association")
    def ios_universal_links() -> dict[str, Any]:
        app_id = os.environ.get(
            "IOS_APP_ID", "TEAMID.com.example.realtimeChatDeeplinkApp"
        )
        return {
            "applinks": {
                "apps": [],
                "details": [
                    {
                        "appID": app_id,
                        "paths": ["/chat/*", "/invite/*"],
                    }
                ],
            }
        }

    @app.post("/api/v1/auth/register", status_code=201)
    def register_user(payload: RegisterPayload) -> dict[str, Any]:
        email = payload.correo.strip().lower()
        now = utc_now_iso()
        user_id = str(uuid.uuid4())
        pw_hash = hash_password(payload.password)
        with connect_db() as conn:
            existing = conn.execute(
                "SELECT id FROM users WHERE correo = ?", (email,)
            ).fetchone()
            if existing:
                raise HTTPException(
                    status_code=409, detail="El correo electrónico ya está registrado."
                )
            conn.execute(
                """
                INSERT INTO users (id, nombre, correo, password_hash, foto_perfil, fecha_registro, ultimo_acceso)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    user_id,
                    payload.nombre.strip(),
                    email,
                    pw_hash,
                    payload.foto_perfil,
                    now,
                    now,
                ),
            )
        token = create_access_token(user_id, email, payload.nombre.strip(), secret)
        return {
            "access_token": token,
            "token_type": "bearer",
            "user": {
                "id": user_id,
                "nombre": payload.nombre.strip(),
                "correo": email,
                "foto_perfil": payload.foto_perfil,
                "fecha_registro": now,
                "ultimo_acceso": now,
                "online": False,
            },
        }

    @app.post("/api/v1/auth/login")
    def login_user(payload: LoginPayload) -> dict[str, Any]:
        email = payload.correo.strip().lower()
        now = utc_now_iso()
        with connect_db() as conn:
            row = conn.execute(
                "SELECT * FROM users WHERE correo = ?", (email,)
            ).fetchone()
            if not row or not verify_password(payload.password, row["password_hash"]):
                raise HTTPException(
                    status_code=401, detail="Correo o contraseña incorrectos."
                )
            conn.execute(
                "UPDATE users SET ultimo_acceso = ? WHERE id = ?", (now, row["id"])
            )
        token = create_access_token(row["id"], row["correo"], row["nombre"], secret)
        return {
            "access_token": token,
            "token_type": "bearer",
            "user": {
                "id": row["id"],
                "nombre": row["nombre"],
                "correo": row["correo"],
                "foto_perfil": row["foto_perfil"],
                "fecha_registro": row["fecha_registro"],
                "ultimo_acceso": now,
                "online": manager.is_online(row["id"]),
            },
        }

    @app.get("/api/v1/auth/me")
    def me(user: dict[str, Any] = Depends(get_current_user)) -> dict[str, Any]:
        return user

    @app.get("/api/v1/users")
    def list_users(user: dict[str, Any] = Depends(get_current_user)) -> list[dict[str, Any]]:
        with connect_db() as conn:
            rows = conn.execute(
                "SELECT id, nombre, correo, foto_perfil, fecha_registro, ultimo_acceso FROM users ORDER BY nombre ASC"
            ).fetchall()
        return [
            {
                **dict(r),
                "online": manager.is_online(r["id"]),
                "is_self": r["id"] == user["id"],
            }
            for r in rows
        ]

    @app.get("/api/v1/conversations")
    def list_conversations(
        user: dict[str, Any] = Depends(get_current_user),
    ) -> list[dict[str, Any]]:
        with connect_db() as conn:
            rows = conn.execute(
                """
                SELECT c.*
                FROM conversations c
                JOIN participants p ON p.conversacion_id = c.id
                WHERE p.usuario_id = ? AND c.activo = 1
                ORDER BY c.ultimo_mensaje DESC
                """,
                (user["id"],),
            ).fetchall()
            return [serialize_conversation(conn, r, user["id"]) for r in rows]

    @app.post("/api/v1/conversations/direct", status_code=201)
    async def create_or_get_direct_conversation(
        payload: DirectConversationPayload,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        if payload.other_user_id == user["id"]:
            raise HTTPException(
                status_code=400,
                detail="Selecciona otro usuario para iniciar una conversación individual.",
            )
        now = utc_now_iso()
        with connect_db() as conn:
            other = conn.execute(
                "SELECT id FROM users WHERE id = ?", (payload.other_user_id,)
            ).fetchone()
            if not other:
                raise HTTPException(
                    status_code=404, detail="El usuario destinatario no existe."
                )
            existing = conn.execute(
                """
                SELECT c.*
                FROM conversations c
                JOIN participants p1 ON p1.conversacion_id = c.id AND p1.usuario_id = ?
                JOIN participants p2 ON p2.conversacion_id = c.id AND p2.usuario_id = ?
                WHERE c.tipo = 'individual' AND c.activo = 1
                LIMIT 1
                """,
                (user["id"], payload.other_user_id),
            ).fetchone()
            if existing:
                return serialize_conversation(conn, existing, user["id"])

            conv_id = str(uuid.uuid4())
            conn.execute(
                """
                INSERT INTO conversations (id, tipo, nombre, fecha_creacion, ultimo_mensaje, activo)
                VALUES (?, 'individual', NULL, ?, ?, 1)
                """,
                (conv_id, now, now),
            )
            for uid in (user["id"], payload.other_user_id):
                conn.execute(
                    """
                    INSERT INTO participants (id, conversacion_id, usuario_id, rol, fecha_ingreso)
                    VALUES (?, ?, ?, 'member', ?)
                    """,
                    (str(uuid.uuid4()), conv_id, uid, now),
                )
            created = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            response_for_creator = serialize_conversation(conn, created, user["id"])
            response_for_peer = serialize_conversation(
                conn, created, payload.other_user_id
            )

        await manager.send_to_user(
            payload.other_user_id,
            {"type": "conversation.update", "conversation": response_for_peer},
        )
        return response_for_creator

    @app.post("/api/v1/conversations/groups", status_code=201)
    async def create_group_conversation(
        payload: GroupConversationPayload,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        now = utc_now_iso()
        conv_id = str(uuid.uuid4())
        unique_members = {user["id"], *(uid for uid in payload.participant_ids if uid)}
        with connect_db() as conn:
            for uid in unique_members:
                exists = conn.execute(
                    "SELECT id FROM users WHERE id = ?", (uid,)
                ).fetchone()
                if not exists:
                    raise HTTPException(
                        status_code=404, detail=f"Usuario participante no válido: {uid}"
                    )
            conn.execute(
                """
                INSERT INTO conversations (id, tipo, nombre, fecha_creacion, ultimo_mensaje, activo)
                VALUES (?, 'grupal', ?, ?, ?, 1)
                """,
                (conv_id, payload.nombre.strip(), now, now),
            )
            for uid in unique_members:
                role = "admin" if uid == user["id"] else "member"
                conn.execute(
                    """
                    INSERT INTO participants (id, conversacion_id, usuario_id, rol, fecha_ingreso)
                    VALUES (?, ?, ?, ?, ?)
                    """,
                    (str(uuid.uuid4()), conv_id, uid, role, now),
                )
            conv_row = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            per_user = {
                uid: serialize_conversation(conn, conv_row, uid)
                for uid in unique_members
            }

        for uid, view in per_user.items():
            if uid != user["id"]:
                await manager.send_to_user(
                    uid, {"type": "conversation.update", "conversation": view}
                )
        return per_user[user["id"]]

    @app.post("/api/v1/conversations/{conversation_id}/participants")
    async def add_group_participant(
        conversation_id: str,
        payload: AddParticipantPayload,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        now = utc_now_iso()
        with connect_db() as conn:
            requester = require_participant(conn, conversation_id, user["id"])
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            if conv["tipo"] != "grupal":
                raise HTTPException(
                    status_code=400,
                    detail="Solo las conversaciones grupales admiten nuevos integrantes.",
                )
            if requester["rol"] != "admin":
                raise HTTPException(
                    status_code=403,
                    detail="Solo un administrador del grupo puede agregar participantes.",
                )
            target = conn.execute(
                "SELECT id FROM users WHERE id = ?", (payload.user_id,)
            ).fetchone()
            if not target:
                raise HTTPException(status_code=404, detail="Usuario no encontrado.")
            conn.execute(
                """
                INSERT OR IGNORE INTO participants (id, conversacion_id, usuario_id, rol, fecha_ingreso)
                VALUES (?, ?, ?, 'member', ?)
                """,
                (str(uuid.uuid4()), conversation_id, payload.user_id, now),
            )
            members = get_participant_ids(conn, conversation_id)
            per_user = {
                uid: serialize_conversation(conn, conv, uid) for uid in members
            }
        for uid, view in per_user.items():
            await manager.send_to_user(
                uid, {"type": "conversation.update", "conversation": view}
            )
        return per_user[user["id"]]

    @app.get("/api/v1/conversations/{conversation_id}")
    def get_conversation_authorized(
        conversation_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        with connect_db() as conn:
            require_participant(conn, conversation_id, user["id"])
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            return serialize_conversation(conn, conv, user["id"])

    @app.get("/api/v1/conversations/{conversation_id}/messages")
    def get_conversation_messages(
        conversation_id: str,
        limit: int = Query(default=50, ge=1, le=200),
        before: str | None = Query(default=None),
        since: str | None = Query(default=None),
        user: dict[str, Any] = Depends(get_current_user),
    ) -> list[dict[str, Any]]:
        with connect_db() as conn:
            require_participant(conn, conversation_id, user["id"])
            if since:
                rows = conn.execute(
                    """
                    SELECT * FROM messages
                    WHERE conversacion_id = ?
                      AND (fecha_creacion > ? OR fecha_actualizacion > ?)
                    ORDER BY fecha_creacion ASC
                    LIMIT ?
                    """,
                    (conversation_id, since, since, limit),
                ).fetchall()
            elif before:
                rows = conn.execute(
                    """
                    SELECT * FROM (
                        SELECT * FROM messages
                        WHERE conversacion_id = ? AND fecha_creacion < ?
                        ORDER BY fecha_creacion DESC
                        LIMIT ?
                    ) sub
                    ORDER BY fecha_creacion ASC
                    """,
                    (conversation_id, before, limit),
                ).fetchall()
            else:
                rows = conn.execute(
                    """
                    SELECT * FROM (
                        SELECT * FROM messages
                        WHERE conversacion_id = ?
                        ORDER BY fecha_creacion DESC
                        LIMIT ?
                    ) sub
                    ORDER BY fecha_creacion ASC
                    """,
                    (conversation_id, limit),
                ).fetchall()
            return [serialize_message(conn, r) for r in rows]

    @app.post("/api/v1/attachments", status_code=201)
    def upload_attachment(
        payload: AttachmentUploadPayload,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        mime = payload.mime_type.strip().lower()
        if not any(mime.startswith(prefix) for prefix in ALLOWED_MIME_PREFIXES):
            raise HTTPException(
                status_code=400, detail=f"Tipo de archivo no permitido: {mime}"
            )
        try:
            raw_bytes = base64.b64decode(payload.datos_base64, validate=True)
        except Exception as exc:
            raise HTTPException(
                status_code=400, detail="Codificación base64 inválida."
            ) from exc
        if len(raw_bytes) == 0 or len(raw_bytes) > MAX_ATTACHMENT_BYTES:
            raise HTTPException(
                status_code=400,
                detail="El archivo excede el límite de 5 MB o está vacío.",
            )

        with connect_db() as conn:
            require_participant(conn, payload.conversacion_id, user["id"])
            attachment_id = str(uuid.uuid4())
            safe_ext = Path(payload.nombre).suffix[:12]
            disk_name = f"{attachment_id}{safe_ext}"
            disk_path = resolved_media / disk_name
            disk_path.write_bytes(raw_bytes)
            now = utc_now_iso()
            conn.execute(
                """
                INSERT INTO attachments (id, conversacion_id, subido_por, nombre, mime_type, ruta_disco, tamano, fecha_creacion)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    attachment_id,
                    payload.conversacion_id,
                    user["id"],
                    Path(payload.nombre).name,
                    mime,
                    str(disk_path),
                    len(raw_bytes),
                    now,
                ),
            )
        return {
            "id": attachment_id,
            "conversacion_id": payload.conversacion_id,
            "nombre": Path(payload.nombre).name,
            "mime_type": mime,
            "tamano": len(raw_bytes),
            "archivo_url": f"/api/v1/attachments/{attachment_id}",
        }

    @app.get("/api/v1/attachments/{attachment_id}")
    def download_attachment(
        attachment_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> FileResponse:
        with connect_db() as conn:
            att = conn.execute(
                "SELECT * FROM attachments WHERE id = ?", (attachment_id,)
            ).fetchone()
            if not att:
                raise HTTPException(status_code=404, detail="Archivo no encontrado.")
            require_participant(conn, att["conversacion_id"], user["id"])
        disk_path = Path(att["ruta_disco"])
        if not disk_path.exists():
            raise HTTPException(
                status_code=404, detail="El archivo ya no está disponible en disco."
            )
        return FileResponse(
            path=disk_path,
            media_type=att["mime_type"],
            filename=att["nombre"],
        )

    @app.post("/api/v1/conversations/{conversation_id}/invites", status_code=201)
    def create_group_invite(
        conversation_id: str,
        payload: CreateInvitePayload,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        with connect_db() as conn:
            member = require_participant(conn, conversation_id, user["id"])
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            if conv["tipo"] != "grupal":
                raise HTTPException(
                    status_code=400,
                    detail="Solo se pueden crear invitaciones para grupos.",
                )
            if member["rol"] != "admin":
                raise HTTPException(
                    status_code=403,
                    detail="Solo un administrador del grupo puede generar invitaciones.",
                )
            invite_id = str(uuid.uuid4())
            token = secrets.token_urlsafe(20)
            expires_at = (
                datetime.now(timezone.utc)
                + timedelta(minutes=payload.expires_in_minutes)
            ).isoformat()
            conn.execute(
                """
                INSERT INTO group_invites (id, conversacion_id, token, creado_por, fecha_expiracion, revocada, requiere_aprobacion)
                VALUES (?, ?, ?, ?, ?, 0, ?)
                """,
                (
                    invite_id,
                    conversation_id,
                    token,
                    user["id"],
                    expires_at,
                    1 if payload.requiere_aprobacion else 0,
                ),
            )
        return {
            "id": invite_id,
            "conversacion_id": conversation_id,
            "token": token,
            "fecha_expiracion": expires_at,
            "revocada": False,
            "requiere_aprobacion": payload.requiere_aprobacion,
            "path": f"/invite/{token}",
        }

    @app.post("/api/v1/invites/{invite_token}/revoke")
    def revoke_group_invite(
        invite_token: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        with connect_db() as conn:
            inv = conn.execute(
                "SELECT * FROM group_invites WHERE token = ?", (invite_token,)
            ).fetchone()
            if not inv:
                raise HTTPException(status_code=404, detail="Invitación no encontrada.")
            member = require_participant(conn, inv["conversacion_id"], user["id"])
            if member["rol"] != "admin":
                raise HTTPException(
                    status_code=403,
                    detail="Solo un administrador puede revocar invitaciones.",
                )
            conn.execute(
                "UPDATE group_invites SET revocada = 1 WHERE id = ?", (inv["id"],)
            )
        return {"token": invite_token, "revocada": True}

    @app.post("/api/v1/invites/{invite_token}/accept")
    async def accept_group_invite(
        invite_token: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        now_dt = datetime.now(timezone.utc)
        now = now_dt.isoformat()
        with connect_db() as conn:
            inv = conn.execute(
                "SELECT * FROM group_invites WHERE token = ?", (invite_token,)
            ).fetchone()
            if not inv:
                raise HTTPException(status_code=404, detail="Enlace de invitación inválido.")
            if int(inv["revocada"]) == 1:
                raise HTTPException(
                    status_code=410, detail="Esta invitación ha sido revocada."
                )
            exp_dt = datetime.fromisoformat(inv["fecha_expiracion"])
            if exp_dt < now_dt:
                raise HTTPException(
                    status_code=410, detail="Esta invitación ha expirado."
                )
            conv_id = inv["conversacion_id"]
            already = conn.execute(
                "SELECT * FROM participants WHERE conversacion_id = ? AND usuario_id = ?",
                (conv_id, user["id"]),
            ).fetchone()
            if already:
                return {
                    "status": "already_member",
                    "conversacion_id": conv_id,
                }
            if int(inv["requiere_aprobacion"]) == 1:
                existing_req = conn.execute(
                    """
                    SELECT * FROM join_requests
                    WHERE conversacion_id = ? AND usuario_id = ?
                    """,
                    (conv_id, user["id"]),
                ).fetchone()
                if existing_req:
                    req_status = existing_req["estado"]
                    if req_status == "rejected":
                        return {
                            "status": "rejected",
                            "conversacion_id": conv_id,
                        }
                    if req_status == "pending":
                        return {
                            "status": "pending_approval",
                            "conversacion_id": conv_id,
                        }
                conn.execute(
                    """
                    INSERT OR REPLACE INTO join_requests (conversacion_id, usuario_id, invite_id, estado, fecha_solicitud)
                    VALUES (?, ?, ?, 'pending', ?)
                    """,
                    (conv_id, user["id"], inv["id"], now),
                )
                return {
                    "status": "pending_approval",
                    "conversacion_id": conv_id,
                }

            conn.execute(
                """
                INSERT INTO participants (id, conversacion_id, usuario_id, rol, fecha_ingreso)
                VALUES (?, ?, ?, 'member', ?)
                """,
                (str(uuid.uuid4()), conv_id, user["id"], now),
            )
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            members = get_participant_ids(conn, conv_id)
            per_user = {
                uid: serialize_conversation(conn, conv, uid) for uid in members
            }

        for uid, view in per_user.items():
            await manager.send_to_user(
                uid, {"type": "conversation.update", "conversation": view}
            )
        return {
            "status": "joined",
            "conversacion_id": conv_id,
        }

    @app.get("/api/v1/conversations/{conversation_id}/join-requests")
    def list_join_requests(
        conversation_id: str,
        estado: str = "pending",
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        with connect_db() as conn:
            member = require_participant(conn, conversation_id, user["id"])
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            if conv["tipo"] != "grupal":
                raise HTTPException(
                    status_code=400,
                    detail="Solo los grupos gestionan solicitudes de incorporación.",
                )
            if member["rol"] != "admin":
                raise HTTPException(
                    status_code=403,
                    detail="Solo un administrador puede consultar solicitudes de incorporación.",
                )
            rows = conn.execute(
                """
                SELECT jr.conversacion_id, jr.usuario_id, jr.invite_id, jr.estado, jr.fecha_solicitud,
                       u.nombre AS usuario_nombre, u.correo AS usuario_correo
                FROM join_requests jr
                JOIN users u ON u.id = jr.usuario_id
                WHERE jr.conversacion_id = ? AND jr.estado = ?
                ORDER BY jr.fecha_solicitud ASC, jr.rowid ASC
                """,
                (conversation_id, estado),
            ).fetchall()
        return {
            "join_requests": [
                {
                    "conversacion_id": r["conversacion_id"],
                    "usuario_id": r["usuario_id"],
                    "usuario_nombre": r["usuario_nombre"],
                    "usuario_correo": r["usuario_correo"],
                    "invite_id": r["invite_id"],
                    "estado": r["estado"],
                    "fecha_solicitud": r["fecha_solicitud"],
                }
                for r in rows
            ]
        }

    @app.post(
        "/api/v1/conversations/{conversation_id}/join-requests/{target_user_id}/approve"
    )
    async def approve_join_request(
        conversation_id: str,
        target_user_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        now = utc_now_iso()
        per_user: dict[str, dict[str, Any]] = {}
        with connect_db() as conn:
            member = require_participant(conn, conversation_id, user["id"])
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            if conv["tipo"] != "grupal":
                raise HTTPException(
                    status_code=400,
                    detail="Solo los grupos gestionan solicitudes de incorporación.",
                )
            if member["rol"] != "admin":
                raise HTTPException(
                    status_code=403,
                    detail="Solo un administrador puede aprobar solicitudes de incorporación.",
                )
            req = conn.execute(
                """
                SELECT * FROM join_requests
                WHERE conversacion_id = ? AND usuario_id = ?
                """,
                (conversation_id, target_user_id),
            ).fetchone()
            if not req:
                raise HTTPException(
                    status_code=404, detail="Solicitud de incorporación no encontrada."
                )
            if req["estado"] == "rejected":
                raise HTTPException(
                    status_code=409,
                    detail="La solicitud ya fue rechazada previamente.",
                )
            already = conn.execute(
                "SELECT 1 FROM participants WHERE conversacion_id = ? AND usuario_id = ?",
                (conversation_id, target_user_id),
            ).fetchone()
            if req["estado"] == "approved" and already:
                return {
                    "status": "already_approved",
                    "conversacion_id": conversation_id,
                    "usuario_id": target_user_id,
                    "conversation": serialize_conversation(conn, conv, user["id"]),
                }

            conn.execute(
                """
                UPDATE join_requests
                SET estado = 'approved'
                WHERE conversacion_id = ? AND usuario_id = ?
                """,
                (conversation_id, target_user_id),
            )
            conn.execute(
                """
                INSERT OR IGNORE INTO participants (id, conversacion_id, usuario_id, rol, fecha_ingreso)
                VALUES (?, ?, ?, 'member', ?)
                """,
                (str(uuid.uuid4()), conversation_id, target_user_id, now),
            )
            members = get_participant_ids(conn, conversation_id)
            per_user = {
                uid: serialize_conversation(conn, conv, uid) for uid in members
            }

        for uid, view in per_user.items():
            await manager.send_to_user(
                uid, {"type": "conversation.update", "conversation": view}
            )
        return {
            "status": "approved",
            "conversacion_id": conversation_id,
            "usuario_id": target_user_id,
            "conversation": per_user[user["id"]],
        }

    @app.post(
        "/api/v1/conversations/{conversation_id}/join-requests/{target_user_id}/reject"
    )
    def reject_join_request(
        conversation_id: str,
        target_user_id: str,
        user: dict[str, Any] = Depends(get_current_user),
    ) -> dict[str, Any]:
        with connect_db() as conn:
            member = require_participant(conn, conversation_id, user["id"])
            conv = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conversation_id,)
            ).fetchone()
            if conv["tipo"] != "grupal":
                raise HTTPException(
                    status_code=400,
                    detail="Solo los grupos gestionan solicitudes de incorporación.",
                )
            if member["rol"] != "admin":
                raise HTTPException(
                    status_code=403,
                    detail="Solo un administrador puede rechazar solicitudes de incorporación.",
                )
            req = conn.execute(
                """
                SELECT * FROM join_requests
                WHERE conversacion_id = ? AND usuario_id = ?
                """,
                (conversation_id, target_user_id),
            ).fetchone()
            if not req:
                raise HTTPException(
                    status_code=404, detail="Solicitud de incorporación no encontrada."
                )
            if req["estado"] == "approved":
                raise HTTPException(
                    status_code=409,
                    detail="La solicitud ya fue aprobada previamente.",
                )
            if req["estado"] == "rejected":
                return {
                    "status": "already_rejected",
                    "conversacion_id": conversation_id,
                    "usuario_id": target_user_id,
                }
            conn.execute(
                """
                UPDATE join_requests
                SET estado = 'rejected'
                WHERE conversacion_id = ? AND usuario_id = ?
                """,
                (conversation_id, target_user_id),
            )
        return {
            "status": "rejected",
            "conversacion_id": conversation_id,
            "usuario_id": target_user_id,
        }

    async def process_ws_message_send(
        user_id: str, data: dict[str, Any], websocket: WebSocket
    ) -> None:
        conv_id = str(data.get("conversacion_id") or "").strip()
        client_id = str(data.get("id_cliente") or "").strip()
        content = str(data.get("contenido") or "").strip()
        msg_type = str(data.get("tipo") or "texto").strip()
        archivo_url = data.get("archivo_url")
        archivo_nombre = data.get("archivo_nombre")

        if not conv_id or not client_id or (not content and not archivo_url):
            await websocket.send_json(
                {"type": "error", "detail": "Datos de mensaje incompletos."}
            )
            return

        now = utc_now_iso()
        with connect_db() as conn:
            try:
                require_participant(conn, conv_id, user_id)
            except HTTPException as exc:
                await websocket.send_json({"type": "error", "detail": exc.detail})
                return

            duplicate = conn.execute(
                "SELECT * FROM messages WHERE remitente_id = ? AND id_cliente = ?",
                (user_id, client_id),
            ).fetchone()
            if duplicate:
                serialized_dup = serialize_message(conn, duplicate)
                await websocket.send_json(
                    {
                        "type": "message.ack",
                        "id": serialized_dup["id"],
                        "id_cliente": client_id,
                        "conversacion_id": conv_id,
                        "status": serialized_dup["status"],
                        "duplicado": True,
                        "fecha_creacion": serialized_dup["fecha_creacion"],
                    }
                )
                return

            server_id = str(uuid.uuid4())
            conn.execute(
                """
                INSERT INTO messages (
                    id, id_cliente, conversacion_id, remitente_id,
                    contenido, tipo, archivo_url, archivo_nombre,
                    fecha_creacion, fecha_actualizacion, eliminado
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                (
                    server_id,
                    client_id,
                    conv_id,
                    user_id,
                    content or (archivo_nombre or "Archivo adjunto"),
                    msg_type,
                    archivo_url,
                    archivo_nombre,
                    now,
                    now,
                ),
            )
            conn.execute(
                "UPDATE conversations SET ultimo_mensaje = ? WHERE id = ?",
                (now, conv_id),
            )

            participant_ids = get_participant_ids(conn, conv_id)
            recipients = [uid for uid in participant_ids if uid != user_id]
            online_recipients = [uid for uid in recipients if manager.is_online(uid)]

            for uid in recipients:
                delivered_ts = now if uid in online_recipients else None
                conn.execute(
                    """
                    INSERT INTO message_receipts (mensaje_id, usuario_id, entregado, leido)
                    VALUES (?, ?, ?, NULL)
                    """,
                    (server_id, uid, delivered_ts),
                )

            saved_row = conn.execute(
                "SELECT * FROM messages WHERE id = ?", (server_id,)
            ).fetchone()
            serialized = serialize_message(conn, saved_row)
            conv_row = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            per_user_conv = {
                uid: serialize_conversation(conn, conv_row, uid)
                for uid in participant_ids
            }

        await websocket.send_json(
            {
                "type": "message.ack",
                "id": server_id,
                "id_cliente": client_id,
                "conversacion_id": conv_id,
                "status": serialized["status"],
                "duplicado": False,
                "fecha_creacion": now,
            }
        )

        new_event = {"type": "message.new", **serialized}
        for uid in participant_ids:
            await manager.send_to_user(uid, new_event)
            await manager.send_to_user(
                uid, {"type": "conversation.update", "conversation": per_user_conv[uid]}
            )

        if online_recipients:
            await manager.send_to_user(
                user_id,
                {
                    "type": "message.delivered",
                    "id": server_id,
                    "id_cliente": client_id,
                    "conversacion_id": conv_id,
                    "delivered_by": online_recipients,
                    "fecha": now,
                },
            )

    async def process_ws_mark_read(user_id: str, data: dict[str, Any]) -> None:
        conv_id = str(data.get("conversacion_id") or "").strip()
        if not conv_id:
            return
        now = utc_now_iso()
        notify_events: list[tuple[str, dict[str, Any]]] = []
        updated_conv_view: dict[str, Any] | None = None

        with connect_db() as conn:
            try:
                require_participant(conn, conv_id, user_id)
            except HTTPException:
                return

            unread_rows = conn.execute(
                """
                SELECT m.id, m.id_cliente, m.remitente_id
                FROM messages m
                LEFT JOIN message_receipts r
                  ON r.mensaje_id = m.id AND r.usuario_id = ?
                WHERE m.conversacion_id = ?
                  AND m.remitente_id != ?
                  AND (r.leido IS NULL)
                """,
                (user_id, conv_id, user_id),
            ).fetchall()

            last_msg_id: str | None = None
            for row in unread_rows:
                last_msg_id = row["id"]
                conn.execute(
                    """
                    INSERT INTO message_receipts (mensaje_id, usuario_id, entregado, leido)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(mensaje_id, usuario_id) DO UPDATE SET
                        entregado = COALESCE(message_receipts.entregado, excluded.entregado),
                        leido = excluded.leido
                    """,
                    (row["id"], user_id, now, now),
                )
                notify_events.append(
                    (
                        row["remitente_id"],
                        {
                            "type": "message.read",
                            "id": row["id"],
                            "id_cliente": row["id_cliente"],
                            "conversacion_id": conv_id,
                            "leido_por": user_id,
                            "fecha": now,
                        },
                    )
                )

            if last_msg_id:
                conn.execute(
                    """
                    UPDATE participants
                    SET ultimo_mensaje_leido = ?
                    WHERE conversacion_id = ? AND usuario_id = ?
                    """,
                    (last_msg_id, conv_id, user_id),
                )

            conv_row = conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            updated_conv_view = serialize_conversation(conn, conv_row, user_id)

        for sender_id, event in notify_events:
            await manager.send_to_user(sender_id, event)
        if updated_conv_view:
            await manager.send_to_user(
                user_id,
                {"type": "conversation.update", "conversation": updated_conv_view},
            )

    async def process_ws_edit_or_delete(
        user_id: str,
        data: dict[str, Any],
        websocket: WebSocket,
        logical_delete: bool,
    ) -> None:
        msg_id = str(data.get("id") or "").strip()
        client_id = str(data.get("id_cliente") or "").strip()
        new_content = str(data.get("contenido") or "").strip()
        now = utc_now_iso()

        with connect_db() as conn:
            row = None
            if msg_id:
                row = conn.execute(
                    "SELECT * FROM messages WHERE id = ?", (msg_id,)
                ).fetchone()
            elif client_id:
                row = conn.execute(
                    "SELECT * FROM messages WHERE id_cliente = ? AND remitente_id = ?",
                    (client_id, user_id),
                ).fetchone()
            if not row:
                await websocket.send_json(
                    {"type": "error", "detail": "Mensaje no encontrado."}
                )
                return
            if row["remitente_id"] != user_id:
                await websocket.send_json(
                    {
                        "type": "error",
                        "detail": "Permiso denegado: solo el autor puede modificar o eliminar su mensaje.",
                    }
                )
                return
            if not logical_delete and not new_content:
                await websocket.send_json(
                    {"type": "error", "detail": "El contenido editado no puede estar vacío."}
                )
                return

            if logical_delete:
                conn.execute(
                    """
                    UPDATE messages
                    SET eliminado = 1, contenido = 'Mensaje eliminado',
                        archivo_url = NULL, archivo_nombre = NULL,
                        fecha_actualizacion = ?
                    WHERE id = ?
                    """,
                    (now, row["id"]),
                )
            else:
                conn.execute(
                    """
                    UPDATE messages
                    SET contenido = ?, fecha_actualizacion = ?
                    WHERE id = ? AND eliminado = 0
                    """,
                    (new_content, now, row["id"]),
                )

            updated = conn.execute(
                "SELECT * FROM messages WHERE id = ?", (row["id"],)
            ).fetchone()
            serialized = serialize_message(conn, updated)
            participants = get_participant_ids(conn, row["conversacion_id"])

        event_type = "message.delete" if logical_delete else "message.edit"
        await manager.broadcast_users(participants, {"type": event_type, **serialized})

    async def flush_pending_deliveries_on_connect(user_id: str) -> None:
        now = utc_now_iso()
        delivered_notifications: list[tuple[str, dict[str, Any]]] = []
        with connect_db() as conn:
            rows = conn.execute(
                """
                SELECT m.id, m.id_cliente, m.conversacion_id, m.remitente_id
                FROM messages m
                JOIN participants p ON p.conversacion_id = m.conversacion_id AND p.usuario_id = ?
                LEFT JOIN message_receipts r ON r.mensaje_id = m.id AND r.usuario_id = ?
                WHERE m.remitente_id != ? AND (r.entregado IS NULL)
                """,
                (user_id, user_id, user_id),
            ).fetchall()
            for r in rows:
                conn.execute(
                    """
                    INSERT INTO message_receipts (mensaje_id, usuario_id, entregado, leido)
                    VALUES (?, ?, ?, NULL)
                    ON CONFLICT(mensaje_id, usuario_id) DO UPDATE SET
                        entregado = COALESCE(message_receipts.entregado, excluded.entregado)
                    """,
                    (r["id"], user_id, now),
                )
                delivered_notifications.append(
                    (
                        r["remitente_id"],
                        {
                            "type": "message.delivered",
                            "id": r["id"],
                            "id_cliente": r["id_cliente"],
                            "conversacion_id": r["conversacion_id"],
                            "delivered_by": [user_id],
                            "fecha": now,
                        },
                    )
                )
        for sender_id, ev in delivered_notifications:
            await manager.send_to_user(sender_id, ev)

    async def broadcast_presence(user_id: str, online: bool) -> None:
        now = utc_now_iso()
        with connect_db() as conn:
            conn.execute(
                "UPDATE users SET ultimo_acceso = ? WHERE id = ?", (now, user_id)
            )
            all_users = [
                r["id"] for r in conn.execute("SELECT id FROM users").fetchall()
            ]
        await manager.broadcast_users(
            all_users,
            {
                "type": "presence.update",
                "usuario_id": user_id,
                "online": online,
                "ultimo_acceso": now,
            },
        )

    @app.websocket("/ws/v1/chat")
    async def websocket_chat(websocket: WebSocket) -> None:
        auth_header = websocket.headers.get("authorization", "")
        raw_token = ""
        if auth_header.lower().startswith("bearer "):
            raw_token = auth_header[7:].strip()

        if not raw_token:
            await websocket.close(code=4401)
            return

        try:
            claims = decode_access_token(raw_token, secret)
        except HTTPException:
            await websocket.close(code=4401)
            return

        user_id = str(claims["sub"])
        with connect_db() as conn:
            exists = conn.execute(
                "SELECT id, nombre FROM users WHERE id = ?", (user_id,)
            ).fetchone()
        if not exists:
            await websocket.close(code=4401)
            return

        await websocket.accept()
        entry = manager.register(user_id, websocket)
        await broadcast_presence(user_id, True)
        await flush_pending_deliveries_on_connect(user_id)

        try:
            while True:
                try:
                    raw_text = await asyncio.wait_for(
                        websocket.receive_text(),
                        timeout=heartbeat_ttl_seconds,
                    )
                except asyncio.TimeoutError:
                    try:
                        await websocket.close(code=1001)
                    except Exception:
                        pass
                    break
                manager.touch(entry)
                try:
                    data = json.loads(raw_text)
                except Exception:
                    await websocket.send_json(
                        {"type": "error", "detail": "JSON inválido."}
                    )
                    continue

                ev_type = str(data.get("type") or "")
                if ev_type == "connection.ping":
                    await websocket.send_json(
                        {"type": "connection.pong", "fecha": utc_now_iso()}
                    )
                elif ev_type in ("typing.start", "typing.stop"):
                    conv_id = str(data.get("conversacion_id") or "").strip()
                    if not conv_id:
                        continue
                    with connect_db() as conn:
                        member = conn.execute(
                            "SELECT 1 FROM participants WHERE conversacion_id = ? AND usuario_id = ?",
                            (conv_id, user_id),
                        ).fetchone()
                        if not member:
                            continue
                        peers = get_participant_ids(conn, conv_id)
                    expires_at = (
                        datetime.now(timezone.utc) + timedelta(seconds=6)
                    ).isoformat()
                    await manager.broadcast_users(
                        peers,
                        {
                            "type": ev_type,
                            "conversacion_id": conv_id,
                            "usuario_id": user_id,
                            "usuario_nombre": exists["nombre"],
                            "expires_at": expires_at,
                        },
                        exclude_user_id=user_id,
                    )
                elif ev_type == "message.send":
                    await process_ws_message_send(user_id, data, websocket)
                elif ev_type == "message.read":
                    await process_ws_mark_read(user_id, data)
                elif ev_type == "message.edit":
                    await process_ws_edit_or_delete(
                        user_id, data, websocket, logical_delete=False
                    )
                elif ev_type == "message.delete":
                    await process_ws_edit_or_delete(
                        user_id, data, websocket, logical_delete=True
                    )
                elif ev_type == "sync.recover":
                    since = data.get("since")
                    with connect_db() as conn:
                        convs = conn.execute(
                            """
                            SELECT c.* FROM conversations c
                            JOIN participants p ON p.conversacion_id = c.id
                            WHERE p.usuario_id = ? AND c.activo = 1
                            """,
                            (user_id,),
                        ).fetchall()
                        recovered_msgs: list[dict[str, Any]] = []
                        for c in convs:
                            if since:
                                rows = conn.execute(
                                    """
                                    SELECT * FROM messages
                                    WHERE conversacion_id = ?
                                      AND (fecha_creacion > ? OR fecha_actualizacion > ?)
                                    ORDER BY fecha_creacion ASC, rowid ASC
                                    """,
                                    (c["id"], since, since),
                                ).fetchall()
                            else:
                                rows = conn.execute(
                                    """
                                    SELECT * FROM (
                                        SELECT *, rowid AS _rid FROM messages
                                        WHERE conversacion_id = ?
                                        ORDER BY fecha_creacion DESC, rowid DESC
                                        LIMIT 50
                                    ) sub
                                    ORDER BY fecha_creacion ASC, _rid ASC
                                    """,
                                    (c["id"],),
                                ).fetchall()
                            recovered_msgs.extend(
                                serialize_message(conn, r) for r in rows
                            )
                    await websocket.send_json(
                        {
                            "type": "sync.recovered",
                            "messages": recovered_msgs,
                            "fecha": utc_now_iso(),
                        }
                    )
        except WebSocketDisconnect:
            pass
        finally:
            went_offline = manager.unregister(entry)
            if went_offline:
                await broadcast_presence(user_id, False)

    return app


def _build_default_app() -> FastAPI:
    if os.environ.get("CHAT_AUTH_SECRET"):
        return create_app()

    @asynccontextmanager
    async def _fail_lifespan(_: FastAPI):
        validate_auth_secret(os.environ.get("CHAT_AUTH_SECRET"))
        yield

    return FastAPI(
        title="App 06 — Configuración de seguridad pendiente",
        lifespan=_fail_lifespan,
    )


app = _build_default_app()
