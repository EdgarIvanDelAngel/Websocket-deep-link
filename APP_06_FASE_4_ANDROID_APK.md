# APP 06 — FASE 4: Configuración Android y generación de APK

**Proyecto:** WebSocket + Deep Link (`realtime_chat_deeplink_app` + `backend`)  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Agente:** Antigravity / Gemini Neon  
**Fecha:** 2026-12-01  

---

## 1. Resumen ejecutivo

Se completó la configuración Android de **App 06 (`realtime_chat_deeplink_app`)**, atendiendo **HALL-01** y la configuración Android de **HALL-12**. Se sustituyó el identificador de ejemplo `com.example.realtime_chat_deeplink_app` por `com.edgar.realtimechat`, se separaron explícitamente las políticas de red Debug y Release, se desvinculó el build Release de la firma Debug preparándolo para `android/key.properties` local, se añadió validación de endpoints en tiempo de ejecución y se compiló e instaló un nuevo `app-debug.apk` en el dispositivo físico **POCO M7 Pro 5G** (`DYT46HZPGAYHY96L`).

No se generaron keystores ni contraseñas reales, no se publicaron artefactos, no se ejecutaron `git commit`/`git push`/`merge` y no se adelantó la verificación externa de Android App Links (Fase 5) ni la campaña funcional completa E2E en dispositivo (Fase 6).

---

## 2. Comparativa de configuración Android (anterior vs. final)

| Aspecto | Configuración anterior | Configuración final |
| --- | --- | --- |
| `applicationId` / `namespace` | `com.example.realtime_chat_deeplink_app` | `com.edgar.realtimechat` |
| `MainActivity.kt` | `kotlin/com/example/realtime_chat_deeplink_app/MainActivity.kt` | `kotlin/com/edgar/realtimechat/MainActivity.kt` (`package com.edgar.realtimechat`, actividad `.MainActivity` conservada en `AndroidManifest.xml`) |
| `ANDROID_APP_PACKAGE` (backend defecto) | `com.example.realtime_chat_deeplink_app` | `com.edgar.realtimechat` (`backend/app.py` y `backend/.env.example`) |
| `src/main/res/xml/network_security_config.xml` | Bloqueaba HTTP global pero permitía `10.0.2.2`, `127.0.0.1` y `localhost` también en Release | HTTPS obligatorio únicamente (`<base-config cleartextTrafficPermitted="false" />`) para Release y Profile |
| `src/debug/res/xml/network_security_config.xml` | No existía | Permite HTTP únicamente hacia `10.0.2.2`, `127.0.0.1` y `localhost` en Debug (`base-config` en `false`) |
| `src/debug/AndroidManifest.xml` | Declaraba `android:usesCleartextTraffic="true"` global | Eliminado `usesCleartextTraffic="true"`; gobierna `src/debug/res/xml/network_security_config.xml` |
| Firma `release` (`build.gradle.kts`) | `signingConfig = signingConfigs.getByName("debug")` | Carga opcional de `android/key.properties`; sin firma Debug en Release y con bloqueo explícito en Gradle si falta `key.properties` |
| Validación de variables en app | Sin validación explícita Debug vs Release | `validateRuntimeEndpoints` en `lib/chat_services.dart` + aviso/bloqueo comprensible en `LoginRegisterPage` + `dart_defines.example.json` |
| APK en disco | `app-debug.apk` del `27/11/2026` (obsoleto) | `app-debug.apk` del `12/01/2026 19:39:05` (`173,812,302` bytes) |

---

## 3. Identificador Android definitivo e impacto en Deep Links

- **Identificador definitivo:** `com.edgar.realtimechat` (alineado entre `namespace`, `applicationId` en `android/app/build.gradle.kts`, paquete Kotlin de `MainActivity.kt`, valor por defecto de `ANDROID_APP_PACKAGE` en `backend/app.py` y `backend/.env.example`).
- **Impacto en enlaces profundos:**
  - **Esquema personalizado (`realtimechat://app/chat/<id>` y `realtimechat://app/invite/<token>`):** sigue operando sin cambios mediante el `<intent-filter>` de `.MainActivity`. Al cambiar el `applicationId`, coexiste de forma independiente respecto a instalaciones previas de `com.example.realtime_chat_deeplink_app`; en pruebas manuales dirigidas con `adb shell am start` se especificó el paquete `com.edgar.realtimechat`.
  - **Android App Links HTTPS (`https://<host>/chat/*` y `/invite/*`):** `backend/app.py` (`/.well-known/assetlinks.json`) ahora declara por defecto `"package_name": "com.edgar.realtimechat"`, listo para combinarse con la huella SHA-256 del keystore de distribución en la Fase 5.

---

## 4. Política de red HTTP/HTTPS y conectividad por entorno

- **Release / Profile (`src/main/res/xml/network_security_config.xml`):**
  - `<base-config cleartextTrafficPermitted="false" />`. Toda comunicación REST/WebSocket en Release exige `https://` y `wss://` con certificado TLS válido.
