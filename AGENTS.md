# Aplicación 06 — WebSocket y enlaces profundos

- **Propósito:** mensajería en tiempo real y deep links. Documento: [`06_WEBSOCKET_DEEP_LINKS.md`](../06_WEBSOCKET_DEEP_LINKS.md); arquitectura: [`BACKEND_ARCHITECTURE.md`](../BACKEND_ARCHITECTURE.md) y contratos en `../shared/contracts/`.
- **Tecnologías aprobadas:** Flutter, BLoC (`flutter_bloc`), `go_router`, Supabase y servidor FastAPI para WebSockets.
- **Estructura:** capas `domain`, `data`, `presentation`; aísla transporte WebSocket, persistencia y navegación.
- **Paquetes compartidos:** usa los necesarios de `../shared/flutter/packages/`; trata contratos AsyncAPI/OpenAPI como interfaces versionadas y coordina sus cambios.
- **Seguridad:** valida JWT en el servidor; no incluyas secretos ni `service_role` en Flutter. No despliegues ni alteres Supabase sin aprobación.
- **Validación:** en Flutter, `flutter pub get` si cambian dependencias, `dart format`, `flutter analyze` y `flutter test`; para backend, usa dependencias declaradas y pruebas/análisis disponibles cuando exista.
- **Límites:** modifica esta aplicación y su backend asociado únicamente; cambios a contratos compartidos requieren coordinación.
