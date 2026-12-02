import 'package:equatable/equatable.dart';

enum MessageStatus {
  sending(0, 'Enviando'),
  sent(1, 'Enviado'),
  delivered(2, 'Entregado'),
  read(3, 'Leído');

  const MessageStatus(this.rank, this.label);
  final int rank;
  final String label;

  static MessageStatus fromCode(String? raw) {
    switch (raw) {
      case 'read':
        return MessageStatus.read;
      case 'delivered':
        return MessageStatus.delivered;
      case 'sent':
        return MessageStatus.sent;
      default:
        return MessageStatus.sending;
    }
  }
}

class ChatUser extends Equatable {
  const ChatUser({
    required this.id,
    required this.name,
    required this.email,
    this.avatarUrl,
    this.online = false,
    this.role = 'member',
    this.lastSeenUtc,
  });

  final String id;
  final String name;
  final String email;
  final String? avatarUrl;
  final bool online;
  final String role;
  final DateTime? lastSeenUtc;

  ChatUser copyWith({bool? online, DateTime? lastSeenUtc, String? role}) {
    return ChatUser(
      id: id,
      name: name,
      email: email,
      avatarUrl: avatarUrl,
      online: online ?? this.online,
      role: role ?? this.role,
      lastSeenUtc: lastSeenUtc ?? this.lastSeenUtc,
    );
  }

  factory ChatUser.fromJson(Map<String, Object?> json) {
    return ChatUser(
      id: (json['id'] as String?) ?? '',
      name:
          (json['nombre'] as String?) ?? (json['name'] as String?) ?? 'Usuario',
      email: (json['correo'] as String?) ?? (json['email'] as String?) ?? '',
      avatarUrl: json['foto_perfil'] as String?,
      online: (json['online'] as bool?) ?? false,
      role: (json['rol'] as String?) ?? 'member',
      lastSeenUtc: DateTime.tryParse((json['ultimo_acceso'] as String?) ?? '')
          ?.toUtc(),
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'nombre': name,
    'correo': email,
    'foto_perfil': avatarUrl,
    'online': online,
    'rol': role,
    'ultimo_acceso': lastSeenUtc?.toIso8601String(),
  };

  @override
  List<Object?> get props => [id, name, email, avatarUrl, online, role];
}

class ChatMessage extends Equatable {
  const ChatMessage({
    this.serverId,
    required this.clientId,
    required this.conversationId,
    required this.senderId,
    this.senderName = 'Usuario',
    required this.content,
    this.messageType = 'texto',
    this.attachmentUrl,
    this.attachmentName,
    required this.createdAtUtc,
    DateTime? updatedAtUtc,
    this.deleted = false,
    required this.status,
    this.deliveredBy = const [],
    this.readBy = const [],
  }) : updatedAtUtc = updatedAtUtc ?? createdAtUtc;

  final String? serverId;
  final String clientId;
  final String conversationId;
  final String senderId;
  final String senderName;
  final String content;
  final String messageType;
  final String? attachmentUrl;
  final String? attachmentName;
  final DateTime createdAtUtc;
  final DateTime updatedAtUtc;
  final bool deleted;
  final MessageStatus status;
  final List<String> deliveredBy;
  final List<String> readBy;

  DateTime get localTime => createdAtUtc.toLocal();

  bool get isEdited =>
      !deleted &&
      updatedAtUtc.difference(createdAtUtc).inMilliseconds.abs() > 250;

  ChatMessage copyWith({
    String? serverId,
    String? senderName,
    String? content,
    String? messageType,
    String? attachmentUrl,
    String? attachmentName,
    DateTime? updatedAtUtc,
    bool? deleted,
    MessageStatus? status,
    List<String>? deliveredBy,
    List<String>? readBy,
  }) {
    return ChatMessage(
      serverId: serverId ?? this.serverId,
      clientId: clientId,
      conversationId: conversationId,
      senderId: senderId,
      senderName: senderName ?? this.senderName,
      content: content ?? this.content,
      messageType: messageType ?? this.messageType,
      attachmentUrl: deleted == true
          ? null
          : (attachmentUrl ?? this.attachmentUrl),
      attachmentName: deleted == true
          ? null
          : (attachmentName ?? this.attachmentName),
      createdAtUtc: createdAtUtc,
      updatedAtUtc: updatedAtUtc ?? this.updatedAtUtc,
      deleted: deleted ?? this.deleted,
      status: status ?? this.status,
      deliveredBy: deliveredBy ?? this.deliveredBy,
      readBy: readBy ?? this.readBy,
    );
  }

