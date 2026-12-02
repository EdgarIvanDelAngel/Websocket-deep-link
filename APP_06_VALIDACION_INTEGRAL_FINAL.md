# APP 06 — VALIDACIÓN INTEGRAL FINAL Y CIERRE TÉCNICO

**Proyecto:** WebSocket + Deep Link (`realtime_chat_deeplink_app` + `backend`)  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Package ID Android:** `com.edgar.realtimechat`  
**Dispositivo físico validado:** POCO M7 Pro 5G (`DYT46HZPGAYHY96L`, modelo `2409FPCC4G`)  
**Agente:** Antigravity / Gemini Neon  
**Fecha:** 2026-12-01  

---

## 1. Resumen ejecutivo

Se ejecutó la **Fase 6 — Validación integral y cierre técnico** de la **Aplicación 06**, integrando las correcciones de las fases 1 a 5 y verificando el comportamiento conjunto del cliente Flutter (`realtime_chat_deeplink_app`), el servidor FastAPI + WebSocket (`/ws/v1/chat`) y el dispositivo físico **POCO M7 Pro 5G** conectado por USB mediante `adb reverse tcp:8006 tcp:8006`.

Todas las pruebas automatizadas pasaron al 100% (`pytest`: `6 passed in 19.18s`; `flutter analyze`: `No issues found!`; `LIVE_CHAT_API_URL=http://127.0.0.1:8006 flutter test`: `13/13` aprobados incluyendo el flujo E2E en vivo de 2 clientes Flutter ↔ FastAPI). En el dispositivo físico se validaron con evidencia real la instalación del APK Debug actualizado, registro/login, persistencia segura tras `force-stop`, logout, mensajería bidireccional en tiempo real, visualización de imágenes protegidas con `Authorization: Bearer`, tarjetas de adjuntos PDF/TXT/ZIP, grupos, deep links locales `realtimechat://` (app abierta, arranque en frío, enlace inválido y retención tras login) y recuperación tras paso a segundo plano/corte temporal del túnel vía `sync.recover`.

La aplicación queda **LISTA PARA ENTREGA EN ENTORNO LOCAL DE DESARROLLO** y **PARCIAL / BLOQUEADA EXTERNAMENTE PARA PRODUCCIÓN PÚBLICA**, debido exclusivamente a requisitos externos pendientes: dominio HTTPS público con certificado TLS válido y keystore Release de distribución (`HALL-02` y firma Release).

---

## 2. Arquitectura final

- **Cliente móvil (`realtime_chat_deeplink_app/`):**
  - Flutter + `flutter_bloc` (`ChatWorkspaceCubit`, `ChatWorkspaceState`) + `go_router` + `app_links` + `dio` + `web_socket_channel` + `flutter_secure_storage` + `shared_preferences` + `image_picker` + `file_picker` + `share_plus`.
  - Organización modular:
    - `lib/chat_domain.dart`: modelos de dominio (`ChatUser`, `ChatConversation`, `ChatMessage`, `PendingAppLink`), `DeepLinkDeduplicator`, `mergeMessages`, `reconnectDelayForAttempt` y `validateAttachmentCandidate` (MIME/extensión y 5 MB).
    - `lib/chat_services.dart`: `SessionAndOutboxStore` (token en `FlutterSecureStorage` con migración automática), `ChatApiClient` (cabeceras `Authorization: Bearer`, `401`/`403`/`404`, `validateRuntimeEndpoints`), `ChatRealtimeSocket` (WebSocket autenticado por cabecera, heartbeat, backoff exponencial y pausa/reanudación en segundo plano).
    - `lib/chat_bloc.dart`: orquestación de sesión, `sync.recover`, vaciado de outbox, `downloadAndSaveAttachment`, `handleAppBackgrounded`/`handleAppResumed`, manejo de `401`/`4401` y limpieza al cerrar sesión.
    - `lib/main.dart`: `RealtimeChatApp` con `WidgetsBindingObserver`, `GoRouter`, deduplicación y limpieza de pila en deep links, `LoginRegisterPage`, `ChatWorkspaceShell`, `ChatRoomPage`, `InviteAcceptPage` y `GroupManagementPage`.
  - Se removió la dependencia sin uso `supabase_flutter` (`HALL-07`).
