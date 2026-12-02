import 'dart:async';
import 'dart:io';

import 'package:app_links/app_links.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import 'chat_bloc.dart';
import 'chat_domain.dart';
import 'chat_services.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final store = await SessionAndOutboxStore.open();
  final appLinks = AppLinks();
  final deduplicator = DeepLinkDeduplicator();

  PendingAppLink? initialLink;
  try {
    final uri = await appLinks.getInitialLink();
    if (uri != null) {
      final parsed = PendingAppLink.parse(uri);
      if (parsed != null && deduplicator.shouldProcess(parsed)) {
        initialLink = parsed;
      }
    }
  } catch (_) {}

  final cubit = ChatWorkspaceCubit(store: store);
  await cubit.initialize(initialLink: initialLink);

  runApp(
    BlocProvider.value(
      value: cubit,
      child: RealtimeChatApp(
        cubit: cubit,
        appLinks: appLinks,
        deduplicator: deduplicator,
      ),
    ),
  );
}

class RealtimeChatApp extends StatefulWidget {
  const RealtimeChatApp({
    super.key,
    required this.cubit,
    required this.appLinks,
    required this.deduplicator,
  });

  final ChatWorkspaceCubit cubit;
  final AppLinks appLinks;
  final DeepLinkDeduplicator deduplicator;

  @override
  State<RealtimeChatApp> createState() => _RealtimeChatAppState();
}

class _CubitRouterRefresh extends ChangeNotifier {
  _CubitRouterRefresh(ChatWorkspaceCubit cubit)
    : _lastAuthenticated = cubit.state.isAuthenticated {
    _sub = cubit.stream.listen((state) {
      if (state.isAuthenticated != _lastAuthenticated) {
        _lastAuthenticated = state.isAuthenticated;
        notifyListeners();
      }
    });
  }

  late final StreamSubscription<ChatWorkspaceState> _sub;
  bool _lastAuthenticated;

  @override
  void dispose() {
    _sub.cancel();
    super.dispose();
  }
}

bool _isSafeNextRoute(String? route) {
  if (route == null || route.isEmpty) return false;
  return route.startsWith('/chat/') || route.startsWith('/invite/');
}

class _RealtimeChatAppState extends State<RealtimeChatApp>
    with WidgetsBindingObserver {
  StreamSubscription<Uri>? _linkSub;
  late final _CubitRouterRefresh _routerRefresh = _CubitRouterRefresh(
    widget.cubit,
  );
  late final GoRouter _router = GoRouter(
    initialLocation: _resolveInitialLocation(),
    refreshListenable: _routerRefresh,
    redirect: (_, state) {
      final st = widget.cubit.state;
      final loc = state.matchedLocation;
      if (!st.isAuthenticated) {
        if (loc == '/login') return null;
        if (loc.startsWith('/chat/') || loc.startsWith('/invite/')) {
          final parsed = PendingAppLink.parse(state.uri);
          if (parsed != null && st.pendingLink != parsed) {
            widget.cubit.setPendingLink(parsed);
          }
          return '/login?next=${Uri.encodeComponent(state.uri.path)}';
        }
        final pending = st.pendingLink;
        if (pending != null) {
          return '/login?next=${Uri.encodeComponent(pending.routePath)}';
        }
        return '/login';
      }
      if (loc == '/login') {
        final pending = widget.cubit.consumePendingLink();
        final nextParam = state.uri.queryParameters['next'];
        if (pending != null) return pending.routePath;
        if (_isSafeNextRoute(nextParam)) return nextParam;
        return '/';
      }
      return null;
    },
    routes: [
      GoRoute(path: '/', builder: (_, _) => const ChatWorkspaceShell()),
      GoRoute(
        path: '/login',
        builder: (_, state) =>
            LoginRegisterPage(nextRoute: state.uri.queryParameters['next']),
      ),
      GoRoute(
        path: '/chat/:id',
        builder: (_, state) =>
            ChatRoomPage(conversationId: state.pathParameters['id']!),
      ),
      GoRoute(
        path: '/invite/:token',
        builder: (_, state) =>
            InviteAcceptPage(token: state.pathParameters['token']!),
      ),
    ],
  );

  String _resolveInitialLocation() {
    final st = widget.cubit.state;
    final pending = st.pendingLink;
    if (!st.isAuthenticated) {
      if (pending != null) {
        return '/login?next=${Uri.encodeComponent(pending.routePath)}';
      }
      return '/login';
    }
    if (pending != null) {
      widget.cubit.consumePendingLink();
      return pending.routePath;
    }
    return '/';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _linkSub = widget.appLinks.uriLinkStream.listen(_handleIncomingUri);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      widget.cubit.handleAppBackgrounded();
    } else if (state == AppLifecycleState.resumed) {
      unawaited(widget.cubit.handleAppResumed());
    }
  }

  void _handleIncomingUri(Uri uri) {
    final parsed = PendingAppLink.parse(uri);
    if (parsed == null) {
      final ctx = _router.routerDelegate.navigatorKey.currentContext;
      if (ctx != null) {
        ScaffoldMessenger.of(ctx).showSnackBar(
          SnackBar(content: Text('Enlace no reconocido o inválido: $uri')),
        );
      }
      return;
    }
    if (!widget.deduplicator.shouldProcess(parsed)) return;

    if (!widget.cubit.state.isAuthenticated) {
      widget.cubit.setPendingLink(parsed);
      _router.go('/login?next=${Uri.encodeComponent(parsed.routePath)}');
      return;
    }

    final currentPath = _router.routerDelegate.currentConfiguration.uri.path;
    if (currentPath == parsed.routePath) return;

    while (_router.canPop()) {
      _router.pop();
    }
    _router.push(parsed.routePath);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _linkSub?.cancel();
    _routerRefresh.dispose();
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp.router(
      title: 'Mensajería WebSocket & Deep Links',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.indigo),
        useMaterial3: true,
      ),
      routerConfig: _router,
    );
  }
}