  Map<String, Object?> toSendEvent() => {
    'type': 'message.send',
    'id_cliente': clientId,
    'conversacion_id': conversationId,
    'remitente_id': senderId,
    'contenido': content,
    'tipo': messageType,
    if (attachmentUrl != null) 'archivo_url': attachmentUrl,
    if (attachmentName != null) 'archivo_nombre': attachmentName,
    'fecha_creacion': createdAtUtc.toUtc().toIso8601String(),
  };

  Map<String, Object?> toJson() => {
    'id': serverId,
    'id_cliente': clientId,
    'conversacion_id': conversationId,
    'remitente_id': senderId,
    'remitente_nombre': senderName,
    'contenido': content,
    'tipo': messageType,
    'archivo_url': attachmentUrl,
    'archivo_nombre': attachmentName,
    'fecha_creacion': createdAtUtc.toUtc().toIso8601String(),
    'fecha_actualizacion': updatedAtUtc.toUtc().toIso8601String(),
    'eliminado': deleted,
    'status': status.name,
    'delivered_by': deliveredBy,
    'read_by': readBy,
  };

  factory ChatMessage.fromJson(Map<String, Object?> json) {
    final created =
        DateTime.tryParse((json['fecha_creacion'] as String?) ?? '')?.toUtc() ??
        DateTime.now().toUtc();
    final updated =
        DateTime.tryParse((json['fecha_actualizacion'] as String?) ?? '')
            ?.toUtc() ??
        created;
    final rawDelivered = (json['delivered_by'] as List?) ?? const [];
    final rawRead = (json['read_by'] as List?) ?? const [];
    return ChatMessage(
      serverId: json['id'] as String?,
      clientId:
          (json['id_cliente'] as String?) ?? (json['id'] as String?) ?? '',
      conversationId: (json['conversacion_id'] as String?) ?? '',
      senderId: (json['remitente_id'] as String?) ?? '',
      senderName: (json['remitente_nombre'] as String?) ?? 'Usuario',
      content: (json['contenido'] as String?) ?? '',
      messageType: (json['tipo'] as String?) ?? 'texto',
      attachmentUrl: json['archivo_url'] as String?,
      attachmentName: json['archivo_nombre'] as String?,
      createdAtUtc: created,
      updatedAtUtc: updated,
      deleted: (json['eliminado'] as bool?) ?? false,
      status: MessageStatus.fromCode(json['status'] as String?),
      deliveredBy: rawDelivered
          .map((e) => e.toString())
          .toList(growable: false),
      readBy: rawRead.map((e) => e.toString()).toList(growable: false),
    );
  }

  @override
  List<Object?> get props => [
    serverId,
    clientId,
    conversationId,
    senderId,
    senderName,
    content,
    messageType,
    attachmentUrl,
    attachmentName,
    createdAtUtc,
    updatedAtUtc,
    deleted,
    status,
    deliveredBy,
    readBy,
  ];
}

class ChatConversation extends Equatable {
  const ChatConversation({
    required this.id,
    required this.type,
    required this.name,
    required this.createdAtUtc,
    required this.lastMessageAtUtc,
    this.participants = const [],
    this.lastMessage,
    this.unreadCount = 0,
  });

  final String id;
  final String type;
  final String name;
  final DateTime createdAtUtc;
  final DateTime lastMessageAtUtc;
  final List<ChatUser> participants;
  final ChatMessage? lastMessage;
  final int unreadCount;

  bool get isGroup => type == 'grupal';

  bool isAdmin(String userId) =>
      participants.any((p) => p.id == userId && p.role == 'admin');

  ChatUser? peerFor(String myUserId) {
    if (isGroup) return null;
    for (final p in participants) {
      if (p.id != myUserId) return p;
    }
    return null;
  }

