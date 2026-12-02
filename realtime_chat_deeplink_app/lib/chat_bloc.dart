import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:uuid/uuid.dart';

import 'chat_domain.dart';
import 'chat_services.dart';

class ChatWorkspaceState {
  const ChatWorkspaceState({
    this.initialized = false,
    this.busy = false,
    this.currentUser,
    this.accessToken,
    required this.apiBaseUrl,
    required this.deepLinkBaseUrl,
    this.socketStatus = RealtimeSocketStatus.disconnected,
    this.errorMessage,
    this.users = const [],
    this.conversations = const [],
    this.messagesByConversation = const {},
    this.typingByConversation = const {},
    this.pendingLink,
  });

  final bool initialized;
  final bool busy;
  final ChatUser? currentUser;
  final String? accessToken;
  final String apiBaseUrl;
  final String deepLinkBaseUrl;
  final RealtimeSocketStatus socketStatus;
  final String? errorMessage;
  final List<ChatUser> users;
  final List<ChatConversation> conversations;
  final Map<String, List<ChatMessage>> messagesByConversation;
  final Map<String, Map<String, String>> typingByConversation;
  final PendingAppLink? pendingLink;

  bool get isAuthenticated =>
      currentUser != null && accessToken != null && accessToken!.isNotEmpty;

  ChatWorkspaceState copyWith({
    bool? initialized,
    bool? busy,
    ChatUser? currentUser,
    bool clearUser = false,
    String? accessToken,
    bool clearToken = false,
    String? apiBaseUrl,
    String? deepLinkBaseUrl,
    RealtimeSocketStatus? socketStatus,
    String? errorMessage,
    bool clearError = false,
    List<ChatUser>? users,
    List<ChatConversation>? conversations,
    Map<String, List<ChatMessage>>? messagesByConversation,
    Map<String, Map<String, String>>? typingByConversation,
    PendingAppLink? pendingLink,
    bool clearPendingLink = false,
  }) {
    return ChatWorkspaceState(
      initialized: initialized ?? this.initialized,
      busy: busy ?? this.busy,
      currentUser: clearUser ? null : (currentUser ?? this.currentUser),
      accessToken: clearToken ? null : (accessToken ?? this.accessToken),
      apiBaseUrl: apiBaseUrl ?? this.apiBaseUrl,
      deepLinkBaseUrl: deepLinkBaseUrl ?? this.deepLinkBaseUrl,
      socketStatus: socketStatus ?? this.socketStatus,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      users: users ?? this.users,
      conversations: conversations ?? this.conversations,
      messagesByConversation:
          messagesByConversation ?? this.messagesByConversation,
      typingByConversation: typingByConversation ?? this.typingByConversation,
      pendingLink: clearPendingLink ? null : (pendingLink ?? this.pendingLink),
    );
  }
}

class ChatWorkspaceCubit extends Cubit<ChatWorkspaceState> {
  ChatWorkspaceCubit({required SessionAndOutboxStore store})
    : _store = store,
      _api = ChatApiClient(
        baseUrl: store.apiBaseUrl,
        accessToken: store.accessToken,
      ),
      super(
        ChatWorkspaceState(
          apiBaseUrl: store.apiBaseUrl,
          deepLinkBaseUrl: store.deepLinkBaseUrl,
          currentUser: store.currentUser,
          accessToken: store.accessToken,
        ),
      ) {
    _socket = ChatRealtimeSocket(
      onEvent: _handleSocketEvent,
      onStatusChanged: _handleSocketStatus,
      onAuthRejected: () => unawaited(_handleAuthRejection()),
    );
  }

  final SessionAndOutboxStore _store;
  final ChatApiClient _api;
  late final ChatRealtimeSocket _socket;
  final Map<String, Timer> _typingTimers = {};
  final Map<String, Uint8List> _attachmentCache = {};

  ChatApiClient get api => _api;

  Future<Uint8List> loadAuthenticatedImage(String attachmentUrl) async {
    final cached = _attachmentCache[attachmentUrl];
    if (cached != null) return cached;
    try {
      final bytes = await _api.downloadAuthenticatedBytes(attachmentUrl);
      if (_attachmentCache.length >= 50) {
        _attachmentCache.remove(_attachmentCache.keys.first);
      }
      _attachmentCache[attachmentUrl] = bytes;
      return bytes;
    } on ChatSessionExpiredException catch (e) {
      await _handleAuthRejection(message: e.message);
      rethrow;
    }
  }

