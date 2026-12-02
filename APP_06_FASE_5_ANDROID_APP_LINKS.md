# APP 06 — FASE 5: Android App Links HTTPS

**Proyecto:** WebSocket + Deep Link (`realtime_chat_deeplink_app` + `backend`)  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Package ID:** `com.edgar.realtimechat`  
**Agente:** Antigravity / Gemini Neon  
**Fecha:** 2026-12-01  

---

## 1. Estado original de HALL-02

- `realtime_chat_deeplink_app/android/app/src/main/AndroidManifest.xml` declaraba el `<intent-filter android:autoVerify="true">` apuntando de forma fija al host de ejemplo `chat.ejemplo.local` (`/chat/` e `/invite/`).
- `backend/app.py` exponía `/.well-known/assetlinks.json` devolviendo `sha256_cert_fingerprints: []` cuando `ANDROID_SHA256_CERT_FINGERPRINTS` no estaba definido y sin validar el formato de las huellas ni ofrecer una plantilla revisable.
- No existía un dominio HTTPS público autorizado ni un keystore Release definitivo, por lo que Android no podía verificar automáticamente la asociación (`chat.ejemplo.local: 1024`).

---

## 2. Configuración final implementada

1. **Parametrización del host en Gradle y Manifiesto:**
   - `realtime_chat_deeplink_app/android/app/build.gradle.kts` (`defaultConfig`): define `manifestPlaceholders["appLinksHost"]` leyendo la propiedad opcional `-PAPP_LINKS_HOST=<dominio_real>`, manteniendo `"chat.ejemplo.local"` únicamente como respaldo de desarrollo cuando no se especifica dominio real.
   - `realtime_chat_deeplink_app/android/app/src/main/AndroidManifest.xml`: reemplaza `android:host="chat.ejemplo.local"` por `android:host="${appLinksHost}"` en el `<intent-filter android:autoVerify="true">` HTTPS (`/chat/` y `/invite/`), conservando íntegro el `<intent-filter>` separado para deep links locales `realtimechat://app/chat/` y `realtimechat://app/invite/`.
2. **Endurecimiento de `/.well-known/assetlinks.json` y plantilla revisable:**
   - `backend/app.py`: añade `parse_android_sha256_fingerprints` (regex `^([0-9A-Fa-f]{2}:){31}[0-9A-Fa-f]{2}$`, normalización a mayúsculas y deduplicación) y responde mediante `JSONResponse(..., media_type="application/json")` sin redirecciones, usando `ANDROID_APP_PACKAGE` por defecto `com.edgar.realtimechat`.
   - `backend/assetlinks.example.json`: plantilla JSON válida con la estructura oficial de Digital Asset Links para `com.edgar.realtimechat` y placeholder explícito para la huella SHA-256 Release.
   - `backend/.env.example`: documenta el formato exacto de `ANDROID_SHA256_CERT_FINGERPRINTS` y la distinción estricta entre huella Debug y Release.
3. **Validación estricta de esquemas en Flutter:**
   - `realtime_chat_deeplink_app/lib/chat_domain.dart` (`PendingAppLink.parse`): acepta únicamente `https`/`http` con host no vacío, `realtimechat` con `host == 'app'` o rutas relativas sin esquema (`/chat/...`, `/invite/...`), rechazando esquemas arbitrarios (`javascript://`, `ftp://`) o hosts inválidos en `realtimechat://`. Se mantiene íntegramente el flujo de retención de destino pendiente tras login, prevención de rutas duplicadas (Fase 3), aprobaciones de grupo (Fase 1) y control de permisos `403` obligatorio en backend.

---

## 3. Dominios detectados y Package ID

- **Package ID definitivo:** `com.edgar.realtimechat`
- **Dominios / hosts detectados en el proyecto:**
  - `chat.ejemplo.local` (placeholder de ejemplo presente en `AndroidManifest.xml` vía respaldo `appLinksHost`, `chat_services.dart`, `main.dart` y `dart_defines.example.json`).
  - **No existe ningún dominio HTTPS público autorizado en el proyecto ni proporcionado por el usuario.** Por restricción expresa, no se inventó un dominio real ni se publicó `chat.ejemplo.local` como si fuera de producción.

---

## 4. Certificados y huellas SHA-256

- **Certificado Debug (solo desarrollo / pruebas locales):**
  - DN: `C=US, O=Android, CN=Android Debug`
  - Huella SHA-256 observada en el APK Debug y en el dispositivo POCO M7 Pro 5G:  
    `47:E8:EB:FB:45:E5:8C:A3:31:F0:BF:23:5B:B5:BA:B5:1F:B2:94:8D:87:8D:46:40:DB:ED:1D:63:B1:60:DD:54`
  - Uso: válido únicamente para pruebas de desarrollo; **no debe reutilizarse como huella de producción**.
- **Certificado Release (distribución):**
  - **Pendiente.** No existe keystore Release ni huella SHA-256 de producción proporcionada por el usuario, y no se generó ni versionó ningún keystore o huella ficticia.

