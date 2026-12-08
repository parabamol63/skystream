import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:skystream/core/domain/entity/multimedia_item.dart';
import 'package:skystream/core/extensions/extension_manager.dart';
import 'package:skystream/core/providers/device_info_provider.dart';
import 'package:skystream/core/router/app_router.dart';
import 'package:skystream/core/storage/episode_watch_repository.dart';
import 'package:skystream/core/storage/history_repository.dart';
import 'package:skystream/core/storage/settings_repository.dart';
import 'package:skystream/features/library/presentation/history_provider.dart';
import 'package:skystream/features/player/presentation/vlc/in_app_pip_host.dart';
import 'package:skystream/features/player/presentation/vlc/side_car_fetch.dart';
import 'package:skystream/features/player/presentation/vlc/source_check_provider.dart';
import 'package:skystream/features/player/presentation/vlc/vlc_player_controls.dart';
import 'package:skystream/features/settings/presentation/player_settings_provider.dart';
import 'package:skystream/features/tracking/data/sync_manager.dart';
import 'package:skystream/features/tracking/data/tracking_service.dart';
import 'package:skystream/l10n/generated/app_localizations.dart';
import 'package:vlc_player/vlc_player.dart';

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

  Future<GoRouter> pumpHostApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    late BuildContext homeContext;
    late GoRouter router;
    router = GoRouter(
      initialLocation: '/home',
      routes: <RouteBase>[
        GoRoute(
          path: '/home',
          builder: (context, state) {
            homeContext = context;
            return Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('home-page'),
                    ElevatedButton(
                      onPressed: () {
                        unawaited(
                          router.push(
                            kPlayerRoutePath,
                            extra: PlayerRouteExtra(
                              item: MultimediaItem(
                                title: 'Test Movie',
                                url: 'https://example.com/movie.mp4',
                                posterUrl: '',
                                provider: 'Remote',
                              ),
                              videoUrl: 'https://example.com/movie.mp4',
                            ),
                          ),
                        );
                      },
                      child: const Text('play-movie'),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
        GoRoute(
          path: kPlayerRoutePath,
          builder: (context, state) => PlayerRoute(
            $extra: state.extra! as PlayerRouteExtra,
          ).build(context, state),
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          deviceProfileProvider.overrideWithValue(
            const AsyncValue.data(DeviceProfile(isTv: false)),
          ),
          playerSettingsProvider.overrideWithBuild(
            (_, _) => const PlayerSettings(),
          ),
          activeProviderProvider.overrideWithValue(null),
          historyRepositoryProvider.overrideWithValue(NoHistory()),
          watchHistoryProvider.overrideWith(MuteWatchHistory.new),
          episodeWatchRepositoryProvider.overrideWithValue(QuietEpisodeWatch()),
          settingsRepositoryProvider.overrideWithValue(QuietSettings()),
          syncManagerProvider.overrideWithValue(
            SyncManager(const <TrackingService>[]),
          ),
          sideCarFetchProvider.overrideWithValue(servedSubtitle),
          sourceCheckProvider.overrideWithValue(answeringCheck),
        ],
        child: MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) =>
              InAppPipHost(router: router, child: child!),
        ),
      ),
    );
    await tester.pump();
    expect(homeContext.mounted, isTrue);

    await tester.tap(find.text('play-movie'));
    await settle(tester);

    // Emit the first decoded video frame so VlcPlayerControls renders.
    await sendEvent(tester, <String, Object?>{
      ...snapshot(position: 5000, duration: 120000),
      'videoSize': <String, Object?>{'width': 1920, 'height': 1080},
      'codedSize': <String, Object?>{'width': 1920, 'height': 1088},
    });
    await settle(tester);

    return router;
  }

  testWidgets(
    'minimizing to in-app PiP pops player route, keeps VlcPlayer alive, and restores cleanly',
    variant: texturePlatform,
    (tester) async {
      final router = await pumpHostApp(tester);

      expect(playerRouteIsOnTop(router), isTrue);
      expect(find.byType(VlcPlayer), findsOneWidget);
      expect(find.byType(VlcPlayerControls), findsOneWidget);

      final playerState = tester.state(find.byType(VlcPlayer));

      // Desktop PiP button minimizes into the in-app floating mini-player.
      final pipButton = find.byIcon(Icons.picture_in_picture_alt_rounded);
      expect(pipButton, findsOneWidget);
      await tester.tap(pipButton);
      await settle(tester);

      // Underlying home route is visible and interactive again.
      expect(playerRouteIsOnTop(router), isFalse);
      expect(find.text('home-page'), findsOneWidget);

      // Mini-player card appears at compact dimensions while keeping VLC mounted.
      final miniCard = find.byKey(const Key('in-app-pip-mini-card'));
      expect(miniCard, findsOneWidget);
      expect(tester.getSize(miniCard).width, lessThan(420));
      expect(
        tester.state(find.byType(VlcPlayer)),
        same(playerState),
        reason: 'In-app PiP must keep the native player mounted',
      );
      expect(find.byType(VlcPlayerControls), findsNothing);

      // Hovering reveals mini controls: Play/Pause, Expand, Close.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(miniCard));
      await tester.pump();
      expect(find.byKey(const Key('in-app-pip-expand')), findsOneWidget);
      expect(find.byKey(const Key('in-app-pip-close')), findsOneWidget);
      expect(find.byKey(const Key('in-app-pip-play-pause')), findsOneWidget);

      // Expanding returns full-screen /player without restarting VLC.
      await tester.tap(find.byKey(const Key('in-app-pip-expand')));
      await settle(tester);
      await mouse.removePointer();

      expect(playerRouteIsOnTop(router), isTrue);
      expect(find.byKey(const Key('in-app-pip-mini-card')), findsNothing);
      expect(tester.state(find.byType(VlcPlayer)), same(playerState));
      expect(find.byType(VlcPlayerControls), findsOneWidget);

      // Press keyboard shortcut I to minimize, then close via mini X button.
      await tester.sendKeyEvent(LogicalKeyboardKey.keyI);
      await settle(tester);
      expect(find.byKey(const Key('in-app-pip-mini-card')), findsOneWidget);

      final closeMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
      );
      await closeMouse.addPointer(
        location: tester.getCenter(find.byKey(const Key('in-app-pip-mini-card'))),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('in-app-pip-close')));
      await settle(tester);
      await closeMouse.removePointer();

      expect(find.byKey(const Key('in-app-pip-mini-card')), findsNothing);
      expect(find.byType(VlcPlayer), findsNothing);
      expect(find.text('home-page'), findsOneWidget);
    },
  );

  testWidgets(
    'dragging mini-player stays within viewport bounds',
    variant: texturePlatform,
    (tester) async {
      await pumpHostApp(tester);

      await tester.tap(find.byIcon(Icons.picture_in_picture_alt_rounded));
      await settle(tester);

      final miniCard = find.byKey(const Key('in-app-pip-mini-card'));
      expect(miniCard, findsOneWidget);

      final before = tester.getTopLeft(miniCard);
      // Drag aggressively toward top-left past screen edge; card must clamp inside.
      await tester.drag(miniCard, const Offset(-1400, -1000));
      await settle(tester);

      final after = tester.getTopLeft(miniCard);
      expect(after.dx, greaterThanOrEqualTo(16.0));
      expect(after.dy, greaterThanOrEqualTo(16.0));
      expect(after, isNot(equals(before)));

      await tester.pumpWidget(const SizedBox());
    },
  );
}
