/// Inbox entries carry meeting metadata directly. Live notifications put
/// the same fields inside data. The destination belongs to the active Core.
class MeetingNotification {
  const MeetingNotification._(this.uri, this.materials);

  final Uri uri;
  final bool materials;

  static final _id = RegExp(
    r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
    caseSensitive: false,
  );

  static MeetingNotification? parse(
    Map<String, Object?> notification,
    String? serverUrl,
  ) {
    final nested = notification['data'];
    final fields =
        nested is Map<Object?, Object?> && nested.containsKey('meeting_id')
            ? nested
            : notification;
    final id = fields['meeting_id'];
    final event = fields['meeting_event'];
    if ((fields['source'] ?? fields['topic']) != 'meet' ||
        id is! String ||
        !_id.hasMatch(id) ||
        id == '00000000-0000-0000-0000-000000000000' ||
        event is! String ||
        event.isEmpty) {
      return null;
    }
    final base = Uri.tryParse(serverUrl?.trim() ?? '');
    if (base == null ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment ||
        (base.scheme != 'https' &&
            !(base.scheme == 'http' &&
                const ['localhost', '127.0.0.1', '::1'].contains(base.host)))) {
      return null;
    }
    final prefix = base.path.replaceFirst(RegExp(r'/+$'), '');
    final uri = base.replace(
      path: '$prefix/me/chat',
      queryParameters: {'meeting_id': id.toLowerCase()},
    );
    return MeetingNotification._(uri, event == 'materials');
  }
}

/// Never place the one-time identity proof on the clipboard or in chat.
class MeetingLaunch {
  final String title;
  final Uri invitation;
  final String _ticket;
  const MeetingLaunch._(this.title, this.invitation, this._ticket);

  static final _path = RegExp(
    r'^/meet/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static final _token = RegExp(r'^[A-Za-z0-9_-]{43}$');

  static bool accepts(Uri base, Uri candidate) {
    if (!base.hasAuthority ||
        !candidate.hasAuthority ||
        !['http', 'https'].contains(base.scheme) ||
        candidate.scheme != base.scheme ||
        candidate.origin != base.origin ||
        candidate.hasQuery ||
        candidate.userInfo.isNotEmpty ||
        base.userInfo.isNotEmpty) {
      return false;
    }
    if (base.scheme != 'https' &&
        !['localhost', '127.0.0.1', '::1'].contains(base.host)) {
      return false;
    }
    return _path.hasMatch(candidate.path) &&
        _token.hasMatch(candidate.fragment);
  }

  factory MeetingLaunch.fromJson(Uri base, Object? data, {Uri? expected}) {
    if (data is! Map<String, dynamic>) {
      throw const FormatException('Invalid meeting');
    }
    final path = data['path'];
    final title = data['title'];
    final ticket = data['ticket'];
    final id = data['id'];
    if (title is! String ||
        title.trim().isEmpty ||
        path is! String ||
        id is! String ||
        ticket is! String ||
        !_token.hasMatch(ticket) ||
        !path.startsWith('/meet/')) {
      throw const FormatException('Invalid meeting');
    }
    final link = base.resolve(path);
    if (!accepts(base, link) ||
        link.pathSegments.last != id ||
        (expected != null && link != expected)) {
      throw const FormatException('Invalid meeting invitation');
    }
    return MeetingLaunch._(title, link, ticket);
  }

  Uri get browserUri =>
      invitation.replace(fragment: '${invitation.fragment}.$_ticket');
}