- **Backend (`backend/app.py`):**
  - FastAPI + SQLite + almacenamiento local de adjuntos + WebSocket `/ws/v1/chat`.
  - Autenticación propia `PBKDF2-HMAC-SHA256` + tokens `HMAC-SHA256` validados exclusivamente por cabecera `Authorization: Bearer` (sin `?token=` en query string ni secreto débil de respaldo), CORS configurable (`CHAT_ALLOWED_ORIGINS`), gestión completa de `join_requests` (listar, aprobar, rechazar), `sync.recover` devolviendo los 50 mensajes más recientes ordenados cronológicamente y endpoints `/.well-known/assetlinks.json` y `/.well-known/apple-app-site-association`.
- **Android (`realtime_chat_deeplink_app/android/`):**
  - `applicationId` y `namespace`: `com.edgar.realtimechat` (`MainActivity.kt` en `kotlin/com/edgar/realtimechat/`).
  - Políticas de red separadas (`src/main/res/xml/network_security_config.xml` con HTTPS obligatorio en Release vs. `src/debug/res/xml/network_security_config.xml` limitado a `10.0.2.2`, `127.0.0.1` y `localhost`).
  - Firma Release separada mediante `android/key.properties` (sin uso de clave Debug en Release) y host App Links parametrizado con `-PAPP_LINKS_HOST`.

---

## 3. Funcionalidades implementadas

- Registro e inicio de sesión con persistencia segura del token en `FlutterSecureStorage` y cierre de sesión limpio.
- Mensajería 1:1 y grupal en tiempo real sobre WebSocket (`/ws/v1/chat`) con ACK, idempotencia por `id_cliente`, recibos de entrega/lectura, indicadores de escritura, edición, borrado lógico, presencia online/offline y heartbeat (`connection.ping`/`pong`).
- Recuperación automática ante desconexiones (`sync.recover`) y vaciado de cola local (`outbox`).
- Envío y descarga autenticada de adjuntos (`png`, `jpg`, `jpeg`, `gif`, `webp`, `pdf`, `txt`, `zip`) con validación previa de extensión/MIME, límite de 5 MB y diálogo de confirmación en UI.
- Grupos e invitaciones con expiración, revocación y flujo de aprobación/rechazo por administradores (`join_requests`).
- Deep links locales (`realtimechat://app/chat/<id>` e `invite/<token>`) y soporte preparado para App Links HTTPS (`https://${appLinksHost}/...`), conservando ruta pendiente durante el login sin omitir el control `403` del backend.
- Manejo de ciclo de vida Android (`WidgetsBindingObserver`) pausando reconexiones agresivas en segundo plano y reconectando al volver a primer plano.

---

## 4. Resultado de cada prueba

