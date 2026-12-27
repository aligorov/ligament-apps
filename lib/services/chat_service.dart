import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../api/client.dart';
import '../models/call_recording.dart';
import '../models/chat_models.dart';
import 'alert_service.dart';
import 'call_session_manager.dart';
import 'debug_log_service.dart';
import 'ws_service.dart' show ReconnectBackoff;

class ChatService extends ChangeNotifier {
  static final ChatService instance = ChatService._();
  ChatService._() {
    unawaited(initSettings());
  }

  List<ChatItem> _chats = const [];
  List<ChatContact> _contacts = const [];
  final Map<String, List<TopicItem>> _topics = {};
  final Map<String, List<ChatMessage>> _messages = {}; // key: "$chatId:$topicId"
  final Map<String, UserPresence> _presences = {};
  bool _isLoadingChats = false;
  final Set<String> _loadingMessages = {};
  int _accountGeneration = 0;
  bool _playSounds = true;
  bool _showNotifications = true;

  bool get playSounds => _playSounds;
  bool get showNotifications => _showNotifications;

  List<ChatItem> get chats => _chats;
  List<ChatContact> get contacts => _contacts;
  Map<String, UserPresence> get presences => _presences;
  bool get isLoadingChats => _isLoadingChats;

  UserPresence getPresence(String userId) {
    return _presences[userId] ??
        UserPresence(
          userId: userId,
          status: 'offline',
          isOnline: false,
          updatedAt: DateTime.now(),
        );
  }

  Future<void> loadPresences(ApiClient client) async {
    try {
      final session = _accountGeneration;
      final list = await client.getChatPresences();
      if (session != _accountGeneration) return;
      for (final raw in list) {
        final p = UserPresence.fromJson(raw);
        _presences[p.userId] = p;
      }
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.presences.failed', error: e);
    }
  }

  Future<void> setMyStatus(ApiClient client, String status, {String statusText = ''}) async {
    try {
      sendWs({
        'type': 'presence.set',
        'payload': {
          'status': status,
          'status_text': statusText,
        },
      });
      final session = _accountGeneration;
      final res = await client.setChatPresence(status: status, statusText: statusText);
      if (session != _accountGeneration) return;
      final p = UserPresence.fromJson(res);
      _presences[p.userId] = p;
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.presence_set.failed', error: e);
      rethrow;
    }
  }

  int get totalUnreadCount {
    var count = 0;
    for (final c in _chats) {
      count += c.unreadCount;
    }
    return count;
  }

  String? _activeChatId;
  int _activeTopicId = 0;
  String? _currentUsername;
  bool _isForeground = true;
  int _lastReceivedMessageId = 0;
  Timer? _secretExpiry;

  final Map<String, int> _peerReadPointer = {}; // "$chatId:$topicId" -> last_read_id собеседника
  final Map<String, String> _typingUsers = {}; // "$chatId:$topicId" -> senderId
  final Map<String, Timer> _typingTimers = {};
  final Map<String, DateTime> _lastTypingSentAt = {};

  String? get activeChatId => _activeChatId;
  bool get isForeground => _isForeground;
  String get currentUserId => _currentUsername ?? '';

  void _trackLastMessageId(int id) {
    if (id > _lastReceivedMessageId) {
      _lastReceivedMessageId = id;
    }
  }

  int getPeerReadPointer(String chatId, int topicId) =>
      _peerReadPointer['$chatId:$topicId'] ?? 0;

  String? getTypingUser(String chatId, int topicId) =>
      _typingUsers['$chatId:$topicId'];

  void sendTyping(String chatId, {int topicId = 0}) {
    if (chatId.isEmpty || !_isWsConnected) return;
    final key = '$chatId:$topicId';
    final now = DateTime.now();
    final prev = _lastTypingSentAt[key];
    if (prev != null && now.difference(prev) < const Duration(seconds: 2)) {
      return;
    }
    _lastTypingSentAt[key] = now;
    sendWs({
      'type': 'chat.typing',
      'chat_id': chatId,
      if (topicId > 0) 'topic_id': topicId,
    });
  }

  void setCurrentUser(String username) {
    final next = username.trim();
    final changed = _currentUsername != null && _currentUsername != next;
    _currentUsername = next;
    if (changed) _resetConnection(keepUser: true);
  }

  void joinChatRoom(String chatId) {
    if (chatId.isEmpty || _wsChannel == null || !_isWsConnected) return;
    sendWs({'type': 'room.join', 'chat_id': chatId});
  }

  void leaveChatRoom(String chatId) {
    if (chatId.isEmpty || _wsChannel == null || !_isWsConnected) return;
    sendWs({'type': 'room.leave', 'chat_id': chatId});
  }

  // Only the open topic can retain an already delivered one-time message.
  // Expiry is absolute, so receiving another page never renews it.
  bool _expireSecrets(String key, {String? reader, int through = 0}) {
    final active = key == '$_activeChatId:$_activeTopicId';
    if (active) {
      _secretExpiry?.cancel();
      _secretExpiry = null;
    }
    final messages = _messages[key];
    if (messages == null || !messages.any((m) => m.kind == 'secret')) return false;
    final now = DateTime.now();
    DateTime? next;
    final kept = messages.where((m) {
      if (m.kind != 'secret') return true;
      final ttl = m.secretTtlSeconds ?? 0;
      if (!active || !_isForeground || m.secretReadAt != null || ttl <= 0 ||
          ttl > 0x7fffffff || (reader != null && m.id <= through && reader != m.senderId)) {
        return false;
      }
      final deadline = m.createdAt.add(Duration(seconds: ttl));
      if (!deadline.isAfter(now)) return false;
      if (next == null || deadline.isBefore(next!)) next = deadline;
      return true;
    }).toList();
    if (next != null) {
      _secretExpiry = Timer(next!.difference(now), () {
        if (_expireSecrets(key)) notifyListeners();
      });
    }
    if (kept.length == messages.length) return false;
    _messages[key] = kept;
    return true;
  }

