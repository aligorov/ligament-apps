/// Chat authorizes an interval, the local WebRTC connection reports delivery.
class CallRecordingState {
  final String callId;
  final bool enabled;
  final String? intervalId;
  final bool canRecord;
  final bool mandatory;
  final bool failed;

  const CallRecordingState(
    this.callId,
    this.enabled, {
    this.intervalId,
    this.canRecord = false,
    this.mandatory = false,
    this.failed = false,
  });

  factory CallRecordingState.fromJson(
    Map<String, dynamic> data, {
    String? requestedCall,
  }) {
    final call = data['call_id'] ?? requestedCall;
    final enabled = data['is_recorded'];
    final interval = data['recorder_session_id'];
    if (call is! String ||
        call.isEmpty ||
        (requestedCall != null && call != requestedCall) ||
        enabled is! bool ||
        (interval != null && interval is! String) ||
        (enabled && (interval is! String || interval.trim().isEmpty))) {
      throw const FormatException('Invalid call recording confirmation');
    }
    return CallRecordingState(
      call,
      enabled,
      intervalId: interval as String?,
      canRecord: data['can_record'] == true && data['mandatory'] != true,
      mandatory: data['mandatory'] == true,
      failed: data['recording_failed'] == true,
    );
  }
}
