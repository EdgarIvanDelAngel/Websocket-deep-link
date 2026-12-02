# APP 06 — AUDITORÍA INTEGRAL PREVIA A LA FINALIZACIÓN
## Proyecto: WebSocket + Deep Link (`realtime_chat_deeplink_app` + Backend FastAPI)

**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Fecha de auditoría:** 2026-12-01  
**Estado Git inicial:** Limpio en commit `837926f` (`feat: inicializa realtime_chat_deeplink_app y backend WebSocket FastAPI (App 06)`)  
**Modalidad:** Inspección integral y documentación únicamente (sin cambios de código, sin reconstrucción de APK y sin commits/push).

---

## 1. Resumen ejecutivo

La **Aplicación 06** cuenta con una base funcional sólida tanto en el backend **FastAPI + SQLite + WebSocket (`/ws/v1/chat`)** como en el cliente **Flutter (`realtime_chat_deeplink_app`)** con `flutter_bloc`, `go_router`, `dio`, `web_socket_channel` y `app_links`. La comunicación bidireccional en tiempo real, presencia, indicadores de escritura, recibos de entrega/lectura, edición/borrado lógico, idempotencia por `id_cliente`, retención de deep links tras login y manejo de `401`/`4401` + timeout de heartbeat están implementados y respaldados por pruebas automatizadas (`pytest` 2/2 y `flutter test` 6/6 en la última corrida documentada).

Sin embargo, **no está lista para pruebas físicas ni entrega final sin una fase breve de cierre**, debido principalmente a:
1. El `app-debug.apk` existente en disco (`27/11/2026`) es **anterior a las correcciones de estabilización** (`HALL-01`) y las pruebas físicas en dispositivo Android real aún no se han ejecutado (`HALL-06`).
2. Los Android App Links HTTPS (`chat.ejemplo.local`) requieren dominio HTTPS real y `ANDROID_SHA256_CERT_FINGERPRINTS` (`HALL-02`).
3. Existen brechas puntuales detectadas en inspección directa: flujo incompleto de `join_requests` / botón erróneo en `pending_approval` (`HALL-04`), consulta `sync.recover` sin `since` que devuelve los 50 mensajes más antiguos en vez de los más recientes (`HALL-05`), dependencia `supabase_flutter` declarada sin uso (`HALL-07`) y configuración de seguridad orientada solo a desarrollo local (`HALL-03`).

---

## 2. Arquitectura y componentes encontrados

### 2.1 Backend (`backend/`)
- `backend/app.py` (`1,566` líneas): API REST + WebSocket `/ws/v1/chat` sobre SQLite (`chat.sqlite3`) y almacenamiento local de adjuntos (`media/`).
  - Autenticación propia (`PBKDF2-HMAC-SHA256` + tokens `HMAC-SHA256`), `RealtimeConnectionManager` con TTL de heartbeat (`65s`), presencia (`presence.update`), chats 1:1 y grupales, adjuntos HTTP (`5 MB`), invitaciones y endpoints `/.well-known/assetlinks.json` y `/.well-known/apple-app-site-association`.
- `backend/test_app.py` (`396` líneas): 2 pruebas E2E con `uvicorn` real y clientes `websockets`.
- `backend/requirements.txt`: `fastapi`, `uvicorn[standard]`, `httpx`, `websockets`, `pytest`.