  void setForegroundState(bool isForeground) {
    if (_isForeground == isForeground) return;
    _isForeground = isForeground;
    final activeId = _activeChatId;
    if (activeId == null) return;
    if (_expireSecrets('$activeId:$_activeTopicId')) notifyListeners();
    if (isForeground) {
      joinChatRoom(activeId);
    } else {
      leaveChatRoom(activeId);
    }
  }

  void setActiveChat(String? chatId, [int? topicId]) {
    final prevChatId = _activeChatId;
    if (prevChatId != null && prevChatId != chatId) {
      leaveChatRoom(prevChatId);
    }
    final previousTopic = _activeTopicId;
    _activeChatId = chatId;
    _activeTopicId = topicId ?? 0;
    if (prevChatId != null && (prevChatId != chatId || previousTopic != _activeTopicId)) {
      _secretExpiry?.cancel();
      _secretExpiry = null;
      _expireSecrets('$prevChatId:$previousTopic');
    }
    if (chatId != null) {
      _updateLocalUnread(chatId, _activeTopicId);
      if (_isForeground) {
        joinChatRoom(chatId);
      }
    }
    notifyListeners();
  }

  List<TopicItem> getTopics(String chatId) => _topics[chatId] ?? const [];
  List<ChatMessage> getMessages(String chatId, int topicId) {
    final list = _messages['$chatId:$topicId'];
    if (list == null || list.isEmpty) return const [];
    var hasDupes = false;
    final seen = <int>{};
    for (final m in list) {
      if (m.id > 0 && !seen.add(m.id)) {
        hasDupes = true;
        break;
      }
    }
    if (!hasDupes) return list;
    final clean = <ChatMessage>[];
    final cleanSeen = <int>{};
    for (final m in list) {
      if (m.id > 0 && !cleanSeen.add(m.id)) continue;
      clean.add(m);
    }
    _messages['$chatId:$topicId'] = clean;
    return clean;
  }

  /// Фильтрует список диалогов по поисковому запросу и категории.
  static List<ChatItem> filterChatList(
    List<ChatItem> source, {
    String query = '',
    String category = 'all',
  }) {
    final cleanQuery = query.trim().toLowerCase();
    return source.where((c) {
      if (category == 'direct' && c.kind != 'direct') return false;
      if (category == 'forum' && !c.isForum) return false;
      if (category == 'unread' && c.unreadCount <= 0) return false;

      if (cleanQuery.isNotEmpty) {
        final matchesTitle = c.title.toLowerCase().contains(cleanQuery);
        final matchesPeer = c.peerUserId.toLowerCase().contains(cleanQuery);
        final matchesDesc = c.description.toLowerCase().contains(cleanQuery);
        if (!matchesTitle && !matchesPeer && !matchesDesc) return false;
      }
      return true;
    }).toList();
  }

  Future<void> loadChats(ApiClient client) async {
    final session = _accountGeneration;
    _isLoadingChats = true;
    notifyListeners();
    try {
      final list = await client.getChats();
      if (session != _accountGeneration) return;
      _chats = list.map(ChatItem.fromJson).toList();
      DebugLogService.instance.record('chat.chats.loaded', fields: {'count': _chats.length});
    } catch (e) {
      DebugLogService.instance.record('chat.chats.failed', error: e);
    } finally {
      if (session == _accountGeneration) {
        _isLoadingChats = false;
        notifyListeners();
      }
    }
  }

  void _sortTopics(String chatId) {
    final list = _topics[chatId];
    if (list == null || list.isEmpty) return;
    list.sort((a, b) {
      if (a.isPinned != b.isPinned) return b.isPinned ? 1 : -1;
      if (a.isGeneral != b.isGeneral) return b.isGeneral ? 1 : -1;
      return a.id.compareTo(b.id);
    });
  }

  Future<List<TopicItem>> loadTopics(
    ApiClient client,
    String chatId, {
    bool throwOnError = false,
  }) async {
    try {
      final session = _accountGeneration;
      final list = await client.getChatTopics(chatId);
      if (session != _accountGeneration) return [];
      final topics = list.map(TopicItem.fromJson).toList();
      _topics[chatId] = topics;
      _sortTopics(chatId);
      notifyListeners();
      return topics;
    } catch (e) {
      DebugLogService.instance.record('chat.topics.failed', error: e, fields: {'chat_id': chatId});
      if (throwOnError) rethrow;
      return [];
    }
  }

  Future<List<ChatContact>> loadContacts(ApiClient client) async {
    try {
      final session = _accountGeneration;
      final list = await client.getChatContacts();
      if (session != _accountGeneration) return [];
      _contacts = list.map(ChatContact.fromJson).toList();
      notifyListeners();
      return _contacts;
    } catch (e) {
      DebugLogService.instance.record('chat.contacts.failed', error: e);
      return [];
    }
  }

  Future<ChatItem> createDirectChat(ApiClient client, String targetUser, {String targetName = ''}) async {
    final session = _accountGeneration;
    final res = await client.createChat(
      kind: 'direct',
      targetUser: targetUser,
      targetName: targetName.isNotEmpty ? targetName : null,
    );
    final item = ChatItem.fromJson(res);
    if (session == _accountGeneration) await loadChats(client);
    return item;
  }

