# APP 06 — FASE 1: Correcciones de Funcionalidad y Lógica (`HALL-04` y `HALL-05`)

**Proyecto:** WebSocket + Deep Link (`backend` FastAPI + `realtime_chat_deeplink_app` Flutter)  
**Ruta:** `C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link`  
**Fecha:** 2026-12-01  

---

## 1. Hallazgos originales abordados

- **`HALL-04` (MEDIA):** El backend (`backend/app.py`) registraba solicitudes en `join_requests` cuando `requiere_aprobacion = 1` y devolvía `status: "pending_approval"`, pero carecía de endpoints administrativos para listar, aprobar o rechazar solicitudes; además, en Flutter (`InviteAcceptPage`), se mostraba el botón **"Ir al chat del grupo"** incluso cuando la solicitud estaba `pending_approval`.
- **`HALL-05` (MEDIA):** En `backend/app.py`, el manejador WebSocket `sync.recover` sin parámetro `since` ejecutaba `ORDER BY fecha_creacion ASC LIMIT 50`, devolviendo los 50 mensajes más antiguos de cada conversación en lugar de los 50 más recientes.

---

## 2. Archivos modificados

| Archivo | Propósito del cambio |
| :--- | :--- |
| `backend/app.py` | Idempotencia/estado en `accept_group_invite`, endpoints administrativos `join-requests` (`GET`, `approve`, `reject`) con validación de rol `admin` y notificación `conversation.update`, y corrección de `sync.recover` sin `since` para devolver los 50 mensajes más recientes en orden cronológico ascendente. |
| `backend/test_app.py` | Nuevas pruebas `test_group_invite_approval_workflow_and_permissions` y `test_sync_recover_returns_50_newest_in_chronological_order_and_incremental_since`. |
| `realtime_chat_deeplink_app/lib/chat_services.dart` | Métodos en `ChatApiClient`: `listJoinRequests`, `approveJoinRequest` y `rejectJoinRequest`. |
| `realtime_chat_deeplink_app/lib/main.dart` | Corrección de `InviteAcceptPage` (estados `joined`, `already_member`, `pending_approval`, `rejected` y error sin habilitar acceso al chat cuando no está aprobado) y soporte en `_showGroupManagementSheet` para crear invitaciones con `requiere_aprobacion` y aprobar/rechazar solicitudes pendientes como administrador. |
| `realtime_chat_deeplink_app/test/chat_domain_test.dart` | Nuevo *widget test* `InviteAcceptPage enforces pending_approval, rejected, joined, and invalid link UI states`. |
| `APP_06_FASE_1_CORRECCIONES.md` | Informe de cierre de Fase 1. |

*(No se modificaron configuraciones de producción, secretos, CORS, dominios ni proyectos vecinos).*

---

## 3. Explicación técnica de las correcciones

### 3.1 `HALL-04` — Flujo completo de `join_requests` y autorización
1. **Persistencia e idempotencia (`backend/app.py`):**
   - `accept_group_invite` verifica si ya existe una fila en `join_requests` para `(conversacion_id, usuario_id)`: si está `pending`, devuelve `{"status": "pending_approval", "conversacion_id": conv_id}` sin duplicar ni reiniciar la solicitud; si está `rejected`, devuelve `{"status": "rejected", "conversacion_id": conv_id}` impidiendo reabrirla por el mismo enlace.
   - `require_participant` continúa validando pertenencia real en `participants`, garantizando que ningún usuario `pending` o `rejected` pueda leer conversación/mensajes/adjuntos ni conectar acciones del grupo en servidor (`403 Forbidden`).
2. **Endpoints administrativos agregados:**
   - `GET /api/v1/conversations/{conversation_id}/join-requests?estado=pending`: restringido a `rol == 'admin'` en grupos (`403` a miembros no admin, `400` en chats 1:1).
   - `POST /api/v1/conversations/{conversation_id}/join-requests/{target_user_id}/approve`: restringido a `admin`; actualiza `estado = 'approved'`, inserta en `participants` (`INSERT OR IGNORE`) y emite `conversation.update` por WebSocket. Repetir la aprobación es idempotente (`already_approved`); intentar aprobar una solicitud previamente rechazada devuelve `409 Conflict`; solicitud inexistente devuelve `404`.
   - `POST /api/v1/conversations/{conversation_id}/join-requests/{target_user_id}/reject`: restringido a `admin`; actualiza `estado = 'rejected'`. Repetir el rechazo devuelve `already_rejected`; rechazar una aprobada devuelve `409 Conflict`; solicitud inexistente devuelve `404`.
