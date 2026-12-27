import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/theme/accent_color_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'resetting the custom palette can collapse the hue slider to zero width',
    (tester) async {
      final value = ValueNotifier(
        const AppearanceSettings(accentMode: ThemeAccentMode.custom),
      );
      addTearDown(value.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ValueListenableBuilder(
                valueListenable: value,
                builder: (context, settings, _) => ZelunaAccentColorPicker(
                  settings: settings,
                  onChanged: (next) => value.value = next,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复黑白'));
      await tester.pumpAndSettle();
      expect(value.value.accentMode, ThemeAccentMode.monochrome);
    },
  );
}