  Future<ChatItem> createGroupChat(
    ApiClient client, {
    required String title,
    String description = '',
    bool isForum = false,
  }) async {
    final session = _accountGeneration;
    final res = await client.createChat(
      kind: isForum ? 'forum' : 'group',
      title: title,
      description: description,
      isForum: isForum,
    );
    final item = ChatItem.fromJson(res);
    if (session == _accountGeneration) await loadChats(client);
    return item;
  }

  Future<void> loadMessages(
    ApiClient client,
    String chatId, {
    int topicId = 0,
    bool loadMore = false,
  }) async {
    final key = '$chatId:$topicId';
    if (_loadingMessages.contains(key)) return;

    final current = _messages[key] ?? const [];
    var beforeId = 0;
    if (loadMore && current.isNotEmpty) {
      // Самое старое сообщение находится в конце списка (reverse: true)
      beforeId = current.last.id;
    }

    final session = _accountGeneration;
    _loadingMessages.add(key);
    try {
      final list = await client.getChatMessages(
        chatId,
        topicId: topicId,
        beforeId: beforeId,
        limit: 40,
      );
      if (session != _accountGeneration) return;
      final fetched = list.map(ChatMessage.fromJson).toList();
      for (final m in fetched) {
        _trackLastMessageId(m.id);
      }
      // Сервер отдаёт сообщения по id ASC (хронологически: 1, 2, 3...)
      // В reverse: true списке индекс 0 должен быть самым НОВЫМ (последним по времени)
      // Поэтому разворачиваем пачку: индекс 0 = новейшее
      final reversedBatch = fetched.reversed.toList();

      if (loadMore) {
        // Добавляем старые сообщения в конец массива:
        // В reverse: true списке это не сдвигает текущую позицию скролла!
        final retained = _messages[key] ?? const [];
        final existingIds = retained.map((m) => m.id).where((id) => id > 0).toSet();
        final filteredBatch = reversedBatch.where((m) => !existingIds.contains(m.id)).toList();
        _messages[key] = [...retained, ...filteredBatch];
      } else {
        final seen = <int>{};
        final deduped = <ChatMessage>[];
        for (final m in reversedBatch) {
          if (m.id > 0 && !seen.add(m.id)) continue;
          deduped.add(m);
        }
        _messages[key] = deduped;
      }

      _expireSecrets(key);
      // A receipt ends access to a secret. Recheck visibility
      // after the request, in case the user switched topics or left the app.
      if (fetched.isNotEmpty && !loadMore && _isForeground &&
          chatId == _activeChatId && topicId == _activeTopicId) {
        final latest = fetched.last;
        unawaited(markRead(client, chatId, topicId, latest.id));
      }
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.messages.failed', error: e, fields: {'key': key});
    } finally {
      if (session == _accountGeneration) _loadingMessages.remove(key);
    }
  }

  Future<void> sendMessage(
    ApiClient client,
    String chatId, {
    int topicId = 0,
    required String body,
    String kind = 'text',
    int? replyToId,
    int? forwardMessageId,
    int? secretTtl,
    Map<String, dynamic>? metadata,
    List<String>? attachments,
    String? clientMsgId,
  }) async {
    final cMsgId = (clientMsgId != null && clientMsgId.isNotEmpty)
        ? clientMsgId
        : 'cmsg_${DateTime.now().microsecondsSinceEpoch}';
    try {
      final session = _accountGeneration;
      final res = await client.sendChatMessage(
        chatId,
        topicId: topicId,
        body: body,
        kind: kind,
        replyToId: replyToId,
        forwardMessageId: forwardMessageId,
        secretTtl: secretTtl,
        metadata: metadata,
        attachments: attachments,
        clientMsgId: cMsgId,
      );
      if (session != _accountGeneration) return;
      final sent = ChatMessage.fromJson(res);
      _trackLastMessageId(sent.id);
      final key = '$chatId:$topicId';
      final current = _messages[key] ?? const [];
      // Если сообщение уже доставлено через WebSocket (echo), не дублируем его в списке
      if (sent.id > 0 && current.any((m) => m.id == sent.id)) {
        return;
      }
      if (sent.clientMsgId.isNotEmpty &&
          current.any((m) => m.clientMsgId.isNotEmpty && m.clientMsgId == sent.clientMsgId)) {
        return;
      }
      // Новое сообщение вставляется на позицию 0 (самый низ экрана в reverse: true)
      _messages[key] = [sent, ...current];
      if (sent.kind == 'secret') _expireSecrets(key);
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.send.failed', error: e);
      rethrow;
    }
  }

  /// Удаление сообщения из чата (у всех или только у себя)
  Future<void> deleteMessage(
    ApiClient client,
    String chatId,
    int messageId, {
    int topicId = 0,
    bool forEveryone = false,
  }) async {
    try {
      final session = _accountGeneration;
      await client.deleteChatMessage(chatId, messageId, forEveryone: forEveryone);
      if (session != _accountGeneration) return;
      final key = '$chatId:$topicId';
      final current = _messages[key];
      if (current != null) {
        _messages[key] = current.where((m) => m.id != messageId).toList();
        notifyListeners();
      }
    } catch (e) {
      DebugLogService.instance.record('chat.delete.failed', error: e);
      rethrow;
    }
  }

  /// Редактирование текста сообщения
  Future<void> editMessage(
    ApiClient client,
    String chatId,
    int messageId, {
    int topicId = 0,
    required String body,
  }) async {
    try {
      final session = _accountGeneration;
      final res = await client.editChatMessage(chatId, messageId, body: body);
      if (session != _accountGeneration) return;
      final updated = ChatMessage.fromJson(res);
      final key = '$chatId:$topicId';
      final current = _messages[key];
      if (current != null) {
        _messages[key] = current.map((m) => m.id == messageId ? updated : m).toList();
        notifyListeners();
      }
    } catch (e) {
      DebugLogService.instance.record('chat.edit.failed', error: e);
      rethrow;
    }
  }