- **Debug (`src/debug/res/xml/network_security_config.xml`):**
  - `<base-config cleartextTrafficPermitted="false" />` (sin HTTP global indiscriminado) + `<domain-config cleartextTrafficPermitted="true">` restringido a `10.0.2.2`, `127.0.0.1` y `localhost`.

| Entorno | Dirección recomendada para `CHAT_API_URL` | Notas técnicas |
| --- | --- | --- |
| **Emulador Android (Debug)** | `http://10.0.2.2:8006` (valor por defecto en `defaultApiBaseUrl()`) | `10.0.2.2` enruta al `127.0.0.1` del host anfitrión; `localhost` dentro del dispositivo apunta al propio teléfono/emulador. |
| **Dispositivo físico USB (Debug)** | `http://127.0.0.1:8006` | Requiere ejecutar `adb reverse tcp:8006 tcp:8006` con el servidor FastAPI corriendo en el puerto `8006` del equipo anfitrión. |
| **Dispositivo físico Wi-Fi LAN (Debug)** | `http://<IP_LAN_ANFITRION>:8006` | Requiere agregar temporalmente `<domain includeSubdomains="false"><IP_LAN_ANFITRION></domain>` en `src/debug/res/xml/network_security_config.xml` (nunca en `src/main/`) o usar túnel HTTPS local. |
| **Producción / Release** | `https://<dominio-real-backend>` (externo, pendiente) | Obligatorio `https://` (`wss://` derivado para WebSocket) y `DEEP_LINK_BASE_URL=https://<dominio-real>`. |

---

## 5. Variables de entorno y validación en cliente

Variables definidas mediante `--dart-define` / `--dart-define-from-file`:
- `CHAT_API_URL`: Base HTTP/HTTPS del backend FastAPI.
- `DEEP_LINK_BASE_URL`: Base HTTPS usada al compartir invitaciones o conversaciones.
- `CHAT_WS_URL` *(opcional)*: Override explícito del endpoint WebSocket (si se omite, se deriva de `CHAT_API_URL` con `ws://` o `wss://` en `/ws/v1/chat`).

Se creó `realtime_chat_deeplink_app/dart_defines.example.json` (sin credenciales ni secretos reales) y se implementó `validateRuntimeEndpoints` en `lib/chat_services.dart` junto con su aviso/bloqueo en `LoginRegisterPage` (`lib/main.dart`):
- En **Debug**, acepta `http://` o `https://` con host válido (incluidos `10.0.2.2` y `127.0.0.1`).
- En **Release** (`kReleaseMode`), exige `https://` en `CHAT_API_URL` distinto de `10.0.2.2`, `127.0.0.1` y `localhost`, y exige `https://` en `DEEP_LINK_BASE_URL` distinto del dominio de ejemplo `chat.ejemplo.local`, mostrando un mensaje claro con los `--dart-define` requeridos en lugar de fallar silenciosamente.

---

## 6. Estado de firma Android

- **Debug:** El APK generado está firmado con el certificado estándar de desarrollo Android Debug:
  - DN: `C=US, O=Android, CN=Android Debug`
  - SHA-256: `47e8ebfb45e58ca331f0bf235bb5bab51fb2948d878d4640dbed1d63b160dd54`
- **Release:** Se eliminó `signingConfigs.getByName("debug")`. `android/app/build.gradle.kts` lee `android/key.properties` únicamente si existe con `storeFile`, `storePassword`, `keyAlias` y `keyPassword` no vacíos. Se creó `android/key.properties.example` como plantilla (y `android/.gitignore` ignora `key.properties`, `**/*.keystore` y `**/*.jks`).
- **Verificación de bloqueo Release:** Al ejecutar `.\gradlew.bat assembleRelease --console=plain` sin `android/key.properties`, Gradle detiene el build con el error explícito:
  `Falta la configuracion de firma Release: crea android/key.properties a partir de android/key.properties.example con tu keystore real.`
- **Nota:** No existe todavía keystore ni APK Release de distribución porque no fue proporcionado por el usuario.

---

## 7. Validaciones automatizadas y compilación ejecutadas

1. `flutter pub get` (en `realtime_chat_deeplink_app/`) → `Got dependencies!`
2. `dart format lib test` → `Formatted 5 files (1 changed) in 0.27 seconds.`
3. `flutter analyze` → `No issues found! (ran in 9.1s)`
4. `flutter test --reporter expanded` → `00:06 +12: All tests passed!` (incluye nueva prueba unitaria para `validateRuntimeEndpoints`; nota: el test `'live 2-client Flutter <-> FastAPI WebSocket & Deep Link authorization E2E'` depende de `LIVE_CHAT_API_URL` cuando se corre contra servidor vivo).
5. `.\.venv\Scripts\pytest.exe -v` (en `backend/`) → `5 passed in 6.75s`
6. `flutter build apk --debug` → `√ Built build\app\outputs\flutter-apk\app-debug.apk` (`364.5s`)
7. `.\gradlew.bat assembleRelease --console=plain` (sin `key.properties`) → Falló según lo esperado con código `1` por la guarda de firma Release.