### 2.2 Aplicación Flutter (`realtime_chat_deeplink_app/`)
- `lib/chat_domain.dart` (`449` líneas): modelos (`ChatUser`, `ChatConversation`, `ChatMessage`, `PendingAppLink`), `DeepLinkDeduplicator`, `mergeMessages` y `reconnectDelayForAttempt` (`1s..30s`).
- `lib/chat_services.dart` (`648` líneas): `SessionAndOutboxStore` (`SharedPreferences`), `ChatApiClient` (`Dio` + mapeo `401`/`403`/`404`) y `ChatRealtimeSocket` (`IOWebSocketChannel`, heartbeat, detección `4401`, control `_connectEpoch` y backoff).
- `lib/chat_bloc.dart` (`653` líneas): `ChatWorkspaceCubit` y `ChatWorkspaceState` con reconciliación `sync.recover`, vaciado de outbox, manejo de `ChatSessionExpiredException`, `logout()` conservando `pendingLink` y limpieza de `_typingTimers`.
- `lib/main.dart` (`1,537` líneas): `RealtimeChatApp`, `GoRouter` con `_CubitRouterRefresh` y `_isSafeNextRoute`, `AppLinks`, y pantallas (`LoginRegisterPage`, `ChatWorkspaceShell`, `ChatRoomPage`, `InviteAcceptPage`).
- `test/chat_domain_test.dart` (`205` líneas): 6 pruebas unitarias/E2E.
- `android/`: `build.gradle.kts` (`applicationId = "com.example.realtime_chat_deeplink_app"`), `AndroidManifest.xml`, `src/debug/AndroidManifest.xml` y `res/xml/network_security_config.xml`.

---

## 3. Estado por área

| Área | Estado | Justificación breve |
| :--- | :---: | :--- |
| Backend FastAPI REST + WebSocket | **PARCIAL** | Funcional y probado en `pytest`, pero con `sync.recover` sin `since` invertido (`HALL-05`), `join_requests` sin gestión admin (`HALL-04`) y seguridad de desarrollo (`HALL-03`). |
| Aplicación Flutter (BLoC, WS, sesiones) | **COMPLETO** | Lógica de sesión, reconexión, heartbeat, outbox, `401`/`4401` y `dispose()` completos en código; falta reconstruir APK y probar en dispositivo físico. |
| Integración Flutter–FastAPI | **PARCIAL** | Contratos compatibles y probados en Dart/Python; falta validar en teléfono físico por LAN/túnel (`CHAT_API_URL`) y rebuild del APK. |
| Deep Links locales (`realtimechat://`) | **COMPLETO** | Esquema configurado en `AndroidManifest.xml`, parseo, retención `?next=` y deduplicador probados; pendiente prueba física con `adb`. |
| Android App Links HTTPS (`assetlinks.json`) | **BLOQUEADO** | Requiere dominio HTTPS público con certificado TLS, `package_name` definitivo y huella SHA-256 externa (`HALL-02`). |
| Pruebas y documentación | **PARCIAL** | `pytest` (2/2) y `flutter test` (6/6, con E2E condicional a `LIVE_CHAT_API_URL`); faltan pruebas físicas reales y actualizar APK/doc de configuración. |

---

## 4. Hallazgos clasificados por criticidad

### CRÍTICA
*(Sin hallazgos críticos que impidan compilar o ejecutar el sistema en entorno local).*

### ALTA
- **`HALL-01` — APK en disco desactualizado respecto a las correcciones de estabilización y restricción HTTP en release**
  - **Evidencia:** `build/app/outputs/flutter-apk/app-debug.apk` data del `27/11/2026 08:09:03 p. m.`, anterior a los cambios documentados en `APP_06_FINAL_REPORT.md` (`401`/`4401`, `GoRouter` `refreshListenable`, `network_security_config.xml`). Además, `network_security_config.xml` bloquea HTTP fuera de `10.0.2.2`, `127.0.0.1` y `localhost` en builds `release`.
  - **Impacto:** Instalar el APK actual probaría código obsoleto; en un teléfono físico en modo `release`, apuntar `CHAT_API_URL` a una IP LAN (`http://192.168.x.x:8006`) fallará por política de red.
- **`HALL-02` — Android App Links HTTPS no verificables con configuración actual**
  - **Evidencia:** `android/app/src/main/AndroidManifest.xml:32-38` usa `android:host="chat.ejemplo.local"` con `android:autoVerify="true"`; `backend/app.py:499-515` devuelve `sha256_cert_fingerprints: []` si `ANDROID_SHA256_CERT_FINGERPRINTS` no está definido.
  - **Impacto:** Los enlaces `https://...` no abrirán automáticamente la app desde apps externas en Android físico hasta contar con dominio HTTPS real + TLS + huella SHA-256.

