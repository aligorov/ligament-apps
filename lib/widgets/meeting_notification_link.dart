import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/meeting.dart';
import '../services/auth_state.dart';

class MeetingNotificationLink extends StatelessWidget {
  const MeetingNotificationLink({
    super.key,
    required this.target,
    required this.notificationId,
  });

  final MeetingNotification target;
  final String notificationId;

  @override
  Widget build(BuildContext context) {
    final auth = context.read<AuthState>();
    final ru = auth.isRu;
    final label = target.materials
        ? (ru ? 'Открыть материалы' : 'Open materials')
        : (ru ? 'Открыть встречу' : 'Open meeting');
    void message(String text) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }

    return Row(
      children: [
        Expanded(
          child: FilledButton.icon(
            onPressed: () async {
              try {
                if (await launchUrl(target.uri,
                    mode: LaunchMode.externalApplication)) {
                  if (context.mounted && notificationId.isNotEmpty) {
                    await auth.markNotificationRead(notificationId);
                  }
                  return;
                }
              } on Exception {
                // The copy action stays available if there is no default browser.
              }
              message(ru
                  ? 'Не удалось открыть браузер. Скопируйте ссылку.'
                  : 'Could not open the browser. Copy the link instead.');
            },
            icon: const Icon(Icons.open_in_new_rounded, size: 18),
            label: Text(label, textAlign: TextAlign.center),
          ),
        ),
        const SizedBox(width: 4),
        IconButton.filledTonal(
          tooltip: ru ? 'Скопировать ссылку' : 'Copy link',
          icon: const Icon(Icons.copy_rounded, size: 18),
          onPressed: () async {
            try {
              await Clipboard.setData(
                  ClipboardData(text: target.uri.toString()));
              message(ru ? 'Ссылка скопирована' : 'Link copied');
            } on PlatformException {
              message(
                  ru ? 'Не удалось скопировать ссылку' : 'Could not copy link');
            }
          },
        ),
      ],
    );
  }
}
