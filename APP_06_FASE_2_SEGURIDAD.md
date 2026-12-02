# APP 06 — FASE 2: Auditoría y Correcciones de Seguridad (`HALL-03` y `HALL-08`)

**Proyecto:** WebSocket + Deep Link (`backend` FastAPI + `realtime_chat_deeplink_app` Flutter)  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Fecha:** 2026-12-01  

---

## 1. Problemas originales y riesgos corregidos

- **`HALL-03` (MEDIA):**
  1. `backend/app.py` contenía el secreto HMAC fijo de respaldo `"local-dev-only-secret-change-in-prod"`.
  2. `CORSMiddleware` permitía `allow_origins=["*"]` junto con `allow_credentials=True`.
  3. `SessionAndOutboxStore` en Flutter almacenaba el token de acceso en texto plano dentro de `SharedPreferences` (`chat.access_token`).
- **`HALL-08` (BAJA):**
  - El backend aceptaba `?token=` en query string en REST (`extract_bearer_token`) y WebSocket (`websocket_chat`), y Flutter enviaba `?token=` mediante `resolveAuthenticatedFileUrl` + `Image.network` al mostrar imágenes adjuntas protegidas.

---

## 2. Archivos modificados y creados

| Archivo | Propósito |
| :--- | :--- |
| `backend/app.py` | Validación estricta de `CHAT_AUTH_SECRET` (`validate_auth_secret`), configuración de CORS por entorno (`resolve_cors_origins`), eliminación de `?token=` en REST y WebSocket, y protección de arranque (`_build_default_app`). |
| `backend/.env.example` | Plantilla de configuración local sin secretos reales. |
| `backend/test_app.py` | Actualización de secreto en pruebas existentes y nueva prueba `test_security_secret_cors_and_no_query_token_auth`. |
| `realtime_chat_deeplink_app/pubspec.yaml` y `pubspec.lock` | Incorporación de `flutter_secure_storage: ^11.2.0`. |
| `realtime_chat_deeplink_app/lib/chat_services.dart` | Abstracción `SecureTokenStorage` / `FlutterSecureTokenStorage`, migración y borrado del token en `SharedPreferences`, y `downloadAuthenticatedBytes` con header `Authorization: Bearer ...` (eliminando `resolveAuthenticatedFileUrl`). |
| `realtime_chat_deeplink_app/lib/chat_bloc.dart` | `loadAuthenticatedImage` con caché en memoria limpiada en `logout()` / `_handleAuthRejection()` y manejo de expiración `401`. |
| `realtime_chat_deeplink_app/lib/main.dart` | Widget `_AuthenticatedAttachmentImage` usando `Image.memory` con descarga autenticada por encabezados. |
| `realtime_chat_deeplink_app/test/chat_domain_test.dart` | Pruebas de migración/persistencia/logout en `SecureTokenStorage` y descarga de imágenes sin `?token=` + expiración `401`. |
| `APP_06_FASE_2_SEGURIDAD.md` | Documentación de cierre de Fase 2. |

---

## 3. Dependencias añadidas o eliminadas

- **Añadida:** `flutter_secure_storage: ^11.2.0` en `realtime_chat_deeplink_app/pubspec.yaml` (almacenamiento cifrado mediante Keystore/Keychain del sistema operativo).
- **Eliminadas:** ninguna en esta fase (`supabase_flutter` no corresponde a `HALL-03`/`HALL-08`).

---

## 4. Variables de entorno y configuración CORS

- **Backend (`backend/.env.example`):**
  - `CHAT_AUTH_SECRET`: **obligatorio**, longitud mínima `32` caracteres, distinta de secretos débiles conocidos y con al menos `8` caracteres únicos. Sin él (o con valor inválido), `create_app()` y el arranque del servidor fallan explícitamente (`RuntimeError`).
  - `APP_ENV`: `development` (defecto) o `production`.
  - `CHAT_ALLOWED_ORIGINS`: orígenes separados por coma. En `production` es **obligatorio** y rechaza `*`. En `development`, si se omite, restringe por defecto a `http://localhost`, `http://127.0.0.1`, `http://localhost:8080`, `http://127.0.0.1:8080` y `http://10.0.2.2`.
  - `CORSMiddleware` restringe `allow_credentials=False`, `allow_methods=["GET", "POST", "PUT", "DELETE", "OPTIONS"]` y `allow_headers=["Authorization", "Content-Type", "Accept"]`.
  - **Cómo añadir un origen autorizado:** agregar la URL exacta (esquema + host + puerto si aplica) separada por coma en `CHAT_ALLOWED_ORIGINS`, sin comodines `*`.

