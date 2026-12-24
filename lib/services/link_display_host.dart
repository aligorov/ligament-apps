import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';

import '../models/link_display.dart';

int Function(int)? _nativeDisplay;
int _displayCommand(int op) {
  if (!Platform.isWindows) return -1;
  try {
    _nativeDisplay ??= ffi.DynamicLibrary.executable()
        .lookupFunction<ffi.Int32 Function(ffi.Int32), int Function(int)>(
            'ligament_link_display_v1');
    return _nativeDisplay!(op);
  } on ArgumentError {
    return -1; // Older interactive runner.
  }
}

/// One instance per worker, scoped to its authenticated control channel.
/// Command IDs strictly increase. Replaying a command only repeats its result.
class LinkDisplayHost {
  LinkDisplayHost({
    required this.permissions,
    required this.send,
    required this.onLocalExit,
    this.command = _displayCommand,
  });

  final LinkDisplayPermissions permissions;
  final void Function(Map<String, dynamic>) send;
  final void Function() onLocalExit;
  final int Function(int) command;
  LinkDisplayReport? _report;
  LinkDisplayReport? _busyRejection;
  Timer? _poll;
  Future<void>? _closing;
  bool _closed = false;
  LinkDisplayReason? _interruption;
  bool get busy => _poll != null;
  bool get pauseInput =>
      _closed || busy && _report?.phase != LinkDisplayPhase.active;

  void receive(Map<String, dynamic> data, {required bool ready}) {
    if (_closed) return;
    final id = data['command_id'];
    if (!validDisplayCommandId(id)) return;
    final previous = _report;
    if (data['type'] == 'display_heartbeat') {
      if (previous?.id != id || !busy) return;
      if (!ready) {
        interrupt(LinkDisplayReason.recorder);
      } else {
        _update(command(3));
        if (busy && identical(previous, _report)) send(_report!.toJson());
      }
      return;
    }
    if (data['type'] != 'display_set' || id is! int) return;
    final rejected = _busyRejection;
    if (rejected != null && id == rejected.id) {
      send(rejected.toJson());
      return;
    }
    if (previous != null && id <= previous.id) {
      if (id == previous.id) send(previous.toJson());
      return;
    }
    final mode = LinkDisplayMode.values.asNameMap()[data['mode']];
    if (mode == null) return;
    if (rejected != null && id < rejected.id) return;
    _busyRejection = null;
    if (mode != LinkDisplayMode.normal && busy) {
      // Switching always requires a confirmed return to normal first.
      _busyRejection = LinkDisplayReport(
          id, mode, LinkDisplayPhase.failed, LinkDisplayReason.interrupted);
      send(_busyRejection!.toJson());
      return;
    }
    _interruption = null;
    if (mode != LinkDisplayMode.normal &&
        (!permissions.allows(mode) || !ready)) {
      _publish(LinkDisplayReport(
          id,
          mode,
          LinkDisplayPhase.failed,
          permissions.allows(mode)
              ? LinkDisplayReason.recorder
              : LinkDisplayReason.denied));
      return;
    }
    if (mode == LinkDisplayMode.normal && !busy) {
      final uncertain = previous?.reason == LinkDisplayReason.wakeUnconfirmed;
      _publish(LinkDisplayReport(
          id,
          mode,
          uncertain ? LinkDisplayPhase.failed : LinkDisplayPhase.normal,
          uncertain ? LinkDisplayReason.wakeUnconfirmed : null));
      return;
    }
    _publish(LinkDisplayReport(
        id,
        mode,
        mode == LinkDisplayMode.normal
            ? LinkDisplayPhase.restoring
            : LinkDisplayPhase.pending));
    _poll ??= Timer.periodic(const Duration(milliseconds: 200), (_) {
      _update(command(-1));
    });
    _update(command(switch (mode) {
      LinkDisplayMode.normal => 0,
      LinkDisplayMode.privacy => 1,
      LinkDisplayMode.standby => 2,
    }));
  }

  void _publish(LinkDisplayReport report) {
    _report = report;
    send(report.toJson());
  }

  void _update(int result) {
    final previous = _report;
    if (previous == null || !busy) return;
    final restoring = previous.phase == LinkDisplayPhase.restoring;
    if (result == 3) return;
    if (result == 4) {
      // The Windows worker can initiate wake itself after a desktop change,
      // timeout or local exit. Pause input while Windows confirms the wake.
      if (!restoring) {
        _interruption = LinkDisplayReason.interrupted;
        _publish(LinkDisplayReport(
            previous.id, LinkDisplayMode.normal, LinkDisplayPhase.restoring));
      }
      return;
    }
    if (result == 1 || result == 2) {
      if (restoring || previous.phase == LinkDisplayPhase.active) return;
      final actual =
          result == 1 ? LinkDisplayMode.privacy : LinkDisplayMode.standby;
      if (actual != previous.mode) {
        interrupt(LinkDisplayReason.unconfirmed);
        return;
      }
      _publish(LinkDisplayReport(previous.id, actual, LinkDisplayPhase.active));
      return;
    }
    _poll?.cancel();
    _poll = null;
    final reason = switch (result) {
      0 => _interruption,
      -2 => LinkDisplayReason.localExit,
      -3 => LinkDisplayReason.interrupted,
      -4 => LinkDisplayReason.expired,
      -5 => LinkDisplayReason.unconfirmed,
      -6 => LinkDisplayReason.inputBlocked,
      -7 => LinkDisplayReason.wakeUnconfirmed,
      -8 => LinkDisplayReason.noConsole,
      _ => LinkDisplayReason.unavailable,
    };
    _publish(LinkDisplayReport(
        previous.id,
        LinkDisplayMode.normal,
        reason == null ? LinkDisplayPhase.normal : LinkDisplayPhase.failed,
        reason));
    if (reason == LinkDisplayReason.localExit) onLocalExit();
  }

  void interrupt(LinkDisplayReason reason) {
    if (!busy || _report?.phase == LinkDisplayPhase.restoring) return;
    _interruption = reason;
    _publish(LinkDisplayReport(
        _report!.id, LinkDisplayMode.normal, LinkDisplayPhase.restoring));
    _update(command(0));
  }

  Future<void> close() => _closing ??= _closeOnce();

  Future<void> _closeOnce() async {
    _closed = true;
    final wasBusy = busy;
    _poll?.cancel();
    _poll = null;
    if (!wasBusy || command(0) <= 0) return;

    // The Windows display thread needs up to 3 seconds to confirm wake.
    // Keep the worker alive until that result, with a bounded shutdown fallback.
    final stopped = Completer<void>();
    final deadline = Timer(const Duration(milliseconds: 3500), () {
      if (!stopped.isCompleted) stopped.complete();
    });
    final poll = Timer.periodic(const Duration(milliseconds: 50), (_) {
      if (command(-1) <= 0 && !stopped.isCompleted) stopped.complete();
    });
    try {
      await stopped.future;
    } finally {
      poll.cancel();
      deadline.cancel();
    }
  }
}