  /// Пересылка сообщения в другой чат / топик
  Future<void> forwardMessage(
    ApiClient client,
    String targetChatId, {
    int targetTopicId = 0,
    required ChatMessage originalMessage,
    String? clientMsgId,
  }) async {
    final cMsgId = clientMsgId ?? 'fwd_${DateTime.now().microsecondsSinceEpoch}';
    try {
      final session = _accountGeneration;
      final res = await client.sendChatMessage(
        targetChatId,
        topicId: targetTopicId,
        body: originalMessage.body,
        kind: originalMessage.kind,
        forwardMessageId: originalMessage.id,
        clientMsgId: cMsgId,
      );
      if (session != _accountGeneration) return;
      final sent = ChatMessage.fromJson(res);
      _trackLastMessageId(sent.id);
      final key = '$targetChatId:$targetTopicId';
      final current = _messages[key] ?? const [];
      if (sent.id > 0 && current.any((m) => m.id == sent.id)) {
        return;
      }
      if (sent.clientMsgId.isNotEmpty &&
          current.any((m) => m.clientMsgId.isNotEmpty && m.clientMsgId == sent.clientMsgId)) {
        return;
      }
      _messages[key] = [sent, ...current];
      if (sent.kind == 'secret') _expireSecrets(key);
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.forward.failed', error: e);
      rethrow;
    }
  }

  Future<String> sendAttachment(
    ApiClient client,
    String chatId, {
    int topicId = 0,
    required String fileName,
    required List<int> bytes,
  }) async {
    try {
      final session = _accountGeneration;
      final att = await client.uploadChatAttachment(chatId, bytes, fileName);
      if (session != _accountGeneration) return '';
      final attId = att['id'] as String? ?? '';
      final lowerName = fileName.toLowerCase();
      final isImage = lowerName.endsWith('.png') ||
          lowerName.endsWith('.jpg') ||
          lowerName.endsWith('.jpeg') ||
          lowerName.endsWith('.gif') ||
          lowerName.endsWith('.webp');
      final isVideo = lowerName.endsWith('.mp4') ||
          lowerName.endsWith('.mov') ||
          lowerName.endsWith('.webm') ||
          lowerName.endsWith('.mkv') ||
          lowerName.endsWith('.avi') ||
          lowerName.endsWith('.m4v');

      final kind = isImage ? 'image' : (isVideo ? 'video' : 'file');
      final body = isImage ? '📷 $fileName' : (isVideo ? '🎥 $fileName' : '📎 $fileName');

      await sendMessage(
        client,
        chatId,
        topicId: topicId,
        body: body,
        kind: kind,
        attachments: attId.isNotEmpty ? [attId] : null,
        metadata: {
          'attachments': [
            {
              'id': attId,
              'name': fileName,
              'size': bytes.length,
              'content_type': att['content_type'] ?? (isVideo ? 'video/mp4' : 'application/octet-stream'),
            }
          ]
        },
      );
      return attId;
    } catch (e) {
      DebugLogService.instance.record('chat.attachment.failed', error: e);
      rethrow;
    }
  }

  /// Создание новой темы форума
  Future<TopicItem> createTopic(
    ApiClient client,
    String chatId, {
    required String title,
    String iconEmoji = '💬',
  }) async {
    try {
      final session = _accountGeneration;
      final res = await client.createChatTopic(chatId, title: title, iconEmoji: iconEmoji);
      final newTopic = TopicItem.fromJson(res);
      if (session != _accountGeneration) return newTopic;
      final current = _topics[chatId] ?? const [];
      _topics[chatId] = [...current, newTopic];
      _sortTopics(chatId);
      notifyListeners();
      return newTopic;
    } catch (e) {
      DebugLogService.instance.record('chat.topic_create.failed', error: e);
      rethrow;
    }
  }

  /// Обновление параметров темы форума
  Future<TopicItem> updateTopic(
    ApiClient client,
    String chatId,
    int topicId, {
    String? title,
    String? iconEmoji,
    bool? isPinned,
    bool? isClosed,
  }) async {
    try {
      final session = _accountGeneration;
      final res = await client.updateChatTopic(
        chatId,
        topicId,
        title: title,
        iconEmoji: iconEmoji,
        isPinned: isPinned,
        isClosed: isClosed,
      );
      final updated = TopicItem.fromJson(res);
      if (session != _accountGeneration) return updated;
      final current = _topics[chatId];
      if (current != null) {
        _topics[chatId] = current.map((t) => t.id == updated.id ? updated : t).toList();
        _sortTopics(chatId);
        notifyListeners();
      }
      return updated;
    } catch (e) {
      DebugLogService.instance.record('chat.topic_update.failed', error: e);
      rethrow;
    }
  }

  /// Удаление темы форума
  Future<void> deleteTopic(
    ApiClient client,
    String chatId,
    int topicId,
  ) async {
    try {
      final session = _accountGeneration;
      await client.deleteChatTopic(chatId, topicId);
      if (session != _accountGeneration) return;
      final current = _topics[chatId];
      if (current != null) {
        _topics[chatId] = current.where((t) => t.id != topicId).toList();
        _messages.remove('$chatId:$topicId');
        notifyListeners();
      }
    } catch (e) {
      DebugLogService.instance.record('chat.topic_delete.failed', error: e);
      rethrow;
    }
  }

  void markLocalRead(String chatId, {int topicId = 0}) {
    _updateLocalUnread(chatId, topicId);
    notifyListeners();
  }