class LoginRegisterPage extends StatefulWidget {
  const LoginRegisterPage({super.key, this.nextRoute});
  final String? nextRoute;

  @override
  State<LoginRegisterPage> createState() => _LoginRegisterPageState();
}

class _LoginRegisterPageState extends State<LoginRegisterPage> {
  final _nameCtrl = TextEditingController();
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  late final TextEditingController _apiCtrl;
  bool _isRegisterMode = false;

  @override
  void initState() {
    super.initState();
    _apiCtrl = TextEditingController(
      text: context.read<ChatWorkspaceCubit>().state.apiBaseUrl,
    );
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _apiCtrl.dispose();
    super.dispose();
  }

  String? _localConfigError;

  Future<void> _submit() async {
    final cubit = context.read<ChatWorkspaceCubit>();
    final configError = validateRuntimeEndpoints(
      apiBaseUrl: _apiCtrl.text,
      deepLinkBaseUrl: cubit.state.deepLinkBaseUrl,
      isRelease: kReleaseMode,
    );
    if (configError != null) {
      setState(() => _localConfigError = configError);
      return;
    }
    if (_localConfigError != null) {
      setState(() => _localConfigError = null);
    }
    await cubit.updateServerConfig(
      apiBaseUrl: _apiCtrl.text,
      deepLinkBaseUrl: cubit.state.deepLinkBaseUrl,
    );
    final ok = _isRegisterMode
        ? await cubit.register(
            name: _nameCtrl.text,
            email: _emailCtrl.text,
            password: _passwordCtrl.text,
          )
        : await cubit.login(
            email: _emailCtrl.text,
            password: _passwordCtrl.text,
          );
    if (!ok || !mounted) return;
    if (GoRouterState.of(context).matchedLocation == '/login') {
      final pending = cubit.consumePendingLink();
      final next = _isSafeNextRoute(widget.nextRoute) ? widget.nextRoute : null;
      context.go(pending?.routePath ?? next ?? '/');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_isRegisterMode ? 'Crear cuenta' : 'Iniciar sesión'),
      ),
      body: BlocBuilder<ChatWorkspaceCubit, ChatWorkspaceState>(
        builder: (context, state) {
          final pendingRoute = widget.nextRoute ?? state.pendingLink?.routePath;
          final runtimeConfigWarning = validateRuntimeEndpoints(
            apiBaseUrl: _apiCtrl.text,
            deepLinkBaseUrl: state.deepLinkBaseUrl,
            isRelease: kReleaseMode,
          );
          final displayedConfigError =
              _localConfigError ?? runtimeConfigWarning;
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: ListView(
                padding: const EdgeInsets.all(24),
                children: [
                  const Icon(Icons.forum_outlined, size: 56),
                  const SizedBox(height: 12),
                  Text(
                    'Mensajería en tiempo real (FastAPI WS + Deep Links)',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (pendingRoute != null) ...[
                    const SizedBox(height: 12),
                    Card(
                      color: Theme.of(context).colorScheme.secondaryContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          'Destino Deep Link en espera: $pendingRoute\nInicia sesión para validar tus permisos y abrirlo automáticamente.',
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  if (_isRegisterMode) ...[
                    TextField(
                      controller: _nameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Nombre visible',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: _emailCtrl,
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(
                      labelText: 'Correo electrónico',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _passwordCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'Contraseña (mín. 6 caracteres)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _apiCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Servidor FastAPI REST/WS',
                      helperText: 'Emulador Android: http://10.0.2.2:8006 · Localhost: http://127.0.0.1:8006',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  if (state.errorMessage != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      state.errorMessage!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  if (displayedConfigError != null) ...[
                    const SizedBox(height: 12),
                    Card(
                      color: Theme.of(context).colorScheme.errorContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          displayedConfigError,
                          style: TextStyle(
                            color: Theme.of(context)
                                .colorScheme
                                .onErrorContainer,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton(
                    onPressed: state.busy ? null : _submit,
                    child: Text(
                      state.busy
                          ? 'Conectando...'
                          : (_isRegisterMode ? 'Registrarme' : 'Entrar'),
                    ),
                  ),
                  TextButton(
                    onPressed: state.busy
                        ? null
                        : () => setState(
                            () => _isRegisterMode = !_isRegisterMode,
                          ),
                    child: Text(
                      _isRegisterMode
                          ? '¿Ya tienes cuenta? Inicia sesión'
                          : '¿No tienes cuenta? Regístrate aquí',
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}

class ChatWorkspaceShell extends StatefulWidget {
  const ChatWorkspaceShell({super.key});

  @override
  State<ChatWorkspaceShell> createState() => _ChatWorkspaceShellState();
}

class _ChatWorkspaceShellState extends State<ChatWorkspaceShell> {
  int _tabIndex = 0;

  String _socketLabel(RealtimeSocketStatus status) {
    switch (status) {
      case RealtimeSocketStatus.connected:
        return 'WS Conectado';
      case RealtimeSocketStatus.connecting:
        return 'WS Conectando...';
      case RealtimeSocketStatus.reconnecting:
        return 'WS Reconectando...';
      case RealtimeSocketStatus.disconnected:
        return 'WS Desconectado';
    }
  }

  Color _socketColor(RealtimeSocketStatus status) {
    switch (status) {
      case RealtimeSocketStatus.connected:
        return Colors.green;
      case RealtimeSocketStatus.connecting:
      case RealtimeSocketStatus.reconnecting:
        return Colors.orange;
      case RealtimeSocketStatus.disconnected:
        return Colors.redAccent;
    }
  }

  Future<void> _openCreateGroupDialog(ChatWorkspaceState state) async {
    final nameCtrl = TextEditingController();
    final selected = <String>{};
    final peers = state.users
        .where((u) => u.id != state.currentUser?.id)
        .toList();

    final created = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          title: const Text('Nuevo grupo'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Nombre del grupo',
                  ),
                ),
                const SizedBox(height: 12),
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Selecciona integrantes:'),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: peers
                        .map(
                          (u) => CheckboxListTile(
                            dense: true,
                            value: selected.contains(u.id),
                            title: Text(u.name),
                            subtitle: Text(u.email),
                            onChanged: (checked) {
                              setModal(() {
                                if (checked == true) {
                                  selected.add(u.id);
                                } else {
                                  selected.remove(u.id);
                                }
                              });
                            },
                          ),
                        )
                        .toList(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogCtx, false),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogCtx, true),
              child: const Text('Crear grupo'),
            ),
          ],
        ),
      ),
    );

    final groupName = nameCtrl.text.trim();
    nameCtrl.dispose();
    if (created == true && groupName.isNotEmpty && mounted) {
      final cubit = context.read<ChatWorkspaceCubit>();
      try {
        final conv = await cubit.api.createGroup(
          name: groupName,
          participantIds: selected.toList(),
        );
        await cubit.refreshOverview();
        if (mounted) {
          context.push('/chat/${Uri.encodeComponent(conv.id)}');
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('Error al crear grupo: $e')));
        }
      }
    }
  }

  Future<void> _openByLinkOrIdDialog() async {
    final ctrl = TextEditingController();
    final input = await showDialog<String>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('Abrir Deep Link o ID'),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            labelText: 'URL (/chat/... o /invite/...) o ID',
            hintText: 'https://chat.ejemplo.local/chat/1234',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogCtx),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogCtx, ctrl.text),
            child: const Text('Abrir'),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (input == null || input.trim().isEmpty || !mounted) return;
    final parsed = PendingAppLink.parseRawInput(input);
    if (parsed == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Enlace inválido: usa formato /chat/<id> o /invite/<token>.',
          ),
        ),
      );
      return;
    }
    context.push(parsed.routePath);
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ChatWorkspaceCubit, ChatWorkspaceState>(
      builder: (context, state) {
        final cubit = context.read<ChatWorkspaceCubit>();
        return Scaffold(
          appBar: AppBar(
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(state.currentUser?.name ?? 'Mensajería'),
                Row(
                  children: [
                    Icon(
                      Icons.circle,
                      size: 9,
                      color: _socketColor(state.socketStatus),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      _socketLabel(state.socketStatus),
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                  ],
                ),
              ],
            ),
            actions: [
              IconButton(
                onPressed: _openByLinkOrIdDialog,
                icon: const Icon(Icons.add_link),
                tooltip: 'Probar Deep Link / ID',
              ),
              IconButton(
                onPressed: () {
                  cubit.refreshOverview();
                  if (state.socketStatus != RealtimeSocketStatus.connected) {
                    cubit.connectRealtime();
                  }
                },
                icon: const Icon(Icons.sync),
                tooltip: 'Actualizar y reconectar',
              ),
            ],
          ),
          body: switch (_tabIndex) {
            0 => _ConversationsTab(conversations: state.conversations),
            1 => _UsersDirectoryTab(users: state.users, me: state.currentUser),
            _ => _ProfileAndSettingsTab(state: state),
          },
          floatingActionButton: _tabIndex == 0
              ? FloatingActionButton.extended(
                  onPressed: () => _openCreateGroupDialog(state),
                  icon: const Icon(Icons.group_add),
                  label: const Text('Nuevo grupo'),
                )
              : null,
          bottomNavigationBar: NavigationBar(
            selectedIndex: _tabIndex,
            onDestinationSelected: (idx) => setState(() => _tabIndex = idx),
            destinations: const [
              NavigationDestination(
                icon: Icon(Icons.chat_bubble_outline),
                label: 'Chats',
              ),
              NavigationDestination(
                icon: Icon(Icons.people_outline),
                label: 'Usuarios',
              ),
              NavigationDestination(
                icon: Icon(Icons.person_outline),
                label: 'Perfil y enlaces',
              ),
            ],
          ),
        );
      },
    );
  }
}

class _ConversationsTab extends StatelessWidget {
  const _ConversationsTab({required this.conversations});
  final List<ChatConversation> conversations;