| Bloque | Caso / Flujo probado | Resultado | Observaciones reales |
| --- | --- | :---: | --- |
| **Automatizadas** | `backend/.venv/Scripts/pytest.exe -v` | **APROBADO** | `6 passed in 19.18s` (WS 2 clientes, timeout idle, `join_requests` admin, `sync.recover` 50 recientes, seguridad secreto/CORS/sin `?token=`, `assetlinks.json`). |
| **Automatizadas** | `dart format lib test` y `flutter analyze` | **APROBADO** | `Formatted 5 files (0 changed)`, `No issues found! (ran in 9.0s)`. |
| **Automatizadas** | `LIVE_CHAT_API_URL=http://127.0.0.1:8006 flutter test --reporter expanded` | **APROBADO** | `13/13` aprobados (`+13: All tests passed!`), incluyendo `live 2-client Flutter <-> FastAPI WebSocket & Deep Link authorization E2E` contra el servidor real en puerto `8006`. |
| **Entorno** | Arranque FastAPI con secreto HMAC >= 48 chars, CORS explícito, `adb reverse tcp:8006 tcp:8006`, `/health`, `/.well-known/assetlinks.json` | **APROBADO** | `/health` y `assetlinks.json` `200 OK`; túnel USB operativo entre POCO y localhost:8006. |
| **Autenticación** | Registro de `poco_f6@test.local` desde UI física del POCO | **APROBADO** | Accede al workspace y conecta WS (`Usuario Poco / WS Conectado`). |
| **Autenticación** | Persistencia tras `am force-stop` y reapertura | **APROBADO** | Restaura sesión desde almacenamiento seguro sin volver a `/login`. |
| **Autenticación** | Logout desde `Perfil y enlaces`, rechazo `401` sin token/inválido y re-login | **APROBADO** | Vuelve a `/login`; backend devuelve `401` sin token o con token inválido. |
| **Autenticación** | Expiración `401`/`4401` en cubit y descarga de imágenes | **PARCIAL** | Comprobado end-to-end contra servidor loopback en `flutter test` (`+8`, `+9`) y rechazo `401` en backend vivo; no se esperó caducidad temporal real en el teléfono durante la sesión. |
| **Chat en vivo** | Conversación 1:1 POCO ↔ `peer_f6@test.local`, `connection.ping`/`pong`, presencia, idempotencia `id_cliente`, envío desde UI física | **APROBADO** | Mensaje `"Hola desde Peer Fase 6"` recibido en POCO; `"Respuesta desde POCO M7"` enviado y reflejado; idempotencia verificada (`1` registro para doble envío `peer-msg-001`). |
| **Adjuntos** | Subida/envío real de PNG, PDF, TXT, ZIP; descarga `200` con token; rechazo `401`/`403`; rechazo >5 MB y `.exe` (`400`) | **APROBADO** | Verificado contra backend vivo + renderizado real en POCO (imagen `evidencia_f6.png` con `Authorization: Bearer` y tarjetas `documento_f6.pdf`, `notas_f6.txt`, `paquete_f6.zip`). |
| **Adjuntos** | Hoja selector en POCO (`Galería`, `Cámara`, `Documento`) y cancelación sin cierre inesperado | **APROBADO** | Hoja desplegada y cancelada limpiamente (`PID 31092` activo). |
| **Adjuntos** | Selección interactiva nativa de PDF/TXT/ZIP desde DocumentsUI Android y denegación manual de permisos del SO | **PARCIAL** | Subida/descarga/renderizado verificados en vivo y validación de tamaño/MIME/errores `401`/`403` en `flutter test`; no se simuló manualmente la denegación de permisos en el diálogo nativo del sistema operativo. |
| **Grupos e invitaciones** | Creación de grupo, invitación con aprobación, `pending_approval`, solicitud repetida, bloqueo `403`, aprobación por no-admin (`403`), aprobación admin (`200`), rechazo (`rejected` + `403`), invitación inválida (`404`) y revocada (`410`) | **APROBADO** | Ejecutado contra el servidor vivo con `poco_f6`, `peer_f6` y `outsider_f6`, y verificado en UI del POCO (`Grupo Validacion F6` y `Grupo DeepLink F6`). |
| **Deep Links** | `realtimechat://app/chat/<id>` con app abierta y en frío; invitación inválida (`Enlace de invitación inválido.`); invitación válida (`Te uniste exitosamente al grupo.`); enlace pendiente sin sesión → login → apertura automática | **APROBADO** | Todos los escenarios físicos verificados en el POCO M7 Pro 5G con capturas y `uiautomator`. |
| **App Links HTTPS** | Asociación automática `https://<dominio>/...` en Android (`pm get-app-links`, TLS y `assetlinks.json` público) | **BLOQUEADO** | `pm get-app-links com.edgar.realtimechat` reporta `chat.ejemplo.local: 1024`; falta dominio HTTPS público, TLS real y keystore Release. |
| **Ciclo de vida y red** | Primer plano → segundo plano (`KEYCODE_HOME`) → corte de túnel (`adb reverse --remove`) → mensaje enviado en offline → restauración de túnel → regreso a primer plano y `sync.recover` | **APROBADO** | Al volver a primer plano recuperó `"Recuperado tras reconexion F6"` sin duplicados y sin `AndroidRuntime:E` en `logcat`. |
| **Ciclo de vida y red** | Corte real de Wi-Fi/datos móviles contra servidor remoto | **PARCIAL** | En pruebas locales por USB la pérdida de red se simuló retirando `adb reverse tcp:8006` durante segundo plano; el flujo en servidor remoto real requiere infraestructura HTTPS externa. |

---

## 5. Matriz de pruebas automatizadas y físicas

| Funcionalidad | Backend `pytest` | Flutter `flutter test` | Física POCO M7 Pro 5G | Estado |
| --- | :---: | :---: | :---: | :---: |
| Registro, login, persistencia segura y logout | Sí | Sí | Sí | **APROBADO** |
| Expiración `401`/`4401` y limpieza | Sí | Sí | Parcial (`401` backend) | **PARCIAL** |
| Mensajería 2 clientes, presencia y heartbeat | Sí | Sí (`LIVE_CHAT_API_URL`) | Sí (POCO + Peer) | **APROBADO** |
| Idempotencia `id_cliente` | Sí | Sí | Sí | **APROBADO** |
| Imágenes protegidas y adjuntos PDF/TXT/ZIP + `401`/`403` + >5 MB | Sí | Sí | Sí (renderizado/picker/backend) | **APROBADO** |
| Permisos denegados manuales en selector nativo OS | No aplica | Sí (manejo `PlatformException`) | No ejecutado | **PARCIAL** |
| Grupos, `pending_approval`, aprobar/rechazar admin, `403`, `404`, `410` | Sí | Sí (`InviteAcceptPage`) | Sí | **APROBADO** |
| Deep Links `realtimechat://` (abierta, frío, inválida, sin sesión → login) | No aplica | Sí | Sí | **APROBADO** |
| Android App Links HTTPS (`assetlinks.json` público + TLS) | Sí (estructura local) | Sí (parser/retención) | Bloqueado (`chat.ejemplo.local: 1024`) | **BLOQUEADO** |
| Ciclo de vida segundo/primer plano + reconexión + `sync.recover` | Sí (`sync.recover`) | Sí (`WidgetsBindingObserver`/cubit) | Sí (túnel USB) | **APROBADO** |

