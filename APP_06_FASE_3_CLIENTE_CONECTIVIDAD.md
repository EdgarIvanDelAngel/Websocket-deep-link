# APP 06 — FASE 3: Cliente y conectividad

**Proyecto:** WebSocket + Deep Link (`realtime_chat_deeplink_app` + `backend`)  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Agente:** Antigravity / Hydrogen Medium  
**Fecha:** 2026-12-01  

---

## 1. Resumen ejecutivo

Se completaron las correcciones locales de cliente y conectividad correspondientes a los hallazgos **HALL-07**, **HALL-09**, **HALL-10** y **HALL-11** definidos en `APP_06_AUDITORIA_INTEGRAL.md`, conservando íntegras las correcciones de la Fase 1 (`HALL-04`, `HALL-05`) y la Fase 2 (`HALL-03`, `HALL-08`).

Todas las validaciones estáticas y automatizadas locales pasaron tras la última edición (`flutter analyze`: `No issues found!`, `flutter test`: `11/11` aprobados, `pytest`: `5/5` aprobados). No se compiló el APK ni se ejecutaron pruebas físicas en dispositivo Android (reservadas para la Fase 4), y no se realizaron operaciones de `git commit`, `git push` ni `merge`.

---

## 2. Hallazgos atendidos y correcciones implementadas

### HALL-07 — Dependencia `supabase_flutter` sin uso
- **Problema original:** `realtime_chat_deeplink_app/pubspec.yaml` declaraba `supabase_flutter`, generando dependencias transitivas innecesarias sin ningún uso real en código, inicialización ni pruebas.
- **Verificación previa:** Se confirmó la ausencia total de referencias a `supabase` en `lib/*.dart`, `test/*.dart` y `android/app/build.gradle.kts`.
- **Corrección:** Se ejecutó `flutter pub remove supabase_flutter` (eliminando la dependencia y 18 paquetes transitivos sin uso) y se validó con `flutter pub get` (`Got dependencies!`).

### HALL-09 — Gestión de adjuntos: MIME/extensión, límite de 5 MB, confirmación, descarga y errores
- **Problema original:** El selector solo contemplaba imágenes mediante `image_picker`, sin validación previa de extensión/MIME ni tamaño máximo de 5 MB antes de leer bytes en memoria, sin confirmación de envío, sin descarga/apertura para documentos permitidos (`pdf`, `txt`, `zip`) ni manejo específico de permisos/errores `401`/`403`.
- **Correcciones:**
  - En `lib/chat_domain.dart`: se añadieron `kMaxAttachmentBytes` (5 MB), `kAllowedAttachmentExtensions` (`jpg`, `jpeg`, `png`, `gif`, `webp`, `pdf`, `txt`, `zip`), `mimeTypeForExtension`, `formatReadableFileSize`, `AttachmentValidationResult` y `validateAttachmentCandidate` para validar extensión/MIME y tamaño antes de leer el archivo completo.
  - En `lib/chat_services.dart`: `ChatApiClient.uploadAttachment` verifica existencia, longitud y `validateAttachmentCandidate` antes de `file.readAsBytes()`, e incluye mapeo de `.zip` a `application/zip`.
  - En `lib/chat_bloc.dart`: se añadió `downloadAndSaveAttachment` usando cabecera `Authorization: Bearer` y manejo de `401`, además de capturar `ChatSessionExpiredException` en `sendAttachmentMessage`.
  - En `lib/main.dart`: se agregó `file_picker` (`^13.4.1`, `FilePicker.pickFiles` sin `withData` y compatible con la API 13.4.1) junto con `_showAttachmentOptions` (galería, cámara, documentos `PDF`/`TXT`/`ZIP`), `_showAttachmentPermissionOrError`, diálogo de confirmación `_confirmAndSendAttachment` (nombre, MIME y tamaño legible) y apertura/descarga interactiva (`_openDocumentAttachment` con `SharePlus`) para adjuntos no imagen.

### HALL-10 — Navegación por deep links sin apilamiento ni duplicación de rutas
- **Problema original:** `_handleIncomingUri` podía empujar rutas duplicadas o apilar pantallas cuando ya existía una ruta activa o subrutas abiertas.
- **Corrección:** En `lib/main.dart`, `_handleIncomingUri` verifica la ruta actual para omitir la navegación si ya se encuentra en `parsed.routePath` y limpia subrutas apiladas (`while (_router.canPop()) _router.pop();`) antes de ejecutar `_router.push(parsed.routePath)`.