  @override
  Widget build(BuildContext context) {
    final myId = context.read<ChatWorkspaceCubit>().state.currentUser?.id ?? '';
    if (conversations.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Aún no tienes conversaciones activas.\nVe a la pestaña "Usuarios" para iniciar un chat 1:1 o pulsa "Nuevo grupo".',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: conversations.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        final conv = conversations[index];
        final peer = conv.peerFor(myId);
        final last = conv.lastMessage;
        final subtitle = last == null
            ? 'Sin mensajes todavía'
            : '${last.senderName}: ${last.content}';
        final timeStr = conv.lastMessageAtUtc.toLocal().toString().substring(
          11,
          16,
        );

        return Card(
          child: ListTile(
            leading: Stack(
              children: [
                CircleAvatar(
                  child: Icon(conv.isGroup ? Icons.groups : Icons.person),
                ),
                if (peer != null)
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: peer.online ? Colors.green : Colors.grey,
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white, width: 2),
                      ),
                    ),
                  ),
              ],
            ),
            title: Text(
              conv.name,
              style: TextStyle(
                fontWeight: conv.unreadCount > 0
                    ? FontWeight.bold
                    : FontWeight.normal,
              ),
            ),
            subtitle: Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(timeStr, style: Theme.of(context).textTheme.bodySmall),
                if (conv.unreadCount > 0) ...[
                  const SizedBox(height: 4),
                  Badge(label: Text('${conv.unreadCount}')),
                ],
              ],
            ),
            onTap: () async {
              await context.push('/chat/${Uri.encodeComponent(conv.id)}');
              if (context.mounted) {
                context.read<ChatWorkspaceCubit>().refreshOverview();
              }
            },
          ),
        );
      },
    );
  }
}