### MEDIA
- **`HALL-03` — Configuración de seguridad de desarrollo en backend y almacenamiento de token en cliente**
  - **Evidencia:** `backend/app.py:224-226` usa secreto HMAC por defecto `"local-dev-only-secret-change-in-prod"`; `backend/app.py:327-333` configura `CORSMiddleware` con `allow_origins=["*"]` y `allow_credentials=True`; `lib/chat_services.dart:96-99` guarda `chat.access_token` en `SharedPreferences` en texto plano.
  - **Impacto:** Riesgoso fuera de desarrollo local.
- **`HALL-04` — Flujo de aprobación de invitaciones incompleto y botón erróneo en `InviteAcceptPage`**
  - **Evidencia:** `backend/app.py:1043-1054` inserta en `join_requests` y retorna `status: "pending_approval"`, pero no existen endpoints para listar/aprobar/rechazar solicitudes; en `lib/main.dart:1520-1526`, `InviteAcceptPage` muestra **"Ir al chat del grupo"** aunque `status == 'pending_approval'` (porque solo verifica `!_failed && _joinedConversationId != null`).
  - **Impacto:** Al pulsar el botón tras solicitar ingreso con aprobación, el usuario recibe `403`.
- **`HALL-05` — Consulta `sync.recover` sin `since` devuelve los 50 mensajes más antiguos**
  - **Evidencia:** `backend/app.py:1536-1544` ejecuta `SELECT * FROM messages WHERE conversacion_id = ? ORDER BY fecha_creacion ASC LIMIT 50` cuando `since` es nulo.
  - **Impacto:** En conversaciones con más de 50 mensajes y sin `lastSyncedUtc` previo, la recuperación inicial omite los mensajes recientes.
- **`HALL-06` — Test E2E Dart omitido condicionalmente y ausencia total de pruebas físicas en Android**
  - **Evidencia:** `test/chat_domain_test.dart:94-97` retorna sin fallar si `LIVE_CHAT_API_URL` está vacía; no hay evidencia de pruebas en teléfono físico (deep links desde navegador/WhatsApp, pérdida real de Wi-Fi/datos, `401`/`4401` en vivo).
- **`HALL-07` — Dependencia `supabase_flutter` sin uso frente a `AGENTS.md`**
  - **Evidencia:** `pubspec.yaml:17` declara `supabase_flutter: ^2.18.3` y `AGENTS.md` menciona Supabase, pero `lib/*.dart` tiene `0` referencias a Supabase (usa autenticación e historial propios en FastAPI + SQLite).

### BAJA
- **`HALL-08` — Token de acceso enviado en query string (`?token=...`)**
  - **Evidencia:** `backend/app.py:337,1421` y `lib/main.dart:1347` (`Image.network(cubit.api.resolveAuthenticatedFileUrl(...))`). Puede quedar en logs de proxies/servidores HTTP.
- **`HALL-09` — Soporte parcial de adjuntos en UI**
  - **Evidencia:** `backend/app.py:30-36` acepta PDF, TXT, ZIP e imágenes, pero `lib/main.dart:955-965` solo expone `ImagePicker.pickImage(source: ImageSource.gallery, imageQuality: 80)` y no ofrece apertura/descarga de adjuntos no-imagen al pulsarlos (`L1358-1375`).
- **`HALL-10` — Posible apilado de ruta al abrir deep link estando autenticado**
  - **Evidencia:** `lib/main.dart:184` usa `_router.push(parsed.routePath)`, pudiendo duplicar la ruta en el stack si pasa la ventana de 2s del deduplicador.
- **`HALL-11` — Sin `WidgetsBindingObserver` para reconexión inmediata al volver a primer plano**
  - **Evidencia:** Búsqueda en `realtime_chat_deeplink_app/lib/*.dart` sin coincidencias de `WidgetsBindingObserver`.
- **`HALL-12` — Detalles de entrega Android y organización de carpetas**
  - **Evidencia:** `android/app/build.gradle.kts:19,36` mantiene `com.example.realtime_chat_deeplink_app` y `release` firmado con `debug`; `lib/` no está dividido en subcarpetas `domain/`, `data/`, `presentation/`.

