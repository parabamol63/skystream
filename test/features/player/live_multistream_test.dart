import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vlc_player/vlc_player.dart';
import 'package:skystream/core/domain/entity/multimedia_item.dart';
import 'package:skystream/core/extensions/base_provider.dart';
import 'package:skystream/core/extensions/extension_manager.dart';
import 'package:skystream/features/player/presentation/vlc/live_multistream_pane.dart';

import 'vlc_screen_harness.dart';

class _FakeProvider extends SkyStreamProvider {
  _FakeProvider({
    required this.packageName,
    required this.name,
    required this.supportedTypes,
    this.home = const <String, List<MultimediaItem>>{},
    this.streams = const <StreamResult>[],
    this.detailsByUrl = const <String, MultimediaItem>{},
  });

  @override
  final String packageName;
  @override
  final String name;
  @override
  String get mainUrl => 'https://example.com';
  @override
  String get version => '1.0.0';
  @override
  List<String> get languages => const <String>['en'];
  @override
  final Set<ProviderType> supportedTypes;

  final Map<String, List<MultimediaItem>> home;
  final List<StreamResult> streams;
  final Map<String, MultimediaItem> detailsByUrl;

  @override
  Future<Map<String, List<MultimediaItem>>> getHome() async => home;

  @override
  Future<MultimediaItem> getDetails(String url) async =>
      detailsByUrl[url] ??
      MultimediaItem(title: 'Detail', url: url, posterUrl: '');

  @override
  Future<List<StreamResult>> loadStreams(String url) async => streams;

  @override
  Future<List<MultimediaItem>> search(
    String query, {
    CancelToken? cancelToken,
  }) async => const <MultimediaItem>[];
}

class _FakeExtensionManager extends ExtensionManager {
  _FakeExtensionManager(this._providers);

  final List<SkyStreamProvider> _providers;

  @override
  List<SkyStreamProvider> build() => _providers;
}