  ChatConversation copyWith({
    List<ChatUser>? participants,
    ChatMessage? lastMessage,
    int? unreadCount,
    DateTime? lastMessageAtUtc,
  }) {
    return ChatConversation(
      id: id,
      type: type,
      name: name,
      createdAtUtc: createdAtUtc,
      lastMessageAtUtc: lastMessageAtUtc ?? this.lastMessageAtUtc,
      participants: participants ?? this.participants,
      lastMessage: lastMessage ?? this.lastMessage,
      unreadCount: unreadCount ?? this.unreadCount,
    );
  }

  factory ChatConversation.fromJson(Map<String, Object?> json) {
    final rawParticipants = (json['participants'] as List?) ?? const [];
    final rawLast = json['last_message'];
    return ChatConversation(
      id: (json['id'] as String?) ?? '',
      type: (json['tipo'] as String?) ?? 'individual',
      name: (json['nombre'] as String?) ?? 'Conversación',
      createdAtUtc:
          DateTime.tryParse((json['fecha_creacion'] as String?) ?? '')
              ?.toUtc() ??
          DateTime.now().toUtc(),
      lastMessageAtUtc:
          DateTime.tryParse((json['ultimo_mensaje'] as String?) ?? '')
              ?.toUtc() ??
          DateTime.now().toUtc(),
      participants: rawParticipants
          .whereType<Map>()
          .map(
            (item) => ChatUser.fromJson(
              item.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList(growable: false),
      lastMessage: rawLast is Map
          ? ChatMessage.fromJson(
              rawLast.map((k, v) => MapEntry(k.toString(), v)),
            )
          : null,
      unreadCount: (json['unread_count'] as num?)?.toInt() ?? 0,
    );
  }

  @override
  List<Object?> get props => [
    id,
    type,
    name,
    createdAtUtc,
    lastMessageAtUtc,
    participants,
    lastMessage,
    unreadCount,
  ];
}

class PendingAppLink extends Equatable {
  const PendingAppLink(this.kind, this.id);
  final String kind;
  final String id;

  String get routePath => kind == 'chat'
      ? '/chat/${Uri.encodeComponent(id)}'
      : '/invite/${Uri.encodeComponent(id)}';

  static PendingAppLink? parse(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    final isAllowedScheme =
        scheme.isEmpty ||
        ((scheme == 'https' || scheme == 'http') && uri.host.isNotEmpty) ||
        (scheme == 'realtimechat' && uri.host.toLowerCase() == 'app');
    if (!isAllowedScheme) {
      return null;
    }
    final parts = uri.pathSegments.where((s) => s.isNotEmpty).toList();
    if (parts.length == 2 && parts[0] == 'chat' && parts[1].isNotEmpty) {
      return PendingAppLink('chat', parts[1]);
    }
    if (parts.length == 2 && parts[0] == 'invite' && parts[1].isNotEmpty) {
      return PendingAppLink('invite', parts[1]);
    }
    return null;
  }

  static PendingAppLink? parseRawInput(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return null;
    final asUri = Uri.tryParse(trimmed);
    if (asUri != null && (asUri.hasScheme || trimmed.startsWith('/'))) {
      final parsed = parse(asUri);
      if (parsed != null) return parsed;
    }
    if (!trimmed.contains('/')) {
      return PendingAppLink('chat', trimmed);
    }
    return null;
  }

  @override
  List<Object?> get props => [kind, id];
}

class DeepLinkDeduplicator {
  String? _lastKey;
  DateTime _lastProcessedAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool shouldProcess(
    PendingAppLink link, {
    DateTime? now,
    Duration window = const Duration(seconds: 2),
  }) {
    final current = now ?? DateTime.now();
    final key = '${link.kind}:${link.id}';
    if (_lastKey == key && current.difference(_lastProcessedAt) < window) {
      return false;
    }
    _lastKey = key;
    _lastProcessedAt = current;
    return true;
  }
}

Duration reconnectDelayForAttempt(int attempt) {
  const secondsByAttempt = [1, 2, 4, 8, 15, 30];
  final idx = attempt.clamp(0, secondsByAttempt.length - 1);
  return Duration(seconds: secondsByAttempt[idx]);
}

/// Combina mensajes existentes y entrantes por `clientId`:
/// - Evita duplicados ante reintentos o ecos de WebSocket.
/// - Conserva actualizaciones más recientes (edición, eliminación lógica y estados).
/// - Ordena cronológicamente en UTC.
List<ChatMessage> mergeMessages(
  Iterable<ChatMessage> existing,
  Iterable<ChatMessage> incoming,
) {
  final byId = <String, ChatMessage>{for (final m in existing) m.clientId: m};
  for (final inc in incoming) {
    final prev = byId[inc.clientId];
    if (prev == null) {
      byId[inc.clientId] = inc;
      continue;
    }
    final isNewerUpdate =
        inc.deleted ||
        inc.updatedAtUtc.isAfter(prev.updatedAtUtc) ||
        (inc.serverId != null && prev.serverId == null);
    final bestStatus = inc.status.rank >= prev.status.rank
        ? inc.status
        : prev.status;
    if (isNewerUpdate) {
      byId[inc.clientId] = inc.copyWith(
        serverId: inc.serverId ?? prev.serverId,
        status: bestStatus,
      );
    } else if (bestStatus != prev.status ||
        inc.readBy.length > prev.readBy.length ||
        inc.deliveredBy.length > prev.deliveredBy.length) {
      byId[inc.clientId] = prev.copyWith(
        serverId: prev.serverId ?? inc.serverId,
        status: bestStatus,
        deliveredBy: inc.deliveredBy.isNotEmpty
            ? inc.deliveredBy
            : prev.deliveredBy,
        readBy: inc.readBy.isNotEmpty ? inc.readBy : prev.readBy,
      );
    }
  }
  final result = byId.values.toList()
    ..sort((a, b) => a.createdAtUtc.compareTo(b.createdAtUtc));
  return List.unmodifiable(result);
}

const int kMaxAttachmentBytes = 5 * 1024 * 1024; // 5 MB

const Set<String> kAllowedAttachmentExtensions = {
  'jpg',
  'jpeg',
  'png',
  'gif',
  'webp',
  'pdf',
  'txt',
  'zip',
};

String mimeTypeForExtension(String extWithOrWithoutDot) {
  final ext = extWithOrWithoutDot.toLowerCase().replaceFirst('.', '');
  return switch (ext) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' => 'text/plain',
    'zip' => 'application/zip',
    _ => 'application/octet-stream',
  };
}

String formatReadableFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} KB';
  return '${(kb / 1024).toStringAsFixed(2)} MB';
}

