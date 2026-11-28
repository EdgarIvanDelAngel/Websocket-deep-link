import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:realtime_chat_deeplink_app/chat_bloc.dart';
import 'package:realtime_chat_deeplink_app/chat_domain.dart';
import 'package:realtime_chat_deeplink_app/chat_services.dart';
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
      final store = await SessionAndOutboxStore.open();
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
}