void main() {
  setUp(installEngineMocks);
  tearDown(removeEngineMocks);

  final movieProvider = _FakeProvider(
    packageName: 'ext.movie',
    name: 'Movie Extension',
    supportedTypes: const <ProviderType>{ProviderType.movie},
    streams: <StreamResult>[
      StreamResult(
        url: 'https://example.com/movie.mp4',
        source: 'Movie',
        providerName: 'ext.movie',
      ),
    ],
  );

  final mixedProvider = _FakeProvider(
    packageName: 'ext.mixed',
    name: 'Mixed Hub',
    supportedTypes: const <ProviderType>{
      ProviderType.movie,
      ProviderType.livestream,
    },
    home: <String, List<MultimediaItem>>{
      'VOD Movies': <MultimediaItem>[
        MultimediaItem(
          title: 'Random Movie',
          url: 'https://example.com/vod',
          posterUrl: '',
          contentType: MultimediaContentType.movie,
          provider: 'ext.mixed',
        ),
      ],
      'Live Matches': <MultimediaItem>[
        MultimediaItem(
          title: 'Mixed Live Derby',
          url: 'https://example.com/derby',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.mixed',
        ),
        MultimediaItem(
          title: 'Twitch Live Channel',
          url: 'https://www.twitch.tv/__discover_channel__/strogo',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.mixed',
        ),
      ],
    },
    detailsByUrl: <String, MultimediaItem>{
      'https://www.twitch.tv/__discover_channel__/strogo': MultimediaItem(
        title: 'Twitch Live Channel',
        url: 'https://www.twitch.tv/__discover_channel__/strogo',
        posterUrl: '',
        contentType: MultimediaContentType.series,
        provider: 'ext.mixed',
        episodes: [
          Episode(
            name: 'LIVE · 75.9K',
            url: 'https://www.twitch.tv/strogo',
            season: 1,
            episode: 1,
          ),
          Episode(
            name: 'VOD · Past Stream',
            url: 'https://www.twitch.tv/videos/123',
            season: 2,
            episode: 1,
          ),
        ],
      ),
    },
    streams: <StreamResult>[
      StreamResult(
        url: 'https://euc11.playlist.ttvnw.net/v1/playlist/test.m3u8',
        source: 'Twitch',
        providerName: 'ext.mixed',
      ),
    ],
  );

  final liveProvider = _FakeProvider(
    packageName: 'ext.live',
    name: 'Live Sports Extension',
    supportedTypes: const <ProviderType>{ProviderType.livestream},
    home: <String, List<MultimediaItem>>{
      'Football': <MultimediaItem>[
        MultimediaItem(
          title: 'Madrid vs Barcelona',
          url: 'https://example.com/football',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.live',
        ),
      ],
      'Cricket': <MultimediaItem>[
        MultimediaItem(
          title: 'India vs Pakistan',
          url: 'https://example.com/cricket',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.live',
        ),
        MultimediaItem(
          title: 'Multi Feed Match',
          url: 'https://example.com/multifeed',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.live',
        ),
      ],
    },
    detailsByUrl: <String, MultimediaItem>{
      'https://example.com/multifeed': MultimediaItem(
        title: 'Multi Feed Match',
        url: 'https://example.com/multifeed',
        posterUrl: '',
        contentType: MultimediaContentType.livestream,
        provider: 'ext.live',
        episodes: [
          Episode(
            name: 'Hindi Feed',
            url: 'https://example.com/feed-hi',
            season: 1,
            episode: 1,
          ),
          Episode(
            name: 'English Feed',
            url: 'https://example.com/feed-en',
            season: 1,
            episode: 2,
          ),
        ],
      ),
    },
    streams: <StreamResult>[
      StreamResult(
        url: ' https://example.com/live feed.m3u8|Referer=https://example.com ',
        source: 'Server 1',
        providerName: 'ext.live',
      ),
      StreamResult(
        url: 'https://example.com/backup.m3u8',
        source: 'Server 2',
        providerName: 'ext.live',
      ),
    ],
  );

  testWidgets(
    'Multi-Stream button is hidden for ordinary non-live extensions',
    (WidgetTester tester) async {
      await pumpPlayer(
        tester,
        isTv: false,
        item: MultimediaItem(
          title: 'Normal Movie',
          url: 'https://example.com/movie-page',
          posterUrl: '',
          contentType: MultimediaContentType.movie,
          provider: 'ext.movie',
        ),
        videoUrl: 'https://example.com/movie-page',
        preloadedStreams: <StreamResult>[
          StreamResult(
            url: 'https://example.com/movie.mp4',
            source: 'Movie',
            providerName: 'ext.movie',
          ),
        ],
        overrides: [
          extensionManagerProvider.overrideWith(
            () => _FakeExtensionManager([movieProvider, liveProvider]),
          ),
        ],
      );

      await sendEvent(tester, snapshot(position: 1000, duration: 10000));
      await settle(tester);

      expect(find.byTooltip('Multi-Stream'), findsNothing);

      await tester.pumpWidget(const SizedBox());
    },
    variant: texturePlatform,
  );

  testWidgets(
    'Mixed extensions hide Multi-Stream on VOD and filter non-live items in picker',
    (WidgetTester tester) async {
      await pumpPlayer(
        tester,
        isTv: false,
        item: MultimediaItem(
          title: 'Random Movie',
          url: 'https://example.com/vod',
          posterUrl: '',
          contentType: MultimediaContentType.movie,
          provider: 'ext.mixed',
        ),
        videoUrl: 'https://example.com/vod',
        preloadedStreams: <StreamResult>[
          StreamResult(
            url: 'https://example.com/vod.mp4',
            source: 'Movie',
            providerName: 'ext.mixed',
          ),
        ],
        overrides: [
          extensionManagerProvider.overrideWith(
            () => _FakeExtensionManager([mixedProvider]),
          ),
        ],
      );

      await sendEvent(tester, snapshot(position: 1000, duration: 10000));
      await settle(tester);
      expect(find.byTooltip('Multi-Stream'), findsNothing);

      await tester.pumpWidget(const SizedBox());

      // Now open a Twitch-style stream typed as series on the mixed extension.
      await pumpPlayer(
        tester,
        isTv: false,
        item: MultimediaItem(
          title: 'Mixed Live Derby',
          url: 'https://example.com/derby',
          posterUrl: '',
          contentType: MultimediaContentType.series,
          provider: 'ext.mixed',
        ),
        videoUrl: 'https://example.com/derby',
        preloadedStreams: <StreamResult>[
          StreamResult(
            url: 'https://euc11.playlist.ttvnw.net/v1/playlist/main.m3u8',
            source: 'Twitch',
            providerName: 'ext.mixed',
          ),
        ],
        overrides: [
          extensionManagerProvider.overrideWith(
            () => _FakeExtensionManager([mixedProvider]),
          ),
        ],
      );

      await sendEvent(tester, snapshot(position: 1000));
      await settle(tester);

      final multiBtn = find.byTooltip('Multi-Stream');
      expect(multiBtn, findsOneWidget);
      await tester.tap(multiBtn);
      await settle(tester);

      expect(find.text('Live Matches'), findsOneWidget);
      expect(find.text('VOD Movies'), findsNothing);
      expect(find.text('Random Movie'), findsNothing);

      // Tapping a Twitch/Kick channel with 1 LIVE + VODs auto-plays LIVE.
      await tester.tap(find.text('Twitch Live Channel'));
      await settle(tester);
      expect(find.textContaining('VOD · Past Stream'), findsNothing);
      expect(find.byTooltip('Change Channel'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
    variant: texturePlatform,
  );

  testWidgets(
    'Multi-Stream supports live categories, multi-feed picker, and backup servers',
    (WidgetTester tester) async {
      await pumpPlayer(
        tester,
        isTv: false,
        item: MultimediaItem(
          title: 'Madrid vs Barcelona',
          url: 'https://example.com/football',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.live',
        ),
        videoUrl: 'https://example.com/football',
        preloadedStreams: <StreamResult>[
          StreamResult(
            url: 'https://example.com/football.m3u8',
            source: 'Live',
            providerName: 'ext.live',
          ),
        ],
        overrides: [
          extensionManagerProvider.overrideWith(
            () => _FakeExtensionManager([movieProvider, liveProvider]),
          ),
        ],
      );

      await sendEvent(tester, snapshot(position: 1000));
      await settle(tester);

      final multiBtn = find.byTooltip('Multi-Stream');
      expect(multiBtn, findsOneWidget);

      await tester.tap(multiBtn);
      await settle(tester);

      expect(find.byType(LiveMultistreamPane), findsOneWidget);
      expect(find.text('Football'), findsOneWidget);
      expect(find.text('Cricket'), findsOneWidget);
      expect(find.text('Multi Feed Match'), findsOneWidget);

      // Multi-feed item should show feed selector before playing.
      await tester.tap(find.text('Multi Feed Match'));
      await settle(tester);

      expect(find.text('Hindi Feed'), findsOneWidget);
      expect(find.text('English Feed'), findsOneWidget);

      await tester.tap(find.text('Hindi Feed'));
      await settle(tester);

      expect(find.textContaining('Could not load stream'), findsNothing);
      expect(find.textContaining('Invalid stream URL'), findsNothing);
      expect(find.byTooltip('Change Channel'), findsOneWidget);
      expect(find.byTooltip('Next Server'), findsOneWidget);

      // Solo audio: unmuting right stream mutes primary and shows Listen Main.
      await tester.tap(find.byTooltip('Listen (Mute Main)'));
      await settle(tester);
      expect(find.text('Listen Main'), findsOneWidget);

      await tester.tap(find.text('Listen Main'));
      await settle(tester);
      expect(find.text('Listen Main'), findsNothing);

      // Expand right pane full-width and restore split cleanly.
      await tester.tap(find.byTooltip('Expand Slot'));
      await settle(tester);
      expect(find.byTooltip('Restore Split'), findsOneWidget);

      await tester.tap(find.byTooltip('Restore Split'));
      await settle(tester);
      expect(find.byTooltip('Expand Slot'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
    variant: texturePlatform,
  );

  testWidgets(
    'Multi-Stream grid scales dynamically from 2x1 to 2x2, 3x2, and 3x3 up to 9 streams',
    (WidgetTester tester) async {
      const viewport = Size(1280, 720);

      final two = MultiStreamGrid.compute(viewport, 2);
      expect(two.columns, 2);
      expect(two.rows, 1);
      expect(two.cells.length, 2);

      final four = MultiStreamGrid.compute(viewport, 4);
      expect(four.columns, 2);
      expect(four.rows, 2);
      expect(four.cells.length, 4);

      final six = MultiStreamGrid.compute(viewport, 6);
      expect(six.columns, 3);
      expect(six.rows, 2);
      expect(six.cells.length, 6);

      final nine = MultiStreamGrid.compute(viewport, 9);
      expect(nine.columns, 3);
      expect(nine.rows, 3);
      expect(nine.cells.length, 9);

      // Verify adding streams up to 9 (1 main + 8 extra) keeps primary alive
      // and lays out 2x1 -> 2x2 -> 3x2 -> 3x3 cells cleanly.
      await pumpPlayer(
        tester,
        isTv: false,
        panelPhysicalSize: viewport,
        item: MultimediaItem(
          title: 'Madrid vs Barcelona',
          url: 'https://example.com/football',
          posterUrl: '',
          contentType: MultimediaContentType.livestream,
          provider: 'ext.live',
        ),
        videoUrl: 'https://example.com/football',
        preloadedStreams: <StreamResult>[
          StreamResult(
            url: 'https://example.com/football.m3u8',
            source: 'Live',
            providerName: 'ext.live',
          ),
        ],
        overrides: [
          extensionManagerProvider.overrideWith(
            () => _FakeExtensionManager([liveProvider]),
          ),
        ],
      );

      await sendEvent(tester, snapshot(position: 1000));
      await settle(tester);

      final primaryPlayer = tester.state(find.byType(VlcPlayer));

      await tester.tap(find.byTooltip('Multi-Stream'));
      await settle(tester);

      // Select channel in slot 1 -> 2 streams (2x1).
      await tester.tap(find.text('Madrid vs Barcelona').last);
      await settle(tester);

      expect(find.byType(VlcPlayer), findsNWidgets(2));
      expect(tester.state(find.byType(VlcPlayer).first), same(primaryPlayer));
      final twoRect = tester.getRect(find.byType(VlcPlayer).first);
      expect(twoRect.width, closeTo(640, 0.5));
      expect(twoRect.height, closeTo(720, 0.5));

      // Slot control bar sits along the bottom edge, while toolbar sits top-right.
      expect(
        tester.getCenter(find.byTooltip('Reload Stream')).dy,
        greaterThan(600),
      );
      expect(
        tester.getCenter(find.byTooltip('Exit Multi-Stream')).dy,
        lessThan(80),
      );

      // Add extra slots 2..8 -> 2x2 (4 streams), 3x2 (6 streams), 3x3 (9 streams).
      for (var extra = 2; extra <= 8; extra++) {
        final addBtn = find.text('Add Stream');
        expect(addBtn, findsOneWidget);
        await tester.tap(addBtn);
        await settle(tester);

        await tester.tap(find.text('Madrid vs Barcelona').last);
        await settle(tester);

        final total = 1 + extra;
        expect(find.byType(VlcPlayer), findsNWidgets(total));
        expect(tester.state(find.byType(VlcPlayer).first), same(primaryPlayer));
        final primaryRect = tester.getRect(find.byType(VlcPlayer).first);
        if (total == 4) {
          // 2x2 grid
          expect(primaryRect.width, closeTo(640, 0.5));
          expect(primaryRect.height, closeTo(360, 0.5));
        } else if (total == 6) {
          // 3x2 grid
          expect(primaryRect.width, closeTo(1280 / 3, 0.5));
          expect(primaryRect.height, closeTo(360, 0.5));
        } else if (total == 9) {
          // 3x3 grid
          expect(primaryRect.width, closeTo(1280 / 3, 0.5));
          expect(primaryRect.height, closeTo(240, 0.5));
        }
      }
      expect(find.text('Add Stream'), findsNothing);

      await tester.pumpWidget(const SizedBox());
    },
    variant: texturePlatform,
  );
}
