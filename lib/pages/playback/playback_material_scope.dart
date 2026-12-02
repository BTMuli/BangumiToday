// Flutter imports:
// media_kit_video 2.0.1 still uses Flutter's original Material inherited
// widgets. Keep its theme and ink surface until that dependency migrates;
// material_ui's distinct Theme/Material types cannot satisfy those lookups.
// ignore: deprecated_member_use

// Flutter imports:
import 'package:flutter/material.dart' as legacy;
import 'package:flutter/widgets.dart';

/// Provides the legacy ancestors required by the locked video controls.
class PlaybackLegacyVideoMaterial extends StatelessWidget {
  const PlaybackLegacyVideoMaterial({
    super.key,
    required this.accentColor,
    required this.child,
  });

  final Color accentColor;
  final Widget child;

  @override
  Widget build(BuildContext context) => legacy.Theme(
    data: legacy.ThemeData(brightness: Brightness.dark, fontFamily: 'SMonoSC')
        .copyWith(
          colorScheme: legacy.ColorScheme.fromSeed(
            seedColor: accentColor,
            brightness: Brightness.dark,
          ),
        ),
    child: legacy.Material(color: const Color(0x00000000), child: child),
  );
}