class _UsersDirectoryTab extends StatelessWidget {
  const _UsersDirectoryTab({required this.users, required this.me});
  final List<ChatUser> users;
  final ChatUser? me;

  @override
  Widget build(BuildContext context) {
    final others = users.where((u) => u.id != me?.id).toList();
    if (others.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'No hay otros usuarios registrados aún en el servidor.',
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: others.length,
      separatorBuilder: (_, _) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        final u = others[index];
        return Card(
          child: ListTile(
            leading: CircleAvatar(child: Text(u.name.characters.first)),
            title: Text(u.name),
            subtitle: Text(
              '${u.online ? "Conectado en línea" : "Desconectado"} · ${u.email}',
            ),
            trailing: FilledButton.tonalIcon(
              onPressed: () async {
                final cubit = context.read<ChatWorkspaceCubit>();
                try {
                  final conv = await cubit.api.createOrGetDirect(u.id);
                  await cubit.refreshOverview();
                  if (context.mounted) {
                    context.push('/chat/${Uri.encodeComponent(conv.id)}');
                  }
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context)
                        .showSnackBar(SnackBar(content: Text('Error: $e')));
                  }
                }
              },
              icon: const Icon(Icons.chat_outlined, size: 18),
              label: const Text('Chatear'),
            ),
          ),
        );
      },
    );
  }
}

class _ProfileAndSettingsTab extends StatefulWidget {
  const _ProfileAndSettingsTab({required this.state});
  final ChatWorkspaceState state;

  @override
  State<_ProfileAndSettingsTab> createState() => _ProfileAndSettingsTabState();
}

class _ProfileAndSettingsTabState extends State<_ProfileAndSettingsTab> {
  late final TextEditingController _apiCtrl = TextEditingController(
    text: widget.state.apiBaseUrl,
  );
  late final TextEditingController _deepCtrl = TextEditingController(
    text: widget.state.deepLinkBaseUrl,
  );

  @override
  void dispose() {
    _apiCtrl.dispose();
    _deepCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final user = widget.state.currentUser;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Card(
          child: ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person)),
            title: Text(user?.name ?? ''),
            subtitle: Text('${user?.email ?? ""}\nID: ${user?.id ?? ""}'),
            isThreeLine: true,
          ),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _apiCtrl,
          decoration: const InputDecoration(
            labelText: 'URL base del backend FastAPI',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _deepCtrl,
          decoration: const InputDecoration(
            labelText: 'Dominio HTTPS para Deep Links compartidos',
            helperText: 'Ej. https://chat.ejemplo.local',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.tonalIcon(
          onPressed: () async {
            await context.read<ChatWorkspaceCubit>().updateServerConfig(
              apiBaseUrl: _apiCtrl.text,
              deepLinkBaseUrl: _deepCtrl.text,
            );
            if (context.mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Configuración guardada.')),
              );
            }
          },
          icon: const Icon(Icons.save_outlined),
          label: const Text('Guardar configuración de servidor'),
        ),
        const SizedBox(height: 20),
        OutlinedButton.icon(
          onPressed: () async {
            await context.read<ChatWorkspaceCubit>().logout();
            if (context.mounted) {
              context.go('/login');
            }
          },
          icon: const Icon(Icons.logout),
          label: const Text('Cerrar sesión'),
        ),
      ],
    );
  }
}

class ChatRoomPage extends StatefulWidget {
  const ChatRoomPage({super.key, required this.conversationId});
  final String conversationId;

  @override
  State<ChatRoomPage> createState() => _ChatRoomPageState();
}

class _ChatRoomPageState extends State<ChatRoomPage> {
  final TextEditingController _inputCtrl = TextEditingController();
  final ImagePicker _picker = ImagePicker();
  ChatConversation? _conversation;
  bool _loading = true;
  bool _accessDenied = false;
  String? _loadError;
  Timer? _typingStopDebounce;

  @override
  void initState() {
    super.initState();
    _loadRoom();
  }

