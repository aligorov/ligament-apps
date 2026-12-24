enum LinkDisplayMode { normal, privacy, standby }

enum LinkDisplayPhase { pending, active, restoring, normal, failed }

enum LinkDisplayReason {
  unavailable,
  localExit,
  interrupted,
  expired,
  unconfirmed,
  inputBlocked,
  wakeUnconfirmed,
  noConsole,
  denied,
  recorder,
  videoLost,
  channelLost,
  timeout,
}

class LinkDisplayPermissions {
  const LinkDisplayPermissions({this.privacy = false, this.standby = false});

  factory LinkDisplayPermissions._flags(Object? flags) {
    if (flags is! Map) return const LinkDisplayPermissions();
    return LinkDisplayPermissions(
      privacy: flags['allow_display_privacy'] == true,
      standby: flags['allow_display_standby'] == true,
    );
  }

  factory LinkDisplayPermissions.catalog(Map<String, dynamic> host) {
    if (host['console_allowed'] != true ||
        !const {'work', 'maintenance'}.contains(host['console_profile'])) {
      return const LinkDisplayPermissions();
    }
    return LinkDisplayPermissions._flags(host);
  }

  // Catalog data is a hint for the picker only. Both peers re-check the
  // actual grants from Core, never the preference passed by the other side.
  factory LinkDisplayPermissions.session(Map<String, dynamic> session,
      {required bool host}) {
    if (session['session_kind'] != 'console' ||
        session['access_mode'] != 'control' ||
        session['access_type'] != 'unattended' ||
        (host && session['desktop_scope'] != 'system_console')) {
      return const LinkDisplayPermissions();
    }
    return LinkDisplayPermissions._flags(
        session[host ? 'dlp' : 'dlp_settings']);
  }

  final bool privacy;
  final bool standby;
  bool get available => privacy || standby;
  bool allows(LinkDisplayMode mode) => switch (mode) {
        LinkDisplayMode.normal => true,
        LinkDisplayMode.privacy => privacy,
        LinkDisplayMode.standby => standby,
      };
}

bool validDisplayCommandId(Object? value) =>
    value is int && value > 0 && value <= 0x7fffffff;

class LinkDisplayReport {
  const LinkDisplayReport(this.id, this.mode, this.phase, [this.reason]);
  final int id;
  final LinkDisplayMode mode;
  final LinkDisplayPhase phase;
  final LinkDisplayReason? reason;

  Map<String, dynamic> toJson() => {
        'type': 'display_state',
        'command_id': id,
        'mode': mode.name,
        'phase': phase.name,
        if (reason != null) 'reason': reason!.name,
      };

  static LinkDisplayReport? parse(Map<String, dynamic> data) {
    final id = data['command_id'];
    if (data['type'] != 'display_state' || !validDisplayCommandId(id)) {
      return null;
    }
    final mode = LinkDisplayMode.values.asNameMap()[data['mode']];
    final phase = LinkDisplayPhase.values.asNameMap()[data['phase']];
    final reason = LinkDisplayReason.values.asNameMap()[data['reason']];
    if (mode == null ||
        phase == null ||
        (phase == LinkDisplayPhase.failed) != (reason != null) ||
        (phase == LinkDisplayPhase.active && mode == LinkDisplayMode.normal) ||
        (phase == LinkDisplayPhase.normal && mode != LinkDisplayMode.normal)) {
      return null;
    }
    return LinkDisplayReport(id as int, mode, phase, reason);
  }
}