  Future<void> markRead(ApiClient client, String chatId, int topicId, int lastReadId) async {
    try {
      final session = _accountGeneration;
      await client.markChatRead(chatId, topicId, lastReadId);
      if (session != _accountGeneration) return;
      // Уменьшаем счетчик в UI локально
      _updateLocalUnread(chatId, topicId);
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.mark_read.failed', error: e);
    }
  }

  void _updateLocalUnread(String chatId, int topicId) {
    var clearedTopicUnread = 0;
    final topics = _topics[chatId];
    if (topics != null && topicId > 0) {
      _topics[chatId] = topics.map((t) {
        if (t.id == topicId && t.unreadCount > 0) {
          clearedTopicUnread = t.unreadCount;
          return t.copyWith(unreadCount: 0);
        }
        return t;
      }).toList();
    }

    _chats = _chats.map((c) {
      if (c.id != chatId) return c;
      if (c.isForum) {
        if (topicId <= 0 || clearedTopicUnread <= 0) return c;
        final remaining = (c.unreadCount - clearedTopicUnread).clamp(0, c.unreadCount);
        return ChatItem(
          id: c.id,
          kind: c.kind,
          title: c.title,
          description: c.description,
          avatarUrl: c.avatarUrl,
          isForum: c.isForum,
          isArchived: c.isArchived,
          unreadCount: remaining,
          updatedAt: c.updatedAt,
          peerUserId: c.peerUserId,
          myRole: c.myRole,
        );
      }
      if (c.unreadCount <= 0) return c;
      return ChatItem(
        id: c.id,
        kind: c.kind,
        title: c.title,
        description: c.description,
        avatarUrl: c.avatarUrl,
        isForum: c.isForum,
        isArchived: c.isArchived,
        unreadCount: 0,
        updatedAt: c.updatedAt,
        peerUserId: c.peerUserId,
        myRole: c.myRole,
      );
    }).toList();
  }