---

## 6. Evidencias disponibles

Todas las evidencias reales se encuentran organizadas en `evidencias_fase_6/` sin secretos ni tokens:

- `01_Instalacion/`: `apk_info.txt`, `01_launch_login.png`
- `02_Autenticacion/`: `01_logged_in_ws_connected.png`, `02_session_persisted.png`, `03_after_logout.png`
- `03_Chat/`: `01_realtime_chat_poco.png`, `02_peer_ws_log.txt`
- `04_Archivos/`: `01_attachments_in_chat.png`, `02_attachment_picker_sheet.png`, `03_attachments_backend_e2e.txt`
- `05_Grupos/`: `01_group_in_poco.png`, `groups_invites_e2e.txt`
- `06_DeepLinks/`: `01_deeplink_chat_open.png`, `02_deeplink_chat_cold.png`, `03_deeplink_invalid.png`, `04_deeplink_after_login.png`, `05_app_links_status.txt`
- `07_Conexion/`: `01_reconnected_and_recovered.png`, `02_logcat_sanitized.txt`
- `08_Validacion_Final/`: `automated_tests.txt`

---

## 7. APK final y sus características

- **Ruta exacta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\realtime_chat_deeplink_app\build\app\outputs\flutter-apk\app-debug.apk`
- **Tipo de compilación:** Debug (`flutter build apk --debug --dart-define=CHAT_API_URL=http://127.0.0.1:8006`)
- **Tamaño:** `207,408,201` bytes
- **Fecha de modificación:** `12/01/2026 20:00:34`
- **Package ID:** `com.edgar.realtimechat`
- **Firma verificada (`apksigner verify --print-certs`):**
  - `DN: C=US, O=Android, CN=Android Debug`
  - `SHA-256: 47e8ebfb45e58ca331f0bf235bb5bab51fb2948d878d4640dbed1d63b160dd54`
- **APK Release:** No generado intencionadamente por ausencia de keystore real de distribución (`android/key.properties` está protegido por guarda Gradle).

---

## 8. Configuración necesaria para ejecutar el proyecto

### Backend FastAPI (`backend/`)
Variables en `.env` (ver plantilla `backend/.env.example`):
- `APP_ENV=development` (o `production`)
- `CHAT_AUTH_SECRET=<secreto_aleatorio_minimo_32_caracteres>` (obligatorio)
- `CHAT_ALLOWED_ORIGINS=http://127.0.0.1:8006,http://localhost:8006` (obligatorio en `production`, sin `*`)
- `ANDROID_APP_PACKAGE=com.edgar.realtimechat`
- `ANDROID_SHA256_CERT_FINGERPRINTS=<huella_sha256_release>` (para producción)

Inicio local:
```powershell
.\.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8006
```

### Cliente Flutter (`realtime_chat_deeplink_app/`)
- **Emulador Android (Debug):** `CHAT_API_URL=http://10.0.2.2:8006` (valor por defecto).
- **Dispositivo físico USB (Debug):** ejecutar `adb reverse tcp:8006 tcp:8006` y usar `--dart-define=CHAT_API_URL=http://127.0.0.1:8006` (ver `dart_defines.example.json`).
- **Release (producción):** requiere `--dart-define=CHAT_API_URL=https://<tu-api>`, `--dart-define=DEEP_LINK_BASE_URL=https://<tu-dominio>`, `-PAPP_LINKS_HOST=<tu-dominio>` y `android/key.properties` local (ver `android/key.properties.example`).

---

## 9. Seguridad y autenticación

