# Backend FastAPI — Aplicación 06 (`Websocket + deep link`)

Servidor local ejecutable en FastAPI + SQLite (`chat.sqlite3`) que implementa la API REST, almacenamiento de adjuntos, asociación de Deep Links y comunicación bidireccional mediante WebSockets autenticados (`/ws/v1/chat`).

## Funcionalidades soportadas

- **Autenticación y sesión:** `POST /api/v1/auth/register`, `POST /api/v1/auth/login`, `GET /api/v1/auth/me` con contraseñas cifradas mediante `PBKDF2-HMAC-SHA256` y tokens firmados `HMAC-SHA256`.
- **Directorio y presencia en tiempo real:** `GET /api/v1/users` y evento `presence.update` con TTL de heartbeat (`connection.ping` / `connection.pong`).
- **Conversaciones individuales y grupales:** `GET /api/v1/conversations`, `POST /api/v1/conversations/direct`, `POST /api/v1/conversations/groups`, `POST /api/v1/conversations/{id}/participants` y validación de permisos `GET /api/v1/conversations/{id}` (`403 Forbidden` si un enlace privado es abierto por un usuario ajeno).
- **WebSocket autenticado (`/ws/v1/chat`):**
  - `message.send` con idempotencia por `(remitente_id, id_cliente)` → `message.ack`, `message.new`, `message.delivered`, `message.read`.
  - Indicador temporal de escritura (`typing.start`, `typing.stop`).
  - Edición de mensajes propios (`message.edit`) y eliminación lógica (`message.delete`), validando autoría en servidor.
  - Conteo persistente de no leídos (`unread_count`) y recuperación tras reconexión (`sync.recover` / `?since=`).
- **Archivos adjuntos por HTTP:** `POST /api/v1/attachments` y `GET /api/v1/attachments/{id}` restringido a integrantes autorizados.
- **Invitaciones de grupo y Deep Links:** `POST /api/v1/conversations/{id}/invites`, `POST /api/v1/invites/{token}/accept`, `POST /api/v1/invites/{token}/revoke`, `GET /.well-known/assetlinks.json` y `GET /.well-known/apple-app-site-association`.

## Instalación y ejecución local

```powershell
python -m venv .venv
.\.venv\Scripts\pip install -r requirements.txt
.\.venv\Scripts\python -m pytest -v
.\.venv\Scripts\uvicorn app:app --host 0.0.0.0 --port 8006
```