3. **Interfaz Flutter (`lib/main.dart`, `lib/chat_services.dart`):**
   - `InviteAcceptPage` habilita `"Ir al chat del grupo"` (`_canOpenChat`) **únicamente** cuando `status` es `'joined'` o `'already_member'`. Para `'pending_approval'` muestra ícono de espera y aviso claro; para `'rejected'` muestra ícono de bloqueo; para enlaces inválidos/expirados (`404`/`410`) muestra error.
   - `_showGroupManagementSheet` permite a administradores activar `"Requiere aprobación de administrador"` al generar enlaces y aprobar/rechazar solicitudes pendientes directamente desde el grupo.

### 3.2 `HALL-05` — Recuperación de mensajes mediante `sync.recover`
- Cuando `since` **no** está presente en `sync.recover`, se reemplazó la consulta plana por una subconsulta:
  ```sql
  SELECT * FROM (
      SELECT *, rowid AS _rid FROM messages
      WHERE conversacion_id = ?
      ORDER BY fecha_creacion DESC, rowid DESC
      LIMIT 50
  ) sub
  ORDER BY fecha_creacion ASC, _rid ASC
  ```
- Con ello se obtienen los **50 mensajes más recientes** (con desempate determinista por `rowid` ante marcas temporales iguales) y se entregan al cliente en **orden cronológico ascendente**, conservando intacto el contrato JSON de `sync.recovered` y el comportamiento incremental cuando `since` sí está presente (`ORDER BY fecha_creacion ASC, rowid ASC`).

---

## 4. Pruebas ejecutadas y resultados reales

1. **Backend (`C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\backend`):**
   - Comando: `.\.venv\Scripts\pytest.exe -v`
   - Resultado: **`4 passed in 5.54s`**:
     - `test_two_client_realtime_chat_presence_typing_receipts_edit_delete_and_idempotency` — **PASSED**
     - `test_websocket_rejects_invalid_token_and_times_out_idle_client` — **PASSED**
     - `test_group_invite_approval_workflow_and_permissions` — **PASSED**
     - `test_sync_recover_returns_50_newest_in_chronological_order_and_incremental_since` — **PASSED**
2. **Flutter (`C:\Users\Rafa\Documents\Desarrollo Movil\Websocket + deep link\realtime_chat_deeplink_app`):**
   - `dart format lib test`: **Exitoso** (`0` errores).
   - `flutter analyze`: **`No issues found!`** (`ran in 9.9s`).
   - `flutter test --reporter expanded`: **`00:04 +7: All tests passed!`** (`7/7`, incluyendo el nuevo widget test de `InviteAcceptPage`).

---

## 5. Casos pendientes o limitaciones

- El test E2E Dart `'live 2-client Flutter <-> FastAPI WebSocket & Deep Link authorization E2E'` en `chat_domain_test.dart` requiere `LIVE_CHAT_API_URL` para ejercitar red viva (sin esa variable retorna temprano; los escenarios en vivo equivalentes sí se ejecutaron en `pytest` contra `uvicorn`).
- La reconstrucción del APK y la validación física en dispositivo Android (incluido probar visualmente `_showGroupManagementSheet` en dispositivo real) corresponden a fases posteriores (Fases 2 y 3 del plan).

---

## 6. Estado final y confirmación Git

- **`HALL-04`:** **CORREGIDO Y PROBADO** (backend + UI `InviteAcceptPage` + tests reproducibles).
- **`HALL-05`:** **CORREGIDO Y PROBADO** (`sync.recover` sin `since` y con `since` + desempate de timestamps iguales).
- **Estado de Git:** Cambios locales sin confirmar en `backend/app.py`, `backend/test_app.py`, `realtime_chat_deeplink_app/lib/chat_services.dart`, `realtime_chat_deeplink_app/lib/main.dart`, `realtime_chat_deeplink_app/test/chat_domain_test.dart` y archivos de documentación (`APP_06_AUDITORIA_INTEGRAL.md`, `APP_06_FASE_1_CORRECCIONES.md`). **No se realizaron `git commit`, `git push`, `merge` ni reconstrucción de APK.**
