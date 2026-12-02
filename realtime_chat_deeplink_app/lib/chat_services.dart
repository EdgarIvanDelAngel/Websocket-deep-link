import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';

import 'chat_domain.dart';

class ChatApiException implements Exception {
  const ChatApiException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class ChatUnauthorizedException extends ChatApiException {
  const ChatUnauthorizedException(super.message) : super(statusCode: 403);
}

class ChatSessionExpiredException extends ChatApiException {
  const ChatSessionExpiredException(super.message) : super(statusCode: 401);
}

class ChatNotFoundException extends ChatApiException {
  const ChatNotFoundException(super.message) : super(statusCode: 404);
}

String defaultApiBaseUrl() {
  const fromEnv = String.fromEnvironment('CHAT_API_URL');
  if (fromEnv.isNotEmpty) return fromEnv;
  if (Platform.isAndroid) return 'http://10.0.2.2:8006';
  return 'http://127.0.0.1:8006';
}

String defaultDeepLinkBaseUrl() {
  const fromEnv = String.fromEnvironment('DEEP_LINK_BASE_URL');
  if (fromEnv.isNotEmpty) return fromEnv;
  return 'https://chat.ejemplo.local';
}

String deriveWebSocketUrl(String apiBaseUrl) {
  const explicitWs = String.fromEnvironment('CHAT_WS_URL');
  if (explicitWs.isNotEmpty) return explicitWs;
  final parsed = Uri.parse(apiBaseUrl.trim());
  final scheme = parsed.scheme == 'https' ? 'wss' : 'ws';
  return parsed
      .replace(scheme: scheme, path: '/ws/v1/chat', queryParameters: null)
      .toString();
}

String? validateRuntimeEndpoints({
  required String apiBaseUrl,
  required String deepLinkBaseUrl,
  required bool isRelease,
}) {
  final parsedApi = Uri.tryParse(apiBaseUrl.trim());
  if (parsedApi == null ||
      parsedApi.host.isEmpty ||
      (parsedApi.scheme != 'http' && parsedApi.scheme != 'https')) {
    return 'Configuracion invalida: define CHAT_API_URL con esquema http:// o https:// y host valido.';
  }

  final parsedDeep = Uri.tryParse(deepLinkBaseUrl.trim());
  if (parsedDeep == null ||
      parsedDeep.host.isEmpty ||
      (parsedDeep.scheme != 'http' && parsedDeep.scheme != 'https')) {
    return 'Configuracion invalida: define DEEP_LINK_BASE_URL con esquema http:// o https:// y host valido.';
  }

  if (isRelease) {
    final apiHost = parsedApi.host.toLowerCase();
    const localOnlyHosts = {'10.0.2.2', '127.0.0.1', 'localhost'};
    if (parsedApi.scheme != 'https' || localOnlyHosts.contains(apiHost)) {
      return 'Configuracion Release incompleta: define --dart-define=CHAT_API_URL=https://<tu-backend> (HTTPS obligatorio y distinto de localhost/10.0.2.2).';
    }
    if (parsedDeep.scheme != 'https' ||
        parsedDeep.host.toLowerCase() == 'chat.ejemplo.local') {
      return 'Configuracion Release incompleta: define --dart-define=DEEP_LINK_BASE_URL=https://<tu-dominio> con un dominio HTTPS real.';
    }
  }
  return null;
}

abstract interface class SecureTokenStorage {
  Future<String?> readToken();
  Future<void> writeToken(String token);
  Future<void> deleteToken();
}

class FlutterSecureTokenStorage implements SecureTokenStorage {
  const FlutterSecureTokenStorage([
    FlutterSecureStorage storage = const FlutterSecureStorage(),
  ]) : _storage = storage;

  static const _tokenKey = 'chat.secure_access_token';
  final FlutterSecureStorage _storage;

  @override
  Future<String?> readToken() => _storage.read(key: _tokenKey);

  @override
  Future<void> writeToken(String token) =>
      _storage.write(key: _tokenKey, value: token);

  @override
  Future<void> deleteToken() => _storage.delete(key: _tokenKey);
}

class InMemorySecureTokenStorage implements SecureTokenStorage {
  InMemorySecureTokenStorage([this._token]);

  String? _token;

  @override
  Future<String?> readToken() async => _token;