  Future<void> _loadRoom() async {
    setState(() {
      _loading = true;
      _accessDenied = false;
      _loadError = null;
    });
    try {
      final conv = await context
          .read<ChatWorkspaceCubit>()
          .loadAuthorizedConversation(widget.conversationId);
      if (mounted) {
        setState(() {
          _conversation = conv;
          _loading = false;
        });
      }
    } on ChatUnauthorizedException catch (e) {
      if (mounted) {
        setState(() {
          _accessDenied = true;
          _loadError = e.message;
          _loading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loadError = e.toString();
          _loading = false;
        });
      }
    }
  }

  @override
  void dispose() {
    _typingStopDebounce?.cancel();
    _inputCtrl.dispose();
    super.dispose();
  }

  void _onChangedText(String value) {
    final cubit = context.read<ChatWorkspaceCubit>();
    if (value.trim().isEmpty) {
      cubit.sendTyping(widget.conversationId, typing: false);
      return;
    }
    cubit.sendTyping(widget.conversationId, typing: true);
    _typingStopDebounce?.cancel();
    _typingStopDebounce = Timer(const Duration(seconds: 3), () {
      if (mounted) {
        cubit.sendTyping(widget.conversationId, typing: false);
      }
    });
  }

  Future<void> _sendText() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    _inputCtrl.clear();
    final cubit = context.read<ChatWorkspaceCubit>();
    cubit.sendTyping(widget.conversationId, typing: false);
    await cubit.sendTextMessage(widget.conversationId, text);
  }

  Future<void> _showAttachmentOptions() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Imagen de galería'),
              onTap: () => Navigator.pop(ctx, 'gallery'),
            ),
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Tomar fotografía'),
              onTap: () => Navigator.pop(ctx, 'camera'),
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined),
              title: const Text('Documento o archivo (PDF, TXT, ZIP, imagen)'),
              onTap: () => Navigator.pop(ctx, 'file'),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice == 'gallery') {
      await _pickImageFromSource(ImageSource.gallery);
    } else if (choice == 'camera') {
      await _pickImageFromSource(ImageSource.camera);
    } else if (choice == 'file') {
      await _pickDocumentFile();
    }
  }

  Future<void> _pickImageFromSource(ImageSource source) async {
    try {
      final picked = await _picker.pickImage(source: source, imageQuality: 80);
      if (picked == null || !mounted) return;
      await _confirmAndSendAttachment(File(picked.path));
    } on PlatformException catch (e) {
      _showAttachmentPermissionOrError(e);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo seleccionar la imagen: $e')),
        );
      }
    }
  }

  Future<void> _pickDocumentFile() async {
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: kAllowedAttachmentExtensions.toList(),
      );
      if (files.isEmpty || !mounted) return;
      final pickedPath = files.first.path;
      if (pickedPath == null || pickedPath.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No se pudo obtener la ruta local del archivo.'),
          ),
        );
        return;
      }
      await _confirmAndSendAttachment(File(pickedPath));
    } on PlatformException catch (e) {
      _showAttachmentPermissionOrError(e);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo seleccionar el archivo: $e')),
        );
      }
    }
  }

  void _showAttachmentPermissionOrError(PlatformException e) {
    if (!mounted) return;
    final code = e.code.toLowerCase();
    final msg = (code.contains('denied') || code.contains('permission'))
        ? 'Permiso denegado para acceder a cámara o archivos.'
        : 'No se pudo acceder al selector (${e.message ?? e.code}).';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _confirmAndSendAttachment(File file) async {
    if (!await file.exists()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('El archivo seleccionado no existe.')),
        );
      }
      return;
    }
    final sizeBytes = await file.length();
    final name = p.basename(file.path);
    final validation = validateAttachmentCandidate(
      fileName: name,
      sizeBytes: sizeBytes,
    );
    if (!validation.isValid) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(validation.errorMessage ?? 'Archivo inválido.'),
          ),
        );
      }
      return;
    }
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Enviar archivo'),
        content: Text(
          'Nombre: $name\n'
          'Tipo: ${validation.mimeType}\n'
          'Tamaño: ${formatReadableFileSize(sizeBytes)}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Enviar'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await context.read<ChatWorkspaceCubit>().sendAttachmentMessage(
        widget.conversationId,
        file,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo adjuntar archivo: $e')),
        );
      }
    }
  }

  Future<void> _openDocumentAttachment(ChatMessage msg) async {
    if (msg.attachmentUrl == null) return;
    try {
      final saved = await context
          .read<ChatWorkspaceCubit>()
          .downloadAndSaveAttachment(
            attachmentUrl: msg.attachmentUrl!,
            fileName: msg.attachmentName ?? 'adjunto',
          );
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(saved.path)],
          text: msg.attachmentName ?? 'Archivo adjunto',
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('No se pudo descargar el adjunto: $e')),
        );
      }
    }
  }

  Future<void> _shareConversationLink() async {
    final base = context.read<ChatWorkspaceCubit>().state.deepLinkBaseUrl;
    final httpsUrl = '$base/chat/${Uri.encodeComponent(widget.conversationId)}';
    final customUrl =
        'realtimechat://app/chat/${Uri.encodeComponent(widget.conversationId)}';
    await SharePlus.instance.share(
      ShareParams(
        text:
            'Abre esta conversación en la app (requiere permisos de participante):\n'
            '$httpsUrl\nEnlace directo local: $customUrl',
      ),
    );
  }

  Future<void> _showGroupManagementSheet(ChatConversation conv) async {
    final cubit = context.read<ChatWorkspaceCubit>();
    final myId = cubit.state.currentUser?.id ?? '';
    final isAdmin = conv.isAdmin(myId);
    final nonMembers = cubit.state.users
        .where((u) => !conv.participants.any((p) => p.id == u.id))
        .toList();
    var joinRequests = <Map<String, dynamic>>[];
    if (isAdmin) {
      try {
        joinRequests = await cubit.api.listJoinRequests(conv.id);
      } catch (_) {}
    }
    if (!mounted) return;
    var requiresApproval = false;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setSheetState) => Padding(
          padding: const EdgeInsets.all(20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Integrantes de ${conv.name}',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                ...conv.participants.map(
                  (p) => ListTile(
                    dense: true,
                    leading: Icon(
                      Icons.circle,
                      size: 10,
                      color: p.online ? Colors.green : Colors.grey,
                    ),
                    title: Text('${p.name} (${p.role})'),
                    subtitle: Text(p.email),
                  ),
                ),
                if (isAdmin && joinRequests.isNotEmpty) ...[
                  const Divider(),
                  const Text('Solicitudes pendientes (Admin):'),
                  ...joinRequests.map((req) {
                    final targetUid = req['usuario_id'] as String? ?? '';
                    final targetName =
                        req['usuario_nombre'] as String? ?? 'Usuario';
                    final targetEmail = req['usuario_correo'] as String? ?? '';
                    return ListTile(
                      dense: true,
                      title: Text(targetName),
                      subtitle: Text(targetEmail),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Aprobar',
                            icon: const Icon(
                              Icons.check_circle_outline,
                              color: Colors.green,
                            ),
                            onPressed: () async {
                              try {
                                final res = await cubit.api.approveJoinRequest(
                                  conversationId: conv.id,
                                  userId: targetUid,
                                );
                                await cubit.refreshOverview();
                                setSheetState(() {
                                  joinRequests = joinRequests
                                      .where(
                                        (r) => r['usuario_id'] != targetUid,
                                      )
                                      .toList();
                                });
                                final rawConv = res['conversation'];
                                if (mounted && rawConv is Map) {
                                  setState(
                                    () => _conversation =
                                        ChatConversation.fromJson(
                                          rawConv.map(
                                            (k, v) => MapEntry(k.toString(), v),
                                          ),
                                        ),
                                  );
                                }
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text('Error al aprobar: $e'),
                                    ),
                                  );
                                }
                              }
                            },
                          ),
                          IconButton(
                            tooltip: 'Rechazar',
                            icon: const Icon(
                              Icons.cancel_outlined,
                              color: Colors.redAccent,
                            ),
                            onPressed: () async {
                              try {
                                await cubit.api.rejectJoinRequest(
                                  conversationId: conv.id,
                                  userId: targetUid,
                                );
                                setSheetState(() {
                                  joinRequests = joinRequests
                                      .where(
                                        (r) => r['usuario_id'] != targetUid,
                                      )
                                      .toList();
                                });
                              } catch (e) {
                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text('Error al rechazar: $e'),
                                    ),
                                  );
                                }
                              }
                            },
                          ),
                        ],
                      ),
                    );
                  }),
                ],
                if (isAdmin && nonMembers.isNotEmpty) ...[
                  const Divider(),
                  const Text('Agregar participante (Admin):'),
                  ...nonMembers.map(
                    (u) => ListTile(
                      dense: true,
                      title: Text(u.name),
                      trailing: TextButton(
                        onPressed: () async {
                          Navigator.pop(sheetCtx);
                          try {
                            final updated = await cubit.api.addParticipant(
                              conversationId: conv.id,
                              userId: u.id,
                            );
                            if (mounted) {
                              setState(() => _conversation = updated);
                            }
                          } catch (e) {
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text('Error al agregar: $e')),
                              );
                            }
                          }
                        },
                        child: const Text('Agregar'),
                      ),
                    ),
                  ),
                ],
                if (isAdmin) ...[
                  const Divider(),
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Requiere aprobación de administrador'),
                    value: requiresApproval,
                    onChanged: (v) => setSheetState(() => requiresApproval = v),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      Navigator.pop(sheetCtx);
                      try {
                        final inv = await cubit.api.createGroupInvite(
                          conversationId: conv.id,
                          requiresApproval: requiresApproval,
                        );
                        final token = inv['token'] as String;
                        final url =
                            '${cubit.state.deepLinkBaseUrl}/invite/$token';
                        await Clipboard.setData(ClipboardData(text: url));
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('Invitación copiada: $url'),
                              action: SnackBarAction(
                                label: 'Compartir',
                                onPressed: () => SharePlus.instance.share(
                                  ShareParams(
                                    text:
                                        'Únete al grupo ${conv.name}:\n$url\nrealtimechat://app/invite/$token',
                                  ),
                                ),
                              ),
                            ),
                          );
                        }
                      } catch (e) {
                        if (mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('Error al generar invitación: $e'),
                            ),
                          );
                        }
                      }
                    },
                    icon: const Icon(Icons.person_add_alt_1),
                    label: const Text('Generar enlace de invitación de grupo'),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showMessageActions(ChatMessage message) async {
    final cubit = context.read<ChatWorkspaceCubit>();
    if (message.senderId != cubit.state.currentUser?.id || message.deleted) {
      return;
    }

    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Editar mensaje'),
              onTap: () => Navigator.pop(ctx, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.red),
              title: const Text('Eliminar mensaje'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );

    if (!mounted || action == null) return;
    if (action == 'delete') {
      cubit.deleteOwnMessage(message);
      return;
    }
    if (action == 'edit') {
      final editCtrl = TextEditingController(text: message.content);
      final updated = await showDialog<String>(
        context: context,
        builder: (dCtx) => AlertDialog(
          title: const Text('Editar mensaje'),
          content: TextField(controller: editCtrl, autofocus: true),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dCtx),
              child: const Text('Cancelar'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dCtx, editCtrl.text),
              child: const Text('Guardar'),
            ),
          ],
        ),
      );
      editCtrl.dispose();
      if (updated != null && updated.trim().isNotEmpty) {
        cubit.editOwnMessage(message, updated);
      }
    }
  }

  Widget _statusIcon(MessageStatus status) {
    switch (status) {
      case MessageStatus.sending:
        return const Icon(Icons.schedule, size: 14, color: Colors.grey);
      case MessageStatus.sent:
        return const Icon(Icons.check, size: 14, color: Colors.grey);
      case MessageStatus.delivered:
        return const Icon(Icons.done_all, size: 15, color: Colors.grey);
      case MessageStatus.read:
        return const Icon(Icons.done_all, size: 15, color: Colors.blue);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return Scaffold(
        appBar: AppBar(title: const Text('Verificando permisos...')),
        body: const Center(child: CircularProgressIndicator()),
      );
    }

    if (_accessDenied || _loadError != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Conversación')),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _accessDenied ? Icons.lock_outline : Icons.error_outline,
                  size: 56,
                  color: Colors.redAccent,
                ),
                const SizedBox(height: 12),
                Text(
                  _loadError ?? 'No fue posible abrir esta conversación.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () => context.go('/'),
                  child: const Text('Volver a mis conversaciones'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return BlocConsumer<ChatWorkspaceCubit, ChatWorkspaceState>(
      listenWhen: (prev, curr) {
        final prevLen =
            prev.messagesByConversation[widget.conversationId]?.length ?? 0;
        final currLen =
            curr.messagesByConversation[widget.conversationId]?.length ?? 0;
        return currLen > prevLen;
      },
      listener: (context, state) {
        context.read<ChatWorkspaceCubit>().markConversationRead(
          widget.conversationId,
        );
      },
      builder: (context, state) {
        final cubit = context.read<ChatWorkspaceCubit>();
        final conv =
            state.conversations
                .where((c) => c.id == widget.conversationId)
                .firstOrNull ??
            _conversation!;
        final messages =
            state.messagesByConversation[widget.conversationId] ?? const [];
        final typingMap =
            state.typingByConversation[widget.conversationId] ?? const {};
        final myId = state.currentUser?.id ?? '';
        final peer = conv.peerFor(myId);

        return Scaffold(
          appBar: AppBar(
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(conv.name),
                Text(
                  typingMap.isNotEmpty
                      ? '${typingMap.values.join(", ")} escribiendo...'
                      : conv.isGroup
                      ? '${conv.participants.length} integrantes'
                      : (peer?.online == true ? 'En línea' : 'Desconectado'),
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ],
            ),
            actions: [
              IconButton(
                onPressed: _shareConversationLink,
                icon: const Icon(Icons.share_outlined),
                tooltip: 'Compartir enlace Deep Link',
              ),
              if (conv.isGroup)
                IconButton(
                  onPressed: () => _showGroupManagementSheet(conv),
                  icon: const Icon(Icons.group_outlined),
                  tooltip: 'Administrar grupo e invitaciones',
                ),
            ],
          ),
          body: Column(
            children: [
              if (messages.length >= 50)
                TextButton.icon(
                  onPressed: () {
                    final oldest = messages.first.createdAtUtc
                        .toUtc()
                        .toIso8601String();
                    cubit.loadAuthorizedConversation(
                      widget.conversationId,
                      before: oldest,
                    );
                  },
                  icon: const Icon(Icons.history, size: 16),
                  label: const Text('Cargar mensajes anteriores'),
                ),
              Expanded(
                child: messages.isEmpty
                    ? const Center(
                        child: Text(
                          'Envía el primer mensaje en esta conversación.',
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.all(12),
                        itemCount: messages.length,
                        itemBuilder: (context, index) {
                          final msg = messages[index];
                          final isMine = msg.senderId == myId;
                          final timeLabel = msg.localTime.toString().substring(
                            11,
                            16,
                          );

                          return Align(
                            alignment: isMine
                                ? Alignment.centerRight
                                : Alignment.centerLeft,
                            child: GestureDetector(
                              onLongPress: isMine
                                  ? () => _showMessageActions(msg)
                                  : null,
                              child: Container(
                                constraints: const BoxConstraints(
                                  maxWidth: 310,
                                ),
                                margin: const EdgeInsets.symmetric(vertical: 4),
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: msg.deleted
                                      ? Colors.grey.shade200
                                      : isMine
                                      ? Theme.of(context)
                                            .colorScheme
                                            .primaryContainer
                                      : Theme.of(context)
                                            .colorScheme
                                            .surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (!isMine && conv.isGroup)
                                      Text(
                                        msg.senderName,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    if (!msg.deleted &&
                                        msg.attachmentUrl != null &&
                                        msg.messageType == 'imagen') ...[
                                      ClipRRect(
                                        borderRadius: BorderRadius.circular(8),
                                        child: _AuthenticatedAttachmentImage(
                                          attachmentUrl: msg.attachmentUrl!,
                                        ),
                                      ),
                                      const SizedBox(height: 6),
                                    ] else if (!msg.deleted &&
                                        msg.attachmentUrl != null) ...[
                                      InkWell(
                                        onTap: () =>
                                            _openDocumentAttachment(msg),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                              Icons.attach_file,
                                              size: 16,
                                            ),
                                            Flexible(
                                              child: Text(
                                                msg.attachmentName ?? 'Adjunto',
                                                style: const TextStyle(
                                                  decoration:
                                                      TextDecoration.underline,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                    ],
                                    Text(
                                      msg.content,
                                      style: TextStyle(
                                        fontStyle: msg.deleted
                                            ? FontStyle.italic
                                            : FontStyle.normal,
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Text(
                                          '$timeLabel${msg.isEdited ? " · editado" : ""}',
                                          style: const TextStyle(fontSize: 10),
                                        ),
                                        if (isMine) ...[
                                          const SizedBox(width: 4),
                                          _statusIcon(msg.status),
                                        ],
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Row(
                    children: [
                      IconButton(
                        onPressed: _showAttachmentOptions,
                        icon: const Icon(Icons.attach_file),
                        tooltip: 'Adjuntar imagen o archivo',
                      ),
                      Expanded(
                        child: TextField(
                          controller: _inputCtrl,
                          onChanged: _onChangedText,
                          onSubmitted: (_) => _sendText(),
                          decoration: const InputDecoration(
                            hintText: 'Escribe un mensaje...',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton.filled(
                        onPressed: _sendText,
                        icon: const Icon(Icons.send),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class InviteAcceptPage extends StatefulWidget {
  const InviteAcceptPage({super.key, required this.token});
  final String token;

  @override
  State<InviteAcceptPage> createState() => _InviteAcceptPageState();
}

class _InviteAcceptPageState extends State<InviteAcceptPage> {
  bool _processing = true;
  String _inviteStatus = '';
  String? _statusText;
  String? _joinedConversationId;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _processInvite();
  }

  Future<void> _processInvite() async {
    final cubit = context.read<ChatWorkspaceCubit>();
    try {
      final res = await cubit.api.acceptGroupInvite(widget.token);
      await cubit.refreshOverview();
      final status = res['status'] as String? ?? '';
      final convId = res['conversacion_id'] as String?;
      if (!mounted) return;
      setState(() {
        _processing = false;
        _inviteStatus = status;
        _joinedConversationId = convId;
        _statusText = switch (status) {
          'joined' => 'Te uniste exitosamente al grupo.',
          'already_member' => 'Ya eres integrante de este grupo.',
          'pending_approval' => 'Solicitud pendiente de aprobación por un administrador del grupo. Podrás entrar al chat cuando sea aprobada.',
          'rejected' => 'Tu solicitud para unirte a este grupo fue rechazada por un administrador.',
          _ => 'Invitación procesada ($status).',
        };
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _processing = false;
        _failed = true;
        _statusText = e.toString();
      });
    }
  }

  bool get _canOpenChat =>
      !_failed &&
      _joinedConversationId != null &&
      (_inviteStatus == 'joined' || _inviteStatus == 'already_member');

  @override
  Widget build(BuildContext context) {
    final (
      IconData statusIcon,
      Color statusColor,
    ) = _failed || _inviteStatus == 'rejected'
        ? (
            _inviteStatus == 'rejected' ? Icons.block : Icons.cancel_outlined,
            Colors.redAccent,
          )
        : _inviteStatus == 'pending_approval'
        ? (Icons.hourglass_top_rounded, Colors.orange)
        : (Icons.check_circle_outline, Colors.green);

    return Scaffold(
      appBar: AppBar(title: const Text('Invitación de grupo')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: _processing
              ? const CircularProgressIndicator()
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(statusIcon, size: 56, color: statusColor),
                    const SizedBox(height: 12),
                    Text(_statusText ?? '', textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    if (_canOpenChat)
                      FilledButton(
                        onPressed: () => context.go(
                          '/chat/${Uri.encodeComponent(_joinedConversationId!)}',
                        ),
                        child: const Text('Ir al chat del grupo'),
                      ),
                    TextButton(
                      onPressed: () => context.go('/'),
                      child: const Text('Volver al inicio'),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

class _AuthenticatedAttachmentImage extends StatefulWidget {
  const _AuthenticatedAttachmentImage({required this.attachmentUrl});

  final String attachmentUrl;

  @override
  State<_AuthenticatedAttachmentImage> createState() =>
      _AuthenticatedAttachmentImageState();
}

class _AuthenticatedAttachmentImageState
    extends State<_AuthenticatedAttachmentImage> {
  late Future<Uint8List> _bytesFuture;

  @override
  void initState() {
    super.initState();
    _bytesFuture = context.read<ChatWorkspaceCubit>().loadAuthenticatedImage(
      widget.attachmentUrl,
    );
  }

  @override
  void didUpdateWidget(covariant _AuthenticatedAttachmentImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.attachmentUrl != widget.attachmentUrl) {
      _bytesFuture = context.read<ChatWorkspaceCubit>().loadAuthenticatedImage(
        widget.attachmentUrl,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List>(
      future: _bytesFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const SizedBox(
            width: 150,
            height: 150,
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          );
        }
        final bytes = snapshot.data;
        if (bytes == null || bytes.isEmpty) {
          return const Icon(Icons.broken_image_outlined);
        }
        return Image.memory(
          bytes,
          height: 150,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => const Icon(Icons.broken_image_outlined),
        );
      },
    );
  }
}