---

## 5. Evidencia concreta verificada

- **Backend:** `backend/app.py` (`RealtimeConnectionManager`, `create_app`, `decode_access_token`, `upload_attachment`, `download_attachment`, `accept_group_invite`, `websocket_chat`), `backend/test_app.py` (2 funciones `test_*`).
- **Flutter:** `lib/chat_domain.dart`, `lib/chat_services.dart` (`defaultApiBaseUrl`, `defaultDeepLinkBaseUrl`, `SessionAndOutboxStore`, `ChatApiClient`, `ChatRealtimeSocket`), `lib/chat_bloc.dart` (`ChatWorkspaceCubit`, `_handleAuthRejection`, `logout`, `_recoverAndFlushAfterConnect`), `lib/main.dart` (`_CubitRouterRefresh`, `GoRouter`, `InviteAcceptPage`, `ChatRoomPage`), `test/chat_domain_test.dart` (6 pruebas).
- **Android:** `android/app/build.gradle.kts`, `android/app/src/main/AndroidManifest.xml`, `android/app/src/debug/AndroidManifest.xml`, `android/app/src/main/res/xml/network_security_config.xml`.

---

## 6. Variables y configuraciones necesarias

| Variable / Parámetro | Valor actual / Defecto | Conocido vs Externo | Uso |
| :--- | :--- | :--- | :--- |
| `CHAT_API_URL` (`--dart-define`) | Android `http://10.0.2.2:8006` / otro `http://127.0.0.1:8006` | **Conocido (local)** / **Externo (LAN o prod)** | Base REST/WS. En teléfono físico debug usar `http://<IP_LAN>:8006` o `adb reverse tcp:8006 tcp:8006` con `http://127.0.0.1:8006`. |
| `DEEP_LINK_BASE_URL` (`--dart-define`) | `https://chat.ejemplo.local` | **Externo para prod** | Base al compartir enlaces HTTPS desde la app. |
| `CHAT_WS_URL` (`--dart-define`, opcional) | Derivado de `CHAT_API_URL` (`ws`/`wss`) | Conocido | Override explícito de endpoint WS. |
| `CHAT_AUTH_SECRET` (env backend) | `"local-dev-only-secret-change-in-prod"` | **Externo en prod** | Secreto firma tokens HMAC-SHA256. |
| `HEARTBEAT_TTL_SECONDS`, `CHAT_DB_PATH`, `CHAT_MEDIA_DIR` | `65s`, `chat.sqlite3`, `media/` | Conocido | Operación del servidor FastAPI. |
| `ANDROID_APP_PACKAGE` (env backend) | `com.example.realtime_chat_deeplink_app` | Conocido (o cambiar si cambia `applicationId`) | `/.well-known/assetlinks.json`. |
| `ANDROID_SHA256_CERT_FINGERPRINTS` (env backend) | `""` (vacío) | **Externo (keystore)** | Obligatorio para App Links HTTPS verificados. |
| `IOS_APP_ID` (env backend) | `TEAMID.com.example.realtimeChatDeeplinkApp` | **Externo (Apple Team ID)** | `/.well-known/apple-app-site-association`. |
| `LIVE_CHAT_API_URL` (env test) | No definida por defecto | Conocido (local) | Activa prueba E2E real en `flutter test`. |

---

## 7. Matriz de funcionalidades frente a pruebas existentes