  @override
  Future<void> writeToken(String token) async {
    _token = token;
  }

  @override
  Future<void> deleteToken() async {
    _token = null;
  }
}

class SessionAndOutboxStore {
  SessionAndOutboxStore(
    this._prefs, {
    SecureTokenStorage? secureStorage,
    String? initialToken,
  }) : _secureStorage = secureStorage ?? const FlutterSecureTokenStorage(),
       _cachedToken = initialToken;

  final SharedPreferences _prefs;
  final SecureTokenStorage _secureStorage;
  String? _cachedToken;

  static const _keyApiUrl = 'chat.api_base_url';
  static const _keyDeepLinkBase = 'chat.deep_link_base_url';
  static const _keyToken = 'chat.access_token';
  static const _keyUser = 'chat.current_user';
  static const _keyOutbox = 'chat.pending_outbox';
  static const _keyLastSync = 'chat.last_sync_utc';

  static Future<SessionAndOutboxStore> open({
    SecureTokenStorage? secureStorage,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final secure = secureStorage ?? const FlutterSecureTokenStorage();
    String? token;
    try {
      token = await secure.readToken();
    } catch (_) {
      token = null;
    }
    final legacyToken = prefs.getString(_keyToken);
    if ((token == null || token.isEmpty) &&
        legacyToken != null &&
        legacyToken.isNotEmpty) {
      await secure.writeToken(legacyToken);
      token = legacyToken;
    }
    if (prefs.containsKey(_keyToken)) {
      await prefs.remove(_keyToken);
    }
    return SessionAndOutboxStore(
      prefs,
      secureStorage: secure,
      initialToken: token,
    );
  }

  String get apiBaseUrl => _prefs.getString(_keyApiUrl) ?? defaultApiBaseUrl();
  Future<void> setApiBaseUrl(String url) =>
      _prefs.setString(_keyApiUrl, url.trim());

  String get deepLinkBaseUrl =>
      _prefs.getString(_keyDeepLinkBase) ?? defaultDeepLinkBaseUrl();
  Future<void> setDeepLinkBaseUrl(String url) =>
      _prefs.setString(_keyDeepLinkBase, url.trim());

  String? get accessToken => _cachedToken;

  ChatUser? get currentUser {
    final raw = _prefs.getString(_keyUser);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return ChatUser.fromJson(
        decoded.map((k, v) => MapEntry(k.toString(), v)),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> saveSession(String token, ChatUser user) async {
    _cachedToken = token;
    await _secureStorage.writeToken(token);
    await _prefs.remove(_keyToken);
    await _prefs.setString(_keyUser, jsonEncode(user.toJson()));
  }

  Future<void> clearSession() async {
    _cachedToken = null;
    await _secureStorage.deleteToken();
    await _prefs.remove(_keyToken);
    await _prefs.remove(_keyUser);
    await _prefs.remove(_keyOutbox);
    await _prefs.remove(_keyLastSync);
  }

  String? get lastSyncedUtc => _prefs.getString(_keyLastSync);
  Future<void> setLastSyncedUtc(String isoUtc) =>
      _prefs.setString(_keyLastSync, isoUtc);

  List<ChatMessage> loadOutbox() {
    final raw = _prefs.getString(_keyOutbox);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map>()
          .map(
            (m) => ChatMessage.fromJson(
              m.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveOutbox(List<ChatMessage> pending) async {
    await _prefs.setString(
      _keyOutbox,
      jsonEncode(pending.map((m) => m.toJson()).toList()),
    );
  }
}

class ChatApiClient {
  ChatApiClient({required this.baseUrl, this.accessToken, Dio? dio})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 8),
              receiveTimeout: const Duration(seconds: 12),
            ),
          );

  String baseUrl;
  String? accessToken;
  final Dio _dio;

  Options _authOptions() => Options(
    headers: {
      if (accessToken != null && accessToken!.isNotEmpty)
        'Authorization': 'Bearer $accessToken',
    },
  );

  Never _rethrowMapped(DioException error) {
    final code = error.response?.statusCode;
    final data = error.response?.data;
    final detail = data is Map && data['detail'] != null
        ? data['detail'].toString()
        : (error.message ?? 'Error de comunicación con el servidor.');
    if (code == 401) {
      throw ChatSessionExpiredException(detail);
    }
    if (code == 403) {
      throw ChatUnauthorizedException(detail);
    }
    if (code == 404) {
      throw ChatNotFoundException(detail);
    }
    throw ChatApiException(detail, statusCode: code);
  }

  Future<({String token, ChatUser user})> register({
    required String name,
    required String email,
    required String password,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/auth/register',
        data: {'nombre': name, 'correo': email, 'password': password},
      );
      final body = res.data!;
      final token = body['access_token'] as String;
      final user = ChatUser.fromJson(
        (body['user'] as Map).map((k, v) => MapEntry(k.toString(), v)),
      );
      accessToken = token;
      return (token: token, user: user);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<({String token, ChatUser user})> login({
    required String email,
    required String password,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/auth/login',
        data: {'correo': email, 'password': password},
      );
      final body = res.data!;
      final token = body['access_token'] as String;
      final user = ChatUser.fromJson(
        (body['user'] as Map).map((k, v) => MapEntry(k.toString(), v)),
      );
      accessToken = token;
      return (token: token, user: user);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<List<ChatUser>> listUsers() async {
    try {
      final res = await _dio.get<List<dynamic>>(
        '$baseUrl/api/v1/users',
        options: _authOptions(),
      );
      return (res.data ?? const [])
          .whereType<Map>()
          .map(
            (m) =>
                ChatUser.fromJson(m.map((k, v) => MapEntry(k.toString(), v))),
          )
          .toList(growable: false);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<List<ChatConversation>> listConversations() async {
    try {
      final res = await _dio.get<List<dynamic>>(
        '$baseUrl/api/v1/conversations',
        options: _authOptions(),
      );
      return (res.data ?? const [])
          .whereType<Map>()
          .map(
            (m) => ChatConversation.fromJson(
              m.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList(growable: false);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<ChatConversation> createOrGetDirect(String otherUserId) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/direct',
        data: {'other_user_id': otherUserId},
        options: _authOptions(),
      );
      return ChatConversation.fromJson(
        res.data!.map((k, v) => MapEntry(k.toString(), v)),
      );
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<ChatConversation> createGroup({
    required String name,
    required List<String> participantIds,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/groups',
        data: {'nombre': name, 'participant_ids': participantIds},
        options: _authOptions(),
      );
      return ChatConversation.fromJson(
        res.data!.map((k, v) => MapEntry(k.toString(), v)),
      );
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<ChatConversation> addParticipant({
    required String conversationId,
    required String userId,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId/participants',
        data: {'user_id': userId},
        options: _authOptions(),
      );
      return ChatConversation.fromJson(
        res.data!.map((k, v) => MapEntry(k.toString(), v)),
      );
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<ChatConversation> getConversationAuthorized(
    String conversationId,
  ) async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId',
        options: _authOptions(),
      );
      return ChatConversation.fromJson(
        res.data!.map((k, v) => MapEntry(k.toString(), v)),
      );
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<List<ChatMessage>> getMessages(
    String conversationId, {
    int limit = 50,
    String? before,
    String? since,
  }) async {
    try {
      final res = await _dio.get<List<dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId/messages',
        queryParameters: {'limit': limit, 'before': ?before, 'since': ?since},
        options: _authOptions(),
      );
      return (res.data ?? const [])
          .whereType<Map>()
          .map(
            (m) => ChatMessage.fromJson(
              m.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList(growable: false);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<({String url, String name, String mimeType})> uploadAttachment({
    required String conversationId,
    required File file,
  }) async {
    try {
      if (!await file.exists()) {
        throw const ChatApiException('El archivo seleccionado ya no existe.');
      }
      final sizeBytes = await file.length();
      final name = p.basename(file.path);
      final validation = validateAttachmentCandidate(
        fileName: name,
        sizeBytes: sizeBytes,
      );
      if (!validation.isValid) {
        throw ChatApiException(
          validation.errorMessage ?? 'Archivo inválido para envío.',
        );
      }
      final bytes = await file.readAsBytes();
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/attachments',
        data: {
          'conversacion_id': conversationId,
          'nombre': name,
          'mime_type': validation.mimeType,
          'datos_base64': base64Encode(bytes),
        },
        options: _authOptions(),
      );
      final data = res.data!;
      return (
        url: data['archivo_url'] as String,
        name: data['nombre'] as String,
        mimeType: data['mime_type'] as String,
      );
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<Uint8List> downloadAuthenticatedBytes(String relativeOrFullUrl) async {
    final full = relativeOrFullUrl.startsWith('http')
        ? relativeOrFullUrl
        : '$baseUrl$relativeOrFullUrl';
    try {
      final res = await _dio.get<List<int>>(
        full,
        options: _authOptions().copyWith(responseType: ResponseType.bytes),
      );
      return Uint8List.fromList(res.data ?? const <int>[]);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<Map<String, dynamic>> createGroupInvite({
    required String conversationId,
    int expiresInMinutes = 1440,
    bool requiresApproval = false,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId/invites',
        data: {
          'expires_in_minutes': expiresInMinutes,
          'requiere_aprobacion': requiresApproval,
        },
        options: _authOptions(),
      );
      return res.data!;
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<void> revokeGroupInvite(String token) async {
    try {
      await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/invites/$token/revoke',
        options: _authOptions(),
      );
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<Map<String, dynamic>> acceptGroupInvite(String token) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/invites/$token/accept',
        options: _authOptions(),
      );
      return res.data!;
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<List<Map<String, dynamic>>> listJoinRequests(
    String conversationId,
  ) async {
    try {
      final res = await _dio.get<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId/join-requests',
        options: _authOptions(),
      );
      final raw = (res.data?['join_requests'] as List?) ?? const [];
      return raw
          .whereType<Map>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
          .toList(growable: false);
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<Map<String, dynamic>> approveJoinRequest({
    required String conversationId,
    required String userId,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId/join-requests/$userId/approve',
        options: _authOptions(),
      );
      return res.data!;
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }

  Future<Map<String, dynamic>> rejectJoinRequest({
    required String conversationId,
    required String userId,
  }) async {
    try {
      final res = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/api/v1/conversations/$conversationId/join-requests/$userId/reject',
        options: _authOptions(),
      );
      return res.data!;
    } on DioException catch (e) {
      _rethrowMapped(e);
    }
  }
}

enum RealtimeSocketStatus { disconnected, connecting, connected, reconnecting }

class ChatRealtimeSocket {
  ChatRealtimeSocket({
    required this.onEvent,
    required this.onStatusChanged,
    this.onAuthRejected,
  });

  final void Function(Map<String, dynamic> event) onEvent;
  final void Function(RealtimeSocketStatus status, {String? error})
  onStatusChanged;
  final void Function()? onAuthRejected;

  static const Duration heartbeatInterval = Duration(seconds: 25);
  static const Duration heartbeatTimeout = Duration(seconds: 60);

  IOWebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _pingTimer;
  Timer? _reconnectTimer;
  String? _wsUrl;
  String? _token;
  bool _disposed = false;
  bool _manualDisconnect = false;
  bool _pausedInBackground = false;
  bool _isConnecting = false;
  int _reconnectAttempt = 0;
  int _connectEpoch = 0;
  DateTime? _lastReceivedAt;

  bool get isConnected => _channel != null && !_disposed && !_manualDisconnect;
  bool get isConnecting => _isConnecting;

  Future<void> connect({required String wsUrl, required String token}) async {
    _pausedInBackground = false;
    if (!_manualDisconnect &&
        _wsUrl == wsUrl &&
        _token == token &&
        (_channel != null || _isConnecting)) {
      return;
    }
    _wsUrl = wsUrl;
    _token = token;
    _manualDisconnect = false;
    await _openSocket(isReconnect: false);
  }

  void pauseForBackground() {
    _pausedInBackground = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
  }

  Future<void> resumeFromBackground() async {
    _pausedInBackground = false;
    if (_disposed ||
        _manualDisconnect ||
        _wsUrl == null ||
        _token == null ||
        isConnected ||
        _isConnecting) {
      return;
    }
    await _openSocket(isReconnect: true);
  }

  Future<void> _openSocket({required bool isReconnect}) async {
    if (_disposed || _manualDisconnect || _wsUrl == null || _token == null) {
      return;
    }
    final epoch = ++_connectEpoch;
    _isConnecting = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeCurrentChannel();
    if (epoch != _connectEpoch || _disposed || _manualDisconnect) {
      if (epoch == _connectEpoch) _isConnecting = false;
      return;
    }

    onStatusChanged(
      isReconnect
          ? RealtimeSocketStatus.reconnecting
          : RealtimeSocketStatus.connecting,
    );

    try {
      final uri = Uri.parse(_wsUrl!);
      final socket = IOWebSocketChannel.connect(
        uri,
        headers: {'Authorization': 'Bearer $_token'},
        pingInterval: heartbeatInterval,
      );
      await socket.ready;
      if (epoch != _connectEpoch || _disposed || _manualDisconnect) {
        await socket.sink.close();
        if (epoch == _connectEpoch) _isConnecting = false;
        return;
      }
      _channel = socket;
      _isConnecting = false;
      _reconnectAttempt = 0;
      _lastReceivedAt = DateTime.now();
      onStatusChanged(RealtimeSocketStatus.connected);

      _sub = socket.stream.listen(
        (raw) {
          _lastReceivedAt = DateTime.now();
          if (raw is String) {
            try {
              final decoded = jsonDecode(raw);
              if (decoded is Map<String, dynamic>) {
                onEvent(decoded);
              }
            } catch (_) {}
          }
        },
        onError: (Object err) {
          if (epoch != _connectEpoch) return;
          _scheduleReconnect(error: err.toString());
        },
        onDone: () {
          if (epoch != _connectEpoch) return;
          if (socket.closeCode == 4401) {
            _handleAuthRejection('Sesión WebSocket rechazada (4401).');
            return;
          }
          _scheduleReconnect();
        },
      );

      _pingTimer?.cancel();
      _pingTimer = Timer.periodic(heartbeatInterval, (_) {
        if (epoch != _connectEpoch) return;
        final last = _lastReceivedAt;
        if (last != null &&
            DateTime.now().difference(last) > heartbeatTimeout) {
          _scheduleReconnect(error: 'Tiempo de espera de heartbeat agotado.');
          return;
        }
        send({
          'type': 'connection.ping',
          'fecha_creacion': DateTime.now().toUtc().toIso8601String(),
        });
      });
    } catch (e) {
      if (epoch != _connectEpoch) return;
      _isConnecting = false;
      final msg = e.toString();
      if (_isAuthHandshakeError(msg)) {
        _handleAuthRejection('Autenticación WebSocket rechazada.');
        return;
      }
      _scheduleReconnect(error: msg);
    }
  }

  bool _isAuthHandshakeError(String msg) {
    return msg.contains('4401') ||
        msg.contains('HTTP status code: 401') ||
        msg.contains('HTTP status code: 403');
  }

  void _handleAuthRejection(String error) {
    _manualDisconnect = true;
    _pingTimer?.cancel();
    _pingTimer = null;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _channel = null;
    onStatusChanged(RealtimeSocketStatus.disconnected, error: error);
    onAuthRejected?.call();
  }

  void _scheduleReconnect({String? error}) {
    _pingTimer?.cancel();
    _pingTimer = null;
    final staleChannel = _channel;
    _channel = null;
    unawaited(_sub?.cancel());
    _sub = null;
    unawaited(staleChannel?.sink.close());
    if (_disposed || _manualDisconnect || _pausedInBackground) {
      onStatusChanged(RealtimeSocketStatus.disconnected, error: error);
      return;
    }
    final delay = reconnectDelayForAttempt(_reconnectAttempt++);
    onStatusChanged(
      RealtimeSocketStatus.reconnecting,
      error:
          error ??
          'Conexión interrumpida. Reintentando en ${delay.inSeconds} s...',
    );
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () => _openSocket(isReconnect: true));
  }

  bool send(Map<String, Object?> payload) {
    final c = _channel;
    if (c == null) return false;
    try {
      c.sink.add(jsonEncode(payload));
      return true;
    } catch (_) {
      _scheduleReconnect();
      return false;
    }
  }

  Future<void> _closeCurrentChannel() async {
    _pingTimer?.cancel();
    _pingTimer = null;
    await _sub?.cancel();
    _sub = null;
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
  }

  Future<void> disconnect() async {
    _connectEpoch++;
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeCurrentChannel();
    onStatusChanged(RealtimeSocketStatus.disconnected);
  }

  Future<void> dispose() async {
    _connectEpoch++;
    _disposed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _closeCurrentChannel();
  }
}