---

## 5. Nuevo almacenamiento de tokens y autenticación WebSocket / imágenes

1. **Almacenamiento seguro en Flutter:** `SessionAndOutboxStore.open()` lee el token desde `SecureTokenStorage` (`FlutterSecureStorage`), migra cualquier `chat.access_token` heredado en `SharedPreferences` hacia el almacenamiento seguro y elimina inmediatamente la clave en `SharedPreferences`. `logout()` y `_handleAuthRejection()` borran el token de ambos almacenamientos y limpian `_attachmentCache`.
2. **Autenticación por encabezados (`HALL-08`):**
   - REST y WebSocket (`/ws/v1/chat`) en `backend/app.py` aceptan **únicamente** `Authorization: Bearer <token>`; `?token=` en query string ya no es aceptado (`401` / `4401`).
   - `ChatRealtimeSocket` conecta mediante `IOWebSocketChannel.connect(..., headers: {'Authorization': 'Bearer $_token'})` validado en el handshake antes de `accept()`.
   - Las imágenes adjuntas se descargan mediante `ChatApiClient.downloadAuthenticatedBytes` con `Authorization: Bearer ...`, se cachean en memoria dentro de `ChatWorkspaceCubit` y se renderizan con `Image.memory`, propagando `401` (`ChatSessionExpiredException`) sin exponer tokens en URLs, errores ni logs.
   - *Nota sobre Flutter Web:* en navegadores web, la API estándar `WebSocket` del navegador no permite enviar encabezados `Authorization` personalizados en el handshake; si en el futuro se compilara para Flutter Web, sería necesario un ticket temporal de un solo uso o cookie `HttpOnly`. Para Android/iOS (`dart:io`), `IOWebSocketChannel` soporta encabezados nativamente.

---

## 6. Pruebas ejecutadas y resultados reales

1. **Backend (`backend/.venv/Scripts/pytest.exe -v`):** **`5 passed in 5.92s`**:
   - `test_two_client_realtime_chat_presence_typing_receipts_edit_delete_and_idempotency` — **PASSED** (regresión)
   - `test_websocket_rejects_invalid_token_and_times_out_idle_client` — **PASSED** (regresión)
   - `test_group_invite_approval_workflow_and_permissions` — **PASSED** (regresión Fase 1)
   - `test_sync_recover_returns_50_newest_in_chronological_order_and_incremental_since` — **PASSED** (regresión Fase 1)
   - `test_security_secret_cors_and_no_query_token_auth` — **PASSED** (arranque sin secreto/secreto débil/baja entropía, CORS permitido vs rechazado, rechazo de `?token=` en REST/WebSocket/adjuntos, rechazo `401`/`403` y conexión válida por header)
2. **Flutter (`realtime_chat_deeplink_app/`):**
   - `dart format lib test`: **Exitoso** (`0` errores)
   - `flutter analyze`: **`No issues found!`** (`6.9s`)
   - `flutter test --reporter expanded`: **`9/9 All tests passed!`** (incluyendo migración/persistencia/logout en `SecureTokenStorage` y descarga de imágenes sin `?token=` + expiración `401` sin filtrar el token en `errorMessage`).

---

## 7. Limitaciones pendientes, estado final y Git

- **Configuraciones externas pendientes:** En producción deberán definirse `CHAT_AUTH_SECRET` y `CHAT_ALLOWED_ORIGINS` reales (además de dominio HTTPS/certificado TLS y huellas SHA-256 correspondientes a fases posteriores).
- **Estado final:** **`HALL-03`: CORREGIDO Y PROBADO**, **`HALL-08`: CORREGIDO Y PROBADO**.
- **Estado de Git:** Cambios locales sin confirmar en `backend/`, `realtime_chat_deeplink_app/` y documentación `APP_06_*.md`. **No se realizaron `git commit`, `git push`, `merge`, despliegues ni generación de APK.**
