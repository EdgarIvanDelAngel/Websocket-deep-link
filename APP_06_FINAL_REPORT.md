# Informe Final — Aplicación 06: Mensajería en tiempo real con WebSockets y Deep Linking

## Estado general: `IMPLEMENTADA Y PROBADA`

Se implementó un backend completo en FastAPI + SQLite + WebSockets autenticados (`Websocket + deep link/backend`) y se conectó de extremo a extremo la aplicación Flutter (`realtime_chat_deeplink_app`), comprobando comunicación en tiempo real entre **dos clientes simultáneos** tanto en pruebas de red Python (`uvicorn` + `websockets`) como desde clientes Dart reales (`flutter test` contra `uvicorn` en vivo), además de control estricto de autorización sobre enlaces Deep Link privados e invitaciones de grupo.

## Matriz de estado por módulo

| Módulo | Clasificación | Detalle |
|---|---|---|
| Backend FastAPI REST + WebSocket `/ws/v1/chat` + SQLite | `IMPLEMENTADA Y PROBADA` | Auth PBKDF2 + tokens HMAC, usuarios, chats 1:1 y grupales, adjuntos HTTP y validación de permisos. |
| Comunicación en tiempo real entre dos clientes, presencia, typing y recibos | `IMPLEMENTADA Y PROBADA` | Probado en vivo con 2 clientes simultáneos (`presence.update`, `connection.ping`/`pong`, `typing.start`, `message.ack`/`new`/`delivered`/`read`, `unread_count`). |
| Edición de mensajes propios, eliminación lógica e idempotencia `id_cliente` | `IMPLEMENTADA Y PROBADA` | Validación de autoría en servidor y deduplicación ante reintentos verificadas en pruebas automatizadas. |
| Reconexión progresiva, bandeja de salida local y recuperación `sync.recover` | `IMPLEMENTADA Y PROBADA` | Backoff progresivo (`1s..30s`), persistencia en `SharedPreferences` y reenvío seguro al reconectar. |
| Deep Linking (`/chat/:id`, `/invite/:token`), retención tras login y permisos `403` | `IMPLEMENTADA Y PROBADA` | Rutas protegidas, retención `?next=`, deduplicador de enlaces y rechazo `403` a no participantes verificados. |
| Verificación automática de dominio público HTTPS (Android App Links / iOS Universal Links) | `IMPLEMENTADA, PENDIENTE DE SERVICIO EXTERNO` | `AndroidManifest.xml` y endpoints `/.well-known/assetlinks.json` y `apple-app-site-association` listos; requiere publicar dominio HTTPS real con certificado y huella de firma. |

## Funcionalidades implementadas

- **Autenticación y directorio:** registro, inicio/cierre de sesión, persistencia local de sesión y directorio de usuarios con indicador en vivo `Conectado` / `Desconectado`.
- **Conversaciones individuales y grupales:** creación de chats 1:1 y grupos con roles (`admin` / `member`), alta de integrantes, historial paginado (`before` / `since`) y contador de no leídos por conversación.
- **Mensajería WebSocket completa:** estados `Enviando`, `Enviado`, `Entregado` y `Leído`, indicador temporal `"escribiendo..."` con auto-expiración, edición y borrado lógico solo por el autor, y carga/descarga autenticada de imágenes y archivos por HTTP notificada por WebSocket.
- **Deep Linking seguro:** soporte para enlaces HTTPS y esquema local `realtimechat://app/chat/<id>` y `realtimechat://app/invite/<token>`, conservación del enlace pendiente antes de autenticarse, validación en servidor antes de abrir conversaciones privadas y gestión de vigencia/revocación en invitaciones grupales.

## Archivos clave

- `Websocket + deep link/backend/app.py` — Servidor FastAPI REST + WebSocket `/ws/v1/chat`, SQLite `chat.sqlite3`, adjuntos y endpoints `.well-known`.
- `Websocket + deep link/backend/test_app.py` — Prueba automatizada de extremo a extremo con servidor `uvicorn` en vivo y dos clientes TCP WebSocket concurrentes.
- `Websocket + deep link/realtime_chat_deeplink_app/lib/chat_domain.dart` — Entidades, `PendingAppLink`, `DeepLinkDeduplicator`, `mergeMessages` y backoff.
- `Websocket + deep link/realtime_chat_deeplink_app/lib/chat_services.dart` — Cliente HTTP `ChatApiClient`, cliente `ChatRealtimeSocket` y persistencia `SessionAndOutboxStore`.
- `Websocket + deep link/realtime_chat_deeplink_app/lib/chat_bloc.dart` — `ChatWorkspaceCubit` con reconciliación en tiempo real y vaciado de bandeja pendiente.
- `Websocket + deep link/realtime_chat_deeplink_app/lib/main.dart` — Navegación `go_router`, captura `AppLinks` y pantallas de acceso, chats, directorio, sala de chat e invitaciones.
- `Websocket + deep link/realtime_chat_deeplink_app/android/app/src/main/AndroidManifest.xml` — Permiso `INTERNET` e `intent-filter` para App Links HTTPS y esquema `realtimechat://`.

