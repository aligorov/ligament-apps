import 'package:flutter/material.dart';

import '../models/link_display.dart';
import '../services/link_display_controller.dart';

String displayTitle(bool ru) => ru ? 'Физические экраны' : 'Physical displays';

Future<LinkDisplayMode?> chooseLinkDisplay(
  BuildContext context, {
  required LinkDisplayPermissions permissions,
  required bool ru,
  bool connecting = false,
}) {
  var selected = LinkDisplayMode.normal;
  return showDialog<LinkDisplayMode>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, update) => AlertDialog(
        title: Text(displayTitle(ru)),
        scrollable: true,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
        content: SizedBox(
          width: 440,
          child: RadioGroup<LinkDisplayMode>(
            groupValue: selected,
            onChanged: (value) {
              if (value != null && permissions.allows(value)) {
                update(() => selected = value);
              }
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                RadioListTile<LinkDisplayMode>(
                  contentPadding: EdgeInsets.zero,
                  value: LinkDisplayMode.normal,
                  title: Text(ru ? 'Без изменений' : 'No change'),
                  subtitle: Text(ru
                      ? 'Изображение остаётся на ПК.'
                      : 'The desktop stays visible on the PC.'),
                ),
                if (permissions.privacy)
                  RadioListTile<LinkDisplayMode>(
                    contentPadding: EdgeInsets.zero,
                    value: LinkDisplayMode.privacy,
                    title: Text(ru ? 'Скрыть изображение' : 'Hide the desktop'),
                    subtitle: Text(ru
                        ? 'На всех экранах ПК появится уведомление о сеансе. Вы продолжите видеть рабочий стол. При блокировке или UAC режим отключится.'
                        : 'Show a local session notice on all displays. You keep seeing the desktop. Locking the PC or a UAC prompt ends this mode.'),
                  ),
                if (permissions.standby)
                  RadioListTile<LinkDisplayMode>(
                    contentPadding: EdgeInsets.zero,
                    value: LinkDisplayMode.standby,
                    title: Text(ru ? 'Режим ожидания' : 'Display standby'),
                    subtitle: Text(ru
                        ? 'После предупреждения Windows попытается погасить экраны. Мышь или клавиатура могут разбудить их, в том числе при удалённом вводе.'
                        : 'After a warning, Windows will request display sleep. Local or remote mouse and keyboard input can wake the screens.'),
                  ),
                if (selected != LinkDisplayMode.normal)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(ru
                        ? 'Только для этого сеанса. На ПК сочетание Ctrl+Alt+F11 завершит сеанс. Блокировка ввода будет недоступна.'
                        : 'This session only. Ctrl+Alt+F11 ends the session locally. Input blocking will be unavailable.'),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: Text(ru ? 'Отмена' : 'Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, selected),
            child: Text(connecting
                ? (ru ? 'Подключиться' : 'Connect')
                : (ru ? 'Применить' : 'Apply')),
          ),
        ],
      ),
    ),
  );
}

String _reason(LinkDisplayReason? reason, bool ru) => switch (reason) {
      LinkDisplayReason.denied =>
        ru ? 'Нет разрешения для этой консоли' : 'Console permission denied',
      LinkDisplayReason.recorder =>
        ru ? 'Запись ещё не готова' : 'Recording is not ready',
      LinkDisplayReason.noConsole => ru
          ? 'Нужен открытый рабочий стол физической консоли'
          : 'An unlocked physical console is required',
      LinkDisplayReason.localExit =>
        ru ? 'Сеанс завершён на ПК' : 'Session ended locally',
      LinkDisplayReason.interrupted => ru
          ? 'Режим экрана прерван на ПК'
          : 'Display mode interrupted on the PC',
      LinkDisplayReason.expired || LinkDisplayReason.timeout => ru
          ? 'ПК не подтвердил режим вовремя'
          : 'Display confirmation timed out',
      LinkDisplayReason.inputBlocked =>
        ru ? 'Сначала разблокируйте ввод на ПК' : 'Unblock local input first',
      LinkDisplayReason.videoLost => ru
          ? 'Нет новых кадров после переключения'
          : 'No new video frames after switching',
      LinkDisplayReason.channelLost => ru
          ? 'Потерян канал управления. Состояние экранов неизвестно'
          : 'Control channel lost. Display state unknown',
      LinkDisplayReason.wakeUnconfirmed => ru
          ? 'Возврат изображения не подтверждён'
          : 'Display wake not confirmed',
      LinkDisplayReason.unconfirmed => ru
          ? 'Windows не подтвердила режим экрана'
          : 'Windows did not confirm display mode',
      _ => ru
          ? 'Режим экрана недоступен на ПК'
          : 'Display mode unavailable on the PC',
    };

class LinkDisplayNotice extends StatelessWidget {
  const LinkDisplayNotice(
      {super.key, required this.controller, required this.ru});
  final LinkDisplayController controller;
  final bool ru;

  @override
  Widget build(BuildContext context) {
    if (!controller.visible) return const SizedBox.shrink();
    final colors = Theme.of(context).colorScheme;
    final failed = controller.phase == LinkDisplayPhase.failed;
    final message = switch (controller.phase) {
      LinkDisplayPhase.pending => ru
          ? 'Проверяем экраны и видео. Ввод приостановлен'
          : 'Checking displays and video. Input paused',
      LinkDisplayPhase.active => controller.mode == LinkDisplayMode.privacy
          ? (ru
              ? 'На экранах ПК показано уведомление о сеансе'
              : 'Local displays show a session notice')
          : (ru
              ? 'Windows сообщает, что экраны спят. Ввод может их разбудить'
              : 'Windows reports display standby. Input can wake the screens'),
      LinkDisplayPhase.restoring => ru
          ? 'Возвращаем изображение. Ввод приостановлен'
          : 'Restoring displays. Input paused',
      LinkDisplayPhase.failed => ru
          ? '${_reason(controller.reason, ru)}. Ввод на паузе. Экран ПК может быть виден.'
          : '${_reason(controller.reason, ru)}. Input paused. The local desktop may be visible.',
      LinkDisplayPhase.normal => '',
    };
    final foreground =
        failed ? colors.onErrorContainer : colors.onSecondaryContainer;
    return Material(
      color: failed ? colors.errorContainer : colors.secondaryContainer,
      child: SafeArea(
        top: false,
        bottom: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: double.infinity,
            maxHeight: MediaQuery.sizeOf(context).height * .60,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                Semantics(
                    liveRegion: true,
                    child: Text(message, style: TextStyle(color: foreground))),
                if (controller.phase != LinkDisplayPhase.restoring)
                  TextButton.icon(
                    style: TextButton.styleFrom(foregroundColor: foreground),
                    onPressed: () => controller.restore(),
                    icon: const Icon(Icons.monitor, size: 18),
                    label:
                        Text(ru ? 'Вернуть изображение' : 'Restore displays'),
                  ),
                if (failed)
                  TextButton(
                    style: TextButton.styleFrom(foregroundColor: foreground),
                    onPressed: controller.continueNormally,
                    child: Text(ru
                        ? 'Продолжить без скрытия'
                        : 'Continue without hiding'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