---

## 5. Plantilla de `assetlinks.json` e Intent Filters

### Plantilla `backend/assetlinks.example.json`
```json
[
  {
    "relation": [
      "delegate_permission/common.handle_all_urls"
    ],
    "target": {
      "namespace": "android_app",
      "package_name": "com.edgar.realtimechat",
      "sha256_cert_fingerprints": [
        "REEMPLAZAR_CON_HUELLA_SHA256_RELEASE_EN_FORMATO_AA:BB:CC:..."
      ]
    }
  }
]
```

### Intent Filters declarados en `AndroidManifest.xml`
1. **Android App Links HTTPS (`autoVerify="true"`):**
   - `android:scheme="https"`, `android:host="${appLinksHost}"`, `android:pathPrefix="/chat/"`
   - `android:scheme="https"`, `android:host="${appLinksHost}"`, `android:pathPrefix="/invite/"`
2. **Deep links locales (conservados sin cambios):**
   - `android:scheme="realtimechat"`, `android:host="app"`, `android:pathPrefix="/chat/"`
   - `android:scheme="realtimechat"`, `android:host="app"`, `android:pathPrefix="/invite/"`

---

## 6. Pruebas ejecutadas y resultados reales

| Prueba / Verificación | Resultado real | Alcance |
| --- | --- | --- |
| `.\.venv\Scripts\python.exe -m json.tool assetlinks.example.json` | `JSON_VALID=OK` (código 0) | Sintaxis JSON de la plantilla |
| `.\.venv\Scripts\pytest.exe -v` (`backend/`) | `6 passed in 6.39s` | Incluye `test_assetlinks_json_structure_package_and_sha256_validation` (`200 OK`, `application/json`, sin redirecciones, `com.edgar.realtimechat`, filtrado y normalización SHA-256) |
| `dart format lib test` | `Formatted 5 files (1 changed) in 0.21 seconds.` | Formato Dart |
| `flutter analyze` | `No issues found! (ran in 21.9s)` | Análisis estático Flutter |
| `flutter test --reporter expanded` | `00:06 +13: All tests passed!` | Incluye `HTTPS App Links preserve pending target across login and still enforce 403 backend authorization` y todas las pruebas previas *(nota: el caso `'live 2-client Flutter <-> FastAPI WebSocket & Deep Link authorization E2E'` depende de `LIVE_CHAT_API_URL`)* |
| `adb -s DYT46HZPGAYHY96L shell pm get-app-links com.edgar.realtimechat` | Firma Debug registrada; `Domain verification state: chat.ejemplo.local: 1024` | Confirma en POCO M7 Pro 5G que el dominio placeholder **no está verificado** (`1024`) |
| Verificación HTTPS pública remota (DNS, TLS, `GET https://<dominio>/.well-known/assetlinks.json` y apertura HTTPS real en dispositivo) | **No ejecutada / Bloqueada** | Sin dominio HTTPS público ni certificado Release definitivo |

---

## 7. Requisitos externos pendientes para completar la asociación HTTPS

Para pasar de preparación local a verificación real de Android App Links en producción se requiere externamente:
1. **Dominio HTTPS público** con resolución DNS activa y **certificado TLS válido** apuntando al servidor donde corre el backend FastAPI (sin redirecciones en `GET /.well-known/assetlinks.json`).
2. **Keystore Release definitivo** configurado localmente en `realtime_chat_deeplink_app/android/key.properties` y extracción de su huella SHA-256 real.
3. **Configuración de despliegue del backend:** establecer `ANDROID_APP_PACKAGE=com.edgar.realtimechat` y `ANDROID_SHA256_CERT_FINGERPRINTS=<HUELLA_SHA256_RELEASE>`.
4. **Compilación Release con host y defines reales:** compilar pasando `-PAPP_LINKS_HOST=<tu-dominio-https>`, `--dart-define=CHAT_API_URL=https://<tu-api>` y `--dart-define=DEEP_LINK_BASE_URL=https://<tu-dominio-https>`.
5. **Revalidación física posterior:** comprobar en el dispositivo con `adb shell pm get-app-links com.edgar.realtimechat` que el dominio aparezca como `verified` y probar la apertura de un enlace `https://<tu-dominio>/chat/...` e `/invite/...` desde una app externa.

---

## 8. Estado final de HALL-02 y confirmación de Git

- **Estado de `HALL-02`:** **Preparado localmente / Bloqueado externamente** (estructura de manifiesto, endpoint `/.well-known/assetlinks.json`, plantilla, validación de huellas y navegación Flutter completados y probados localmente; **no se declara verificada la asociación HTTPS remota** por falta de dominio público real y keystore Release).
- **Confirmación de Git y aislamiento:** Solo se modificó App 06 (`C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`). No se ejecutaron `git commit`, `git push`, `merge` ni despliegues remotos.