## Cómo ejecutar el backend y la aplicación

### 1. Backend FastAPI + WebSocket

```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\backend"
.\.venv\Scripts\uvicorn app:app --host 0.0.0.0 --port 8006
```

### 2. Aplicación Flutter

```powershell
cd "C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\realtime_chat_deeplink_app"
flutter pub get
flutter run --dart-define=CHAT_API_URL=http://10.0.2.2:8006
```

### 3. Prueba de Deep Link en emulador/dispositivo Android conectado

```powershell
adb shell am start -a android.intent.action.VIEW -d "realtimechat://app/chat/<CONVERSATION_ID>"
```

## Pruebas ejecutadas y resultados reales

- Backend `pytest -v`: **Exitoso** — `1/1 passed in 2.38s` (`EXIT_PYTEST_APP06: 0`; ejercita registro de 3 usuarios, 2 conexiones WebSocket concurrentes, presencia, ping/pong, typing, `message.send`, idempotencia `id_cliente`, `unread_count`, `message.read`, bloqueo de edición ajena, edición propia, borrado lógico, adjuntos HTTP protegidos, bloqueo `403` en Deep Link privado e invitación de grupo + revocación `410`).
- `flutter pub get`: **Exitoso** (`exit code 0`).
- `dart format lib test`: **Exitoso** (`exit code 0`).
- `flutter analyze`: **Exitoso** — `No issues found! (ran in 21.0s)` (`exit code 0`).
- `flutter test` (con `LIVE_CHAT_API_URL=http://127.0.0.1:8006` contra `uvicorn` en vivo): **Exitoso** — `5/5` pruebas aprobadas (`exit code 0`).
- `flutter build apk --debug`: **Exitoso** (`exit code 0`).

## Artefacto APK Debug

