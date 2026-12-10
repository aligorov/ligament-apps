import 'package:flutter/material.dart';

import 'global_call_overlay.dart';

/// Keeps the call above the Navigator and gives its tooltips an overlay.
class AppOverlayHost extends StatelessWidget {
  const AppOverlayHost({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Overlay.wrap(
        child: Stack(
          children: [child, const GlobalCallOverlayWidget()],
        ),
      );
}
