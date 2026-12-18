import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import '../api/client.dart';
import '../models/chat_models.dart';
import '../models/meeting.dart';
import '../services/auth_state.dart';
import '../services/chat_service.dart';
import '../services/call_session_manager.dart';
import '../widgets/waveform_bubble.dart';
import '../widgets/neural_mesh_background.dart';
import '../widgets/window_caption_controls.dart';

enum _MessageAction { reply, copy, forward, edit, delete }

typedef _ChatDraft = ({String text, ChatMessage? reply, ChatMessage? edit});
typedef _ChatSendAttempt = ({String text, int? replyId, String id});

List<String> _chatSearchTerms(String query) => query
    .trim()
    .toLowerCase()
    .replaceAll('ё', 'е')
    .split(RegExp(r'\s+'))
    .map((term) => term.startsWith('@') ? term.substring(1) : term)
    .where((term) => term.isNotEmpty)
    .toList();

bool _matchesChatSearch(List<String> terms, List<String> fields) {
  final searchable = fields.join(' ').toLowerCase().replaceAll('ё', 'е');
  return terms.every(searchable.contains);
}

String _chatContactName(ChatContact contact) =>
    contact.displayName.trim().isEmpty
        ? contact.username
        : contact.displayName.trim();

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key});

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> with WidgetsBindingObserver {
  static const double _wideChatBreakpoint = 720;
  final TextEditingController _textController = TextEditingController();
  final FocusNode _composerFocus = FocusNode();
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final ChatService _chatService = ChatService.instance;

  ChatItem? _selectedChat;
  TopicItem? _selectedTopic;
  bool _showScrollToBottom = false;
  bool _showEmojiBar = false;
  bool _isUploading = false;
  bool _openingMeeting = false;
  ApiClient? _meetingAccount;
  bool _loadingChatContacts = false;
  String? _openingContact;
  String _searchQuery = '';
  String _selectedCategory = 'all';
  final Map<String, _ChatDraft> _drafts = {};
  final Map<String, _ChatDraft> _draftsBeforeEdit = {};
  final Map<String, _ChatSendAttempt> _sendAttempts = {};
  final Set<String> _sendingDrafts = {};
  ChatMessage? _replyingTo;
  ChatMessage? _editingMessage;
  final Set<String> _downloadingPreviews = {};

  static const List<String> _quickEmojis = [
    '👍', '❤️', '🔥', '😂', '😊', '🎉', '🚀', '✅', '❌', '👋', '🤔', '🤝', '👏', '💯', '☕'
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final auth = context.read<AuthState>();
      if (auth.api != null) {
        _chatService.setCurrentUser(auth.username);
        _chatService.setForegroundState(true);
        _chatService.connectWebSocket(auth.api!);
        _loadChatContacts(auth.api!);
        unawaited(_loadMeetingAccess(auth.api!));
        _chatService.loadChats(auth.api!).then((_) {
          if (mounted && _selectedChat == null && _chatService.chats.isNotEmpty) {
            final isWide = MediaQuery.sizeOf(context).width >= _wideChatBreakpoint;
            if (isWide) {
              _selectChat(_chatService.chats.first);
            }
          }
        });
      }
    });
  }

  @override
  void dispose() {
    _chatService.setActiveChat(null);
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _textController.dispose();
    _composerFocus.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _chatService.setForegroundState(true);
      final auth = context.read<AuthState>();
      if (auth.api != null) {
        _chatService.setCurrentUser(auth.username);
        _chatService.connectWebSocket(auth.api!);
        if (_selectedChat != null) {
          _chatService.loadMessages(
            auth.api!,
            _selectedChat!.id,
            topicId: _selectedTopic?.id ?? 0,
          );
        }
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _chatService.setForegroundState(false);
    }
  }

  void _onScroll() {
    if (_scrollController.hasClients) {
      final offset = _scrollController.offset;
      if (offset > 250 && !_showScrollToBottom) {
        setState(() => _showScrollToBottom = true);
      } else if (offset <= 250 && _showScrollToBottom) {
        setState(() => _showScrollToBottom = false);
      }

      if (offset >= _scrollController.position.maxScrollExtent - 150) {
        final auth = context.read<AuthState>();
        if (auth.api != null && _selectedChat != null) {
          _chatService.loadMessages(
            auth.api!,
            _selectedChat!.id,
            topicId: _selectedTopic?.id ?? 0,
            loadMore: true,
          );
        }
      }
    }
  }

  void _scrollToBottom() {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    }
  }

  String? get _draftKey {
    final chatId = _selectedChat?.id;
    return chatId == null ? null : '$chatId:${_selectedTopic?.id ?? 0}';
  }

  _ChatDraft get _currentDraft =>
      (text: _textController.text, reply: _replyingTo, edit: _editingMessage);

  void _saveDraft() {
    final key = _draftKey;
    if (key == null) return;
    final draft = _currentDraft;
    if (draft.text.isEmpty && draft.reply == null && draft.edit == null) {
      _drafts.remove(key);
      return;
    }
    _drafts[key] = draft;
  }

  void _restoreDraftAfterEdit(String key) {
    final draft = _draftsBeforeEdit.remove(key);
    if (draft == null || (draft.text.isEmpty && draft.reply == null)) {
      _drafts.remove(key);
    } else {
      _drafts[key] = draft;
    }
    if (_draftKey != key) return;
    final text = draft?.text ?? '';
    _textController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    setState(() {
      _replyingTo = draft?.reply;
      _editingMessage = null;
    });
  }

  void _setComposer(ChatItem? chat, TopicItem? topic) {
    _saveDraft();
    final next = chat == null ? null : _drafts['${chat.id}:${topic?.id ?? 0}'];
    _textController.text = next?.text ?? '';

    setState(() {
      _selectedChat = chat;
      _selectedTopic = topic;
      _replyingTo = next?.reply;
      _editingMessage = next?.edit;
    });
  }

  void _selectChat(ChatItem chat) {
    _setComposer(chat, null);

    final auth = context.read<AuthState>();
    if (auth.api == null) return;

    _chatService.setActiveChat(chat.id, 0);
    _chatService.markLocalRead(chat.id);

    if (chat.isForum) {
      _chatService.loadTopics(auth.api!, chat.id).then((topics) {
        if (topics.isNotEmpty && mounted && _selectedChat?.id == chat.id &&
            _selectedTopic == null) {
          _selectTopic(topics.first);
        }
      });
    } else {
      _chatService.loadMessages(auth.api!, chat.id, topicId: 0);
    }
  }

  void _selectTopic(TopicItem topic) {
    if (_selectedChat == null) return;
    _setComposer(_selectedChat, topic);
    final auth = context.read<AuthState>();
    if (auth.api != null && _selectedChat != null) {
      _chatService.setActiveChat(_selectedChat!.id, topic.id);
      _chatService.loadMessages(auth.api!, _selectedChat!.id, topicId: topic.id);
    }
  }

  Future<void> _handleSend() async {
    final api = context.read<AuthState>().api;
    final chat = _selectedChat;
    final topicId = _selectedTopic?.id ?? 0;
    final draft = _currentDraft;
    final text = draft.text.trim();
    if (api == null || chat == null || text.isEmpty) return;

    final key = '${chat.id}:$topicId';
    if (!_sendingDrafts.add(key)) return;
    setState(() => _showEmojiBar = false);

    try {
      final edit = draft.edit;
      if (edit != null) {
        await _chatService.editMessage(
          api, chat.id, edit.id, topicId: topicId, body: text,
        );
      } else {
        final replyId = draft.reply?.id;
        final previous = _sendAttempts[key];
        final id = previous != null && previous.text == text && previous.replyId == replyId
            ? previous.id
            : 'cmsg_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(1 << 32)}';
        _sendAttempts[key] = (text: text, replyId: replyId, id: id);
        await _chatService.sendMessage(
          api, chat.id, topicId: topicId, body: text, replyToId: replyId, clientMsgId: id,
        );
        _sendAttempts.remove(key);
      }
      if (!mounted) return;
      if (edit != null) {
        final sameDraft = _draftKey == key
            ? _currentDraft == draft
            : _drafts[key] == draft;
        if (sameDraft) _restoreDraftAfterEdit(key);
        return;
      }
      if (_drafts[key] == draft) _drafts.remove(key);
      if (_draftKey != key) return;
      if (_currentDraft == draft) {
        _textController.clear();
        setState(() {
          _replyingTo = null;
          _editingMessage = null;
        });
      }
      _scrollToBottom();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(draft.edit == null
              ? 'Ошибка отправки сообщения'
              : 'Не удалось изменить сообщение')),
        );
      }
    } finally {
      _sendingDrafts.remove(key);
      if (mounted) setState(() {});
    }
  }

  Future<void> _loadChatContacts(ApiClient api) async {
    if (_loadingChatContacts) return;
    setState(() => _loadingChatContacts = true);
    try {
      await _chatService.loadContacts(api);
    } finally {
      if (mounted) setState(() => _loadingChatContacts = false);
    }
  }

  Future<ChatItem> _getContactChat(ApiClient api, ChatContact contact) async {
    final username = contact.username.toLowerCase();
    final contactId = contact.id.toLowerCase();
    for (final chat in _chatService.chats) {
      if (chat.kind != 'direct') continue;
      final peer = chat.peerUserId.toLowerCase();
      if (peer.isNotEmpty && (peer == username || peer == contactId)) {
        return chat;
      }
    }
    return _chatService.createDirectChat(
      api,
      contact.username,
      targetName: _chatContactName(contact),
    );
  }

  Future<void> _openSearchContact(ChatContact contact) async {
    final api = context.read<AuthState>().api;
    if (api == null || _openingContact != null || _chatService.isLoadingChats) {
      return;
    }
    final query = _searchQuery;
    final selectedChat = _selectedChat;
    setState(() => _openingContact = contact.username);
    try {
      final chat = await _getContactChat(api, contact);
      if (!mounted || _searchQuery != query || _selectedChat != selectedChat) {
        return;
      }
      _selectChat(chat);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Не удалось открыть диалог. Попробуйте ещё раз.')),
      );
    } finally {
      if (mounted) setState(() => _openingContact = null);
    }
  }

  Future<void> _showNewChatDialog(BuildContext context) async {
    final api = context.read<AuthState>().api;
    if (api == null) return;
    if (_chatService.contacts.isEmpty) unawaited(_loadChatContacts(api));

    final wide = MediaQuery.sizeOf(context).width >= _wideChatBreakpoint;
    final form = _NewChatSheet(
      api: api,
      openContact: (contact) => _getContactChat(api, contact),
      autofocusSearch: wide,
    );
    final chat = wide
        ? await showDialog<ChatItem>(
            context: context,
            builder: (_) => Dialog(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: form,
              ),
            ),
          )
        : await showModalBottomSheet<ChatItem>(
            context: context,
            isScrollControlled: true,
            useSafeArea: true,
            builder: (_) => form,
          );
    if (mounted && chat != null) _selectChat(chat);
  }

  void _showCreateTopicDialog(BuildContext context) {
    final auth = context.read<AuthState>();
    if (auth.api == null || _selectedChat == null) return;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _CreateTopicSheet(
        api: auth.api!,
        chatId: _selectedChat!.id,
        onTopicCreated: (topic) {
          Navigator.of(ctx).pop();
          _selectTopic(topic);
        },
      ),
    );
  }

  bool _canManageTopics(AuthState auth) {
    if (_selectedChat == null) return false;
    final myRole = _selectedChat!.myRole.toLowerCase();
    if (myRole == 'admin' || myRole == 'moderator') return true;
    if (auth.isAdmin) return true;
    final userRole = (auth.currentUser?['role']?.toString() ?? '').toLowerCase();
    return userRole == 'admin' || userRole == 'superadmin' || userRole == 'chat_admin' || userRole == 'moderator' || userRole == 'operator';
  }

  void _showEditTopicDialog(BuildContext context, TopicItem topic) {
    final auth = context.read<AuthState>();
    if (auth.api == null || _selectedChat == null) return;
    final isManager = _canManageTopics(auth);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _EditTopicSheet(
        api: auth.api!,
        chatId: _selectedChat!.id,
        topic: topic,
        isManager: isManager,
        onTopicUpdated: (updated) {
          Navigator.of(ctx).pop();
          if (_selectedTopic?.id == updated.id) {
            setState(() => _selectedTopic = updated);
          }
        },
        onTopicDeleted: () {
          Navigator.of(ctx).pop();
          if (_selectedTopic?.id == topic.id) {
            final remaining = _chatService.getTopics(_selectedChat!.id);
            if (remaining.isNotEmpty) {
              _selectTopic(remaining.first);
            } else {
              _setComposer(_selectedChat, null);
            }
          }
        },
      ),
    );
  }

  void _showMembersDialog(BuildContext context) {
    final auth = context.read<AuthState>();
    if (auth.api == null || _selectedChat == null) return;

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _ChatMembersSheet(
        api: auth.api!,
        chat: _selectedChat!,
      ),
    );
  }

  Widget _buildChatSubtitle(ThemeData theme, ChatItem chat,
      {bool editTopic = false}) {
    final typingUser = _chatService.getTypingUser(chat.id, _selectedTopic?.id ?? 0);
    if (typingUser != null && typingUser.isNotEmpty) {
      final typingText = chat.kind == 'direct'
          ? '✏️ печатает...'
          : '✏️ $typingUser печатает...';
      return Text(
        typingText,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      );
    }

    final topic = _selectedTopic;
    if (chat.isForum && topic != null) {
      final label = Text(
        '${topic.iconEmoji} ${topic.title}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w500,
        ),
      );
      if (!editTopic || !_canManageTopics(context.read<AuthState>())) {
        return label;
      }
      return Tooltip(
        message: 'Управление текущей темой',
        child: InkWell(
          onTap: () => _showEditTopicDialog(context, topic),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(child: label),
              const SizedBox(width: 4),
              Icon(Icons.settings_outlined,
                  size: 12, color: theme.colorScheme.primary),
            ],
          ),
        ),
      );
    }

    if (chat.kind == 'direct') {
      final peer = chat.peerUserId.isNotEmpty ? chat.peerUserId : chat.title;
      final p = _chatService.getPresence(peer);
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: p.statusColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              p.fullStatusDisplay,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                color: p.isOnline || p.status == 'vacation'
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      );
    }

    return Text(
      chat.description.isNotEmpty ? chat.description : 'Групповой чат',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant),
    );
  }

  Widget _buildMyStatusAction(ThemeData theme) {
    final auth = context.watch<AuthState>();
    final myPresence = _chatService.getPresence(auth.username);

    return IconButton(
      tooltip: 'Мой статус · ${myPresence.fullStatusDisplay}',
      onPressed: () => _showPresenceStatusDialog(context),
      icon: Stack(
        children: [
          const Icon(Icons.account_circle_outlined, size: 22),
          Positioned(
            right: 0,
            bottom: 0,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: myPresence.statusColor,
                shape: BoxShape.circle,
                border: Border.all(color: theme.colorScheme.surface),
              ),
              child: const SizedBox.square(dimension: 9),
            ),
          ),
        ],
      ),
    );
  }

  void _showPresenceStatusDialog(BuildContext context) {
    final auth = context.read<AuthState>();
    if (auth.api == null) return;
    final currentUsername = auth.username;
    final myPresence = _chatService.getPresence(currentUsername);

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _PresenceStatusSheet(
        api: auth.api!,
        initialStatus: myPresence.status,
        initialStatusText: myPresence.statusText,
        onStatusChanged: (status, statusText) async {
          Navigator.of(ctx).pop();
          await _chatService.setMyStatus(auth.api!, status, statusText: statusText);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final isWide = width >= _wideChatBreakpoint;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: NeuralMeshBackground(
        child: AnimatedBuilder(
          animation: _chatService,
          builder: (context, _) {
            if (isWide) {
              return _buildWideLayout(theme, width);
            }
            return _buildMobileLayout(theme);
          },
        ),
      ),
    );
  }

  Widget _buildWideLayout(ThemeData theme, double width) {
    final showTopicsSidebar = _showTopicsSidebar(width);

    return Row(
      children: [
        SizedBox(
          key: const ValueKey('chat-dialog-sidebar'),
          width: _chatSidebarWidth(width),
          child: _buildChatList(theme),
        ),
        VerticalDivider(width: 1, color: theme.colorScheme.outlineVariant),
        if (showTopicsSidebar) ...[
          SizedBox(
            width: 210,
            child: _buildTopicsList(theme),
          ),
          VerticalDivider(width: 1, color: theme.colorScheme.outlineVariant),
        ],
        Expanded(
          child: _selectedChat != null
              ? _buildChatArea(theme)
              : _buildEmptyState(theme),
        ),
      ],
    );
  }

  double _chatSidebarWidth(double width) => (width * 0.30).clamp(286.0, 440.0);

  bool _showTopicsSidebar(double width) =>
      _selectedChat?.isForum == true && width - _chatSidebarWidth(width) >= 700;

  Widget _buildMobileLayout(ThemeData theme) {
    if (_selectedChat == null) {
      return _buildChatList(theme);
    }
    final displayTitle = _resolveChatTitle(_selectedChat!);
    final initials = _getInitials(displayTitle);
    final compactDesktopHeader = WindowCaptionControls.isSupported &&
        MediaQuery.sizeOf(context).width < 400;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _chatService.setActiveChat(null);
        _setComposer(null, null);
      },
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: const Color(0xEB0B0F19).withValues(alpha: 0.85),
          elevation: 0,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () {
              _chatService.setActiveChat(null);
              _setComposer(null, null);
            },
          ),
          titleSpacing: 0,
          title: Row(
            children: [
              CircleAvatar(
                radius: 17,
                backgroundColor: _selectedChat?.isForum == true
                    ? const Color(0xFF0284C7).withValues(alpha: 0.25)
                    : theme.colorScheme.primaryContainer,
                foregroundColor: _selectedChat?.isForum == true
                    ? const Color(0xFF38BDF8)
                    : theme.colorScheme.onPrimaryContainer,
                child: Text(
                  _selectedChat?.isForum == true ? '🏛️' : initials,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                    ),
                    if (_selectedChat != null)
                      _buildChatSubtitle(theme, _selectedChat!),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            if (_selectedCallChat != null && !compactDesktopHeader) ...[
              IconButton(
                icon: const Icon(Icons.phone_outlined),
                tooltip: 'Аудиозвонок',
                onPressed: () => _startCall(isVideo: false),
              ),
              IconButton(
                icon: const Icon(Icons.videocam_outlined),
                tooltip: 'Видеозвонок',
                onPressed: () => _startCall(isVideo: true),
              ),
            ],
            _buildChatActionsMenu(callsInMenu: compactDesktopHeader),
            if (WindowCaptionControls.isSupported)
              const WindowCaptionControls(),
          ],
        ),
        body: _buildChatArea(theme),
      ),
    );
  }

  Future<void> _loadMeetingAccess(ApiClient api) async {
    var enabled = false;
    try {
      enabled = await api.meetingsEnabled();
    } catch (_) {
      // Older Core builds may not advertise conferences.
    }
    if (mounted && context.read<AuthState>().api == api) {
      setState(() => _meetingAccount = enabled ? api : null);
    }
  }

  bool get _canCreateMeeting =>
      _meetingAccount != null && context.read<AuthState>().api == _meetingAccount;

  Future<void> _openMeeting({Uri? link}) async {
    final api = context.read<AuthState>().api;
    if (api == null || _openingMeeting || (link == null && !_canCreateMeeting)) return;
    setState(() => _openingMeeting = true);
    try {
      final MeetingLaunch launch;
      if (link == null) {
        var title = _selectedChat?.title.trim() ?? '';
        if (title.isEmpty) title = 'Видеовстреча';
        final topic = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Видеовстреча'),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextFormField(
                  initialValue: title,
                  decoration: const InputDecoration(labelText: 'Тема встречи'),
                  maxLength: 100,
                  autofocus: true,
                  onChanged: (value) => title = value,
                ),
                const Text('До 30 участников. Встреча откроется в браузере. '
                    'Ссылку для гостей можно скопировать после входа.'),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
              FilledButton(
                onPressed: () {
                  if (title.trim().isNotEmpty) Navigator.pop(ctx, title.trim());
                },
                child: const Text('Создать'),
              ),
            ],
          ),
        );
        if (topic == null || !mounted || context.read<AuthState>().api != api) return;
        launch = await api.createMeeting(topic, generateUuidV4());
      } else {
        launch = await api.joinMeeting(link);
      }
      if (!mounted || context.read<AuthState>().api != api) return;
      if (!await launchUrl(launch.browserUri, mode: LaunchMode.externalApplication)) {
        throw const FormatException('Browser unavailable');
      }
    } catch (error) {
      if (!mounted) return;
      final message = switch (error) {
        ApiException(statusCode: 401) => 'Войдите в Ligament заново',
        ApiException(statusCode: 403) => 'Доступ к видеовстречам ограничен',
        ApiException(statusCode: 404 || 410) => 'Встреча недоступна или ссылка истекла',
        ApiException(statusCode: 429) => 'Повторите попытку через несколько секунд',
        _ => 'Не удалось открыть видеовстречу. Проверьте подключение и браузер.',
      };
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) setState(() => _openingMeeting = false);
    }
  }

  Widget _buildChatActionsMenu({bool callsInMenu = false}) {
    return PopupMenuButton<VoidCallback>(
      tooltip: 'Действия с чатом',
      onSelected: (action) => action(),
      itemBuilder: (_) => [
        if (_selectedCallChat != null && callsInMenu) ...[
          PopupMenuItem(
            value: () => _startCall(isVideo: false),
            child: const Text('Аудиозвонок'),
          ),
          PopupMenuItem(
            value: () => _startCall(isVideo: true),
            child: const Text('Видеозвонок'),
          ),
        ],
        if (_canCreateMeeting)
          PopupMenuItem(
            value: () => _openMeeting(),
            enabled: !_openingMeeting,
            child: const Text('Создать видеовстречу'),
          ),
        PopupMenuItem(
          value: _showMediaSettingsDialog,
          child: const Text('Настройки камеры/микрофона'),
        ),
        PopupMenuItem(
          value: _showChatSettingsDialog,
          child: const Text('Настройки чата'),
        ),
        if (_selectedChat?.kind != 'direct')
          PopupMenuItem(
            value: () => _showMembersDialog(context),
            child: const Text('Участники и права'),
          ),
        if (_selectedChat?.isForum == true)
          PopupMenuItem(
            value: _showTopicsBottomSheet,
            child: const Text('Темы форума'),
          ),
        PopupMenuItem(
          value: _confirmDeleteChat,
          child: const Text('Удалить диалог'),
        ),
      ],
    );
  }

  Widget _buildCategoryChip(String category, String label, int count) {
    final isSelected = _selectedCategory == category;
    final theme = Theme.of(context);

    return FilterChip(
      selected: isSelected,
      label: Text('$label ($count)'),
      labelStyle: TextStyle(
        fontSize: 12,
        fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
        color: isSelected
            ? theme.colorScheme.onPrimaryContainer
            : theme.colorScheme.onSurfaceVariant,
      ),
      backgroundColor: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
      selectedColor: theme.colorScheme.primaryContainer,
      showCheckmark: false,
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      visualDensity: VisualDensity.compact,
      onSelected: (_) => setState(() => _selectedCategory = category),
    );
  }

  Widget _buildChatList(ThemeData theme) {
    final chats = _chatService.chats;
    final contacts = _chatService.contacts;
    final currentUsername = context.read<AuthState>().username.toLowerCase();
    final contactsByPeer = <String, ChatContact>{
      for (final contact in contacts) ...{
        if (contact.id.isNotEmpty) contact.id.toLowerCase(): contact,
        if (contact.username.isNotEmpty)
          contact.username.toLowerCase(): contact,
      },
    };
    final terms = _chatSearchTerms(_searchQuery);
    final searching = terms.isNotEmpty;
    final filteredChats = searching
        ? chats.where((chat) {
            final contact = chat.kind == 'direct'
                ? contactsByPeer[_displayPeerKey(chat)]
                : null;
            return _matchesChatSearch(terms, [
              chat.title,
              chat.description,
              chat.peerUserId,
              if (contact != null) ...[contact.username, contact.displayName],
            ]);
          }).toList()
        : ChatService.filterChatList(chats, category: _selectedCategory);
    final existingPeers = {
      for (final chat in chats)
        if (chat.kind == 'direct') chat.peerUserId.toLowerCase(),
    };
    final matchedContacts = searching
        ? contacts.where((contact) {
            final username = contact.username.toLowerCase();
            final contactId = contact.id.toLowerCase();
            return username.isNotEmpty &&
                username != currentUsername &&
                !existingPeers.contains(username) &&
                (contactId.isEmpty || !existingPeers.contains(contactId)) &&
                _matchesChatSearch(terms,
                    [contact.username, contact.displayName, contact.title]);
          }).toList()
        : const <ChatContact>[];
    final loading =
        _chatService.isLoadingChats || (searching && _loadingChatContacts);

    void clearSearch() {
      if (_searchQuery.isEmpty) return;
      _searchController.clear();
      setState(() => _searchQuery = '');
    }

    return Scaffold(
      backgroundColor: theme.colorScheme.surface.withValues(alpha: 0.88),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leadingWidth: 44,
        titleSpacing: 12,
        leading: Navigator.of(context).canPop()
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Назад',
                onPressed: () => Navigator.of(context).maybePop(),
              )
            : null,
        title: const Text(
          'Диалоги',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.edit_outlined, size: 20),
            tooltip: 'Новый чат',
            onPressed: _openingContact == null
                ? () => _showNewChatDialog(context)
                : null,
          ),
          _buildMyStatusAction(theme),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 20),
            tooltip: 'Действия со списком диалогов',
            onSelected: (val) {
              if (val == 'meeting') {
                _openMeeting();
              } else if (val == 'settings') {
                _showChatSettingsDialog();
              } else if (val == 'refresh') {
                final api = context.read<AuthState>().api;
                if (api == null) return;
                _chatService.loadChats(api);
                _loadChatContacts(api);
                unawaited(_loadMeetingAccess(api));
              }
            },
            itemBuilder: (ctx) => [
              if (_canCreateMeeting)
                const PopupMenuItem(
                  value: 'meeting',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.groups_outlined, size: 18),
                    title: Text('Создать видеовстречу'),
                  ),
                ),
              const PopupMenuItem(
                value: 'refresh',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.refresh, size: 18),
                  title: Text('Обновить'),
                ),
              ),
              const PopupMenuItem(
                value: 'settings',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.tune_outlined, size: 18),
                  title: Text('Настройки'),
                ),
              ),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): clearSearch,
              },
              child: TextField(
                key: const ValueKey('chat-dialog-search'),
                controller: _searchController,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Диалоги и сотрудники',
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: _searchQuery.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.clear, size: 18),
                          tooltip: 'Очистить поиск',
                          onPressed: clearSearch,
                        )
                      : null,
                  isDense: true,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  filled: true,
                  fillColor: theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.65),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
                onChanged: (val) => setState(() => _searchQuery = val),
                onSubmitted: (_) {
                  if (!searching ||
                      filteredChats.length + matchedContacts.length != 1) {
                    return;
                  }
                  if (filteredChats.isNotEmpty) {
                    _selectChat(filteredChats.single);
                  } else {
                    _openSearchContact(matchedContacts.single);
                  }
                },
              ),
            ),
          ),
          if (!searching)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Wrap(
                  spacing: 6,
                  children: [
                    _buildCategoryChip('all', 'Все', chats.length),
                    _buildCategoryChip('direct', 'Личные',
                        chats.where((c) => c.kind == 'direct').length),
                    _buildCategoryChip('forum', 'Форумы',
                        chats.where((c) => c.isForum).length),
                    _buildCategoryChip('unread', 'Непрочитанные',
                        chats.where((c) => c.unreadCount > 0).length),
                  ],
                ),
              ),
            ),
          if (loading) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: filteredChats.isEmpty && matchedContacts.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        loading
                            ? 'Загрузка…'
                            : searching
                                ? 'Диалоги и сотрудники не найдены'
                                : 'Нет диалогов в этой категории',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ),
                  )
                : CustomScrollView(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    slivers: [
                      if (searching && filteredChats.isNotEmpty)
                        const SliverToBoxAdapter(
                          child: _ChatSearchSection(title: 'Диалоги'),
                        ),
                      SliverList.separated(
                        itemCount: filteredChats.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (context, index) {
                          final chat = filteredChats[index];
                          final contact = chat.kind == 'direct'
                              ? contactsByPeer[_displayPeerKey(chat)]
                              : null;
                          return _buildChatRow(theme, chat, contact);
                        },
                      ),
                      if (matchedContacts.isNotEmpty) ...[
                        const SliverToBoxAdapter(
                          child: _ChatSearchSection(title: 'Сотрудники'),
                        ),
                        SliverList.separated(
                          itemCount: matchedContacts.length,
                          separatorBuilder: (_, __) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final contact = matchedContacts[index];
                            return _ChatContactTile(
                              key: ValueKey(
                                  'chat-search-contact-${contact.username}'),
                              contact: contact,
                              opening: _openingContact == contact.username,
                              onTap: _openingContact == null &&
                                      !_chatService.isLoadingChats
                                  ? () => _openSearchContact(contact)
                                  : null,
                            );
                          },
                        ),
                      ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildChatRow(ThemeData theme, ChatItem chat, ChatContact? contact) {
    final displayTitle = _chatTitle(chat, contact);
    final isDirect = chat.kind == 'direct';
    final presence =
        isDirect ? _chatService.getPresence(chat.peerUserId) : null;
    final subtitle =
        contact != null ? '@${contact.username}' : chat.description;

    return ListTile(
      key: ValueKey('chat-dialog-${chat.id}'),
      selected: _selectedChat?.id == chat.id,
      selectedTileColor:
          theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
      contentPadding: const EdgeInsetsDirectional.only(start: 12, end: 6),
      horizontalTitleGap: 10,
      minVerticalPadding: 8,
      leading: Stack(
        clipBehavior: Clip.none,
        children: [
          CircleAvatar(
            backgroundColor: chat.isForum
                ? theme.colorScheme.tertiaryContainer
                : isDirect
                    ? theme.colorScheme.primaryContainer
                    : theme.colorScheme.secondaryContainer,
            foregroundColor: chat.isForum
                ? theme.colorScheme.onTertiaryContainer
                : isDirect
                    ? theme.colorScheme.onPrimaryContainer
                    : theme.colorScheme.onSecondaryContainer,
            child: Text(chat.isForum ? '🏛️' : _getInitials(displayTitle)),
          ),
          if (presence != null)
            Positioned(
              right: 0,
              bottom: 0,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: presence.statusColor,
                  shape: BoxShape.circle,
                  border:
                      Border.all(color: theme.colorScheme.surface, width: 1.5),
                ),
                child: const SizedBox.square(dimension: 10),
              ),
            ),
        ],
      ),
      title: Tooltip(
        message: displayTitle,
        excludeFromSemantics: true,
        child: Text(
          displayTitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
        ),
      ),
      subtitle: subtitle.isEmpty
          ? null
          : Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (chat.unreadCount > 0)
            Semantics(
              label: 'Непрочитанных сообщений: ${chat.unreadCount}',
              excludeSemantics: true,
              child: Badge.count(count: chat.unreadCount),
            ),
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert, size: 18),
            tooltip: 'Действия с диалогом «$displayTitle»',
            onSelected: (_) => _confirmDeleteChat(chat),
            itemBuilder: (ctx) => [
              PopupMenuItem(
                value: 'delete',
                child: Text(
                  'Удалить диалог',
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
      onTap: () => _selectChat(chat),
      onLongPress: () => _confirmDeleteChat(chat),
    );
  }

  Widget _buildTopicsList(ThemeData theme) {
    if (_selectedChat == null) return const SizedBox.shrink();
    final topics = _chatService.getTopics(_selectedChat!.id);

    return Scaffold(
      backgroundColor: const Color(0xEB0B0F19).withValues(alpha: 0.75),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('Темы форума', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold)),
        actions: [
          IconButton(
            icon: const Icon(Icons.add_rounded),
            tooltip: 'Создать тему',
            onPressed: () => _showCreateTopicDialog(context),
          ),
        ],
      ),
      body: ListView.builder(
        itemCount: topics.length,
        itemBuilder: (context, index) {
          final topic = topics[index];
          final isSelected = _selectedTopic?.id == topic.id;
          final auth = context.read<AuthState>();
          final canManage = _canManageTopics(auth);

          String prefix = '';
          if (topic.isPinned) prefix += '📌 ';
          if (topic.isClosed) prefix += '🔒 ';

          return ListTile(
            dense: true,
            selected: isSelected,
            selectedTileColor: const Color(0xFF0284C7).withValues(alpha: 0.25),
            leading: Text(topic.iconEmoji, style: const TextStyle(fontSize: 16)),
            title: Text(
              '$prefix${topic.title}',
              style: TextStyle(
                fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                fontSize: 13,
                color: isSelected ? const Color(0xFF38BDF8) : null,
              ),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (topic.unreadCount > 0)
                  Badge(
                    label: Text('${topic.unreadCount}'),
                    backgroundColor: const Color(0xFF0284C7),
                  ),
                if (canManage)
                  IconButton(
                    icon: const Icon(Icons.more_vert, size: 16),
                    tooltip: 'Управление темой',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () => _showEditTopicDialog(context, topic),
                  ),
              ],
            ),
            onTap: () => _selectTopic(topic),
          );
        },
      ),
    );
  }

  void _showTopicsBottomSheet() {
    if (_selectedChat == null) return;
    final topics = _chatService.getTopics(_selectedChat!.id);

    showModalBottomSheet<void>(
      context: context,
      builder: (context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text('Выберите тему форума', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.pop(context);
                        _showCreateTopicDialog(context);
                      },
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: const Text('Создать'),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: topics.length,
                  itemBuilder: (context, index) {
                    final t = topics[index];
                    final auth = context.read<AuthState>();
                    final canManage = _canManageTopics(auth);
                    String prefix = '';
                    if (t.isPinned) prefix += '📌 ';
                    if (t.isClosed) prefix += '🔒 ';
                    return ListTile(
                      leading: Text(t.iconEmoji),
                      title: Text('$prefix${t.title}'),
                      trailing: canManage
                          ? IconButton(
                              icon: const Icon(Icons.settings_outlined, size: 18),
                              tooltip: 'Управление темой',
                              onPressed: () {
                                Navigator.pop(context);
                                _showEditTopicDialog(context, t);
                              },
                            )
                          : null,
                      onTap: () {
                        Navigator.pop(context);
                        _selectTopic(t);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHorizontalTopicsBar(ThemeData theme) {
    if (_selectedChat == null || !_selectedChat!.isForum) return const SizedBox.shrink();
    final topics = _chatService.getTopics(_selectedChat!.id);

    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xEB0B0F19).withValues(alpha: 0.65),
        border: Border(
          bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08)),
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.forum_outlined, size: 16, color: Color(0xFF38BDF8)),
          const SizedBox(width: 8),
          const Text(
            'Темы:',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.bold,
              color: Color(0xFF94A3B8),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: topics.length + 1,
              separatorBuilder: (_, __) => const SizedBox(width: 6),
              itemBuilder: (context, index) {
                if (index == topics.length) {
                  return ActionChip(
                    avatar: const Icon(Icons.add, size: 14, color: Color(0xFF38BDF8)),
                    label: const Text('Тема', style: TextStyle(fontSize: 12, color: Color(0xFF38BDF8))),
                    backgroundColor: const Color(0xFF0284C7).withValues(alpha: 0.15),
                    side: BorderSide(color: const Color(0xFF0284C7).withValues(alpha: 0.4)),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _showCreateTopicDialog(context),
                  );
                }
                final topic = topics[index];
                final isSelected = _selectedTopic?.id == topic.id;
                final auth = context.read<AuthState>();
                final canManage = _canManageTopics(auth);
                String prefix = '';
                if (topic.isPinned) prefix += '📌 ';
                if (topic.isClosed) prefix += '🔒 ';
                return GestureDetector(
                  onSecondaryTap: canManage ? () => _showEditTopicDialog(context, topic) : null,
                  onLongPress: canManage ? () => _showEditTopicDialog(context, topic) : null,
                  child: ChoiceChip(
                    avatar: Text(topic.iconEmoji, style: const TextStyle(fontSize: 13)),
                    label: Text(
                      '$prefix${topic.title}${topic.unreadCount > 0 ? ' (${topic.unreadCount})' : ''}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                        color: isSelected ? Colors.white : const Color(0xFFCBD5E1),
                      ),
                    ),
                    selected: isSelected,
                    selectedColor: const Color(0xFF0284C7),
                    backgroundColor: const Color(0xFF1E293B).withValues(alpha: 0.7),
                    side: BorderSide(
                      color: isSelected
                          ? const Color(0xFF38BDF8)
                          : Colors.white.withValues(alpha: 0.12),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                    onSelected: (_) => _selectTopic(topic),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChatArea(ThemeData theme) {
    final chatId = _selectedChat?.id ?? '';
    final topicId = _selectedTopic?.id ?? 0;
    final messages = _chatService.getMessages(chatId, topicId);
    final auth = context.read<AuthState>();
    final currentUsername = auth.username;
    final currentUserId = auth.currentUser?['id']?.toString() ?? '';
    final width = MediaQuery.sizeOf(context).width;
    final isWide = width >= _wideChatBreakpoint;
    final showTopicsSidebar = _showTopicsSidebar(width);

    return Stack(
      children: [
        Column(
          children: [
            if (isWide && _selectedChat != null)
              LayoutBuilder(
                builder: (_, constraints) => _buildWideChatHeader(theme,
                    compact: constraints.maxWidth < 600),
              ),
            if (_selectedChat?.isForum == true && !showTopicsSidebar)
              _buildHorizontalTopicsBar(theme),
            Expanded(
              child: messages.isEmpty
                  ? Center(
                      child: Text(
                        'Нет сообщений в этой теме',
                        style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      reverse: true, // Индекс 0 внизу экрана
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      itemCount: messages.length,
                      itemBuilder: (context, index) {
                        final msg = messages[index];
                        final isMe =
                            (currentUserId.isNotEmpty && msg.senderId == currentUserId) ||
                            (currentUsername.isNotEmpty &&
                                msg.senderId.toLowerCase() == currentUsername.toLowerCase());
                        return _buildMessageBubble(theme, msg, isMe);
                      },
                    ),
            ),
            _buildComposer(theme),
          ],
        ),
        if (_showScrollToBottom)
          Positioned(
            right: 16,
            bottom: 80,
            child: FloatingActionButton.small(
              onPressed: _scrollToBottom,
              backgroundColor: theme.colorScheme.primaryContainer,
              foregroundColor: theme.colorScheme.onPrimaryContainer,
              child: const Icon(Icons.arrow_downward),
            ),
          ),
      ],
    );
  }

  Widget _buildMessageBubble(ThemeData theme, ChatMessage msg, bool isMe) {
    final timeStr = '${msg.createdAt.hour.toString().padLeft(2, '0')}:${msg.createdAt.minute.toString().padLeft(2, '0')}';
    final senderTitle = _resolveSenderName(msg);
    final actions = _messageActions(msg, isMe);
    final canAct = actions.isNotEmpty;

    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: canAct
            ? () => _showMessageContextMenu(msg, isMe, actions)
            : null,
        onSecondaryTapUp: canAct
            ? (details) => _showMessageContextMenu(
                  msg, isMe, actions, position: details.globalPosition)
            : null,
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: isMe
                ? const Color(0xFF0284C7)
                : const Color(0xFF1E293B).withValues(alpha: 0.85),
            border: Border.all(
              color: isMe
                  ? const Color(0xFF38BDF8).withValues(alpha: 0.3)
                  : Colors.white.withValues(alpha: 0.08),
            ),
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(16),
              topRight: const Radius.circular(16),
              bottomLeft: Radius.circular(isMe ? 16 : 4),
              bottomRight: Radius.circular(isMe ? 4 : 16),
            ),
          ),
          child: Column(
            crossAxisAlignment: isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
            children: [
              if (!isMe)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    senderTitle,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ),
              if (msg.isForwarded)
                Padding(
                  padding: const EdgeInsets.only(bottom: 3),
                  child: Text(
                    '➡️ Переслано от: ${msg.forwardSenderName ?? 'Сотрудник'}',
                    style: TextStyle(
                      fontSize: 11,
                      fontStyle: FontStyle.italic,
                      color: isMe ? Colors.white70 : theme.colorScheme.primary,
                    ),
                  ),
                ),
              if (msg.replyTo != null || msg.replyToId != null)
                Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: isMe
                        ? Colors.white.withValues(alpha: 0.15)
                        : theme.colorScheme.surface.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(6),
                    border: Border(
                      left: BorderSide(
                        color: isMe ? Colors.white : theme.colorScheme.primary,
                        width: 3,
                      ),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        msg.replyTo != null && msg.replyTo!.senderName.isNotEmpty
                            ? msg.replyTo!.senderName
                            : (msg.replyTo?.senderId ?? 'Сообщение'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: isMe ? Colors.white : theme.colorScheme.primary,
                        ),
                      ),
                      Text(
                        msg.replyTo != null && msg.replyTo!.body.isNotEmpty
                            ? _formatReplySnippet(msg.replyTo!.body)
                            : (msg.replyToId != null ? 'Ответ на сообщение #${msg.replyToId}' : 'Вложение'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: isMe ? Colors.white70 : theme.colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                ),
              if (msg.kind == 'voice' && msg.metadata['waveform'] is String)
                WaveformBubble.fromBase64(
                  base64Waveform: msg.metadata['waveform'] as String,
                )
              else if (msg.kind == 'link_call')
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      msg.metadata['is_video'] == true
                          ? Icons.videocam_off_outlined
                          : Icons.phone_missed_outlined,
                      size: 18,
                      color: isMe
                          ? theme.colorScheme.onPrimary
                          : (msg.metadata['call_status'] == 'missed'
                              ? theme.colorScheme.error
                              : theme.colorScheme.primary),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        msg.body.isNotEmpty ? msg.body : '📞 Пропущенный звонок',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w500,
                          color: isMe
                              ? theme.colorScheme.onPrimary
                              : theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                    if (_selectedCallChat != null) ...[
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () => _startCall(
                          isVideo: msg.metadata['is_video'] == true,
                        ),
                        style: TextButton.styleFrom(
                          foregroundColor: isMe
                              ? theme.colorScheme.onPrimary
                              : theme.colorScheme.primary,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const Text('Перезвонить'),
                      ),
                    ],
                  ],
                )
              else if (msg.body.isNotEmpty && !_isDefaultAttachmentBody(msg))
                Text.rich(
                  TextSpan(
                    children: msg.getSpans(
                      context,
                      onLinkTap: (url) async {
                        if (!mounted) return;
                        final uri = Uri.tryParse(url);
                        final base = Uri.tryParse(context.read<AuthState>().api?.baseUrl ?? '');
                        if (base != null && uri != null && MeetingLaunch.accepts(base, uri)) {
                          await _openMeeting(link: uri);
                          return;
                        }
                        if (uri != null && await canLaunchUrl(uri)) {
                          await launchUrl(uri, mode: LaunchMode.externalApplication);
                        }
                      },
                    ),
                    style: TextStyle(
                      fontSize: 14,
                      color: isMe ? Colors.white : theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              if (msg.hasAttachments)
                ...msg.attachments.map((att) => _buildAttachmentItem(theme, att, isMe)),
              const SizedBox(height: 3),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    timeStr,
                    style: TextStyle(
                      fontSize: 10,
                      color: isMe ? Colors.white70 : theme.colorScheme.outline,
                    ),
                  ),
                  if (msg.isEdited) ...[
                    const SizedBox(width: 4),
                    Text(
                      '(изм.)',
                      style: TextStyle(
                        fontSize: 9,
                        fontStyle: FontStyle.italic,
                        color: isMe ? Colors.white70 : theme.colorScheme.outline,
                      ),
                    ),
                  ],
                  if (isMe) ...[
                    const SizedBox(width: 4),
                    Builder(
                      builder: (_) {
                        final readPtr = _chatService.getPeerReadPointer(msg.chatId, msg.topicId);
                        final isRead = (msg.id > 0 && msg.id <= readPtr) ||
                            (msg.id > 0 &&
                                _chatService.getMessages(msg.chatId, msg.topicId).any(
                                      (m) =>
                                          m.id > msg.id &&
                                          m.senderId.toLowerCase() !=
                                              msg.senderId.toLowerCase(),
                                    ));
                        return Icon(
                          isRead ? Icons.done_all : Icons.done,
                          size: 13,
                          color: isRead ? Colors.lightBlueAccent : Colors.white70,
                        );
                      },
                    ),
                  ],
                  if (canAct)
                    PopupMenuButton<_MessageAction>(
                      key: ValueKey('message-actions-${msg.id}'),
                      tooltip: 'Действия с сообщением',
                      icon: Icon(
                        Icons.more_horiz,
                        size: 18,
                        color: isMe ? Colors.white70 : theme.colorScheme.onSurfaceVariant,
                      ),
                      padding: EdgeInsets.zero,
                      style: IconButton.styleFrom(
                        minimumSize: const Size(36, 36),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onSelected: (action) => _performMessageAction(action, msg, isMe),
                      itemBuilder: (_) => _messageMenuItems(actions),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<_MessageAction> _messageActions(ChatMessage msg, bool isMe) {
    if (msg.id <= 0 || msg.deletedAt != null) return const [];
    final role = _messageRoomRole(msg.chatId);
    final canWrite = role != 'viewer' && role != 'read_only';
    final canReply = canWrite &&
        (_selectedTopic?.isClosed != true ||
            role == 'admin' ||
            role == 'moderator');
    final isContent = !const {'system', 'secret', 'link_call', 'action_card'}
        .contains(msg.kind);
    return [
      if (isContent && canReply) _MessageAction.reply,
      if (isContent &&
          msg.body.trim().isNotEmpty &&
          !_isDefaultAttachmentBody(msg))
        _MessageAction.copy,
      if (isContent) _MessageAction.forward,
      if (isMe && canWrite && (msg.kind == 'text' || msg.kind == 'file'))
        _MessageAction.edit,
      _MessageAction.delete,
    ];
  }

  String _messageRoomRole(String chatId) {
    for (final chat in _chatService.chats) {
      if (chat.id == chatId) return chat.myRole.toLowerCase();
    }
    return _selectedChat?.id == chatId
        ? _selectedChat!.myRole.toLowerCase()
        : '';
  }

  List<PopupMenuEntry<_MessageAction>> _messageMenuItems(
      List<_MessageAction> actions) {
    return actions
        .map((action) => PopupMenuItem(
              value: action,
              child: _messageActionLabel(action),
            ))
        .toList();
  }

  Widget _messageActionLabel(_MessageAction action) {
    final (icon, label) = switch (action) {
      _MessageAction.reply => (Icons.reply, 'Ответить'),
      _MessageAction.copy => (Icons.copy_outlined, 'Копировать текст'),
      _MessageAction.forward => (Icons.forward, 'Переслать'),
      _MessageAction.edit => (Icons.edit_outlined, 'Редактировать'),
      _MessageAction.delete => (Icons.delete_outline, 'Удалить'),
    };
    final color = action == _MessageAction.delete
        ? Theme.of(context).colorScheme.error
        : null;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 20, color: color),
        const SizedBox(width: 12),
        Flexible(child: Text(label, style: TextStyle(color: color))),
      ],
    );
  }

  Future<void> _showMessageContextMenu(
    ChatMessage msg,
    bool isMe,
    List<_MessageAction> actions, {
    Offset? position,
  }) async {
    final _MessageAction? action;
    if (position != null) {
      final overlay =
          Overlay.of(context).context.findRenderObject() as RenderBox;
      final anchor = overlay.globalToLocal(position);
      action = await showMenu<_MessageAction>(
        context: context,
        position: RelativeRect.fromSize(anchor & Size.zero, overlay.size),
        items: _messageMenuItems(actions),
      );
    } else {
      action = await showModalBottomSheet<_MessageAction>(
        context: context,
        showDragHandle: true,
        builder: (sheetContext) => SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final option in actions)
                  ListTile(
                    title: _messageActionLabel(option),
                    onTap: () => Navigator.pop(sheetContext, option),
                  ),
              ],
            ),
          ),
        ),
      );
    }
    if (mounted && action != null) {
      await _performMessageAction(action, msg, isMe);
    }
  }

  Future<void> _performMessageAction(
    _MessageAction action,
    ChatMessage msg,
    bool isMe,
  ) async {
    if (!_messageActions(msg, isMe).contains(action)) return;
    final sameThread = _selectedChat?.id == msg.chatId &&
        (_selectedTopic?.id ?? 0) == msg.topicId;
    switch (action) {
      case _MessageAction.reply:
        if (!sameThread) return;
        final key = _draftKey!;
        if (_editingMessage != null) _restoreDraftAfterEdit(key);
        setState(() => _replyingTo = msg);
        _composerFocus.requestFocus();
      case _MessageAction.copy:
        try {
          await Clipboard.setData(ClipboardData(text: msg.body));
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Текст скопирован')),
            );
          }
        } catch (_) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Не удалось скопировать текст')),
            );
          }
        }
      case _MessageAction.forward:
        _showForwardDialog(msg);
      case _MessageAction.edit:
        if (!sameThread) return;
        final key = _draftKey!;
        if (_editingMessage == null) _draftsBeforeEdit[key] = _currentDraft;
        setState(() {
          _editingMessage = msg;
          _replyingTo = null;
          _textController.value = TextEditingValue(
            text: msg.body,
            selection: TextSelection.collapsed(offset: msg.body.length),
          );
        });
        _composerFocus.requestFocus();
      case _MessageAction.delete:
        await _confirmDeleteMessage(msg, isMe);
    }
  }

  Future<void> _confirmDeleteMessage(ChatMessage msg, bool isMe) async {
    final auth = context.read<AuthState>();
    final api = auth.api;
    if (api == null) return;

    final role = _messageRoomRole(msg.chatId);
    final canDeleteEveryone =
        isMe || auth.isAdmin || role == 'admin' || role == 'moderator';
    bool forEveryone = false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text('Удалить сообщение?'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Выберите вариант удаления:'),
                  const SizedBox(height: 12),
                  if (canDeleteEveryone)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      value: forEveryone,
                      title: const Text('Удалить для всех'),
                      subtitle: const Text(
                          'Сообщение будет удалено у всех участников чата'),
                      onChanged: (val) {
                        setDialogState(() {
                          forEveryone = val ?? false;
                        });
                      },
                    )
                  else
                    const Text(
                      'Сообщение будет скрыто только у вас.',
                      style: TextStyle(fontSize: 13, color: Colors.grey),
                    ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Отмена'),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(
                    'Удалить',
                    style:
                        TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                ),
              ],
            );
          },
        );
      },
    );

    if (confirmed == true && mounted) {
      try {
        await _chatService.deleteMessage(
          api,
          msg.chatId,
          msg.id,
          topicId: msg.topicId,
          forEveryone: forEveryone,
        );
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Не удалось удалить сообщение')),
          );
        }
      }
    }
  }

  Future<void> _showForwardDialog(ChatMessage msg) async {
    final api = context.read<AuthState>().api;
    if (api == null) return;
    final destination = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (context) => _ForwardMessageDialog(
        chats: _chatService.chats.where((chat) {
          final role = chat.myRole.toLowerCase();
          return role != 'viewer' && role != 'read_only';
        }).toList(),
        titleOf: _resolveChatTitle,
        loadTopics: (chat) => _chatService.loadTopics(
          api,
          chat.id,
          throwOnError: true,
        ),
        send: (chat, topicId, clientMsgId) => _chatService.forwardMessage(
          api,
          chat.id,
          targetTopicId: topicId,
          originalMessage: msg,
          clientMsgId: clientMsgId,
        ),
      ),
    );
    if (mounted && destination != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Переслано в «$destination»')),
      );
    }
  }

  bool _isUuid(String s) {
    return RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$').hasMatch(s.trim());
  }

  String _resolveChatTitle(ChatItem chat) {
    if (chat.kind == 'direct') {
      final key = _displayPeerKey(chat);
      for (final contact in _chatService.contacts) {
        if (key.isNotEmpty &&
            (contact.id.toLowerCase() == key ||
                contact.username.toLowerCase() == key)) {
          return _chatTitle(chat, contact);
        }
      }
    }
    return _chatTitle(chat, null);
  }

  String _displayPeerKey(ChatItem chat) {
    final peer = chat.peerUserId.trim();
    return (peer.isNotEmpty ? peer : chat.title.trim()).toLowerCase();
  }

  String _chatTitle(ChatItem chat, ChatContact? contact) {
    if (contact != null) return _chatContactName(contact);
    final title = chat.title.trim();
    if (_isUuid(title)) {
      return 'Диалог с сотрудником';
    }
    return title.isNotEmpty ? title : 'Диалог';
  }

  String _resolveSenderName(ChatMessage msg) {
    for (final c in _chatService.contacts) {
      if ((c.id.isNotEmpty && c.id == msg.senderId) ||
          (c.username.isNotEmpty && (c.username.toLowerCase() == msg.senderId.toLowerCase() || c.username.toLowerCase() == msg.senderName.toLowerCase())) ||
          (c.displayName.isNotEmpty && c.displayName == msg.senderName)) {
        return c.displayName.isNotEmpty ? c.displayName : c.username;
      }
    }
    if (msg.senderName.isNotEmpty && !_isUuid(msg.senderName)) {
      return msg.senderName;
    }
    return msg.senderName.isNotEmpty ? msg.senderName : (msg.senderId.isNotEmpty ? msg.senderId : 'Сотрудник');
  }

  String _getInitials(String title) {
    if (title.isEmpty) return 'U';
    final parts = title.trim().split(RegExp(r'\s+'));
    if (parts.length >= 2) {
      return (parts[0][0] + parts[1][0]).toUpperCase();
    }
    return title.substring(0, title.length >= 2 ? 2 : 1).toUpperCase();
  }

  Widget _buildComposer(ThemeData theme) {
    final auth = context.read<AuthState>();
    final isTopicClosed = _selectedTopic?.isClosed == true;
    final isManager = _canManageTopics(auth);
    final role = _messageRoomRole(_selectedChat?.id ?? '');
    final isReadOnly = role == 'viewer' || role == 'read_only';

    if (isReadOnly || (isTopicClosed && !isManager && _editingMessage == null)) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: const Color(0xEB0B0F19).withValues(alpha: 0.85),
          border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
        ),
        child: SafeArea(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: theme.colorScheme.errorContainer.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.colorScheme.error.withValues(alpha: 0.3)),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.lock_outline_rounded, size: 18, color: theme.colorScheme.error),
                const SizedBox(width: 8),
                Text(
                  isReadOnly
                      ? 'Только чтение'
                      : 'Тема закрыта для новых сообщений',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xEB0B0F19).withValues(alpha: 0.85),
        border: Border(top: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
      ),
      child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isTopicClosed)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.amber.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(8),
                  border: const Border(left: BorderSide(color: Colors.amber, width: 3)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.lock_outline_rounded, size: 16, color: Colors.amber),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Тема закрыта (вы можете писать как администратор/модератор)',
                        style: TextStyle(fontSize: 12, color: Colors.amber, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ],
                ),
              ),
            if (_editingMessage != null)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E293B).withValues(alpha: 0.8),
                  borderRadius: BorderRadius.circular(10),
                  border: const Border(
                    left: BorderSide(color: Colors.amber, width: 3),
                  ),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.edit, size: 16, color: Colors.amber),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            'Редактирование сообщения',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: Colors.amber,
                            ),
                          ),
                          Text(
                            _editingMessage!.body,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      tooltip: 'Отменить редактирование',
                      onPressed: () {
                        final key = _draftKey;
                        if (key != null) _restoreDraftAfterEdit(key);
                      },
                    ),
                  ],
                ),
              )
            else if (_replyingTo != null)
              Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFF1E293B).withValues(alpha: 0.8),
                  borderRadius: BorderRadius.circular(10),
                  border: const Border(
                    left: BorderSide(color: Color(0xFF38BDF8), width: 3),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _resolveSenderName(_replyingTo!),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                          Text(
                            _formatReplySnippet(_replyingTo!.body, msg: _replyingTo),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      tooltip: 'Отменить ответ (Esc)',
                      onPressed: () => setState(() => _replyingTo = null),
                    ),
                  ],
                ),
              ),
            if (_showEmojiBar)
              Container(
                height: 44,
                margin: const EdgeInsets.only(bottom: 6),
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _quickEmojis.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 4),
                  itemBuilder: (context, i) {
                    final em = _quickEmojis[i];
                    return InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () {
                        _textController.text += em;
                        _textController.selection = TextSelection.fromPosition(
                          TextPosition(offset: _textController.text.length),
                        );
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        alignment: Alignment.center,
                        child: Text(em, style: const TextStyle(fontSize: 20)),
                      ),
                    );
                  },
                ),
              ),
            Row(
              children: [
                IconButton(
                  icon: Icon(
                    Icons.emoji_emotions_outlined,
                    color: _showEmojiBar ? theme.colorScheme.primary : null,
                  ),
                  tooltip: 'Смайлики',
                  onPressed: () => setState(() => _showEmojiBar = !_showEmojiBar),
                ),
                if (_isUploading)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  IconButton(
                    icon: const Icon(Icons.attach_file),
                    tooltip: 'Прикрепить файл',
                    onPressed: _handlePickAndSendFile,
                  ),
                Expanded(
                  child: CallbackShortcuts(
                    bindings: {
                      const SingleActivator(LogicalKeyboardKey.enter): _handleSend,
                      const SingleActivator(LogicalKeyboardKey.escape): () {
                        if (_replyingTo != null) {
                          setState(() => _replyingTo = null);
                        }
                      },
                    },
                    child: TextField(
                      controller: _textController,
                      focusNode: _composerFocus,
                      maxLines: 4,
                      minLines: 1,
                      textInputAction: TextInputAction.newline,
                      onChanged: (_) {
                        if (_selectedChat != null) {
                          _chatService.sendTyping(
                            _selectedChat!.id,
                            topicId: _selectedTopic?.id ?? 0,
                          );
                        }
                      },
                      decoration: InputDecoration(
                        hintText: _selectedTopic != null
                            ? 'Сообщение в ${_selectedTopic!.title}...'
                            : 'Напишите сообщение...',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(24),
                          borderSide: BorderSide.none,
                        ),
                        filled: true,
                        fillColor: const Color(0xFF1E293B).withValues(alpha: 0.7),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filled(
                  icon: const Icon(Icons.send),
                  tooltip: 'Отправить (Enter)',
                  onPressed: _sendingDrafts.contains(_draftKey) ? null : _handleSend,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWideChatHeader(ThemeData theme, {required bool compact}) {
    if (_selectedChat == null) return const SizedBox.shrink();
    final chatTitle = _resolveChatTitle(_selectedChat!);
    final initials = _getInitials(chatTitle);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xEB0B0F19).withValues(alpha: 0.85),
        border: Border(bottom: BorderSide(color: Colors.white.withValues(alpha: 0.08))),
      ),
      child: Row(
        children: [
          CircleAvatar(
            radius: 19,
            backgroundColor: _selectedChat!.isForum
                ? const Color(0xFF0284C7).withValues(alpha: 0.25)
                : const Color(0xFF38BDF8).withValues(alpha: 0.25),
            foregroundColor: const Color(0xFF38BDF8),
            child: Text(
              _selectedChat!.isForum ? '🏛️' : initials,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  chatTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                ),
                _buildChatSubtitle(theme, _selectedChat!, editTopic: true),
              ],
            ),
          ),
          if (_selectedCallChat != null) ...[
            IconButton(
              icon: const Icon(Icons.phone_outlined),
              tooltip: 'Аудиозвонок',
              onPressed: () => _startCall(isVideo: false),
            ),
            IconButton(
              icon: const Icon(Icons.videocam_outlined),
              tooltip: 'Видеозвонок',
              onPressed: () => _startCall(isVideo: true),
            ),
          ],
          if (compact)
            _buildChatActionsMenu()
          else ...[
            IconButton(
              icon: const Icon(Icons.settings_voice_outlined),
              tooltip: 'Настройки звонков',
              onPressed: _showMediaSettingsDialog,
            ),
            IconButton(
              icon: const Icon(Icons.tune_outlined),
              tooltip: 'Настройки чата',
              onPressed: _showChatSettingsDialog,
            ),
            if (_selectedChat?.kind != 'direct')
              IconButton(
                icon: const Icon(Icons.people_outline_rounded),
                tooltip: 'Участники и права',
                onPressed: () => _showMembersDialog(context),
              ),
            IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: 'Удалить диалог',
              onPressed: _confirmDeleteChat,
            ),
          ],
          if (WindowCaptionControls.isSupported)
            const WindowCaptionControls(),
        ],
      ),
    );
  }

  String _formatReplySnippet(String raw, {ChatMessage? msg}) {
    final clean = raw.trim();
    final hasImgAtt = msg != null && msg.attachments.any(_isImageAttachment);
    final isImg = (msg != null && msg.kind == 'image') ||
        hasImgAtt ||
        RegExp(r'\.(png|jpe?g|gif|webp|bmp|svg)$', caseSensitive: false).hasMatch(clean);

    if (isImg) {
      final isGeneric = clean.isEmpty ||
          clean == 'Вложение' ||
          clean.startsWith('c-att-') ||
          RegExp(r'^\{?[0-9a-fA-F-]{32,38}\}?\.(png|jpe?g|gif|webp)$', caseSensitive: false).hasMatch(clean) ||
          RegExp(r'^(image|photo|screenshot|img|снимок[\s_]*экрана|безымянный)[\w\s\(\).-]*\.(png|jpe?g|gif|webp)$', caseSensitive: false).hasMatch(clean);
      if (isGeneric) {
        return '📷 Фотография';
      }
      return '📷 $clean';
    }

    final hasVideoAtt = msg != null && msg.attachments.any((a) {
      final ct = (a['content_type'] ?? a['contentType'] ?? '').toString().toLowerCase();
      final n = (a['name'] ?? a['file_name'] ?? '').toString().toLowerCase();
      return ct.startsWith('video/') || RegExp(r'\.(mp4|webm|mov|mkv|m4v)$', caseSensitive: false).hasMatch(n);
    });
    if ((msg != null && msg.kind == 'video') || hasVideoAtt || RegExp(r'\.(mp4|webm|mov|mkv|m4v)$', caseSensitive: false).hasMatch(clean)) {
      return '🎥 ${clean.isEmpty || clean.endsWith('.mp4') ? 'Видео' : clean}';
    }

    if (msg != null && (msg.kind == 'voice' || msg.kind == 'audio')) {
      return '🎙️ Голосовое сообщение';
    }

    if (clean.isEmpty) return 'Вложение';
    return clean;
  }

  bool _isDefaultAttachmentBody(ChatMessage msg) {
    if (!msg.hasAttachments) return false;
    final body = msg.body.trim();
    for (final att in msg.attachments) {
      final name = (att['name'] ?? att['file_name'] ?? '').toString().trim();
      if (name.isEmpty) continue;
      if (body == name ||
          body == '📷 $name' ||
          body == '📎 $name' ||
          body == '🎥 $name' ||
          body == '📹 $name' ||
          body == '▶️ $name' ||
          body == 'Вложение' ||
          body == 'Видео') {
        return true;
      }
    }
    return false;
  }

  bool _isImageAttachment(Map<String, dynamic> att) {
    final contentType = (att['content_type'] ?? att['contentType'] ?? '').toString().toLowerCase();
    if (contentType.startsWith('image/')) return true;
    final name = (att['name'] ?? att['file_name'] ?? '').toString().toLowerCase();
    return name.endsWith('.png') ||
        name.endsWith('.jpg') ||
        name.endsWith('.jpeg') ||
        name.endsWith('.webp') ||
        name.endsWith('.gif') ||
        name.endsWith('.bmp') ||
        name.endsWith('.heic') ||
        name.endsWith('.heif') ||
        name.endsWith('.ico');
  }

  bool _isVideoAttachment(Map<String, dynamic> att) {
    final contentType = (att['content_type'] ?? att['contentType'] ?? '').toString().toLowerCase();
    if (contentType.startsWith('video/')) return true;
    final name = (att['name'] ?? att['file_name'] ?? '').toString().toLowerCase();
    return name.endsWith('.mp4') ||
        name.endsWith('.mov') ||
        name.endsWith('.webm') ||
        name.endsWith('.mkv') ||
        name.endsWith('.avi') ||
        name.endsWith('.m4v') ||
        name.endsWith('.3gp') ||
        name.endsWith('.ts');
  }

  IconData _getFileIcon(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.pdf')) return Icons.picture_as_pdf_outlined;
    if (lower.endsWith('.mp3') || lower.endsWith('.wav') || lower.endsWith('.m4a') || lower.endsWith('.ogg')) {
      return Icons.audiotrack_outlined;
    }
    if (lower.endsWith('.mp4') || lower.endsWith('.mov') || lower.endsWith('.avi') || lower.endsWith('.mkv')) {
      return Icons.video_file_outlined;
    }
    if (lower.endsWith('.zip') || lower.endsWith('.rar') || lower.endsWith('.7z') || lower.endsWith('.tar') || lower.endsWith('.gz')) {
      return Icons.folder_zip_outlined;
    }
    if (lower.endsWith('.doc') || lower.endsWith('.docx') || lower.endsWith('.txt') || lower.endsWith('.rtf') || lower.endsWith('.md')) {
      return Icons.description_outlined;
    }
    if (lower.endsWith('.xls') || lower.endsWith('.xlsx') || lower.endsWith('.csv')) {
      return Icons.table_chart_outlined;
    }
    if (lower.endsWith('.ppt') || lower.endsWith('.pptx')) {
      return Icons.slideshow_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  Future<File?> _ensureAttachmentCached(
    ApiClient api,
    String attId,
    String fileName, {
    List<int>? initialBytes,
  }) async {
    if (attId.isEmpty) return null;
    try {
      final tempDir = await getTemporaryDirectory();
      final cacheDir = Directory('${tempDir.path}/ligament_chat_cache');
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }
      final safeName = fileName.replaceAll(RegExp(r'[^\w\.\-\(\) ]'), '_');
      final targetFile = File('${cacheDir.path}/${attId}_$safeName');
      if (await targetFile.exists() && await targetFile.length() > 0) {
        return targetFile;
      }
      final List<int> bytes;
      if (initialBytes != null && initialBytes.isNotEmpty) {
        bytes = initialBytes;
      } else {
        bytes = await api.downloadChatAttachment(attId);
      }
      await targetFile.writeAsBytes(bytes, flush: true);
      return targetFile;
    } catch (e) {
      return null;
    }
  }

  Future<void> _previewAttachmentNatively(String attId, String fileName) async {
    final auth = context.read<AuthState>();
    if (auth.api == null || attId.isEmpty) return;

    if (mounted) {
      setState(() => _downloadingPreviews.add(attId));
    }

    try {
      final file = await _ensureAttachmentCached(auth.api!, attId, fileName);
      if (file == null || !await file.exists()) {
        throw Exception('Не удалось загрузить файл');
      }

      final result = await OpenFilex.open(file.path);
      if (result.type != ResultType.done && mounted) {
        if (result.type == ResultType.noAppToOpen) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Нет приложения для открытия данного типа файла')),
          );
        } else if (result.type == ResultType.permissionDenied) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Отказано в доступе к файлу')),
          );
        } else if (result.type == ResultType.fileNotFound) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Файл не найден на устройстве')),
          );
        } else if (result.message.isNotEmpty && result.message != 'done') {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Ошибка открытия: ${result.message}')),
          );
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка предпросмотра: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _downloadingPreviews.remove(attId));
      }
    }
  }

  Widget _buildAttachmentItem(ThemeData theme, Map<String, dynamic> att, bool isMe) {
    final auth = context.read<AuthState>();
    if (_isImageAttachment(att)) {
      return _ChatImageAttachmentPreview(
        attachment: att,
        isMe: isMe,
        apiClient: auth.api,
        ensureCached: (attId, name, {initialBytes}) =>
            _ensureAttachmentCached(auth.api!, attId, name, initialBytes: initialBytes),
        onPreview: (attId, name) => _previewAttachmentNatively(attId, name),
        onSave: (attId, name) => _downloadAndSaveFile(attId, name),
      );
    }
    if (_isVideoAttachment(att)) {
      return _ChatVideoAttachmentPreview(
        attachment: att,
        isMe: isMe,
        apiClient: auth.api,
        ensureCached: (attId, name, {initialBytes}) =>
            _ensureAttachmentCached(auth.api!, attId, name, initialBytes: initialBytes),
        onPreview: (attId, name) => _previewAttachmentNatively(attId, name),
        onSave: (attId, name) => _downloadAndSaveFile(attId, name),
      );
    }
    return _buildFileAttachmentCard(theme, att, isMe);
  }

  Widget _buildFileAttachmentCard(ThemeData theme, Map<String, dynamic> att, bool isMe) {
    final name = att['name']?.toString() ?? att['file_name']?.toString() ?? 'Файл';
    final sizeBytes = (att['size'] as num?)?.toInt() ?? (att['file_size'] as num?)?.toInt() ?? 0;
    final attId = att['id']?.toString() ?? att['attachment_id']?.toString() ?? '';
    final sizeStr = sizeBytes > 1024 * 1024
        ? '${(sizeBytes / (1024 * 1024)).toStringAsFixed(1)} МБ'
        : '${(sizeBytes / 1024).toStringAsFixed(1)} КБ';
    final isDownloading = _downloadingPreviews.contains(attId);

    return Container(
      margin: const EdgeInsets.only(top: 6),
      decoration: BoxDecoration(
        color: isMe
            ? Colors.white.withValues(alpha: 0.15)
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isMe
              ? Colors.white24
              : theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () => _previewAttachmentNatively(attId, name),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: isMe
                        ? Colors.white24
                        : theme.colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    _getFileIcon(name),
                    size: 20,
                    color: isMe ? Colors.white : theme.colorScheme.primary,
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: isMe ? Colors.white : theme.colorScheme.onSurface,
                        ),
                      ),
                      Text(
                        '$sizeStr • Просмотр',
                        style: TextStyle(
                          fontSize: 11,
                          color: isMe ? Colors.white70 : theme.colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                if (isDownloading)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: isMe ? Colors.white : theme.colorScheme.primary,
                      ),
                    ),
                  )
                else ...[
                  IconButton(
                    icon: Icon(
                      Icons.visibility_outlined,
                      size: 20,
                      color: isMe ? Colors.white : theme.colorScheme.primary,
                    ),
                    tooltip: 'Просмотр нативно',
                    onPressed: () => _previewAttachmentNatively(attId, name),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.download_rounded,
                      size: 20,
                      color: isMe ? Colors.white : theme.colorScheme.primary,
                    ),
                    tooltip: 'Скачать файл',
                    onPressed: () => _downloadAndSaveFile(attId, name),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _handlePickAndSendFile() async {
    final auth = context.read<AuthState>();
    if (auth.api == null || _selectedChat == null) return;

    try {
      final result = await FilePicker.platform.pickFiles(withData: true);
      if (result == null || result.files.isEmpty) return;
      final file = result.files.first;
      var bytes = file.bytes;
      if ((bytes == null || bytes.isEmpty) && file.path != null && file.path!.isNotEmpty) {
        try {
          bytes = await File(file.path!).readAsBytes();
        } catch (_) {}
      }
      if (bytes == null || bytes.isEmpty) return;

      setState(() => _isUploading = true);
      final attId = await _chatService.sendAttachment(
        auth.api!,
        _selectedChat!.id,
        topicId: _selectedTopic?.id ?? 0,
        fileName: file.name,
        bytes: bytes,
      );
      if (attId.isNotEmpty) {
        unawaited(_ensureAttachmentCached(auth.api!, attId, file.name, initialBytes: bytes));
      }
      _scrollToBottom();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка отправки файла: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isUploading = false);
    }
  }

  Future<void> _downloadAndSaveFile(String attId, String fileName) async {
    final auth = context.read<AuthState>();
    if (auth.api == null || attId.isEmpty) return;

    try {
      final cached = await _ensureAttachmentCached(auth.api!, attId, fileName);
      final Uint8List bytes;
      if (cached != null && await cached.exists()) {
        bytes = await cached.readAsBytes();
      } else {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Скачивание файла...'), duration: Duration(seconds: 1)),
          );
        }
        bytes = await auth.api!.downloadChatAttachment(attId);
      }
      final outputFilePath = await FilePicker.platform.saveFile(
        dialogTitle: 'Сохранить файл',
        fileName: fileName,
        bytes: bytes,
      );
      if (outputFilePath != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Файл сохранён: $fileName')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка скачивания: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _showChatSettingsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.tune_outlined),
                  SizedBox(width: 8),
                  Text('Настройки чата'),
                ],
              ),
              content: SizedBox(
                width: 380,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SwitchListTile(
                      title: const Text('Звуковые оповещения'),
                      subtitle: const Text('Воспроизводить звук при входящих сообщениях'),
                      value: _chatService.playSounds,
                      onChanged: (val) async {
                        await _chatService.setPlaySounds(val);
                        setDialogState(() {});
                      },
                    ),
                    SwitchListTile(
                      title: const Text('Всплывающие уведомления'),
                      subtitle: const Text('Системные уведомления о новых сообщениях'),
                      value: _chatService.showNotifications,
                      onChanged: (val) async {
                        await _chatService.setShowNotifications(val);
                        setDialogState(() {});
                      },
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Закрыть'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _confirmDeleteChat([ChatItem? targetChat]) async {
    final chat = targetChat ?? _selectedChat;
    if (chat == null) return;
    final chatTitle = _resolveChatTitle(chat);
    final auth = context.read<AuthState>();
    final api = auth.api;
    if (api == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Row(
          children: [
            Icon(Icons.delete_outline, color: Colors.red),
            SizedBox(width: 8),
            Text('Удалить диалог?'),
          ],
        ),
        content: Text(
          'Вы уверены, что хотите удалить диалог с «$chatTitle»? Все сообщения и история переписки будут удалены навсегда.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      try {
        await _chatService.deleteChat(api, chat.id);
        if (_selectedChat?.id == chat.id) {
          _chatService.setActiveChat(null);
          setState(() {
            _selectedChat = null;
          });
        }
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Диалог успешно удален')),
          );
        }
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Ошибка удаления диалога: $e'),
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
          );
        }
      }
    }
  }

  Future<void> _showMediaSettingsDialog() async {
    List<MediaDeviceInfo> devices = [];
    try {
      devices = await navigator.mediaDevices.enumerateDevices();
    } catch (_) {}

    final audioInputs = devices.where((d) => d.kind == 'audioinput').toList();
    final videoInputs = devices.where((d) => d.kind == 'videoinput').toList();

    if (!mounted) return;

    final preferredAudio = CallSessionManager.instance.selectedAudioDeviceId;
    final preferredVideo = CallSessionManager.instance.selectedVideoDeviceId;
    String? selectedAudio = preferredAudio != null &&
            audioInputs.any((d) => d.deviceId == preferredAudio)
        ? preferredAudio
        : (audioInputs.isNotEmpty ? audioInputs.first.deviceId : null);
    String? selectedVideo = preferredVideo != null &&
            videoInputs.any((d) => d.deviceId == preferredVideo)
        ? preferredVideo
        : (videoInputs.isNotEmpty ? videoInputs.first.deviceId : null);

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final theme = Theme.of(context);
            return AlertDialog(
              title: const Row(
                children: [
                  Icon(Icons.settings_voice_outlined),
                  SizedBox(width: 8),
                  Flexible(child: Text('Настройки звонков')),
                ],
              ),
              content: SizedBox(
                width: 400,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Микрофон', style: TextStyle(fontWeight: FontWeight.bold, color: theme.colorScheme.primary)),
                    const SizedBox(height: 6),
                    if (audioInputs.isEmpty)
                      Text(
                        'Микрофоны не найдены',
                        style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurfaceVariant),
                      )
                    else
                      DropdownButtonFormField<String>(
                        isExpanded: true,
                        initialValue: selectedAudio,
                        decoration: InputDecoration(
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        ),
                        items: audioInputs.map((d) {
                          return DropdownMenuItem(
                            value: d.deviceId,
                            child: Text(
                              d.label.isNotEmpty ? d.label : 'Микрофон ${d.deviceId.substring(0, d.deviceId.length > 6 ? 6 : d.deviceId.length)}',
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13),
                            ),
                          );
                        }).toList(),
                        onChanged: (val) => setDialogState(() => selectedAudio = val),
                      ),
                    const SizedBox(height: 16),
                    Text('Камера', style: TextStyle(fontWeight: FontWeight.bold, color: theme.colorScheme.primary)),
                    const SizedBox(height: 6),
                    if (videoInputs.isEmpty)
                      Text(
                        'Камеры не найдены',
                        style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurfaceVariant),
                      )
                    else
                      DropdownButtonFormField<String>(
                        isExpanded: true,
                        initialValue: selectedVideo,
                        decoration: InputDecoration(
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        ),
                        items: videoInputs.map((d) {
                          return DropdownMenuItem(
                            value: d.deviceId,
                            child: Text(
                              d.label.isNotEmpty ? d.label : 'Камера ${d.deviceId.substring(0, d.deviceId.length > 6 ? 6 : d.deviceId.length)}',
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13),
                            ),
                          );
                        }).toList(),
                        onChanged: (val) => setDialogState(() => selectedVideo = val),
                      ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () {
                    unawaited(
                      CallSessionManager.instance.setPreferredMediaDevices(
                        audioDeviceId: selectedAudio,
                        videoDeviceId: selectedVideo,
                      ),
                    );
                    Navigator.pop(ctx);
                  },
                  child: const Text('Готово'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  ChatItem? get _selectedCallChat {
    final id = _selectedChat?.id;
    if (id == null || id.isEmpty) return null;
    // The refreshed chat list also resolves newly created direct chats.
    final chat = _chatService.chats.where((item) => item.id == id).firstOrNull;
    if (chat == null || chat.kind != 'direct' || chat.peerUserId.trim().isEmpty) return null;
    return chat;
  }

  void _startCall({required bool isVideo}) {
    final chat = _selectedCallChat;
    if (chat == null) return;
    CallSessionManager.instance.startCall(
      chatId: chat.id,
      chatTitle: _resolveChatTitle(chat),
      targetUserId: chat.peerUserId,
      isVideo: isVideo,
      iceServers: context.read<AuthState>().iceServers,
      onSignalingUnavailable: () {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Нет соединения с чатом. Попробуйте позвонить ещё раз.')),
        );
      },
    );
  }

  Widget _buildEmptyState(ThemeData theme) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(Icons.chat_bubble_outline, size: 64, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(height: 16),
          Text(
            'Выберите диалог или топик форума',
            style: TextStyle(
              fontSize: 16,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _ForwardMessageDialog extends StatefulWidget {
  const _ForwardMessageDialog({
    required this.chats,
    required this.titleOf,
    required this.loadTopics,
    required this.send,
  });

  final List<ChatItem> chats;
  final String Function(ChatItem) titleOf;
  final Future<List<TopicItem>> Function(ChatItem) loadTopics;
  final Future<void> Function(ChatItem, int topicId, String clientMsgId) send;

  @override
  State<_ForwardMessageDialog> createState() => _ForwardMessageDialogState();
}

class _ForwardMessageDialogState extends State<_ForwardMessageDialog> {
  final _query = TextEditingController();
  final _attempts = <(String, int), String>{};
  ChatItem? _forum;
  List<TopicItem> _topics = const [];
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _chooseChat(ChatItem chat) async {
    if (_busy) return;
    if (!chat.isForum) {
      await _forward(chat, 0);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final topics = await widget.loadTopics(chat);
      if (!mounted) return;
      final role = chat.myRole.toLowerCase();
      final canPostToClosed = role == 'admin' || role == 'moderator';
      _query.clear();
      setState(() {
        _forum = chat;
        _topics = topics
            .where((topic) => !topic.isClosed || canPostToClosed)
            .toList();
      });
    } catch (_) {
      if (mounted) setState(() => _error = 'Не удалось загрузить темы');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _forward(ChatItem chat, int topicId,
      {String? topicTitle}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final id = _attempts.putIfAbsent(
      (chat.id, topicId),
      () =>
          'fwd_${DateTime.now().microsecondsSinceEpoch}_${Random.secure().nextInt(1 << 32)}',
    );
    try {
      await widget.send(chat, topicId, id);
      if (mounted) {
        Navigator.of(context).pop(topicTitle ?? widget.titleOf(chat));
      }
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Не удалось переслать. Попробуйте ещё раз.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = _query.text.trim().toLowerCase();
    final forum = _forum;
    final rows = forum == null
        ? [
            for (final chat in widget.chats)
              if (widget.titleOf(chat).toLowerCase().contains(query) ||
                  chat.peerUserId.toLowerCase().contains(query))
                ListTile(
                  title: Text(widget.titleOf(chat)),
                  trailing:
                      chat.isForum ? const Icon(Icons.chevron_right) : null,
                  onTap: _busy ? null : () => _chooseChat(chat),
                ),
          ]
        : [
            for (final topic in _topics)
              if (topic.title.toLowerCase().contains(query))
                ListTile(
                  title: Text(topic.title),
                  onTap: _busy
                      ? null
                      : () =>
                          _forward(forum, topic.id, topicTitle: topic.title),
                ),
          ];
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(forum == null
            ? 'Переслать сообщение'
            : 'Тема в «${widget.titleOf(forum)}»'),
        content: SizedBox(
          width: 416,
          height: 320,
          child: Column(
            children: [
              TextField(
                controller: _query,
                autofocus: MediaQuery.sizeOf(context).width >= 720,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search),
                  hintText: forum == null ? 'Поиск диалога…' : 'Поиск темы…',
                  suffixIcon: query.isEmpty
                      ? null
                      : IconButton(
                          tooltip: 'Очистить поиск',
                          onPressed: () => setState(_query.clear),
                          icon: const Icon(Icons.close),
                        ),
                ),
              ),
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      _error!,
                      style:
                          TextStyle(color: Theme.of(context).colorScheme.error),
                    ),
                  ),
                ),
              const SizedBox(height: 8),
              Expanded(
                child: rows.isEmpty
                    ? Center(
                        child: Text(query.isNotEmpty
                            ? 'Ничего не найдено'
                            : forum == null
                                ? 'Нет доступных диалогов'
                                : 'Нет доступных тем'))
                    : ListView(children: rows),
              ),
            ],
          ),
        ),
        actions: [
          if (forum != null)
            TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      _query.clear();
                      setState(() {
                        _forum = null;
                        _error = null;
                      });
                    },
              child: const Text('К диалогам'),
            ),
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            child: const Text('Отмена'),
          ),
        ],
      ),
    );
  }
}