| Funcionalidad | Prueba Python (`backend/test_app.py`) | Prueba Dart (`test/chat_domain_test.dart`) | Prueba física Android |
| :--- | :---: | :---: | :---: |
| Registro, login, token inválido (`4401`) | Sí | Sí (solo con `LIVE_CHAT_API_URL`) | **Pendiente** |
| Mensajería 2 clientes, ACK, entrega, lectura, presencia, typing | Sí | Sí (solo con `LIVE_CHAT_API_URL`) | **Pendiente** |
| Edición propia, borrado lógico, bloqueo edición ajena | Sí | `mergeMessages` (unit) | **Pendiente** |
| Idempotencia `id_cliente` y backoff reconexión | Sí (idempotencia) | Sí (backoff unit) | **Pendiente** |
| Heartbeat timeout (`1001`) y offline presence | Sí | No (mock/timer no ejercitado en unit) | **Pendiente** |
| Adjuntos HTTP (`403` no participante + descarga) | Sí | No | **Pendiente** |
| Deep Link parser, deduplicador, retención en `logout()` | No | Sí (unit) | **Pendiente** |
| Deep Link privado `403` e invitación grupo / revocación `410` | Sí | `403` solo con `LIVE_CHAT_API_URL` | **Pendiente** |
| Expiración `401`/`4401` en UI/Cubits + `pending_approval` | No | No | **Pendiente** |

---

## 8. Lista ordenada de correcciones y fases recomendadas

1. **Fase 1 — Correcciones rápidas previas a pruebas físicas:**
   - Corregir `InviteAcceptPage` (`lib/main.dart:1520`) para no mostrar *"Ir al chat del grupo"* cuando `status == 'pending_approval'` (y decidir si se implementan endpoints de aprobación para `join_requests` o se oculta `requiere_aprobacion` si no se requiere).
   - Corregir `sync.recover` sin `since` en `backend/app.py:1536-1544` para obtener los **50 más recientes** ordenados cronológicamente.
   - Limpiar dependencia no utilizada `supabase_flutter` en `pubspec.yaml` (o documentar explícitamente su exclusión si `AGENTS.md` ya no la requiere en App 06).
   - Añadir `WidgetsBindingObserver` en `_RealtimeChatAppState` para reconectar al volver a primer plano.
2. **Fase 2 — Revalidación automatizada y compilación:**
   - Ejecutar `pytest -v`, `flutter analyze`, `flutter test` (con `LIVE_CHAT_API_URL=http://127.0.0.1:8006` contra `uvicorn` vivo) y recompilar `app-debug.apk`.
3. **Fase 3 — Pruebas físicas en Android (entorno local sin dominio público):**
   - Conectar dispositivo Android por ADB (`adb reverse tcp:8006 tcp:8006` con `CHAT_API_URL=http://127.0.0.1:8006`, o LAN HTTP en build debug).
   - Validar login/registro, chat en tiempo real con segundo cliente, envío de imagen, modo avión + reconexión + `sync.recover`, apertura de `realtimechat://app/chat/<id>` y `realtimechat://app/invite/<token>` en frío/segundo plano/sin sesión y rechazo `403`.
4. **Fase 4 — Endurecimiento para producción (si se despliega públicamente):**
   - Configurar `CHAT_AUTH_SECRET`, restringir `allow_origins` en CORS, evaluar `flutter_secure_storage`, definir dominio HTTPS + `ANDROID_SHA256_CERT_FINGERPRINTS` y keystore de release.

---

## 9. Criterios verificables para considerar terminada la aplicación

1. Correcciones de Fase 1 aplicadas sin advertencias en `flutter analyze` (`0 issues`).
2. `pytest -v` (`backend/test_app.py`) y `flutter test` (incluyendo ejecución real con `LIVE_CHAT_API_URL`) aprobados al 100%.
3. `app-debug.apk` recompilado tras las últimas correcciones e instalado en dispositivo físico Android.
4. Evidencia física (capturas + logs sanitizados) de:
   - Comunicación en vivo entre 2 sesiones (presencia, typing, envío, entrega y lectura).
   - Persistencia de outbox offline tras pérdida real de red y recuperación automática al reconectar.
   - Apertura de Deep Link `realtimechat://app/chat/<id>` e `invite/<token>` con y sin sesión activa, y bloqueo `403` para usuario ajeno.
   - Manejo limpio de sesión expirada (`401`/`4401`) redirigiendo a `/login` sin bucles de reconexión.
5. *(Solo si el alcance exige App Links HTTPS públicos)*: dominio HTTPS activo sirviendo `/.well-known/assetlinks.json` con huella SHA-256 verificada en dispositivo.
