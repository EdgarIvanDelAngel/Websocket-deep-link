# Aplicación 06 — Mensajería en tiempo real con WebSockets y Deep Linking (`realtime_chat_deeplink_app`)

Aplicación móvil desarrollada con Flutter, `flutter_bloc`, `go_router`, `web_socket_channel`, `dio` y `app_links`, conectada al servidor FastAPI local ubicado en `../backend`.

## Funcionalidades principales

- **Autenticación y sesión persistente:** Registro, inicio de sesión, cierre de sesión y almacenamiento local de sesión y bandeja de salida (`SharedPreferences`).
- **Directorio de usuarios y presencia en vivo:** Estado online/offline en tiempo real (`presence.update`) respaldado por heartbeat `connection.ping` / `connection.pong`.
- **Conversaciones individuales y grupales:** Creación de chats 1:1 y grupos, administración de integrantes y conteo de mensajes no leídos (`unread_count`).
- **Mensajería bidireccional WebSocket (`/ws/v1/chat`):**
  - Estados `sending`, `sent`, `delivered` y `read`.
  - Indicador temporal de escritura (`typing.start` / `typing.stop` con expiración automática).
  - Edición de mensajes propios y eliminación lógica validada en servidor.
  - Subida de imágenes y archivos por HTTP (`POST /api/v1/attachments`) con notificación WebSocket y descarga autenticada.
  - Reconexión automática progresiva (`1s..30s`), recuperación `sync.recover` y reenvío idempotente de mensajes pendientes por `id_cliente`.
- **Deep Linking y seguridad:**
  - Enlaces HTTPS (`https://<dominio>/chat/<id>`, `/invite/<token>`) y esquema local `realtimechat://app/...`.
  - Retención del destino pendiente durante el inicio de sesión (`/login?next=...`).
  - Verificación obligatoria de permisos en servidor antes de abrir cualquier conversación privada (`403 Acceso denegado` para usuarios ajenos).
  - Enlaces de invitación a grupos con vigencia y revocación.

## Configuración de Android App Links e iOS Universal Links

1. **Android (`android/app/src/main/AndroidManifest.xml`):**
   - Sustituir `android:host="chat.ejemplo.local"` por el dominio HTTPS real y publicar `GET /.well-known/assetlinks.json` desde el backend configurando `ANDROID_APP_PACKAGE` y `ANDROID_SHA256_CERT_FINGERPRINTS`.
   - Para pruebas locales sin dominio público en emulador/dispositivo mediante ADB:
     ```powershell
     adb shell am start -a android.intent.action.VIEW -d "realtimechat://app/chat/<CONVERSATION_ID>"
     ```
2. **iOS (`Runner.entitlements` / Associated Domains):**
   - Agregar `applinks:<dominio>` en Xcode y exponer `GET /.well-known/apple-app-site-association` con `IOS_APP_ID=<TEAM_ID>.<BUNDLE_ID>`.

## Ejecución

1. Iniciar el backend FastAPI en `../backend`:
   ```powershell
   cd ..\backend
   .\.venv\Scripts\uvicorn app:app --host 0.0.0.0 --port 8006
   ```
2. Ejecutar la aplicación Flutter:
   ```powershell
   flutter pub get
   flutter run
   ```