  Future<void> initSettings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _playSounds = prefs.getBool('chat_sound_enabled') ?? true;
      _showNotifications = prefs.getBool('chat_notifications_enabled') ?? true;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setPlaySounds(bool val) async {
    _playSounds = val;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('chat_sound_enabled', val);
    } catch (_) {}
  }

  Future<void> setShowNotifications(bool val) async {
    _showNotifications = val;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('chat_notifications_enabled', val);
    } catch (_) {}
  }

  Future<void> deleteChat(ApiClient client, String chatId) async {
    try {
      final session = _accountGeneration;
      await client.deleteChat(chatId);
      if (session != _accountGeneration) return;
      _chats = _chats.where((c) => c.id != chatId).toList();
      _messages.removeWhere((k, _) => k.startsWith('$chatId:'));
      notifyListeners();
    } catch (e) {
      DebugLogService.instance.record('chat.delete.failed', error: e, fields: {'chat_id': chatId});
      rethrow;
    }
  }

  WebSocketChannel? _wsChannel;
  late final String _wsClientId = _newWsClientId();

  String _newWsClientId() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }
  bool _isWsConnected = false;
  bool _isWsConnecting = false;
  Timer? _reconnectTimer;
  final ReconnectBackoff _reconnectBackoff = ReconnectBackoff();
  ApiClient? _lastClient;
  (String, String?)? _boundCredentials;
  final List<String> _pendingOutgoingWs = [];

  bool get isWsConnected => _isWsConnected;

  void _bindCallCallbacks() {
    ApiClient client() => _lastClient ?? (throw StateError('Chat disconnected'));
    CallSessionManager.instance.onReadRecording =
        (callId) => client().readCallRecording(callId);
    CallSessionManager.instance.onToggleRecording =
        (callId, {required record, bool isVideo = false}) =>
            client().toggleCallRecording(callId, record: record, isVideo: isVideo);
    CallSessionManager.instance.onSendRecordOffer =
        (intervalId, {required sdp}) =>
            client().sendCallRecordOffer(intervalId, sdp: sdp);
  }

  void _bindClient(ApiClient client) {
    // ApiClient is mutable. Comparing client references misses in-place
    // changes of server or token, including while a socket is connecting.
    final credentials = (client.baseUrl, client.token);
    if (_boundCredentials != null && _boundCredentials != credentials) {
      _resetConnection(keepUser: true);
    }
    _boundCredentials = credentials;
    _lastClient = client;
    _bindCallCallbacks();
  }

  void connectWebSocket(ApiClient client, {bool force = false}) {
    _bindClient(client);
    if (!force && (_isWsConnected || _isWsConnecting)) return;
    _reconnectBackoff.reset();
    unawaited(loadPresences(client));
    _connectWsInternal();
  }

  void ensureConnected([ApiClient? client, bool respectBackoff = false]) {
    final current = client ?? _lastClient;
    if (current == null) return;
    _bindClient(current);
    if (_isWsConnected || _isWsConnecting) return;
    if (respectBackoff && _reconnectTimer != null) return;
    _connectWsInternal();
  }

  void _markWsDisconnected() {
    _isWsConnected = false;
    CallSessionManager.instance.onSendSignal = null;
    CallSessionManager.instance.handleSignalingDisconnected();
  }

  void _connectWsInternal() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;

    final client = _lastClient;
    if (client == null || client.baseUrl.isEmpty) return;

    final wsBase = client.baseUrl
        .replaceFirst('http://', 'ws://')
        .replaceFirst('https://', 'wss://');
    final token = client.token ?? '';
    final lastIdParam = _lastReceivedMessageId > 0 ? '&last_message_id=$_lastReceivedMessageId' : '';
    final urlStr = '$wsBase/apps/chat/api/v1/ws?ws_client=$_wsClientId$lastIdParam';

    try {
      final uri = Uri.parse(urlStr);
      final headers = <String, String>{
        if (token.isNotEmpty) 'Authorization': 'Bearer $token',
      };

      _isWsConnecting = true;
      if (_isWsConnected) _markWsDisconnected();
      final prev = _wsChannel;
      _wsChannel = null;
      unawaited(prev?.sink.close());
      final ch = IOWebSocketChannel.connect(
        uri,
        headers: headers,
        pingInterval: const Duration(seconds: 15),
      );
      _wsChannel = ch;

      unawaited(ch.ready.then((_) {
        if (!identical(_wsChannel, ch)) return;
        _isWsConnecting = false;
        _isWsConnected = true;
        CallSessionManager.instance.onSendSignal = sendWebRTCSignal;
        _reconnectBackoff.reset();
        _flushPendingOutgoingWs();
        unawaited(CallSessionManager.instance.syncRecording());
        if (_activeChatId != null && _isForeground) {
          joinChatRoom(_activeChatId!);
          if (_lastClient != null) {
            unawaited(loadMessages(_lastClient!, _activeChatId!, topicId: _activeTopicId));
          }
        }
        notifyListeners();
      }).catchError((e) {
        if (!identical(_wsChannel, ch)) return;
        _isWsConnecting = false;
        _markWsDisconnected();
        notifyListeners();
        _scheduleReconnect();
      }));

      ch.stream.listen(
        (data) {
          if (!identical(_wsChannel, ch)) return;
          try {
            final str = data is List<int> ? utf8.decode(data) : data.toString();
            final lines = str.split('\n');
            for (final line in lines) {
              final trimmed = line.trim();
              if (trimmed.isEmpty) continue;
              final map = jsonDecode(trimmed) as Map<String, dynamic>;
              onWebSocketEvent(map);
            }
          } catch (e) {
            DebugLogService.instance.record('chat.ws.parse.failed', error: e);
          }
        },
        onError: (e) {
          if (!identical(_wsChannel, ch)) return;
          _isWsConnecting = false;
          _markWsDisconnected();
          notifyListeners();
          _scheduleReconnect();
        },
        onDone: () {
          if (!identical(_wsChannel, ch)) return;
          _isWsConnecting = false;
          _markWsDisconnected();
          notifyListeners();
          _scheduleReconnect();
        },
        cancelOnError: true,
      );
    } catch (e) {
      _isWsConnecting = false;
      _markWsDisconnected();
      _scheduleReconnect();
    }
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(_reconnectBackoff.nextDelay(), () => ensureConnected());
  }

  void disconnectWebSocket() => _resetConnection(keepUser: false);

  void _resetConnection({required bool keepUser}) {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _reconnectBackoff.reset();
    final ch = _wsChannel;
    _wsChannel = null;
    unawaited(ch?.sink.close());
    _lastClient = null;
    _boundCredentials = null;
    _accountGeneration++;
    _isLoadingChats = false;
    _secretExpiry?.cancel();
    _secretExpiry = null;
    _loadingMessages.clear();
    _messages.clear();
    _chats = const [];
    _topics.clear();
    _contacts = const [];
    _presences.clear();
    _isWsConnecting = false;
    // A name change without a Chat socket must not tear down other signaling.
    if (!keepUser || ch != null || _isWsConnected) _markWsDisconnected();
    _activeChatId = null;
    _activeTopicId = 0;
    if (!keepUser) {
      _currentUsername = null;
      _isForeground = true;
    }
    _lastReceivedMessageId = 0;
    _pendingOutgoingWs.clear();
    _peerReadPointer.clear();
    _typingUsers.clear();
    for (final timer in _typingTimers.values) {
      timer.cancel();
    }
    _typingTimers.clear();
    _lastTypingSentAt.clear();
    notifyListeners();
  }

  void _flushPendingOutgoingWs() {
    if (_wsChannel == null || !_isWsConnected || _pendingOutgoingWs.isEmpty) return;
    final items = List<String>.from(_pendingOutgoingWs);
    _pendingOutgoingWs.clear();
    for (final raw in items) {
      try {
        _wsChannel!.sink.add(raw);
      } catch (e) {
        DebugLogService.instance.record('chat.ws.flush.failed', error: e);
      }
    }
  }

  bool sendWs(Map<String, dynamic> data, {bool queueIfOffline = true}) {
    final encoded = jsonEncode(data);
    if (_wsChannel != null && _isWsConnected) {
      try {
        _wsChannel!.sink.add(encoded);
        return true;
      } catch (e) {
        DebugLogService.instance.record('chat.ws.send.failed', error: e);
        _markWsDisconnected();
      }
    }
    if (queueIfOffline) {
      if (_pendingOutgoingWs.length >= 64) {
        _pendingOutgoingWs.removeAt(0);
      }
      _pendingOutgoingWs.add(encoded);
    }
    ensureConnected();
    return false;
  }

  bool sendWebRTCSignal(String targetUserId, String chatId, Map<String, dynamic> payload) {
    return sendWs({
      'type': 'webrtc.signal',
      'chat_id': chatId,
      'target_id': targetUserId,
      'payload': payload,
    }, queueIfOffline: false);
  }

  void onWebSocketEvent(Map<String, dynamic> event) {
    final type = event['type'] as String?;
    if (type == 'presence.snapshot') {
      final payload = event['payload'] as Map<String, dynamic>?;
      final rawList = payload?['presences'] as List<dynamic>?;
      if (rawList != null) {
        for (final raw in rawList) {
          if (raw is Map<String, dynamic>) {
            final p = UserPresence.fromJson(raw);
            _presences[p.userId] = p;
          }
        }
        notifyListeners();
      }
    } else if (type == 'presence.update') {
      final payload = event['payload'] as Map<String, dynamic>?;
      final rawPresence = payload?['presence'] as Map<String, dynamic>?;
      if (rawPresence != null) {
        final p = UserPresence.fromJson(rawPresence);
        _presences[p.userId] = p;
        notifyListeners();
      }
    } else if (type == 'chat.notify') {
      // A one-time message is fetched only for the open conversation. Its
      // body and attachments must never appear in a system notification.
      final client = _lastClient;
      final payload = event['payload'] as Map<String, dynamic>?;
      final chatId = event['chat_id'] as String? ?? '';
      final topicId = (event['topic_id'] as num?)?.toInt() ?? 0;
      if (client == null || chatId.isEmpty || payload?['kind'] != 'secret') return;
      _trackLastMessageId((payload?['message_id'] as num?)?.toInt() ?? 0);
      if (_isForeground && chatId == _activeChatId && topicId == _activeTopicId) {
        unawaited(loadMessages(client, chatId, topicId: topicId));
      } else {
        unawaited(loadChats(client));
      }
    } else if (type == 'chat.message') {
      final payload = event['payload'] as Map<String, dynamic>?;
      final rawMsg = payload?['message'] as Map<String, dynamic>?;
      if (rawMsg != null) {
        final msg = ChatMessage.fromJson(rawMsg);
        _trackLastMessageId(msg.id);
        final key = '${msg.chatId}:${msg.topicId}';
        if (_typingUsers[key] == msg.senderId) {
          _typingTimers.remove(key)?.cancel();
          _typingUsers.remove(key);
        }
        final current = _messages[key] ?? const [];
        if (msg.id > 0 && current.any((m) => m.id == msg.id)) {
          return;
        }
        if (msg.clientMsgId.isNotEmpty &&
            current.any((m) => m.clientMsgId.isNotEmpty && m.clientMsgId == msg.clientMsgId)) {
          return;
        }
        _messages[key] = [msg, ...current];
        if (msg.kind == 'secret') _expireSecrets(key);

        final isMe = _currentUsername != null &&
            _currentUsername!.isNotEmpty &&
            msg.senderId.toLowerCase() == _currentUsername!.toLowerCase();
        final isViewingThisChat = _activeChatId == msg.chatId &&
            _activeTopicId == msg.topicId && _isForeground;

        if (!isViewingThisChat) {
          final hasChat = _chats.any((c) => c.id == msg.chatId);
          if (hasChat) {
            _chats = _chats.map((c) {
              if (c.id == msg.chatId) {
                return ChatItem(
                  id: c.id,
                  kind: c.kind,
                  title: c.title,
                  description: c.description,
                  avatarUrl: c.avatarUrl,
                  isForum: c.isForum,
                  isArchived: c.isArchived,
                  unreadCount: isMe ? c.unreadCount : c.unreadCount + 1,
                  updatedAt: msg.createdAt,
                  peerUserId: c.peerUserId,
                  myRole: c.myRole,
                );
              }
              return c;
            }).toList();
          } else if (_lastClient != null) {
            unawaited(loadChats(_lastClient!));
          }

          if (!isMe && _showNotifications) {
            final sender = msg.senderName.isNotEmpty ? msg.senderName : msg.senderId;
            final body = msg.kind == 'secret'
                ? 'Секретное сообщение'
                : msg.body.isNotEmpty ? msg.body : 'Новое сообщение';
            unawaited(
              AlertService.instance.triggerChatUnreadNotification(
                title: sender.isNotEmpty ? sender : 'Ligament Chat',
                body: body,
                chatId: msg.chatId,
              ),
            );
          }
        }
        if (_playSounds && !isMe) {
          SystemSound.play(SystemSoundType.alert);
        }
        notifyListeners();
      }
    } else if (type == 'chat.message_deleted') {
      final chatId = event['chat_id'] as String? ?? '';
      final topicId = (event['topic_id'] as num?)?.toInt() ?? 0;
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final msgId = (payload['message_id'] as num?)?.toInt();
      if (msgId != null) {
        final key = '$chatId:$topicId';
        final current = _messages[key];
        if (current != null) {
          _messages[key] = current.where((m) => m.id != msgId).toList();
          notifyListeners();
        }
      }
    } else if (type == 'chat.message_updated') {
      final chatId = event['chat_id'] as String? ?? '';
      final topicId = (event['topic_id'] as num?)?.toInt() ?? 0;
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final rawMsg = payload['message'] as Map<String, dynamic>?;
      if (rawMsg != null) {
        final updated = ChatMessage.fromJson(rawMsg);
        _trackLastMessageId(updated.id);
        final key = '$chatId:$topicId';
        final current = _messages[key];
        if (current != null) {
          _messages[key] = current.map((m) => m.id == updated.id ? updated : m).toList();
          notifyListeners();
        }
      }
    } else if (type == 'chat.topic_created') {
      final chatId = event['chat_id'] as String? ?? '';
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final rawTopic = payload['topic'] as Map<String, dynamic>?;
      if (chatId.isNotEmpty && rawTopic != null) {
        final newTopic = TopicItem.fromJson(rawTopic);
        final current = _topics[chatId] ?? const [];
        if (!current.any((t) => t.id == newTopic.id)) {
          _topics[chatId] = [...current, newTopic];
          _sortTopics(chatId);
          notifyListeners();
        }
      }
    } else if (type == 'chat.topic_updated') {
      final chatId = event['chat_id'] as String? ?? '';
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final rawTopic = payload['topic'] as Map<String, dynamic>?;
      if (chatId.isNotEmpty && rawTopic != null) {
        final updated = TopicItem.fromJson(rawTopic);
        final current = _topics[chatId];
        if (current != null) {
          _topics[chatId] = current.map((t) => t.id == updated.id ? updated : t).toList();
          _sortTopics(chatId);
          notifyListeners();
        }
      }
    } else if (type == 'chat.topic_deleted') {
      final chatId = event['chat_id'] as String? ?? '';
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final deletedId = (payload['topic_id'] as num?)?.toInt() ?? (event['topic_id'] as num?)?.toInt();
      if (chatId.isNotEmpty && deletedId != null) {
        final current = _topics[chatId];
        if (current != null) {
          _topics[chatId] = current.where((t) => t.id != deletedId).toList();
          _messages.remove('$chatId:$deletedId');
          notifyListeners();
        }
      }
    } else if (type == 'webrtc.signal') {
      final targetId = event['target_id'] as String? ?? '';
      final chatId = event['chat_id'] as String? ?? '';
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final signalType = payload['type'] as String?;
      if (signalType != 'offer' &&
          !CallSessionManager.instance.matchesCurrentSignal(chatId, targetId, payload['call_id'] as String?)) {
        return;
      }

      if (signalType == 'offer') {
        CallSessionManager.instance.handleIncomingOffer(
          fromUser: targetId,
          chatId: chatId,
          offerPayload: payload,
        );
      } else if (signalType == 'ringing') {
        CallSessionManager.instance.handleRinging(expiresAt: (payload['expires_at'] as num?)?.toInt());
      } else if (signalType == 'offline') {
        CallSessionManager.instance.handleOffline();
      } else if (signalType == 'busy') {
        CallSessionManager.instance.handleBusy();
      } else if (signalType == 'answer') {
        final sdp = payload['sdp'] as String? ?? '';
        if (sdp.isNotEmpty) {
          unawaited(CallSessionManager.instance.handleAnswer(sdp));
        }
      } else if (signalType == 'candidate') {
        final cand = payload['candidate'] as Map<String, dynamic>? ?? {};
        unawaited(CallSessionManager.instance.handleRemoteCandidate(cand));
      } else if (signalType == 'candidates') {
        final cands = payload['candidates'] as List<dynamic>? ?? [];
        for (final c in cands) {
          if (c is Map<String, dynamic>) {
            unawaited(CallSessionManager.instance.handleRemoteCandidate(c));
          } else if (c is Map) {
            unawaited(CallSessionManager.instance.handleRemoteCandidate(Map<String, dynamic>.from(c)));
          }
        }
      } else if (signalType == 'cancel') {
        final reason = payload['reason'] as String? ?? '';
        CallSessionManager.instance.handleCancel(reason: reason);
      } else if (signalType == 'hangup' || signalType == 'rejected') {
        CallSessionManager.instance.endCall(notifyPeer: false);
      }
    } else if (type == 'call.recording') {
      final payload = event['payload'];
      if (payload is! Map<String, dynamic>) return;
      try {
        CallSessionManager.instance.handleRecordingState(
          CallRecordingState.fromJson(payload),
        );
      } on FormatException {
        DebugLogService.instance.record('call.recording.invalid_event');
      }
    } else if (type == 'chat.read_pointer') {
      final chatId = event['chat_id'] as String? ?? '';
      final topicId = (event['topic_id'] as num?)?.toInt() ?? 0;
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final userId = payload['user_id'] as String? ?? '';
      final lastReadId = (payload['last_read_id'] as num?)?.toInt() ?? 0;
      if (chatId.isNotEmpty && lastReadId > 0 && userId.isNotEmpty) {
        final isMe = _currentUsername != null &&
            _currentUsername!.isNotEmpty &&
            userId.toLowerCase() == _currentUsername!.toLowerCase();
        if (isMe) {
          _updateLocalUnread(chatId, topicId);
          notifyListeners();
        } else {
          final key = '$chatId:$topicId';
          final removed = _expireSecrets(key, reader: userId, through: lastReadId);
          if (lastReadId > (_peerReadPointer[key] ?? 0)) {
            _peerReadPointer[key] = lastReadId;
            notifyListeners();
          } else if (removed) {
            notifyListeners();
          }
        }
      }
    } else if (type == 'chat.typing') {
      final chatId = event['chat_id'] as String? ?? '';
      final topicId = (event['topic_id'] as num?)?.toInt() ?? 0;
      final payload = event['payload'] as Map<String, dynamic>? ?? {};
      final userId = payload['user_id'] as String? ?? '';
      final isMe = _currentUsername != null &&
          _currentUsername!.isNotEmpty &&
          userId.toLowerCase() == _currentUsername!.toLowerCase();
      if (chatId.isNotEmpty && userId.isNotEmpty && !isMe) {
        final key = '$chatId:$topicId';
        _typingUsers[key] = userId;
        _typingTimers.remove(key)?.cancel();
        _typingTimers[key] = Timer(const Duration(seconds: 4), () {
          _typingUsers.remove(key);
          _typingTimers.remove(key);
          notifyListeners();
        });
        notifyListeners();
      }
    }
  }

  @visibleForTesting
  void setChatsForTest(List<ChatItem> chats) {
    _chats = chats;
    notifyListeners();
  }

  @visibleForTesting
  void setTopicsForTest(String chatId, List<TopicItem> topics) {
    _topics[chatId] = topics;
    notifyListeners();
  }

  @visibleForTesting
  void setMessagesForTest(String chatId, int topicId, List<ChatMessage> messages) {
    _messages['$chatId:$topicId'] = messages;
    notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    disconnectWebSocket();
  }
}