  Future<File> downloadAndSaveAttachment({
    required String attachmentUrl,
    required String fileName,
  }) async {
    try {
      final bytes = await loadAuthenticatedImage(attachmentUrl);
      final safeBase = fileName
          .replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_')
          .replaceAll(RegExp(r'^_+'), '');
      final resolvedName = safeBase.isEmpty ? 'adjunto.bin' : safeBase;
      final target = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}$resolvedName',
      );
      await target.writeAsBytes(bytes, flush: true);
      return target;
    } on ChatSessionExpiredException catch (e) {
      await _handleAuthRejection(message: e.message);
      rethrow;
    }
  }

  Future<void> initialize({PendingAppLink? initialLink}) async {
    final outbox = _store.loadOutbox();
    final groupedOutbox = <String, List<ChatMessage>>{};
    for (final msg in outbox) {
      groupedOutbox.putIfAbsent(msg.conversationId, () => []).add(msg);
    }

    emit(
      state.copyWith(
        initialized: true,
        messagesByConversation: groupedOutbox,
        pendingLink: initialLink ?? state.pendingLink,
      ),
    );

    if (state.isAuthenticated) {
      await refreshOverview();
      await connectRealtime();
    }
  }

  void setPendingLink(PendingAppLink? link) {
    if (link == null) {
      emit(state.copyWith(clearPendingLink: true));
    } else {
      emit(state.copyWith(pendingLink: link));
    }
  }

  PendingAppLink? consumePendingLink() {
    final link = state.pendingLink;
    if (link != null) {
      emit(state.copyWith(clearPendingLink: true));
    }
    return link;
  }

  Future<void> updateServerConfig({
    required String apiBaseUrl,
    required String deepLinkBaseUrl,
  }) async {
    final cleanApi = apiBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final cleanDeep = deepLinkBaseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    await _store.setApiBaseUrl(cleanApi);
    await _store.setDeepLinkBaseUrl(cleanDeep);
    _api.baseUrl = cleanApi;
    emit(
      state.copyWith(
        apiBaseUrl: cleanApi,
        deepLinkBaseUrl: cleanDeep,
        clearError: true,
      ),
    );
    if (state.isAuthenticated) {
      await connectRealtime();
      await refreshOverview();
    }
  }

  Future<bool> login({required String email, required String password}) async {
    emit(state.copyWith(busy: true, clearError: true));
    try {
      final res = await _api.login(email: email.trim(), password: password);
      await _store.saveSession(res.token, res.user);
      emit(
        state.copyWith(
          busy: false,
          currentUser: res.user,
          accessToken: res.token,
          clearError: true,
        ),
      );
      await refreshOverview();
      await connectRealtime();
      return true;
    } catch (e) {
      emit(state.copyWith(busy: false, errorMessage: e.toString()));
      return false;
    }
  }

  Future<bool> register({
    required String name,
    required String email,
    required String password,
  }) async {
    emit(state.copyWith(busy: true, clearError: true));
    try {
      final res = await _api.register(
        name: name.trim(),
        email: email.trim(),
        password: password,
      );
      await _store.saveSession(res.token, res.user);
      emit(
        state.copyWith(
          busy: false,
          currentUser: res.user,
          accessToken: res.token,
          clearError: true,
        ),
      );
      await refreshOverview();
      await connectRealtime();
      return true;
    } catch (e) {
      emit(state.copyWith(busy: false, errorMessage: e.toString()));
      return false;
    }
  }

  void _cancelTypingTimers() {
    for (final timer in _typingTimers.values) {
      timer.cancel();
    }
    _typingTimers.clear();
  }

  Future<void> _handleAuthRejection({
    String message =
        'Tu sesión expiró o no es válida. Inicia sesión nuevamente.',
  }) async {
    if (isClosed) return;
    _cancelTypingTimers();
    _attachmentCache.clear();
    await _socket.disconnect();
    await _store.clearSession();
    _api.accessToken = null;
    emit(
      ChatWorkspaceState(
        initialized: true,
        apiBaseUrl: state.apiBaseUrl,
        deepLinkBaseUrl: state.deepLinkBaseUrl,
        pendingLink: state.pendingLink,
        errorMessage: message,
      ),
    );
  }

  Future<void> logout() async {
    _cancelTypingTimers();
    _attachmentCache.clear();
    await _socket.disconnect();
    await _store.clearSession();
    _api.accessToken = null;
    emit(
      ChatWorkspaceState(
        initialized: true,
        apiBaseUrl: state.apiBaseUrl,
        deepLinkBaseUrl: state.deepLinkBaseUrl,
        pendingLink: state.pendingLink,
      ),
    );
  }

  Future<void> connectRealtime() async {
    final token = state.accessToken;
    if (token == null || token.isEmpty) return;
    final wsUrl = deriveWebSocketUrl(state.apiBaseUrl);
    await _socket.connect(wsUrl: wsUrl, token: token);
  }

  void handleAppBackgrounded() {
    _socket.pauseForBackground();
  }

  Future<void> handleAppResumed() async {
    if (isClosed || !state.isAuthenticated) return;
    if (!_socket.isConnected) {
      await _socket.resumeFromBackground();
      if (!_socket.isConnected && state.isAuthenticated) {
        await connectRealtime();
      }
      return;
    }
    await refreshOverview();
  }

  Future<void> refreshOverview() async {
    if (!state.isAuthenticated) return;
    try {
      final results = await Future.wait([
        _api.listUsers(),
        _api.listConversations(),
      ]);
      if (isClosed) return;
      emit(
        state.copyWith(
          users: results[0] as List<ChatUser>,
          conversations: results[1] as List<ChatConversation>,
          clearError: true,
        ),
      );
    } on ChatSessionExpiredException catch (e) {
      await _handleAuthRejection(message: e.message);
    } catch (e) {
      if (isClosed) return;
      emit(state.copyWith(errorMessage: e.toString()));
    }
  }

  Future<ChatConversation> loadAuthorizedConversation(
    String conversationId, {
    String? before,
  }) async {
    try {
      final conv = await _api.getConversationAuthorized(conversationId);
      final history = await _api.getMessages(
        conversationId,
        limit: 50,
        before: before,
      );
      final current = state.messagesByConversation[conversationId] ?? const [];
      final merged = mergeMessages(current, history);
      final nextMap = {...state.messagesByConversation, conversationId: merged};
      final updatedConvs = _upsertConversation(state.conversations, conv);
      emit(
        state.copyWith(
          conversations: updatedConvs,
          messagesByConversation: nextMap,
        ),
      );
      if (merged.isNotEmpty) {
        await _store.setLastSyncedUtc(
          merged.last.updatedAtUtc.toUtc().toIso8601String(),
        );
      }
      markConversationRead(conversationId);
      return conv;
    } on ChatSessionExpiredException catch (e) {
      await _handleAuthRejection(message: e.message);
      rethrow;
    }
  }

  void markConversationRead(String conversationId) {
    _socket.send({'type': 'message.read', 'conversacion_id': conversationId});
    final updatedConvs = state.conversations
        .map((c) => c.id == conversationId ? c.copyWith(unreadCount: 0) : c)
        .toList(growable: false);
    emit(state.copyWith(conversations: updatedConvs));
  }

  Future<void> sendTextMessage(String conversationId, String text) async {
    final user = state.currentUser;
    final trimmed = text.trim();
    if (user == null || trimmed.isEmpty) return;

    final pendingMessage = ChatMessage(
      clientId: const Uuid().v4(),
      conversationId: conversationId,
      senderId: user.id,
      senderName: user.name,
      content: trimmed,
      messageType: 'texto',
      createdAtUtc: DateTime.now().toUtc(),
      status: MessageStatus.sending,
    );

    await _enqueueAndDispatch(pendingMessage);
  }

  Future<void> sendAttachmentMessage(
    String conversationId,
    File file, {
    String caption = '',
  }) async {
    final user = state.currentUser;
    if (user == null) return;
    try {
      final uploaded = await _api.uploadAttachment(
        conversationId: conversationId,
        file: file,
      );
      final isImg = uploaded.mimeType.startsWith('image/');
      final pendingMessage = ChatMessage(
        clientId: const Uuid().v4(),
        conversationId: conversationId,
        senderId: user.id,
        senderName: user.name,
        content: caption.trim().isNotEmpty ? caption.trim() : uploaded.name,
        messageType: isImg ? 'imagen' : 'archivo',
        attachmentUrl: uploaded.url,
        attachmentName: uploaded.name,
        createdAtUtc: DateTime.now().toUtc(),
        status: MessageStatus.sending,
      );
      await _enqueueAndDispatch(pendingMessage);
    } on ChatSessionExpiredException catch (e) {
      await _handleAuthRejection(message: e.message);
      rethrow;
    }
  }

  Future<void> _enqueueAndDispatch(ChatMessage message) async {
    final current =
        state.messagesByConversation[message.conversationId] ?? const [];
    final merged = mergeMessages(current, [message]);
    final nextMap = {
      ...state.messagesByConversation,
      message.conversationId: merged,
    };
    emit(state.copyWith(messagesByConversation: nextMap));
    await _persistPendingOutbox(nextMap);
    _socket.send(message.toSendEvent());
  }

  void sendTyping(String conversationId, {required bool typing}) {
    _socket.send({
      'type': typing ? 'typing.start' : 'typing.stop',
      'conversacion_id': conversationId,
    });
  }

  void editOwnMessage(ChatMessage message, String newContent) {
    final trimmed = newContent.trim();
    if (trimmed.isEmpty) return;
    _socket.send({
      'type': 'message.edit',
      if (message.serverId != null) 'id': message.serverId,
      'id_cliente': message.clientId,
      'contenido': trimmed,
    });
  }

  void deleteOwnMessage(ChatMessage message) {
    _socket.send({
      'type': 'message.delete',
      if (message.serverId != null) 'id': message.serverId,
      'id_cliente': message.clientId,
    });
  }

  Future<void> _persistPendingOutbox(
    Map<String, List<ChatMessage>> allMessages,
  ) async {
    final pending = <ChatMessage>[];
    for (final list in allMessages.values) {
      for (final msg in list) {
        if (msg.status == MessageStatus.sending && !msg.deleted) {
          pending.add(msg);
        }
      }
    }
    await _store.saveOutbox(pending);
  }

  void _handleSocketStatus(RealtimeSocketStatus status, {String? error}) {
    if (isClosed) return;
    emit(
      state.copyWith(
        socketStatus: status,
        errorMessage: error,
        clearError: status == RealtimeSocketStatus.connected,
      ),
    );
    if (status == RealtimeSocketStatus.connected && state.isAuthenticated) {
      _recoverAndFlushAfterConnect();
    }
  }

  Future<void> _recoverAndFlushAfterConnect() async {
    _socket.send({
      'type': 'sync.recover',
      if (_store.lastSyncedUtc != null) 'since': _store.lastSyncedUtc,
    });

    for (final list in state.messagesByConversation.values) {
      for (final msg in list) {
        if (msg.status == MessageStatus.sending && !msg.deleted) {
          _socket.send(msg.toSendEvent());
        }
      }
    }
    await refreshOverview();
  }

  void _handleSocketEvent(Map<String, dynamic> data) {
    if (isClosed) return;
    final type = data['type'] as String? ?? '';

    switch (type) {
      case 'presence.update':
        final uid = data['usuario_id'] as String?;
        final online = data['online'] as bool? ?? false;
        if (uid == null) return;
        final updatedUsers = state.users
            .map((u) => u.id == uid ? u.copyWith(online: online) : u)
            .toList(growable: false);
        final updatedConvs = state.conversations
            .map(
              (c) => c.copyWith(
                participants: c.participants
                    .map((p) => p.id == uid ? p.copyWith(online: online) : p)
                    .toList(growable: false),
              ),
            )
            .toList(growable: false);
        emit(state.copyWith(users: updatedUsers, conversations: updatedConvs));

      case 'conversation.update':
        final rawConv = data['conversation'];
        if (rawConv is Map) {
          final conv = ChatConversation.fromJson(
            rawConv.map((k, v) => MapEntry(k.toString(), v)),
          );
          emit(
            state.copyWith(
              conversations: _upsertConversation(state.conversations, conv),
            ),
          );
        }

      case 'message.ack':
        final clientId = data['id_cliente'] as String?;
        final convId = data['conversacion_id'] as String?;
        final serverId = data['id'] as String?;
        final status = MessageStatus.fromCode(
          (data['status'] as String?) ?? 'sent',
        );
        if (clientId == null || convId == null) return;
        final list = state.messagesByConversation[convId] ?? const [];
        final updated = list
            .map(
              (m) => m.clientId == clientId
                  ? m.copyWith(
                      serverId: serverId ?? m.serverId,
                      status: status.rank >= m.status.rank ? status : m.status,
                    )
                  : m,
            )
            .toList(growable: false);
        final nextMap = {...state.messagesByConversation, convId: updated};
        emit(state.copyWith(messagesByConversation: nextMap));
        _persistPendingOutbox(nextMap);

      case 'message.new':
      case 'message.edit':
      case 'message.delete':
        final incoming = ChatMessage.fromJson(
          data.map((k, v) => MapEntry(k.toString(), v)),
        );
        final convId = incoming.conversationId;
        if (convId.isEmpty) return;
        final current = state.messagesByConversation[convId] ?? const [];
        final merged = mergeMessages(current, [incoming]);
        final nextMap = {...state.messagesByConversation, convId: merged};
        emit(state.copyWith(messagesByConversation: nextMap));
        _store.setLastSyncedUtc(
          incoming.updatedAtUtc.toUtc().toIso8601String(),
        );
        _persistPendingOutbox(nextMap);

      case 'message.delivered':
      case 'message.read':
        final clientId = data['id_cliente'] as String?;
        final convId = data['conversacion_id'] as String?;
        if (clientId == null || convId == null) return;
        final nextStatus = type == 'message.read'
            ? MessageStatus.read
            : MessageStatus.delivered;
        final list = state.messagesByConversation[convId] ?? const [];
        final updated = list
            .map(
              (m) => m.clientId == clientId && nextStatus.rank > m.status.rank
                  ? m.copyWith(status: nextStatus)
                  : m,
            )
            .toList(growable: false);
        emit(
          state.copyWith(
            messagesByConversation: {
              ...state.messagesByConversation,
              convId: updated,
            },
          ),
        );

      case 'sync.recovered':
        final rawList = (data['messages'] as List?) ?? const [];
        if (rawList.isEmpty) return;
        final nextMap = {...state.messagesByConversation};
        DateTime? latest;
        for (final item in rawList.whereType<Map>()) {
          final msg = ChatMessage.fromJson(
            item.map((k, v) => MapEntry(k.toString(), v)),
          );
          final existing = nextMap[msg.conversationId] ?? const [];
          nextMap[msg.conversationId] = mergeMessages(existing, [msg]);
          if (latest == null || msg.updatedAtUtc.isAfter(latest)) {
            latest = msg.updatedAtUtc;
          }
        }
        emit(state.copyWith(messagesByConversation: nextMap));
        if (latest != null) {
          _store.setLastSyncedUtc(latest.toUtc().toIso8601String());
        }
        _persistPendingOutbox(nextMap);

      case 'typing.start':
      case 'typing.stop':
        final convId = data['conversacion_id'] as String?;
        final userId = data['usuario_id'] as String?;
        final userName = (data['usuario_nombre'] as String?) ?? 'Participante';
        if (convId == null ||
            userId == null ||
            userId == state.currentUser?.id) {
          return;
        }
        final timerKey = '$convId:$userId';
        _typingTimers.remove(timerKey)?.cancel();
        final convTyping = {
          ...(state.typingByConversation[convId] ?? const {}),
        };
        if (type == 'typing.start') {
          convTyping[userId] = userName;
          _typingTimers[timerKey] = Timer(const Duration(seconds: 6), () {
            if (isClosed) return;
            final currentConv = {
              ...(state.typingByConversation[convId] ?? const {}),
            }..remove(userId);
            emit(
              state.copyWith(
                typingByConversation: {
                  ...state.typingByConversation,
                  convId: currentConv,
                },
              ),
            );
          });
        } else {
          convTyping.remove(userId);
        }
        emit(
          state.copyWith(
            typingByConversation: {
              ...state.typingByConversation,
              convId: convTyping,
            },
          ),
        );

      case 'error':
        final detail = data['detail']?.toString();
        if (detail != null && detail.isNotEmpty) {
          emit(state.copyWith(errorMessage: detail));
        }
    }
  }

  List<ChatConversation> _upsertConversation(
    List<ChatConversation> existing,
    ChatConversation updated,
  ) {
    final map = <String, ChatConversation>{for (final c in existing) c.id: c};
    map[updated.id] = updated;
    final sorted = map.values.toList()
      ..sort((a, b) => b.lastMessageAtUtc.compareTo(a.lastMessageAtUtc));
    return List.unmodifiable(sorted);
  }

  @override
  Future<void> close() async {
    _cancelTypingTimers();
    await _socket.dispose();
    return super.close();
  }
}