- **Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\realtime_chat_deeplink_app\build\app\outputs\flutter-apk\app-debug.apk`
- **Tamaño:** `200,310,764` bytes (~191.0 MB).

## Configuraciones externas requeridas y pruebas físicas pendientes

- Para App Links HTTPS verificados automáticamente fuera de entorno local, publicar el backend bajo un dominio HTTPS real, configurar `ANDROID_APP_PACKAGE`, `ANDROID_SHA256_CERT_FINGERPRINTS` e `IOS_APP_ID`, y actualizar `android:host` en `AndroidManifest.xml` (o Associated Domains en iOS).
- Pendiente probar la apertura de enlaces desde WhatsApp/navegador externo en un teléfono físico conectado (`adb devices` vacío).

---

## Actualización — Reparación y validación (Estabilización App 06)

### Hallazgos iniciales y causas raíz

1. **Manejo incompleto de `401` y `4401`:**
   - `ChatApiClient._rethrowMapped` no distinguía respuestas HTTP `401` (token expirado o inválido), manteniéndose la sesión local activa con un token rechazado.
   - `ChatRealtimeSocket` no inspeccionaba `socket.closeCode == 4401` ni errores de autenticación en el handshake WebSocket, provocando reintentos infinitos de reconexión con un token inválido, y `GoRouter` carecía de `refreshListenable` para redirigir automáticamente a `/login` al expirar la sesión.
2. **Pérdida de `PendingAppLink` al cerrar sesión y doble consumo potencial:**
   - `ChatWorkspaceCubit.logout()` emitía un estado nuevo sin conservar `state.pendingLink`.
   - El redireccionamiento post-login dependía manualmente de `LoginRegisterPage._submit()` sin sincronización centralizada en `GoRouter`.
3. **Detección de conexiones WebSocket inactivas (heartbeat):**
   - En el cliente (`ChatRealtimeSocket`), no se verificaba la falta de recepción de tráfico/`connection.pong` más allá de `heartbeatTimeout` (60 s), ni existía control de época (`_connectEpoch`) ante reconexiones o cierres concurrentes.
   - En el backend (`backend/app.py`), `await websocket.receive_text()` bloqueaba indefinidamente si un cliente perdía conectividad sin cierre TCP limpio, impidiendo liberar la entrada y emitir `presence.update (online: false)`.
4. **Tráfico HTTP inseguro en Android para producción:**
   - `android/app/src/main/AndroidManifest.xml` tenía `android:usesCleartextTraffic="true"` de forma global para todos los builds, incluido `release`.
5. **Manejo de errores en gestión de grupo y timers en logout:**
   - `_showGroupManagementSheet` llamaba a `addParticipant` y `createGroupInvite` sin `try/catch`, y `logout()` no cancelaba `_typingTimers`.

### Correcciones realizadas y archivos modificados

- **`Websocket + deep link/backend/app.py`**:
  - Se agregó `heartbeat_ttl_seconds` configurable en `RealtimeConnectionManager` y `create_app(..., heartbeat_ttl_seconds=HEARTBEAT_TTL_SECONDS)`.
  - Se envolvió `websocket.receive_text()` con `asyncio.wait_for(..., timeout=heartbeat_ttl_seconds)` para cerrar conexiones inactivas con código `1001`, desregistrarlas y emitir `presence.update (online: false)`.
- **`Websocket + deep link/backend/test_app.py`**:
  - Se añadió `test_websocket_rejects_invalid_token_and_times_out_idle_client` para validar rechazo de token inválido y desconexión automática por inactividad con notificación de presencia.
- **`Websocket + deep link/realtime_chat_deeplink_app/lib/chat_services.dart`**:
  - Se añadió `ChatSessionExpiredException` para respuestas HTTP `401`.
  - Se reforzó `ChatRealtimeSocket` con `onAuthRejected`, detección de `closeCode == 4401` y errores de handshake `401`/`403`/`4401` sin bucle de reconexión, control de concurrencia `_connectEpoch` y timeout de heartbeat (`heartbeatTimeout = 60s` sobre `_lastReceivedAt`).
- **`Websocket + deep link/realtime_chat_deeplink_app/lib/chat_bloc.dart`**:
  - Se conectó `onAuthRejected` a `_handleAuthRejection`, se capturó `ChatSessionExpiredException` en `refreshOverview` y `loadAuthorizedConversation`, se cancelaron `_typingTimers` en `logout()`/`_handleAuthRejection()` y se preservó `state.pendingLink` al cerrar o expirar la sesión.
- **`Websocket + deep link/realtime_chat_deeplink_app/lib/main.dart`**:
  - Se añadió `_CubitRouterRefresh` + `refreshListenable` y redirección centralizada en `GoRouter` (con validación `_isSafeNextRoute`) para capturar deep links sin sesión, redirigir ante `401`/`4401` o logout y consumir `pendingLink` una sola vez tras autenticar.
  - Se agregó `try/catch` con retroalimentación `SnackBar` en `_showGroupManagementSheet` (`addParticipant`, `createGroupInvite`).
- **`Websocket + deep link/realtime_chat_deeplink_app/android/app/src/main/res/xml/network_security_config.xml`**, **`AndroidManifest.xml`** y **`src/debug/AndroidManifest.xml`**:
  - Se reemplazó `android:usesCleartextTraffic="true"` global por `android:networkSecurityConfig="@xml/network_security_config"` (`cleartextTrafficPermitted="false"` por defecto, permitiendo HTTP solo para `10.0.2.2`, `127.0.0.1` y `localhost`), manteniendo `android:usesCleartextTraffic="true"` únicamente en `src/debug/AndroidManifest.xml`.
- **`Websocket + deep link/realtime_chat_deeplink_app/test/chat_domain_test.dart`**:
  - Se añadió prueba unitaria para verificar que `ChatWorkspaceCubit.logout()` conserva `pendingLink` y `consumePendingLink()` lo consume una sola vez.

### Resultados exactos de validaciones tras la última edición

- Backend `.\.venv\Scripts\pytest.exe -v`: **Exitoso** — `2 passed in 3.53s` (`test_two_client_realtime_chat_presence_typing_receipts_edit_delete_and_idempotency`, `test_websocket_rejects_invalid_token_and_times_out_idle_client`).
- `dart format lib test`: **Exitoso** (`Formatted 5 files (3 changed) in 0.18 seconds`, `exit code 0`).
- `flutter analyze`: **Exitoso** (`No issues found! (ran in 20.3s)`, `exit code 0`).
- `flutter test`: **Exitoso** (`6/6` pruebas aprobadas — `All tests passed!`; nota: sin `LIVE_CHAT_API_URL` en el entorno, la prueba E2E en vivo retorna sin ejecutar la red, mientras las pruebas de red Python sí levantaron `uvicorn` en vivo).
- **APK:** No se regeneró en esta etapa por instrucción explícita; el `app-debug.apk` previo en disco es anterior a estas correcciones.

### Configuración externa pendiente, pruebas físicas y limitaciones

- **Servicios externos:** Dominio HTTPS público con certificado TLS, `ANDROID_APP_PACKAGE`, `ANDROID_SHA256_CERT_FINGERPRINTS` e `IOS_APP_ID` para verificación automática de Android App Links / iOS Universal Links; Associated Domains en iOS.
- **Pruebas físicas pendientes:** Verificar en dispositivo físico Android/iOS la apertura de deep links desde apps externas en frío y en segundo plano, transición `401`/`4401` en vivo y pérdida real de red móvil/Wi-Fi.
- **Limitación conocida:** El backend usa SQLite local (`chat.sqlite3`) y secreto por defecto de desarrollo (`CHAT_AUTH_SECRET`); en producción requiere secreto seguro y base de datos/despliegue HTTPS dedicado.