class AttachmentValidationResult {
  const AttachmentValidationResult._({
    required this.isValid,
    this.mimeType,
    this.sizeBytes,
    this.errorMessage,
  });

  const AttachmentValidationResult.valid({
    required String mimeType,
    required int sizeBytes,
  }) : this._(isValid: true, mimeType: mimeType, sizeBytes: sizeBytes);

  const AttachmentValidationResult.invalid(String message)
    : this._(isValid: false, errorMessage: message);

  final bool isValid;
  final String? mimeType;
  final int? sizeBytes;
  final String? errorMessage;
}

AttachmentValidationResult validateAttachmentCandidate({
  required String fileName,
  required int sizeBytes,
}) {
  final dotIdx = fileName.lastIndexOf('.');
  final ext = dotIdx >= 0 ? fileName.substring(dotIdx + 1).toLowerCase() : '';
  if (ext.isEmpty || !kAllowedAttachmentExtensions.contains(ext)) {
    return const AttachmentValidationResult.invalid(
      'Tipo de archivo no permitido. Usa JPG, PNG, GIF, WEBP, PDF, TXT o ZIP.',
    );
  }
  if (sizeBytes <= 0) {
    return const AttachmentValidationResult.invalid(
      'El archivo seleccionado está vacío.',
    );
  }
  if (sizeBytes > kMaxAttachmentBytes) {
    return AttachmentValidationResult.invalid(
      'El archivo excede el límite permitido de ${formatReadableFileSize(kMaxAttachmentBytes)}.',
    );
  }
  return AttachmentValidationResult.valid(
    mimeType: mimeTypeForExtension(ext),
    sizeBytes: sizeBytes,
  );
}
