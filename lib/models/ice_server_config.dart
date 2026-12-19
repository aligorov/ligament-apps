/// Decode the server-owned WebRTC configuration at the API or IPC boundary.
/// A successful empty list deliberately disables STUN/TURN configuration.
List<Map<String, dynamic>> decodeIceServers(Object? value) {
  if (value is! List || value.length > 32) {
    throw const FormatException('Invalid ICE server list');
  }
  final result = <Map<String, dynamic>>[];
  for (final entry in value) {
    if (entry is! Map) {
      throw const FormatException('Invalid ICE server entry');
    }
    final raw = entry['urls'];
    final List<Object?> urls;
    if (raw is String) {
      urls = [raw];
    } else if (raw is List) {
      urls = raw;
    } else {
      throw const FormatException('Invalid ICE server URLs');
    }
    if (urls.isEmpty || urls.length > 32) {
      throw const FormatException('Invalid ICE server URLs');
    }
    final normalized = <String>[];
    var needsCredentials = false;
    for (final rawUrl in urls) {
      if (rawUrl is! String || rawUrl.length > 2048) {
        throw const FormatException('Invalid ICE server URL');
      }
      final url = rawUrl.trim();
      final match = RegExp(
        r'^(stun|stuns|turn|turns):(\[[0-9a-fA-F:.]+\]|[a-zA-Z0-9_.-]+)(?::([0-9]+))?(?:\?transport=(udp|tcp))?$',
        caseSensitive: false,
      ).firstMatch(url);
      if (match == null) {
        throw const FormatException('Invalid ICE server URL');
      }
      final scheme = match.group(1)!.toLowerCase();
      final port = match.group(3);
      if (port != null &&
          ((int.tryParse(port) ?? 0) < 1 ||
              (int.tryParse(port) ?? 65536) > 65535)) {
        throw const FormatException('Invalid ICE server port');
      }
      if ((scheme == 'stuns' || scheme == 'turns') &&
          match.group(4)?.toLowerCase() == 'udp') {
        throw const FormatException('Invalid secure ICE transport');
      }
      needsCredentials |= scheme == 'turn' || scheme == 'turns';
      normalized.add('$scheme${url.substring(scheme.length)}');
    }
    final username = entry['username'];
    final credential = entry['credential'];
    if ((username != null && username is! String) ||
        (credential != null && credential is! String) ||
        (needsCredentials &&
            (username is! String ||
                username.isEmpty ||
                credential is! String ||
                credential.isEmpty))) {
      throw const FormatException('Invalid TURN credentials');
    }
    result.add({
      'urls': normalized,
      if (username is String && username.isNotEmpty) 'username': username,
      if (credential is String && credential.isNotEmpty)
        'credential': credential,
    });
  }
  return result;
}

/// Older config responses may omit ICE. Authenticated ICE responses use the
/// strict decoder directly, so errors cannot be mistaken for an empty policy.
List<Map<String, dynamic>> parseIceServersConfig(Map<String, dynamic>? config) {
  if (config == null || !config.containsKey('ice_servers')) return const [];
  try {
    return decodeIceServers(config['ice_servers']);
  } on FormatException {
    return const [];
  }
}
