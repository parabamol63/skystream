import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skystream/core/domain/entity/multimedia_item.dart';
import 'package:skystream/core/providers/device_info_provider.dart';
import 'package:skystream/features/settings/presentation/player_settings_provider.dart';

import 'fake_vlc_engine.dart';
import 'vlc_screen_harness.dart';

const MethodChannel _windowChannel = MethodChannel('window_manager');

void main() {
  late FakeVlcEngine engine;

  setUp(() {
    engine = FakeVlcEngine();
    installEngineMocks(engine: engine);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, (call) async {
          if (call.method == 'isFullScreen') return false;
          return null;
        });
  });

  tearDown(() {
    removeEngineMocks();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_windowChannel, null);
  });

  testWidgets(
    'pressing C toggles embedded subtitle track off and restores it',
    variant: texturePlatform,
    (tester) async {
      engine.subtitle = <Map<String, Object?>>[
        <String, Object?>{'id': -1, 'name': 'Disable'},
        <String, Object?>{'id': 2, 'name': 'English', 'language': 'eng'},
      ];
      engine.activeSubtitleId = 2;

      await pumpPlayer(
        tester,
        isTv: false,
        profile: const DeviceProfile(isTv: false),
        settings: const PlayerSettings(subtitleDefault: SubtitleDefault.auto),
      );
      engine.emit(<String, Object?>{
        ...snapshot(position: 5000, duration: 120000),
        'videoSize': <String, Object?>{'width': 1920, 'height': 1080},
        'codedSize': <String, Object?>{'width': 1920, 'height': 1088},
      });
      await tester.pump();
      await settle(tester);

      expect(engine.activeSubtitleId, 2);

      // Press C to turn subtitles off.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await settle(tester);
      expect(engine.activeSubtitleId, -1);
      expect(find.text('Subtitles: Off'), findsOneWidget);

      // Press C again to restore the previously active subtitle track.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await settle(tester);
      expect(engine.activeSubtitleId, 2);
      expect(find.text('Subtitles: English'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'pressing C toggles side-car subtitle off and restores it',
    variant: texturePlatform,
    (tester) async {
      await pumpPlayer(
        tester,
        isTv: false,
        profile: const DeviceProfile(isTv: false),
        settings: const PlayerSettings(subtitleDefault: SubtitleDefault.auto),
        preloadedStreams: <StreamResult>[
          StreamResult(
            url: 'https://example.com/movie.mp4',
            source: 'Primary',
            subtitles: <SubtitleFile>[
              SubtitleFile(
                url: 'https://example.com/english_cc.srt',
                label: 'English CC',
                lang: 'en',
              ),
            ],
          ),
        ],
      );
      engine.emit(<String, Object?>{
        ...snapshot(position: 1000, duration: 120000),
        'videoSize': <String, Object?>{'width': 1920, 'height': 1080},
        'codedSize': <String, Object?>{'width': 1920, 'height': 1088},
      });
      await tester.pump();
      await settle(tester);

      // Auto picked English CC side-car subtitle and rendered its cue
      // (SideCarSubtitleView renders outline + fill text widgets).
      expect(find.text('english_cc.srt'), findsWidgets);

      // Press C to turn side-car subtitle off.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await settle(tester);
      expect(find.text('english_cc.srt'), findsNothing);
      expect(find.text('Subtitles: Off'), findsOneWidget);

      // Press C again to turn English CC back on.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await settle(tester);
      expect(find.text('english_cc.srt'), findsWidgets);
      expect(find.text('Subtitles: English CC'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );
}