class _ChatSearchSection extends StatelessWidget {
  const _ChatSearchSection({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Semantics(
        header: true,
        child: Text(title, style: Theme.of(context).textTheme.labelLarge),
      ),
    );
  }
}

class _ChatContactTile extends StatelessWidget {
  const _ChatContactTile({
    super.key,
    required this.contact,
    required this.onTap,
    this.opening = false,
  });

  final ChatContact contact;
  final VoidCallback? onTap;
  final bool opening;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final name = _chatContactName(contact);
    final presence = ChatService.instance.getPresence(contact.username);
    final subtitle = [
      if (contact.username.isNotEmpty) '@${contact.username}',
      presence.statusLabel
    ].join(' · ');

    return ListTile(
      leading: CircleAvatar(
        backgroundColor: colors.primaryContainer,
        foregroundColor: colors.onPrimaryContainer,
        child: Text(name.characters.first.toUpperCase()),
      ),
      title: Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: opening
          ? const SizedBox.square(
              dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
          : const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _NewChatSheet extends StatefulWidget {
  final ApiClient api;
  final Future<ChatItem> Function(ChatContact) openContact;
  final bool autofocusSearch;

  const _NewChatSheet({
    required this.api,
    required this.openContact,
    required this.autofocusSearch,
  });

  @override
  State<_NewChatSheet> createState() => _NewChatSheetState();
}

class _NewChatSheetState extends State<_NewChatSheet>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _groupTitleController = TextEditingController();
  final TextEditingController _groupDescController = TextEditingController();
  bool _isForum = false;
  bool _submitting = false;
  String? _openingContact;
  String? _error;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    _groupTitleController.dispose();
    _groupDescController.dispose();
    super.dispose();
  }

  Future<void> _submit(Future<ChatItem> Function() open,
      {String? contact}) async {
    if (_submitting) return;
    setState(() {
      _submitting = true;
      _openingContact = contact;
      _error = null;
    });
    try {
      final chat = await open();
      if (mounted) Navigator.of(context).pop(chat);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Не удалось открыть чат. Попробуйте ещё раз.');
      }
    } finally {
      if (mounted) {
        setState(() {
          _submitting = false;
          _openingContact = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(
        bottom: widget.autofocusSearch
            ? 0
            : MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: SizedBox(
        height: 520,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Новый диалог или группа',
                      style:
                          TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'Закрыть новый чат',
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            TabBar(
              controller: _tabController,
              tabs: const [
                Tab(icon: Icon(Icons.people_outline), text: 'Сотрудники'),
                Tab(
                    icon: Icon(Icons.group_add_outlined),
                    text: 'Группа / форум'),
              ],
            ),
            Expanded(
              child: TabBarView(
                controller: _tabController,
                children: [
                  AnimatedBuilder(
                    animation: ChatService.instance,
                    builder: (context, _) {
                      final terms = _chatSearchTerms(_searchController.text);
                      final contacts = ChatService.instance.contacts
                          .where((c) =>
                              c.username.isNotEmpty &&
                              _matchesChatSearch(
                                  terms, [c.username, c.displayName, c.title]))
                          .toList();
                      return Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.all(12),
                            child: TextField(
                              key: const ValueKey('new-chat-contact-search'),
                              controller: _searchController,
                              autofocus: widget.autofocusSearch,
                              textInputAction: TextInputAction.search,
                              decoration: InputDecoration(
                                prefixIcon: const Icon(Icons.search),
                                hintText: 'Имя или логин',
                                suffixIcon: _searchController.text.isEmpty
                                    ? null
                                    : IconButton(
                                        icon: const Icon(Icons.clear, size: 18),
                                        tooltip: 'Очистить поиск сотрудников',
                                        onPressed: () =>
                                            setState(_searchController.clear),
                                      ),
                                isDense: true,
                                border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(12)),
                              ),
                              onChanged: (_) => setState(() {}),
                              onSubmitted: (_) {
                                if (contacts.length != 1) return;
                                final contact = contacts.single;
                                _submit(() => widget.openContact(contact),
                                    contact: contact.username);
                              },
                            ),
                          ),
                          Expanded(
                            child: contacts.isEmpty
                                ? const Center(
                                    child: Text('Сотрудники не найдены'))
                                : ListView.separated(
                                    itemCount: contacts.length,
                                    separatorBuilder: (_, __) =>
                                        const Divider(height: 1),
                                    itemBuilder: (context, i) {
                                      final contact = contacts[i];
                                      return _ChatContactTile(
                                        contact: contact,
                                        opening:
                                            _openingContact == contact.username,
                                        onTap: _submitting
                                            ? null
                                            : () => _submit(
                                                  () => widget
                                                      .openContact(contact),
                                                  contact: contact.username,
                                                ),
                                      );
                                    },
                                  ),
                          ),
                        ],
                      );
                    },
                  ),
                  ListView(
                    padding: const EdgeInsets.all(16),
                    children: [
                      TextField(
                        controller: _groupTitleController,
                        decoration: InputDecoration(
                          labelText: 'Название',
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        controller: _groupDescController,
                        maxLines: 2,
                        decoration: InputDecoration(
                          labelText: 'Описание (опционально)',
                          border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                      const SizedBox(height: 14),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Форум с темами'),
                        value: _isForum,
                        onChanged: (v) => setState(() => _isForum = v),
                      ),
                      const SizedBox(height: 14),
                      FilledButton(
                        onPressed: _submitting
                            ? null
                            : () {
                                final title = _groupTitleController.text.trim();
                                if (title.isEmpty) {
                                  setState(() => _error = 'Укажите название.');
                                  return;
                                }
                                _submit(
                                    () => ChatService.instance.createGroupChat(
                                          widget.api,
                                          title: title,
                                          description:
                                              _groupDescController.text.trim(),
                                          isForum: _isForum,
                                        ));
                              },
                        child:
                            Text(_isForum ? 'Создать форум' : 'Создать группу'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Semantics(
                  liveRegion: true,
                  child: Text(_error!,
                      style: TextStyle(color: theme.colorScheme.error)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _CreateTopicSheet extends StatefulWidget {
  final ApiClient api;
  final String chatId;
  final ValueChanged<TopicItem> onTopicCreated;

  const _CreateTopicSheet({
    required this.api,
    required this.chatId,
    required this.onTopicCreated,
  });

  @override
  State<_CreateTopicSheet> createState() => _CreateTopicSheetState();
}

class _CreateTopicSheetState extends State<_CreateTopicSheet> {
  final _titleController = TextEditingController();
  String _selectedEmoji = '💬';
  bool _isLoading = false;

  final _emojis = const ['💬', '🚀', '💡', '📢', '⚙️', '📁', '🛠️', '📌'];

  @override
  void dispose() {
    _titleController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) return;

    setState(() => _isLoading = true);
    try {
      final topic = await ChatService.instance.createTopic(
        widget.api,
        widget.chatId,
        title: title,
        iconEmoji: _selectedEmoji,
      );
      widget.onTopicCreated(topic);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка создания темы: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: Container(
        height: 340,
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  '➕ Новая тема форума',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _titleController,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Название темы *',
                hintText: 'Например: Обсуждение релизов',
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 16),
            const Text(
              'Иконка темы:',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: _emojis.map((emoji) {
                final isSelected = _selectedEmoji == emoji;
                return ChoiceChip(
                  label: Text(emoji, style: const TextStyle(fontSize: 18)),
                  selected: isSelected,
                  onSelected: (selected) {
                    if (selected) setState(() => _selectedEmoji = emoji);
                  },
                );
              }).toList(),
            ),
            const Spacer(),
            FilledButton(
              onPressed: _isLoading ? null : _submit,
              child: _isLoading
                  ? const SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Создать тему'),
            ),
          ],
        ),
      ),
    );
  }
}

class _EditTopicSheet extends StatefulWidget {
  final ApiClient api;
  final String chatId;
  final TopicItem topic;
  final bool isManager;
  final ValueChanged<TopicItem> onTopicUpdated;
  final VoidCallback onTopicDeleted;

  const _EditTopicSheet({
    required this.api,
    required this.chatId,
    required this.topic,
    required this.isManager,
    required this.onTopicUpdated,
    required this.onTopicDeleted,
  });

  @override
  State<_EditTopicSheet> createState() => _EditTopicSheetState();
}

class _EditTopicSheetState extends State<_EditTopicSheet> {
  late final TextEditingController _titleController;
  late String _selectedEmoji;
  late bool _isPinned;
  late bool _isClosed;
  bool _isLoading = false;

  final _emojis = const ['💬', '🚀', '💡', '📢', '⚙️', '📁', '🛠️', '📌', '🔒', '❓', '🎯'];

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(text: widget.topic.title);
    _selectedEmoji = widget.topic.iconEmoji;
    _isPinned = widget.topic.isPinned;
    _isClosed = widget.topic.isClosed;
  }

  @override
  void dispose() {
    _titleController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final title = _titleController.text.trim();
    if (title.isEmpty) return;

    setState(() => _isLoading = true);
    try {
      final updated = await ChatService.instance.updateTopic(
        widget.api,
        widget.chatId,
        widget.topic.id,
        title: title,
        iconEmoji: _selectedEmoji,
        isPinned: widget.isManager ? _isPinned : null,
        isClosed: widget.isManager ? _isClosed : null,
      );
      widget.onTopicUpdated(updated);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка обновления темы: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _confirmDelete() async {
    if (widget.topic.isGeneral) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Удалить тему?'),
        content: Text('Тема «${widget.topic.title}» и все сообщения в ней будут удалены.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Отмена'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _isLoading = true);
    try {
      await ChatService.instance.deleteTopic(
        widget.api,
        widget.chatId,
        widget.topic.id,
      );
      widget.onTopicDeleted();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка удаления темы: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Container(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    '⚙️ Управление темой',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _titleController,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Название темы *',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
                onSubmitted: (_) => _submit(),
              ),
              const SizedBox(height: 16),
              const Text(
                'Иконка темы:',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: _emojis.map((emoji) {
                  final isSelected = _selectedEmoji == emoji;
                  return ChoiceChip(
                    label: Text(emoji, style: const TextStyle(fontSize: 18)),
                    selected: isSelected,
                    onSelected: (selected) {
                      if (selected) setState(() => _selectedEmoji = emoji);
                    },
                  );
                }).toList(),
              ),
              if (widget.isManager) ...[
                const SizedBox(height: 16),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Закрепить тему вверху', style: TextStyle(fontSize: 14)),
                  secondary: const Text('📌', style: TextStyle(fontSize: 18)),
                  value: _isPinned,
                  onChanged: (val) => setState(() => _isPinned = val),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Закрыть тему (только чтение)', style: TextStyle(fontSize: 14)),
                  secondary: const Text('🔒', style: TextStyle(fontSize: 18)),
                  value: _isClosed,
                  onChanged: (val) => setState(() => _isClosed = val),
                ),
              ],
              const SizedBox(height: 20),
              Row(
                children: [
                  if (widget.isManager && !widget.topic.isGeneral)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: theme.colorScheme.error,
                      ),
                      onPressed: _isLoading ? null : _confirmDelete,
                      icon: const Icon(Icons.delete_outline, size: 18),
                      label: const Text('Удалить'),
                    ),
                  const Spacer(),
                  FilledButton(
                    onPressed: _isLoading ? null : _submit,
                    child: _isLoading
                        ? const SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Text('Сохранить'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatMembersSheet extends StatefulWidget {
  final ApiClient api;
  final ChatItem chat;

  const _ChatMembersSheet({
    required this.api,
    required this.chat,
  });

  @override
  State<_ChatMembersSheet> createState() => _ChatMembersSheetState();
}

class _ChatMembersSheetState extends State<_ChatMembersSheet> {
  bool _isLoading = true;
  List<Map<String, dynamic>> _members = [];
  List<Map<String, dynamic>> _contacts = [];
  String? _selectedContactUser;
  String _selectedRole = 'member';

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  Future<void> _loadData() async {
    setState(() => _isLoading = true);
    try {
      final members = await widget.api.getChatMembers(widget.chat.id);
      final contacts = await widget.api.getChatContacts();
      if (mounted) {
        setState(() {
          _members = members;
          _contacts = contacts;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка загрузки участников: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _addMember() async {
    if (_selectedContactUser == null || _selectedContactUser!.isEmpty) return;

    try {
      await widget.api.addChatMember(
        widget.chat.id,
        userId: _selectedContactUser!,
        role: _selectedRole,
      );
      setState(() => _selectedContactUser = null);
      await _loadData();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка добавления: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _updateRole(String userId, String newRole) async {
    try {
      await widget.api.updateChatMemberRole(
        widget.chat.id,
        userId: userId,
        role: newRole,
      );
      await _loadData();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка обновления роли: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _removeMember(String userId) async {
    try {
      await widget.api.removeChatMember(widget.chat.id, userId);
      await _loadData();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Ошибка удаления: $e'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // Фильтруем контакты, которые еще не добавлены
    final existingUserIds = _members.map((m) => (m['user_id'] as String? ?? '')).toSet();
    final availableContacts = _contacts.where((c) => !existingUserIds.contains(c['username'] as String? ?? '')).toList();

    return Container(
      height: 520,
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                '👥 Участники и права (${_members.length})',
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
              ),
              IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          const SizedBox(height: 12),
          // Добавление участника
          Row(
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: theme.colorScheme.outlineVariant),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _selectedContactUser,
                      isDense: true,
                      isExpanded: true,
                      hint: const Text('Сотрудник...', style: TextStyle(fontSize: 13)),
                      items: availableContacts.map((c) {
                        final uname = c['username'] as String? ?? '';
                        final dname = c['display_name'] as String? ?? uname;
                        return DropdownMenuItem<String>(
                          value: uname,
                          child: Text(dname, style: const TextStyle(fontSize: 13)),
                        );
                      }).toList(),
                      onChanged: (v) => setState(() => _selectedContactUser = v),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              DropdownButton<String>(
                value: _selectedRole,
                items: const [
                  DropdownMenuItem(value: 'member', child: Text('Участник', style: TextStyle(fontSize: 13))),
                  DropdownMenuItem(value: 'moderator', child: Text('Модератор', style: TextStyle(fontSize: 13))),
                  DropdownMenuItem(value: 'read_only', child: Text('Только чтение', style: TextStyle(fontSize: 13))),
                  DropdownMenuItem(value: 'admin', child: Text('Админ', style: TextStyle(fontSize: 13))),
                ],
                onChanged: (v) {
                  if (v != null) setState(() => _selectedRole = v);
                },
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: _selectedContactUser != null ? _addMember : null,
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                ),
                child: const Text('+ Добавить'),
              ),
            ],
          ),
          const Divider(height: 24),
          Expanded(
            child: _isLoading
                ? const Center(child: CircularProgressIndicator())
                : _members.isEmpty
                    ? Center(
                        child: Text(
                          'Нет участников',
                          style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
                        ),
                      )
                    : ListView.separated(
                        itemCount: _members.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (ctx, i) {
                          final m = _members[i];
                          final uid = m['user_id'] as String? ?? '';
                          final role = m['role'] as String? ?? 'member';
                          final letter = uid.isNotEmpty ? uid[0].toUpperCase() : '?';

                          return ListTile(
                            dense: true,
                            leading: CircleAvatar(
                              radius: 16,
                              backgroundColor: theme.colorScheme.primaryContainer,
                              foregroundColor: theme.colorScheme.onPrimaryContainer,
                              child: Text(letter, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                            ),
                            title: Text(uid, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                DropdownButton<String>(
                                  value: role,
                                  underline: const SizedBox.shrink(),
                                  items: const [
                                    DropdownMenuItem(value: 'admin', child: Text('Админ', style: TextStyle(fontSize: 12))),
                                    DropdownMenuItem(value: 'moderator', child: Text('Модератор', style: TextStyle(fontSize: 12))),
                                    DropdownMenuItem(value: 'member', child: Text('Участник', style: TextStyle(fontSize: 12))),
                                    DropdownMenuItem(value: 'read_only', child: Text('Только чтение', style: TextStyle(fontSize: 12))),
                                  ],
                                  onChanged: (newRole) {
                                    if (newRole != null && newRole != role) {
                                      _updateRole(uid, newRole);
                                    }
                                  },
                                ),
                                IconButton(
                                  icon: Icon(Icons.delete_outline, size: 18, color: theme.colorScheme.error),
                                  tooltip: 'Удалить участника',
                                  onPressed: () => _removeMember(uid),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

class _PresenceStatusSheet extends StatefulWidget {
  final ApiClient api;
  final String initialStatus;
  final String initialStatusText;
  final Future<void> Function(String status, String statusText) onStatusChanged;

  const _PresenceStatusSheet({
    required this.api,
    required this.initialStatus,
    required this.initialStatusText,
    required this.onStatusChanged,
  });

  @override
  State<_PresenceStatusSheet> createState() => _PresenceStatusSheetState();
}

class _PresenceStatusSheetState extends State<_PresenceStatusSheet> {
  late String _selectedStatus;
  late final TextEditingController _textController;
  bool _isLoading = false;

  static const List<Map<String, String>> _statusOptions = [
    {
      'id': 'online',
      'label': 'В сети',
      'emoji': '🟢',
      'desc': 'Обычный статус, активен при открытом чате',
    },
    {
      'id': 'busy',
      'label': 'Занят',
      'emoji': '🔴',
      'desc': 'Не беспокоить звонками и сообщениями',
    },
    {
      'id': 'vacation',
      'label': 'В отпуске',
      'emoji': '🏖️',
      'desc': 'Отображается постоянно, даже если чат закрыт',
    },
    {
      'id': 'away',
      'label': 'Отошёл',
      'emoji': '🟡',
      'desc': 'Временное отсутствие на рабочем месте',
    },
    {
      'id': 'dnd',
      'label': 'Не беспокоить',
      'emoji': '⛔',
      'desc': 'Фокусировка на срочной задаче',
    },
  ];

  @override
  void initState() {
    super.initState();
    _selectedStatus = widget.initialStatus.isNotEmpty ? widget.initialStatus : 'online';
    _textController = TextEditingController(text: widget.initialStatusText);
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _isLoading = true);
    try {
      await widget.onStatusChanged(_selectedStatus, _textController.text.trim());
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom,
        left: 16,
        right: 16,
        top: 16,
      ),
      child: SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Text(
                    'Статус в корпоративном чате',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '«В сети» означает только открытый чат. Статусы видны коллегам в списке диалогов и контактов.',
                style: TextStyle(fontSize: 12, color: theme.colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              ..._statusOptions.map((opt) {
                final isSelected = _selectedStatus == opt['id'];
                return Container(
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  decoration: BoxDecoration(
                    color: isSelected
                        ? theme.colorScheme.primaryContainer.withValues(alpha: 0.3)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: isSelected
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outlineVariant.withValues(alpha: 0.3),
                    ),
                  ),
                  child: ListTile(
                    dense: true,
                    leading: Text(opt['emoji']!, style: const TextStyle(fontSize: 20)),
                    title: Text(
                      opt['label']!,
                      style: TextStyle(
                        fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                    subtitle: Text(
                      opt['desc']!,
                      style: TextStyle(fontSize: 11, color: theme.colorScheme.onSurfaceVariant),
                    ),
                    trailing: isSelected
                        ? Icon(Icons.check_circle, color: theme.colorScheme.primary, size: 20)
                        : null,
                    onTap: () => setState(() => _selectedStatus = opt['id']!),
                  ),
                );
              }),
              const SizedBox(height: 12),
              TextField(
                controller: _textController,
                decoration: InputDecoration(
                  labelText: 'Комментарий к статусу',
                  hintText: 'например: до 15 ноября, на встрече...',
                  isDense: true,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  prefixIcon: const Icon(Icons.edit_note_outlined),
                ),
                maxLength: 100,
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: _isLoading ? null : _save,
                child: _isLoading
                    ? const SizedBox(
                        height: 20,
                        width: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Сохранить статус'),
              ),
              const SizedBox(height: 16),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatImageAttachmentPreview extends StatefulWidget {
  final Map<String, dynamic> attachment;
  final bool isMe;
  final ApiClient? apiClient;
  final Future<File?> Function(String attId, String fileName, {List<int>? initialBytes}) ensureCached;
  final void Function(String attId, String fileName) onPreview;
  final void Function(String attId, String fileName) onSave;

  const _ChatImageAttachmentPreview({
    required this.attachment,
    required this.isMe,
    required this.apiClient,
    required this.ensureCached,
    required this.onPreview,
    required this.onSave,
  });

  @override
  State<_ChatImageAttachmentPreview> createState() => _ChatImageAttachmentPreviewState();
}

class _ChatImageAttachmentPreviewState extends State<_ChatImageAttachmentPreview> {
  File? _file;
  bool _isLoading = true;
  bool _hasError = false;

  @override
  void initState() {
    super.initState();
    _loadFile();
  }

  @override
  void didUpdateWidget(covariant _ChatImageAttachmentPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldId = (oldWidget.attachment['id'] ?? oldWidget.attachment['attachment_id'] ?? '').toString();
    final newId = (widget.attachment['id'] ?? widget.attachment['attachment_id'] ?? '').toString();
    if (oldId != newId) {
      _loadFile();
    }
  }

  Future<void> _loadFile() async {
    final attId = (widget.attachment['id'] ?? widget.attachment['attachment_id'] ?? '').toString();
    final name = (widget.attachment['name'] ?? widget.attachment['file_name'] ?? 'image.png').toString();
    if (attId.isEmpty) {
      if (mounted) setState(() { _isLoading = false; _hasError = true; });
      return;
    }
    setState(() {
      _isLoading = true;
      _hasError = false;
    });
    try {
      final file = await widget.ensureCached(attId, name);
      if (!mounted) return;
      if (file != null && await file.exists()) {
        setState(() {
          _file = file;
          _isLoading = false;
          _hasError = false;
        });
      } else {
        setState(() {
          _isLoading = false;
          _hasError = true;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _isLoading = false;
          _hasError = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = (widget.attachment['name'] ?? widget.attachment['file_name'] ?? 'image.png').toString();
    final attId = (widget.attachment['id'] ?? widget.attachment['attachment_id'] ?? '').toString();
    final sizeBytes = (widget.attachment['size'] as num?)?.toInt() ??
        (widget.attachment['file_size'] as num?)?.toInt() ?? 0;
    final sizeStr = sizeBytes > 1024 * 1024
        ? '${(sizeBytes / (1024 * 1024)).toStringAsFixed(1)} МБ'
        : '${(sizeBytes / 1024).toStringAsFixed(1)} КБ';

    if (_file != null) {
      return Container(
        margin: const EdgeInsets.only(top: 6),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: widget.isMe
                ? Colors.white24
                : theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(11),
          child: Stack(
            children: [
              GestureDetector(
                onTap: () => widget.onPreview(attId, name),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxHeight: 280,
                    maxWidth: 320,
                    minWidth: 160,
                  ),
                  child: Image.file(
                    _file!,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => _buildFallback(theme, name, sizeStr, attId),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [Colors.black87, Colors.transparent],
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        sizeStr,
                        style: const TextStyle(
                          fontSize: 11,
                          color: Colors.white,
                          fontWeight: FontWeight.w500,
                          shadows: [Shadow(color: Colors.black54, blurRadius: 4)],
                        ),
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                            icon: const Icon(Icons.fullscreen_rounded, size: 20, color: Colors.white),
                            tooltip: 'Открыть нативно',
                            onPressed: () => widget.onPreview(attId, name),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                            icon: const Icon(Icons.download_rounded, size: 20, color: Colors.white),
                            tooltip: 'Скачать файл',
                            onPressed: () => widget.onSave(attId, name),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (_isLoading) {
      return Container(
        margin: const EdgeInsets.only(top: 6),
        width: 220,
        height: 140,
        decoration: BoxDecoration(
          color: widget.isMe
              ? Colors.white.withValues(alpha: 0.15)
              : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.8),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: widget.isMe
                ? Colors.white24
                : theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 26,
              height: 26,
              child: CircularProgressIndicator(
                strokeWidth: 2.5,
                color: widget.isMe ? Colors.white : theme.colorScheme.primary,
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: widget.isMe ? Colors.white : theme.colorScheme.onSurface,
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              sizeStr,
              style: TextStyle(
                fontSize: 11,
                color: widget.isMe ? Colors.white70 : theme.colorScheme.outline,
              ),
            ),
          ],
        ),
      );
    }

    return _buildFallback(theme, name, sizeStr, attId);
  }

  Widget _buildFallback(ThemeData theme, String name, String sizeStr, String attId) {
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: widget.isMe
            ? Colors.white.withValues(alpha: 0.15)
            : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: widget.isMe
              ? Colors.white24
              : theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: widget.isMe
                  ? Colors.white24
                  : theme.colorScheme.primaryContainer,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              Icons.image_outlined,
              size: 20,
              color: widget.isMe ? Colors.white : theme.colorScheme.primary,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: widget.isMe ? Colors.white : theme.colorScheme.onSurface,
                  ),
                ),
                Text(
                  _hasError ? 'Ошибка загрузки • Нажмите для повтора' : sizeStr,
                  style: TextStyle(
                    fontSize: 11,
                    color: _hasError
                        ? theme.colorScheme.error
                        : (widget.isMe ? Colors.white70 : theme.colorScheme.outline),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          if (_hasError)
            IconButton(
              icon: Icon(
                Icons.refresh_rounded,
                size: 20,
                color: widget.isMe ? Colors.white : theme.colorScheme.primary,
              ),
              tooltip: 'Повторить загрузку',
              onPressed: _loadFile,
            )
          else ...[
            IconButton(
              icon: Icon(
                Icons.visibility_outlined,
                size: 20,
                color: widget.isMe ? Colors.white : theme.colorScheme.primary,
              ),
              tooltip: 'Просмотр нативно',
              onPressed: () => widget.onPreview(attId, name),
            ),
            IconButton(
              icon: Icon(
                Icons.download_rounded,
                size: 20,
                color: widget.isMe ? Colors.white : theme.colorScheme.primary,
              ),
              tooltip: 'Скачать файл',
              onPressed: () => widget.onSave(attId, name),
            ),
          ],
        ],
      ),
    );
  }
}

class _ChatVideoAttachmentPreview extends StatefulWidget {
  final Map<String, dynamic> attachment;
  final bool isMe;
  final ApiClient? apiClient;
  final Future<File?> Function(String attId, String fileName, {List<int>? initialBytes}) ensureCached;
  final void Function(String attId, String fileName) onPreview;
  final void Function(String attId, String fileName) onSave;

  const _ChatVideoAttachmentPreview({
    required this.attachment,
    required this.isMe,
    required this.apiClient,
    required this.ensureCached,
    required this.onPreview,
    required this.onSave,
  });

  @override
  State<_ChatVideoAttachmentPreview> createState() => _ChatVideoAttachmentPreviewState();
}

class _ChatVideoAttachmentPreviewState extends State<_ChatVideoAttachmentPreview> {
  void _handlePlay() {
    final attId = (widget.attachment['id'] ?? widget.attachment['attachment_id'] ?? '').toString();
    final name = (widget.attachment['name'] ?? widget.attachment['file_name'] ?? 'video.mp4').toString();
    widget.onPreview(attId, name);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final name = (widget.attachment['name'] ?? widget.attachment['file_name'] ?? 'Видео').toString();
    final attId = (widget.attachment['id'] ?? widget.attachment['attachment_id'] ?? '').toString();
    final sizeBytes = (widget.attachment['size'] as num?)?.toInt() ??
        (widget.attachment['file_size'] as num?)?.toInt() ?? 0;
    final sizeStr = sizeBytes > 1024 * 1024
        ? '${(sizeBytes / (1024 * 1024)).toStringAsFixed(1)} МБ'
        : '${(sizeBytes / 1024).toStringAsFixed(1)} КБ';

    final ext = name.contains('.') ? name.split('.').last.toUpperCase() : 'VIDEO';

    return Container(
      margin: const EdgeInsets.only(top: 6),
      constraints: const BoxConstraints(
        maxWidth: 320,
        minWidth: 220,
        maxHeight: 180,
        minHeight: 130,
      ),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: widget.isMe
              ? [const Color(0xFF1E3A5F), const Color(0xFF122338)]
              : [const Color(0xFF1F2430), const Color(0xFF131720)],
        ),
        border: Border.all(
          color: widget.isMe
              ? Colors.white24
              : theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(11),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: _handlePlay,
            child: Stack(
              children: [
                const Positioned.fill(
                  child: Opacity(
                    opacity: 0.08,
                    child: Center(
                      child: Icon(
                        Icons.videocam_rounded,
                        size: 110,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
                Positioned(
                  top: 8,
                  left: 10,
                  right: 10,
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(4),
                          border: Border.all(color: Colors.white24, width: 0.5),
                        ),
                        child: Text(
                          ext,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 0.5,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            shadows: [Shadow(color: Colors.black87, blurRadius: 4)],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Center(
                  child: Container(
                    width: 52,
                    height: 52,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.black.withValues(alpha: 0.6),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.8), width: 2),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.4),
                          blurRadius: 10,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      size: 34,
                      color: Colors.white,
                    ),
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.bottomCenter,
                        end: Alignment.topCenter,
                        colors: [Colors.black87, Colors.transparent],
                      ),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.movie_outlined, size: 14, color: Colors.white70),
                            const SizedBox(width: 4),
                            Text(
                              sizeStr,
                              style: const TextStyle(
                                fontSize: 11,
                                color: Colors.white,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                              icon: const Icon(Icons.fullscreen_rounded, size: 20, color: Colors.white),
                              tooltip: 'Смотреть нативно',
                              onPressed: _handlePlay,
                            ),
                            const SizedBox(width: 4),
                            IconButton(
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                              icon: const Icon(Icons.download_rounded, size: 20, color: Colors.white),
                              tooltip: 'Скачать файл',
                              onPressed: () => widget.onSave(attId, name),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
