import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:realtime_chat_deeplink_app/chat_bloc.dart';
import 'package:realtime_chat_deeplink_app/chat_domain.dart';
import 'package:realtime_chat_deeplink_app/chat_services.dart';
import 'package:realtime_chat_deeplink_app/main.dart' show InviteAcceptPage;
import 'package:shared_preferences/shared_preferences.dart';

ChatMessage message(String id, String content) => ChatMessage(
  clientId: id,
  conversationId: 'c',
  senderId: 'u',
  content: content,
  createdAtUtc: DateTime.utc(2026),
  status: MessageStatus.sent,
);

void main() {
  test(
    'deep link parser accepts HTTPS and custom scheme chat and invite paths',
    () {
      expect(
        PendingAppLink.parse(Uri.parse('https://example.test/chat/conv-1'))?.id,
        'conv-1',
      );
      expect(
        PendingAppLink.parse(Uri.parse('realtimechat://app/invite/token-abc'))
            ?.kind,
        'invite',
      );
      expect(
        PendingAppLink.parse(Uri.parse('https://example.test/other/id')),
        isNull,
      );
    },
  );

  test('deep link deduplicator suppresses rapid duplicate dispatches', () {
    final dedup = DeepLinkDeduplicator();
    const link = PendingAppLink('chat', 'conv-99');
    final t0 = DateTime.utc(2026, 5, 1, 12, 0, 0);
    expect(dedup.shouldProcess(link, now: t0), isTrue);
    expect(
      dedup.shouldProcess(link, now: t0.add(const Duration(milliseconds: 500))),
      isFalse,
    );
    expect(
      dedup.shouldProcess(link, now: t0.add(const Duration(seconds: 3))),
      isTrue,
    );
  });

  test('message merge deduplicates by client id, upgrades status, and applies edits/deletes', () {
    final earlier = message('a', 'uno');
    final later = ChatMessage(
      clientId: 'b',
      conversationId: 'c',
      senderId: 'u',
      content: 'dos',
      createdAtUtc: DateTime.utc(2026, 1, 2),
      status: MessageStatus.sent,
    );

    final merged = mergeMessages(
      [later],
      [
        earlier,
        later.copyWith(
          serverId: 'srv-b',
          content: 'dos editado',
          updatedAtUtc: DateTime.utc(2026, 1, 2, 0, 5),
          status: MessageStatus.read,
        ),
      ],
    );

    expect(merged.map((item) => item.clientId), ['a', 'b']);
    expect(merged.last.content, 'dos editado');
    expect(merged.last.isEdited, isTrue);
    expect(merged.last.status, MessageStatus.read);
  });

  test('progressive reconnect backoff increases monotonically up to cap', () {
    expect(reconnectDelayForAttempt(0).inSeconds, 1);
    expect(reconnectDelayForAttempt(1).inSeconds, 2);
    expect(reconnectDelayForAttempt(2).inSeconds, 4);
    expect(reconnectDelayForAttempt(99).inSeconds, 30);
  });

  test(
    'live 2-client Flutter <-> FastAPI WebSocket & Deep Link authorization E2E',
    () async {
      final liveUrl = Platform.environment['LIVE_CHAT_API_URL'];
      if (liveUrl == null || liveUrl.isEmpty) {
        return;
      }
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final suffix = DateTime.now().millisecondsSinceEpoch;
      final apiAlice = ChatApiClient(baseUrl: liveUrl);
      final apiBob = ChatApiClient(baseUrl: liveUrl);
      final apiOutsider = ChatApiClient(baseUrl: liveUrl);

      final aliceAuth = await apiAlice.register(
        name: 'Alice Flutter',
        email: 'alice.$suffix@test.local',
        password: 'password123',
      );
      final bobAuth = await apiBob.register(
        name: 'Bob Flutter',
        email: 'bob.$suffix@test.local',
        password: 'password123',
      );
      await apiOutsider.register(
        name: 'Outsider Flutter',
        email: 'outsider.$suffix@test.local',
        password: 'password123',
      );

      final conv = await apiAlice.createOrGetDirect(bobAuth.user.id);

      // Outsider cannot access private Deep Link conversation
      await expectLater(
        () => apiOutsider.getConversationAuthorized(conv.id),
        throwsA(isA<ChatUnauthorizedException>()),
      );

      final bobReceived = Completer<Map<String, dynamic>>();
      final aliceReadReceipt = Completer<Map<String, dynamic>>();

      final wsAlice = ChatRealtimeSocket(
        onEvent: (ev) {
          if (ev['type'] == 'message.read' && !aliceReadReceipt.isCompleted) {
            aliceReadReceipt.complete(ev);
          }
        },
        onStatusChanged: (_, {error}) {},
      );
      final wsBob = ChatRealtimeSocket(
        onEvent: (ev) {
          if (ev['type'] == 'message.new' && !bobReceived.isCompleted) {
            bobReceived.complete(ev);
          }
        },
        onStatusChanged: (_, {error}) {},
      );

      final wsEndpoint = deriveWebSocketUrl(liveUrl);
      await wsAlice.connect(wsUrl: wsEndpoint, token: aliceAuth.token);
      await wsBob.connect(wsUrl: wsEndpoint, token: bobAuth.token);

      wsAlice.send({
        'type': 'message.send',
        'id_cliente': 'flutter-e2e-$suffix',
        'conversacion_id': conv.id,
        'contenido': 'Mensaje E2E desde cliente Dart',
        'tipo': 'texto',
      });

      final msgNew = await bobReceived.future.timeout(
        const Duration(seconds: 5),
      );
      expect(msgNew['contenido'], 'Mensaje E2E desde cliente Dart');

      wsBob.send({'type': 'message.read', 'conversacion_id': conv.id});
      final readEv = await aliceReadReceipt.future.timeout(
        const Duration(seconds: 5),
      );
      expect(readEv['leido_por'], bobAuth.user.id);

      await wsAlice.dispose();
      await wsBob.dispose();
    },
  );

  test(
    'ChatWorkspaceCubit preserves pendingLink on logout and consumes it once',
    () async {
      SharedPreferences.setMockInitialValues({});
      final secure = InMemorySecureTokenStorage();
      final store = await SessionAndOutboxStore.open(secureStorage: secure);
      await store.saveSession(
        'tok-123',
        const ChatUser(id: 'u1', name: 'Ana', email: 'ana@test.local'),
      );
      final cubit = ChatWorkspaceCubit(store: store);
      const pending = PendingAppLink('chat', 'conv-42');
      await cubit.initialize(initialLink: pending);

      expect(cubit.state.isAuthenticated, isTrue);
      expect(cubit.state.pendingLink, pending);

      await cubit.logout();
      expect(cubit.state.isAuthenticated, isFalse);
      expect(cubit.state.pendingLink, pending);

      final first = cubit.consumePendingLink();
      final second = cubit.consumePendingLink();
      expect(first, pending);
      expect(second, isNull);
      expect(cubit.state.pendingLink, isNull);

      await cubit.close();
    },
  );

  testWidgets(
    'InviteAcceptPage enforces pending_approval, rejected, joined, and invalid link UI states',
    (WidgetTester tester) async {
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = prevOverrides);

      final server = await tester.runAsync(
        () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      );
      addTearDown(() async {
        await tester.runAsync(() => server!.close(force: true));
      });

      final sub = server!.listen((req) async {
        final path = req.uri.path;
        if (path == '/api/v1/conversations') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'conversations': []}));
        } else if (path == '/api/v1/users') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'users': []}));
        } else if (path == '/api/v1/invites/tok-pending/accept') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({
                'status': 'pending_approval',
                'conversacion_id': 'grp-1',
              }),
            );
        } else if (path == '/api/v1/invites/tok-rejected/accept') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({'status': 'rejected', 'conversacion_id': 'grp-1'}),
            );
        } else if (path == '/api/v1/invites/tok-joined/accept') {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(
              jsonEncode({'status': 'joined', 'conversacion_id': 'grp-1'}),
            );
        } else {
          req.response
            ..statusCode = 404
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'detail': 'Enlace de invitación inválido.'}));
        }
        await req.response.close();
      });
      addTearDown(sub.cancel);

      SharedPreferences.setMockInitialValues({});
      final secure = InMemorySecureTokenStorage();
      final store = (await tester.runAsync(
        () => SessionAndOutboxStore.open(secureStorage: secure),
      ))!;
      await tester.runAsync(() async {
        await store.setApiBaseUrl('http://127.0.0.1:${server.port}');
        await store.saveSession(
          'tok-user',
          const ChatUser(id: 'u1', name: 'Ana', email: 'ana@test.local'),
        );
      });
      final cubit = ChatWorkspaceCubit(store: store);
      addTearDown(() => tester.runAsync(cubit.close));

      Future<void> pumpInvite(String token) async {
        await tester.pumpWidget(
          BlocProvider.value(
            value: cubit,
            child: MaterialApp(
              home: InviteAcceptPage(key: ValueKey(token), token: token),
            ),
          ),
        );
        for (
          var i = 0;
          i < 30 &&
              find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pumpAndSettle();
      }

      // 1. Pendiente de aprobación: NO muestra botón de entrar al chat
      await pumpInvite('tok-pending');
      expect(find.textContaining('Solicitud pendiente'), findsOneWidget);
      expect(find.text('Ir al chat del grupo'), findsNothing);
      expect(find.byIcon(Icons.hourglass_top_rounded), findsOneWidget);

      // 2. Rechazada: muestra rechazo y NO permite entrar al chat
      await pumpInvite('tok-rejected');
      expect(find.textContaining('fue rechazada'), findsOneWidget);
      expect(find.text('Ir al chat del grupo'), findsNothing);
      expect(find.byIcon(Icons.block), findsOneWidget);

      // 3. Inválida / inexistente (404): muestra error y NO permite entrar al chat
      await pumpInvite('tok-invalid');
      expect(find.textContaining('inválido'), findsOneWidget);
      expect(find.text('Ir al chat del grupo'), findsNothing);
      expect(find.byIcon(Icons.cancel_outlined), findsOneWidget);

      // 4. Aceptada / unida: SÍ muestra el botón para ir al chat
      await pumpInvite('tok-joined');
      expect(find.textContaining('Te uniste exitosamente'), findsOneWidget);
      expect(find.text('Ir al chat del grupo'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
    },
  );

  test('SessionAndOutboxStore migrates plaintext token to SecureTokenStorage, restores on restart, and clears on logout', () async {
    final secure = InMemorySecureTokenStorage();
    const user = ChatUser(id: 'u1', name: 'Ana', email: 'ana@test.local');
    SharedPreferences.setMockInitialValues({
      'chat.access_token': 'legacy-plain-token',
      'chat.current_user': jsonEncode(user.toJson()),
    });

    final store = await SessionAndOutboxStore.open(secureStorage: secure);
    expect(store.accessToken, 'legacy-plain-token');
    expect(await secure.readToken(), 'legacy-plain-token');

    // Copia en SharedPreferences ordinarias debe quedar eliminada tras migrar.
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('chat.access_token'), isFalse);

    // Simular reinicio de app: prefs ya sin token, lectura desde SecureTokenStorage.
    final restartedStore = await SessionAndOutboxStore.open(
      secureStorage: secure,
    );
    expect(restartedStore.accessToken, 'legacy-plain-token');
    expect(restartedStore.currentUser?.id, 'u1');

    // Logout elimina token de almacenamiento seguro y prefs.
    final cubit = ChatWorkspaceCubit(store: restartedStore);
    await cubit.initialize();
    await cubit.logout();
    expect(restartedStore.accessToken, isNull);
    expect(await secure.readToken(), isNull);
    await cubit.close();
  });

  test('ChatWorkspaceCubit loads protected images with Authorization header without ?token= and handles 401 expiration', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    var imageRequests = 0;
    var return401 = false;
    final pngBytes = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final sub = server.listen((req) async {
      if (req.uri.path.startsWith('/api/v1/attachments/')) {
        imageRequests++;
        // Nunca debe enviarse token en query string.
        expect(req.uri.queryParameters.containsKey('token'), isFalse);
        if (return401 ||
            req.headers.value(HttpHeaders.authorizationHeader) !=
                'Bearer sec-tok-123') {
          req.response
            ..statusCode = 401
            ..headers.contentType = ContentType.json
            ..write(jsonEncode({'detail': 'Token expirado.'}));
        } else {
          req.response
            ..statusCode = 200
            ..headers.contentType = ContentType('image', 'png')
            ..add(pngBytes);
        }
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(sub.cancel);

    SharedPreferences.setMockInitialValues({});
    final secure = InMemorySecureTokenStorage();
    final store = await SessionAndOutboxStore.open(secureStorage: secure);
    await store.setApiBaseUrl('http://127.0.0.1:${server.port}');
    await store.saveSession(
      'sec-tok-123',
      const ChatUser(id: 'u1', name: 'Ana', email: 'ana@test.local'),
    );

    final cubit = ChatWorkspaceCubit(store: store);
    addTearDown(cubit.close);

    // Primera descarga autenticada por header + hit de caché en la segunda.
    final bytes1 = await cubit.loadAuthenticatedImage(
      '/api/v1/attachments/img-1',
    );
    final bytes2 = await cubit.loadAuthenticatedImage(
      '/api/v1/attachments/img-1',
    );
    expect(bytes1, pngBytes);
    expect(bytes2, pngBytes);
    expect(imageRequests, 1);

    // Expiración 401 limpia sesión sin exponer el token en errorMessage.
    return401 = true;
    await expectLater(
      () => cubit.loadAuthenticatedImage('/api/v1/attachments/img-2'),
      throwsA(isA<ChatSessionExpiredException>()),
    );
    expect(cubit.state.isAuthenticated, isFalse);
    expect(await secure.readToken(), isNull);
    expect(cubit.state.errorMessage ?? '', isNot(contains('sec-tok-123')));
  });

  test('validateAttachmentCandidate enforces allowed MIME/extensions and 5 MB limit; upload/download handles 403 and 401', () async {
    expect(
      validateAttachmentCandidate(
        fileName: 'doc.pdf',
        sizeBytes: 1024,
      ).mimeType,
      'application/pdf',
    );
    expect(
      validateAttachmentCandidate(
        fileName: 'notas.txt',
        sizeBytes: 128,
      ).mimeType,
      'text/plain',
    );
    expect(
      validateAttachmentCandidate(
        fileName: 'pack.zip',
        sizeBytes: 2048,
      ).mimeType,
      'application/zip',
    );
    expect(
      validateAttachmentCandidate(fileName: 'bad.exe', sizeBytes: 100).isValid,
      isFalse,
    );
    expect(
      validateAttachmentCandidate(fileName: 'empty.pdf', sizeBytes: 0).isValid,
      isFalse,
    );
    expect(
      validateAttachmentCandidate(
        fileName: 'huge.zip',
        sizeBytes: kMaxAttachmentBytes + 1,
      ).isValid,
      isFalse,
    );

    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final sub = server.listen((req) async {
      if (req.uri.path == '/api/v1/attachments' && req.method == 'POST') {
        req.response
          ..statusCode = 201
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'id': 'att-pdf-1',
              'conversacion_id': 'c1',
              'nombre': 'guia.pdf',
              'mime_type': 'application/pdf',
              'tamano': 4,
              'archivo_url': '/api/v1/attachments/att-pdf-1',
            }),
          );
      } else if (req.uri.path == '/api/v1/attachments/att-forbidden') {
        req.response
          ..statusCode = 403
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'detail': 'Sin permiso.'}));
      } else if (req.uri.path == '/api/v1/attachments/att-pdf-1') {
        expect(
          req.headers.value(HttpHeaders.authorizationHeader),
          'Bearer tok-att',
        );
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType('application', 'pdf')
          ..add(<int>[0x25, 0x50, 0x44, 0x46]);
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(sub.cancel);

    final tmpDir = await Directory.systemTemp.createTemp('chat_att_');
    addTearDown(() => tmpDir.delete(recursive: true));
    final pdfFile = File('${tmpDir.path}/guia.pdf');
    await pdfFile.writeAsBytes(<int>[0x25, 0x50, 0x44, 0x46]);

    SharedPreferences.setMockInitialValues({});
    final store = await SessionAndOutboxStore.open(
      secureStorage: InMemorySecureTokenStorage(),
    );
    await store.setApiBaseUrl('http://127.0.0.1:${server.port}');
    await store.saveSession(
      'tok-att',
      const ChatUser(id: 'u1', name: 'Ana', email: 'ana@test.local'),
    );
    final cubit = ChatWorkspaceCubit(store: store);
    addTearDown(cubit.close);

    await cubit.sendAttachmentMessage('c1', pdfFile);
    final sent = cubit.state.messagesByConversation['c1']!.first;
    expect(sent.messageType, 'archivo');
    expect(sent.attachmentName, 'guia.pdf');

    final saved = await cubit.downloadAndSaveAttachment(
      attachmentUrl: '/api/v1/attachments/att-pdf-1',
      fileName: 'guia.pdf',
    );
    expect(await saved.exists(), isTrue);
    expect(await saved.readAsBytes(), <int>[0x25, 0x50, 0x44, 0x46]);

    await expectLater(
      () => cubit.downloadAndSaveAttachment(
        attachmentUrl: '/api/v1/attachments/att-forbidden',
        fileName: 'x.pdf',
      ),
      throwsA(isA<ChatUnauthorizedException>()),
    );
  });

  test('ChatWorkspaceCubit avoids duplicate WebSocket connections, pauses in background, reconnects on resume, and closes on logout', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    var wsConnections = 0;
    var syncRecoverCount = 0;
    WebSocket? lastServerSocket;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await lastServerSocket?.close();
      await server.close(force: true);
    });

    final sub = server.listen((req) async {
      if (req.uri.path == '/ws/v1/chat' &&
          WebSocketTransformer.isUpgradeRequest(req)) {
        wsConnections++;
        final ws = await WebSocketTransformer.upgrade(req);
        lastServerSocket = ws;
        ws.listen((raw) {
          if (raw is String) {
            final decoded = jsonDecode(raw) as Map<String, dynamic>;
            if (decoded['type'] == 'sync.recover') {
              syncRecoverCount++;
              if (ws.readyState == WebSocket.open) {
                ws.add(
                  jsonEncode({'type': 'sync.recovered', 'messages': const []}),
                );
              }
            }
          }
        });
        return;
      }
      if (req.uri.path == '/api/v1/users') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'users': []}));
      } else if (req.uri.path == '/api/v1/conversations') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'conversations': []}));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(sub.cancel);

    SharedPreferences.setMockInitialValues({});
    final secure = InMemorySecureTokenStorage();
    final store = await SessionAndOutboxStore.open(secureStorage: secure);
    await store.setApiBaseUrl('http://127.0.0.1:${server.port}');
    await store.saveSession(
      'tok-ws-life',
      const ChatUser(id: 'u1', name: 'Ana', email: 'ana@test.local'),
    );

    final cubit = ChatWorkspaceCubit(store: store);
    addTearDown(cubit.close);

    await cubit.connectRealtime();
    await cubit.connectRealtime();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wsConnections, 1);
    expect(cubit.state.socketStatus, RealtimeSocketStatus.connected);
    expect(syncRecoverCount, 1);

    // Segundo plano + caída de socket no dispara reconexión agresiva hasta volver a primer plano
    cubit.handleAppBackgrounded();
    await lastServerSocket!.close();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wsConnections, 1);

    await cubit.handleAppResumed();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(wsConnections, 2);
    expect(cubit.state.socketStatus, RealtimeSocketStatus.connected);
    expect(syncRecoverCount, 2);

    // Logout desconecta y limpia estado
    await cubit.logout();
    expect(cubit.state.isAuthenticated, isFalse);
    expect(cubit.state.socketStatus, RealtimeSocketStatus.disconnected);
    expect(await secure.readToken(), isNull);
  });

  test('validateRuntimeEndpoints separates Debug local HTTP from strict Release HTTPS', () {
    expect(
      validateRuntimeEndpoints(
        apiBaseUrl: 'http://10.0.2.2:8006',
        deepLinkBaseUrl: 'https://chat.ejemplo.local',
        isRelease: false,
      ),
      isNull,
    );
    expect(
      validateRuntimeEndpoints(
        apiBaseUrl: 'http://127.0.0.1:8006',
        deepLinkBaseUrl: 'https://chat.ejemplo.local',
        isRelease: false,
      ),
      isNull,
    );
    expect(
      validateRuntimeEndpoints(
        apiBaseUrl: 'ftp://127.0.0.1:8006',
        deepLinkBaseUrl: 'https://chat.ejemplo.local',
        isRelease: false,
      ),
      isNotNull,
    );
    expect(
      validateRuntimeEndpoints(
        apiBaseUrl: 'http://10.0.2.2:8006',
        deepLinkBaseUrl: 'https://chat.midominio.dev',
        isRelease: true,
      ),
      contains('CHAT_API_URL'),
    );
    expect(
      validateRuntimeEndpoints(
        apiBaseUrl: 'https://api.midominio.dev',
        deepLinkBaseUrl: 'https://chat.ejemplo.local',
        isRelease: true,
      ),
      contains('DEEP_LINK_BASE_URL'),
    );
    expect(
      validateRuntimeEndpoints(
        apiBaseUrl: 'https://api.midominio.dev',
        deepLinkBaseUrl: 'https://chat.midominio.dev',
        isRelease: true,
      ),
      isNull,
    );
  });

  test('HTTPS App Links preserve pending target across login and still enforce 403 backend authorization', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    // 1. Validación estricta de esquemas y hosts en PendingAppLink.parse
    expect(
      PendingAppLink.parse(Uri.parse('https://chat.midominio.dev/chat/c-1'))
          ?.routePath,
      '/chat/c-1',
    );
    expect(
      PendingAppLink.parse(Uri.parse('https://chat.midominio.dev/invite/tok-1'))
          ?.routePath,
      '/invite/tok-1',
    );
    expect(
      PendingAppLink.parse(Uri.parse('realtimechat://app/chat/c-local'))
          ?.routePath,
      '/chat/c-local',
    );
    expect(
      PendingAppLink.parse(Uri.parse('realtimechat://otrohost/chat/c-local')),
      isNull,
    );
    expect(
      PendingAppLink.parse(Uri.parse('javascript://host/chat/c-1')),
      isNull,
    );
    expect(PendingAppLink.parse(Uri.parse('ftp://host/invite/tok-1')), isNull);

    // 2. Retención de enlace HTTPS sin sesión y control 403 obligatorio tras login
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final sub = server.listen((req) async {
      if (req.uri.path == '/api/v1/auth/login') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'access_token': 'tok-https-user',
              'user': {'id': 'u1', 'nombre': 'Eva', 'correo': 'eva@test.local'},
            }),
          );
      } else if (req.uri.path == '/api/v1/users') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'users': []}));
      } else if (req.uri.path == '/api/v1/conversations') {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'conversations': []}));
      } else if (req.uri.path == '/api/v1/conversations/conv-privada') {
        req.response
          ..statusCode = 403
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'detail': 'No tienes permiso para acceder a esta conversación.',
            }),
          );
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    addTearDown(sub.cancel);

    SharedPreferences.setMockInitialValues({});
    final store = await SessionAndOutboxStore.open(
      secureStorage: InMemorySecureTokenStorage(),
    );
    await store.setApiBaseUrl('http://127.0.0.1:${server.port}');
    final cubit = ChatWorkspaceCubit(store: store);
    addTearDown(cubit.close);

    final httpsLink = PendingAppLink.parse(
      Uri.parse('https://chat.midominio.dev/chat/conv-privada'),
    )!;
    cubit.setPendingLink(httpsLink);
    expect(cubit.state.pendingLink, httpsLink);

    final loggedIn = await cubit.login(
      email: 'eva@test.local',
      password: 'password123',
    );
    expect(loggedIn, isTrue);
    final consumed = cubit.consumePendingLink();
    expect(consumed?.routePath, '/chat/conv-privada');
    expect(cubit.consumePendingLink(), isNull);

    await expectLater(
      () => cubit.loadAuthorizedConversation('conv-privada'),
      throwsA(isA<ChatUnauthorizedException>()),
    );
  });
}