### HALL-11 — Ciclo de vida del WebSocket (segundo plano, reconexión y cierre limpio)
- **Problema original:** `ChatRealtimeSocket` y `ChatWorkspaceCubit` no gestionaban explícitamente las transiciones a segundo/primer plano de la app ni prevenían intentos simultáneos de conexión.
- **Correcciones:**
  - En `lib/chat_services.dart`: `ChatRealtimeSocket` incorpora `_pausedInBackground`, `_isConnecting`, guarda contra conexiones duplicadas en `connect()`, `pauseForBackground()` y `resumeFromBackground()`.
  - En `lib/chat_bloc.dart`: se añadieron `handleAppBackgrounded()` y `handleAppResumed()`, además de guardas `isClosed` en `refreshOverview()` para evitar emisiones tras el cierre del cubit.
  - En `lib/main.dart`: `_RealtimeChatAppState` implementa `WidgetsBindingObserver` (`addObserver`/`removeObserver` y `didChangeAppLifecycleState`) para invocar `handleAppBackgrounded()` y `handleAppResumed()`.

---

## 3. Archivos modificados y creados en Fase 3

| Archivo | Cambio |
| --- | --- |
| `realtime_chat_deeplink_app/pubspec.yaml` | Eliminado `supabase_flutter`; añadido `file_picker: ^13.4.1` |
| `realtime_chat_deeplink_app/pubspec.lock` | Actualizado tras `remove supabase_flutter` y `add file_picker` |
| `realtime_chat_deeplink_app/lib/chat_domain.dart` | Validación previa de adjuntos (`validateAttachmentCandidate`, constantes y helpers) |
| `realtime_chat_deeplink_app/lib/chat_services.dart` | Validación/MIME en `uploadAttachment` y control de ciclo de vida en `ChatRealtimeSocket` |
| `realtime_chat_deeplink_app/lib/chat_bloc.dart` | `downloadAndSaveAttachment`, `handleAppBackgrounded`, `handleAppResumed`, manejo `401` y guardas `isClosed` |
| `realtime_chat_deeplink_app/lib/main.dart` | `WidgetsBindingObserver`, deduplicación de deep links, selector/confirmación/descarga de adjuntos |
| `realtime_chat_deeplink_app/test/chat_domain_test.dart` | 2 nuevas pruebas automatizadas para adjuntos (`HALL-09`) y ciclo de vida WebSocket (`HALL-11`) |
| `APP_06_FASE_3_CLIENTE_CONECTIVIDAD.md` | Informe técnico de cierre de la Fase 3 (nuevo) |

---

## 4. Dependencias modificadas

- **Eliminada:** `supabase_flutter` (y 18 paquetes transitivos no utilizados).
- **Agregada:** `file_picker: ^13.4.1` (para selección de documentos e imágenes desde el explorador nativo).

---

## 5. Validaciones ejecutadas y resultados reales

1. **Dependencias (`realtime_chat_deeplink_app`):**
   - `flutter pub get` → `Got dependencies!`
2. **Formato, análisis estático y pruebas Flutter (`realtime_chat_deeplink_app`):**
   - `dart format lib test` → `Formatted 5 files (0 changed) in 0.21 seconds.`
   - `flutter analyze` → `No issues found! (ran in 7.0s)`
   - `flutter test --reporter expanded` → `00:06 +11: All tests passed!` (11 pruebas en `test/chat_domain_test.dart`, incluyendo las 2 nuevas pruebas de `HALL-09` y `HALL-11`; nota: la prueba `'live 2-client Flutter <-> FastAPI WebSocket & Deep Link authorization E2E'` depende de `LIVE_CHAT_API_URL` cuando se ejecuta en modo live, mientras que el resto corre con servidores/almacenamiento de prueba locales).
3. **Regresión del backend (`backend`):**
   - `.\.venv\Scripts\pytest.exe -v` → `5 passed in 5.96s`

---

## 6. Limitaciones conocidas y estado de Git

- **Pruebas físicas pendientes (Fase 4):** No se compiló el APK ni se ejecutaron pruebas en dispositivo Android físico (cámara, permisos de almacenamiento/archivos en Android, deep links reales del SO y transiciones reales de red/segundo plano).
- **Estado de Git:** Los cambios acumulados de las Fases 1, 2 y 3 permanecen en el árbol de trabajo local sin `git commit`, `git push` ni `merge`.
- **Aislamiento:** No se modificaron archivos fuera de `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`.

---

## 7. Estado final de hallazgos de la Fase 3

| Hallazgo | Estado |
| --- | --- |
| `HALL-07` | Corregido y verificado |
| `HALL-09` | Corregido y verificado en pruebas automatizadas |
| `HALL-10` | Corregido y verificado en análisis estático / pruebas de deep links |
| `HALL-11` | Corregido y verificado en pruebas automatizadas |