- Tokens HMAC-SHA256 con secreto obligatorio de >= 32 caracteres validado al arranque (`validate_auth_secret`), sin secretos débiles de respaldo.
- CORS restrictivo sin `allow_origins=["*"]`.
- Eliminación total de `?token=` en URLs REST, descarga de archivos e inicio de WebSocket: toda autenticación viaja en cabecera `Authorization: Bearer <token>`.
- Almacenamiento de sesión en cliente mediante `FlutterSecureStorage` (`FlutterSecureTokenStorage`) con migración y borrado al hacer `logout`.
- Tráfico HTTP en claro bloqueado globalmente en Release (`network_security_config.xml`) y limitado a hosts locales en Debug.
- Validación estricta de endpoints en Release (`validateRuntimeEndpoints`) y autorización del servidor obligatoria incluso cuando la navegación proviene de un Deep Link (`403` bloquea acceso ajeno).

---

## 10. Limitaciones externas

1. **Dominio HTTPS público y TLS válido:** necesarios para verificar `https://<dominio>/.well-known/assetlinks.json` y activar Android App Links (`HALL-02`), así como para compilar y usar la app en modo `release`.
2. **Keystore de distribución Android:** no proporcionado por el usuario; requerido localmente en `android/key.properties` para firmar APK/AAB Release y extraer la huella SHA-256 definitiva.
3. **Pruebas de red Wi-Fi/datos reales contra backend público y denegación manual de permisos OS en DocumentsUI:** cubiertas de forma parcial mediante túnel USB (`adb reverse`), corte controlado y pruebas automatizadas.

---

## 11. Hallazgos resueltos

- `HALL-01`: Resuelto (APK reconstruido con Fases 1–5 y políticas de red Debug/Release separadas).
- `HALL-03`: Resuelto (secreto HMAC obligatorio >= 32 chars, CORS estricto, `FlutterSecureStorage`).
- `HALL-04`: Resuelto (endpoints administrativos de `join_requests` y corrección de UI en `InviteAcceptPage` para `pending_approval`/`rejected`).
- `HALL-05`: Resuelto (`sync.recover` sin `since` devuelve los 50 mensajes más recientes en orden cronológico).
- `HALL-06`: Resuelto para entorno local y USB (prueba Flutter live con `LIVE_CHAT_API_URL` ejecutada `13/13` + campaña física en POCO M7 Pro 5G con evidencias en `evidencias_fase_6/`).
- `HALL-07`: Resuelto (`supabase_flutter` eliminado de `pubspec.yaml` y `pubspec.lock`).
- `HALL-08`: Resuelto (eliminación de `?token=` en query string; uso exclusivo de `Authorization: Bearer`).
- `HALL-09`: Resuelto (`file_picker`, validación MIME/5 MB previa a lectura, confirmación de envío y descarga autenticada).
- `HALL-10`: Resuelto (`_handleIncomingUri` evita rutas duplicadas y limpia subrutas apiladas).
- `HALL-11`: Resuelto (`WidgetsBindingObserver` + pausa en segundo plano / reconexión en primer plano sin conexiones simultáneas duplicadas).
- `HALL-12`: Resuelto en configuración Android (`com.edgar.realtimechat` y firma Release desacoplada de Debug; la reorganización interna de `lib/` en subcarpetas `domain/`/`data/`/`presentation/` se conservó sin mover archivos por alcance incremental).

---

## 12. Hallazgos pendientes

- `HALL-02` (**BLOQUEADO externamente**): requiere dominio HTTPS real, certificado TLS válido, despliegue público de `/.well-known/assetlinks.json` y huella SHA-256 del keystore Release definitivo para que `pm get-app-links com.edgar.realtimechat` pase de `1024` a `verified`.
- Reorganización opcional de `lib/*.dart` en subcarpetas (`domain/`, `data/`, `presentation/`) dentro de `HALL-12`, si se decide refactorizar en una entrega futura.

---

## 13. Evaluación final de preparación para entrega

- **Evaluación técnica:** **APROBADO PARA ENTREGA LOCAL / BLOQUEADO EXTERNAMENTE PARA PUBLICACIÓN EN PRODUCCIÓN HTTPS**.
- **Justificación:** Toda la funcionalidad principal de **App 06** (autenticación segura, mensajería WebSocket en tiempo real, adjuntos con control de permisos y tamaño, grupos con aprobación de invitaciones, deep links locales `realtimechat://` y recuperación ante desconexiones) funciona de extremo a extremo y está verificada mediante pruebas automatizadas reproducibles y validación física real en el **POCO M7 Pro 5G**. Únicamente la asociación pública de Android App Links HTTPS y la firma Release permanecen a la espera de dominio público y keystore definitivo.
- **Estado de Git y limpieza:** Entorno temporal limpiado (`uvicorn` detenido, `adb reverse --remove-all` ejecutado y carpeta temporal en `%TEMP%` eliminada). No se realizaron `git commit`, `git push`, `merge` ni modificaciones fuera de `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`.