---

## 8. Artefacto APK generado

- **Ruta exacta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\realtime_chat_deeplink_app\build\app\outputs\flutter-apk\app-debug.apk`
- **Tamaño:** `173,812,302` bytes (`~165.76 MB`)
- **Fecha de modificación:** `12/01/2026 19:39:05`
- **Verificación de firma (`apksigner verify --print-certs`):**
  - `Signer #1 certificate DN: C=US, O=Android, CN=Android Debug`
  - `Signer #1 certificate SHA-256 digest: 47e8ebfb45e58ca331f0bf235bb5bab51fb2948d878d4640dbed1d63b160dd54`

---

## 9. Instalación y comprobaciones físicas iniciales en POCO M7 Pro 5G

- **Dispositivo:** `DYT46HZPGAYHY96L` (`model:2409FPCC4G`, `citrine_p_global`, estado `device`).
- **Instalación:** `adb -s DYT46HZPGAYHY96L install -r build\app\outputs\flutter-apk\app-debug.apk` → `Performing Streamed Install` / `Success`. No se eliminaron datos de `com.example.realtime_chat_deeplink_app` ni de otras aplicaciones.
- **Inicio en frío (`am start -W -n com.edgar.realtimechat/.MainActivity`):** `Status: ok`, `LaunchState: COLD`, `TotalTime: 6024`, proceso activo `PID 19660`.
- **Pantallas de autenticación:** Se verificó mediante `uiautomator dump` la vista **Iniciar sesión** (`Mensajería en tiempo real (FastAPI WS + Deep Links)`, campo servidor `http://10.0.2.2:8006`, botón `Entrar`, enlace `¿No tienes cuenta? Regístrate aquí`) y al pulsar el cambio a registro se verificó la vista **Crear cuenta** (`Registrarme`, `¿Ya tienes cuenta? Inicia sesión`).
- **Permisos y proveedores (`dumpsys package com.edgar.realtimechat`):** `android.permission.INTERNET: granted=true`, `versionName=1.0.0`, `ImagePickerFileProvider` y `ShareFileProvider` bajo autoridad `com.edgar.realtimechat.*`.
- **Deep links locales:**
  - `realtimechat://app/chat/test-conv-123` → La UI mostró el aviso `Destino Deep Link en espera: /chat/test-conv-123` sin cierre inesperado.
  - `realtimechat://app/invite/test-token-123` → La UI actualizó a `Destino Deep Link en espera: /invite/test-token-123` sin cierre inesperado.
- **Segundo plano y regreso (`KEYCODE_HOME` → espera 2s → `am start`):** `LaunchState: HOT`, `TotalTime: 173`, conservando el mismo `PID 19660`.
- **Logs (`logcat -d -s AndroidRuntime:E flutter:I`):** Sin excepciones fatales (`AndroidRuntime:E` vacío); inicialización correcta de Flutter/Impeller.

---

## 10. Limitaciones y requisitos externos pendientes

1. **Login y WebSocket en vivo desde dispositivo:** En esta Fase 4 no se levantó una sesión de backend conectada ni se ejecutaron pruebas E2E funcionales (mensajería, adjuntos con cámara/archivos, `401`/`4401`, outbox offline); esa validación completa corresponde a la **Fase 6**, usando en Debug `adb reverse tcp:8006 tcp:8006` con `http://127.0.0.1:8006` o una URL de backend accesible.
2. **Release / producción:** Requiere externamente dominio público HTTPS para `CHAT_API_URL` y `DEEP_LINK_BASE_URL`, certificado TLS válido y keystore real en `android/key.properties` + huella SHA-256 en `ANDROID_SHA256_CERT_FINGERPRINTS` (Fase 5).
3. **Estructura de carpetas en `lib/`:** Dentro de `HALL-12`, quedó pendiente únicamente la reorganización cosmética de `lib/*.dart` en subcarpetas `domain/`, `data/`, `presentation/`, omitida deliberadamente para respetar entregas incrementales sin mover archivos innecesariamente.

---

## 11. Estado final de hallazgos y de Git

| Hallazgo | Estado tras Fase 4 |
| --- | --- |
| `HALL-01` | **Resuelto**: nuevo `app-debug.apk` compilado tras Fases 1–4 y políticas de red Debug/Release separadas explícitamente. |
| `HALL-12` | **Resuelto en configuración Android**: `applicationId`/`namespace` definitivo (`com.edgar.realtimechat`), `MainActivity` migrada y firma Release desacoplada de Debug mediante `android/key.properties`. *(Organización interna de `lib/` en subcarpetas queda fuera de alcance incremental).* |

- **Estado de Git:** Sin commits, sin push y sin merge. Todos los cambios modificados y creados permanecen únicamente dentro de `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`.
