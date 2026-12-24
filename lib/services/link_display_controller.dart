import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/link_display.dart';

/// Owns a single, non-persistent operator selection. Only an acknowledgement
/// for this command followed by *newly decoded* video enables remote input.
class LinkDisplayController extends ChangeNotifier {
  LinkDisplayController({
    required this.send,
    required this.decodedFrames,
    required this.audit,
    this.mode = LinkDisplayMode.normal,
  }) : phase = mode == LinkDisplayMode.normal
            ? LinkDisplayPhase.normal
            : LinkDisplayPhase.pending;

  final bool Function(Map<String, dynamic>) send;
  final Future<int?> Function() decodedFrames;
  final void Function(LinkDisplayReport) audit;
  LinkDisplayPermissions permissions = const LinkDisplayPermissions();
  LinkDisplayMode mode;
  LinkDisplayPhase phase;
  LinkDisplayReason? reason;
  int _id = 0;
  bool _configured = false;
  bool _checking = false;
  bool _hostActive = false;
  int? _frames;
  Timer? _deadline;
  Timer? _heartbeat;
  Timer? _video;
  Timer? _response;

  bool get pauseInput =>
      phase != LinkDisplayPhase.normal && phase != LinkDisplayPhase.active;
  bool get visible => phase != LinkDisplayPhase.normal;

  void configure(LinkDisplayPermissions value) {
    permissions = value;
    _configured = true;
    if (!permissions.allows(mode)) {
      _failure(LinkDisplayReason.denied);
    } else {
      notifyListeners();
    }
  }

  void ready() {
    if (_configured && _id == 0 && phase == LinkDisplayPhase.pending) {
      _request(mode);
    }
  }

  void select(LinkDisplayMode value) {
    if (value == LinkDisplayMode.normal) {
      restore();
    } else if (_configured && !visible && permissions.allows(value)) {
      _request(value);
    }
  }

  void _request(LinkDisplayMode value, [LinkDisplayReason? failure]) {
    _cancelTimers();
    final id = ++_id;
    mode = value;
    phase = value == LinkDisplayMode.normal
        ? LinkDisplayPhase.restoring
        : LinkDisplayPhase.pending;
    reason = failure;
    _publish();
    if (!send({'type': 'display_set', 'mode': mode.name, 'command_id': id})) {
      _failure(LinkDisplayReason.channelLost);
      return;
    }
    _deadline =
        Timer(Duration(seconds: value == LinkDisplayMode.normal ? 5 : 12), () {
      if (value == LinkDisplayMode.normal) {
        _failure(LinkDisplayReason.wakeUnconfirmed);
      } else {
        restore(LinkDisplayReason.timeout);
      }
    });
    if (value == LinkDisplayMode.normal) return;
    _heartbeat = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!send({'type': 'display_heartbeat', 'command_id': id})) {
        _failure(LinkDisplayReason.channelLost);
        return;
      }
      if (_hostActive) unawaited(_checkVideo(id));
    });
  }

  void receive(Map<String, dynamic> data) {
    final report = LinkDisplayReport.parse(data);
    if (report == null ||
        report.id != _id ||
        !visible ||
        phase == LinkDisplayPhase.failed) {
      return;
    }
    if (report.phase == LinkDisplayPhase.failed) {
      _failure(report.reason!);
      return;
    }
    if (report.phase == LinkDisplayPhase.normal) {
      if (phase != LinkDisplayPhase.restoring || reason != null) {
        _failure(reason ?? LinkDisplayReason.interrupted);
        return;
      }
      _cancelTimers();
      mode = LinkDisplayMode.normal;
      phase = LinkDisplayPhase.normal;
      _publish();
      return;
    }
    if (report.phase == LinkDisplayPhase.restoring) {
      if (phase != LinkDisplayPhase.restoring) {
        _cancelTimers();
        phase = LinkDisplayPhase.restoring;
        reason = LinkDisplayReason.interrupted;
        _deadline = Timer(const Duration(seconds: 5),
            () => _failure(LinkDisplayReason.wakeUnconfirmed));
        _publish();
      }
      return;
    }
    if (report.mode != mode || phase == LinkDisplayPhase.restoring) return;
    if (report.phase != LinkDisplayPhase.active) return;
    _response?.cancel();
    _response = Timer(
        const Duration(seconds: 7), () => restore(LinkDisplayReason.timeout));
    if (_hostActive) return;
    _hostActive = true;
    _deadline?.cancel();
    _watchVideo();
    unawaited(_checkVideo(_id));
  }

  void _watchVideo() {
    _video?.cancel();
    _video = Timer(
        const Duration(seconds: 7), () => restore(LinkDisplayReason.videoLost));
  }

  Future<void> _checkVideo(int id) async {
    if (_checking) return;
    _checking = true;
    try {
      final count = await decodedFrames().timeout(const Duration(seconds: 2));
      if (id != _id || !_hostActive || count == null) return;
      final previous = _frames;
      _frames = count;
      if (previous == null || count <= previous) return;
      _watchVideo();
      if (phase == LinkDisplayPhase.pending) {
        phase = LinkDisplayPhase.active;
        _publish();
      }
    } catch (_) {
      // An unavailable counter cannot establish video continuity. The watchdog
      // restores the displays if no fresh sample arrives before its deadline.
    } finally {
      if (id == _id) _checking = false;
    }
  }

  void restore([LinkDisplayReason? failure]) {
    if (!visible || phase == LinkDisplayPhase.restoring) return;
    if (_id == 0) {
      mode = LinkDisplayMode.normal;
      phase = LinkDisplayPhase.normal;
      reason = null;
      notifyListeners();
      return;
    }
    _request(LinkDisplayMode.normal, failure);
  }

  void disconnect() {
    if (!visible || phase == LinkDisplayPhase.failed) return;
    _failure(LinkDisplayReason.channelLost);
  }

  // A failed request never silently falls back to a visible desktop.
  void continueNormally() {
    if (phase != LinkDisplayPhase.failed) return;
    reason = null;
    mode = LinkDisplayMode.normal;
    phase = LinkDisplayPhase.normal;
    notifyListeners();
  }

  void _failure(LinkDisplayReason value) {
    _cancelTimers();
    phase = LinkDisplayPhase.failed;
    reason = value;
    _publish();
  }

  void _publish() {
    if (_id > 0) audit(LinkDisplayReport(_id, mode, phase, reason));
    notifyListeners();
  }

  void _cancelTimers() {
    _deadline?.cancel();
    _heartbeat?.cancel();
    _video?.cancel();
    _response?.cancel();
    _hostActive = false;
    _checking = false;
    _frames = null;
  }

  @override
  void dispose() {
    _cancelTimers();
    if (visible && phase != LinkDisplayPhase.restoring && _id > 0) {
      send({'type': 'display_set', 'command_id': ++_id, 'mode': 'normal'});
    }
    super.dispose();
  }
}
