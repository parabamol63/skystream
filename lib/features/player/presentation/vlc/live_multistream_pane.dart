import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vlc_player/vlc_player.dart';

import '../../../../core/domain/entity/multimedia_item.dart';
import '../../../../core/extensions/base_provider.dart';
import '../../../../core/extensions/extension_manager.dart';
import '../../../../core/network/http_defaults.dart';
import '../../../../core/services/local_proxy_service.dart';
import '../../../../core/utils/app_utils.dart';
import '../../domain/clear_key.dart';
import '../../domain/media_options.dart'
    show kLiveCachingMs, kLiveDelayMs, playerInstanceOptions;
import '../../domain/stream_resolver.dart';
import '../player_debug_flags.dart';
import 'chrome_visibility_controller.dart';

/// Maximum number of additional live slots shown alongside the main player
/// (1 main + 8 extra = up to 9 streams in a 3x3 grid).
const int _kMaxExtraSlots = 8;

/// Computes symmetric grid cell rectangles for [totalStreams] (2 to 9).
/// Cell 0 belongs to the primary player; cells 1..N hold extra live slots.
class MultiStreamGrid {
  const MultiStreamGrid({
    required this.columns,
    required this.rows,
    required this.cells,
  });

  final int columns;
  final int rows;
  final List<Rect> cells;

  static MultiStreamGrid compute(Size viewport, int totalStreams) {
    final count = totalStreams.clamp(2, 1 + _kMaxExtraSlots);
    final portrait = viewport.height > viewport.width;
    final int cols;
    final int rows;
    if (count == 2) {
      cols = portrait ? 1 : 2;
      rows = portrait ? 2 : 1;
    } else if (count <= 4) {
      cols = 2;
      rows = 2;
    } else if (count <= 6) {
      cols = portrait ? 2 : 3;
      rows = portrait ? 3 : 2;
    } else {
      cols = 3;
      rows = 3;
    }

    final cellW = viewport.width / cols;
    final cellH = viewport.height / rows;
    final cells = List<Rect>.generate(count, (i) {
      final col = i % cols;
      final row = i ~/ cols;
      return Rect.fromLTWH(col * cellW, row * cellH, cellW, cellH);
    }, growable: false);
    return MultiStreamGrid(columns: cols, rows: rows, cells: cells);
  }
}

/// Adaptive resolution cap for secondary live streams based on total streams
/// active so CPU software decoding and network bandwidth stay smooth.
int _secondaryAdaptiveHeight(int totalStreams) {
  if (totalStreams >= 5) return 360;
  if (totalStreams >= 4) return 480;
  return 720;
}

/// Media options applied to secondary live slots.
List<String> _secondaryLiveMediaOptions({required int totalStreams}) {
  final maxHeight = _secondaryAdaptiveHeight(totalStreams);
  final caching = totalStreams >= 4 ? 3000 : kLiveCachingMs;
  return <String>[
    ':network-caching=$caching',
    ':adaptive-livedelay=$kLiveDelayMs',
    ':adaptive-maxheight=$maxHeight',
  ];
}

/// Side pane displayed inside [VlcPlayerScreen] when multi-stream mode is active
/// on a live-streaming extension.
///
/// Hosts 1–3 secondary live streams next to the primary player without altering
/// the primary player's widget tree or playback state. Uses the same pure-black
/// canvas and [chrome] auto-hide rhythm as the primary player so both sides
/// stay visually aligned and fade out cleanly during playback.
class LiveMultistreamPane extends ConsumerStatefulWidget {
  const LiveMultistreamPane({
    required this.initialProviderPackageName,
    required this.onExitMultiStream,
    this.homeCache,
    this.chrome,
    this.pausedForPip = false,
    this.primaryMuted = false,
    this.onSetPrimaryMuted,
    this.isPaneFocused = false,
    this.onTogglePaneFocus,
    this.onSetPaneFocused,
    this.onSlotCountChanged,
    super.key,
  });

  /// Package name of the extension currently playing in the primary player,
  /// selected by default in new slots.
  final String? initialProviderPackageName;

  /// Called when the user closes multi-stream mode or removes the last slot.
  final VoidCallback onExitMultiStream;

  /// Optional session-level cache shared with the host screen so toggling
  /// multi-stream off and back on keeps loaded categories instant.
  final Map<String, Map<String, List<MultimediaItem>>>? homeCache;

  /// Shared chrome visibility controller so right-side controls auto-hide and
  /// reveal together with the primary player's bars.
  final ChromeVisibilityController? chrome;

  /// When true (PiP mode), active secondary slots pause instead of disposing
  /// so returning from PiP resumes them without reloading.
  final bool pausedForPip;

  /// Whether the primary player is currently muted by multi-stream audio focus.
  final bool primaryMuted;

  /// Called when unmuting a secondary stream (or restoring primary audio) so
  /// only one match plays audio at a time.
  final ValueChanged<bool>? onSetPrimaryMuted;

  /// Whether the secondary pane is expanded to fill the full player width.
  final bool isPaneFocused;

  /// Toggles expanding/restoring the secondary pane across the full player.
  final VoidCallback? onTogglePaneFocus;

  /// Explicitly sets whether the primary player should be hidden/paused behind
  /// a focused secondary slot.
  final ValueChanged<bool>? onSetPaneFocused;

  /// Notifies the host whenever extra slot count changes (for grid sizing).
  final ValueChanged<int>? onSlotCountChanged;

  @override
  ConsumerState<LiveMultistreamPane> createState() =>
      _LiveMultistreamPaneState();
}

class _LiveMultistreamPaneState extends ConsumerState<LiveMultistreamPane> {
  final List<_LiveSlot> _slots = <_LiveSlot>[];
  late final Map<String, Map<String, List<MultimediaItem>>> _homeCache =
      widget.homeCache ?? <String, Map<String, List<MultimediaItem>>>{};
  int _nextSlotId = 1;
  int? _expandedSlotId;
  int? _hoveredSlotId;

  @override
  void initState() {
    super.initState();
    _addSlot();
  }

  @override
  void didUpdateWidget(LiveMultistreamPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pausedForPip != widget.pausedForPip) {
      _syncPipPauseState(widget.pausedForPip);
    }
  }

  @override
  void dispose() {
    for (final slot in _slots) {
      slot.dispose();
    }
    _slots.clear();
    super.dispose();
  }

  void _syncPipPauseState(bool pause) {
    for (final slot in _slots) {
      final controller = slot.controller;
      if (controller == null || !controller.isAttached) continue;
      if (pause) {
        if (controller.value.isPlaying) {
          slot.pausedByPip = true;
          unawaited(controller.pause().catchError((Object _) {}));
        }
      } else if (slot.pausedByPip) {
        slot.pausedByPip = false;
        unawaited(controller.play().catchError((Object _) {}));
      }
    }
  }

  void _addSlot() {
    if (_slots.length >= _kMaxExtraSlots) return;
    widget.chrome?.poke();
    setState(() {
      _expandedSlotId = null;
      _slots.add(
        _LiveSlot(
          id: _nextSlotId++,
          selectedProviderId: widget.initialProviderPackageName,
        ),
      );
    });
    if (widget.isPaneFocused) widget.onSetPaneFocused?.call(false);
    widget.onSlotCountChanged?.call(_slots.length);
  }

  void _removeSlot(int index) {
    if (index < 0 || index >= _slots.length) return;
    if (_slots.length == 1) {
      widget.onExitMultiStream();
      return;
    }
    final removed = _slots.removeAt(index);
    if (_expandedSlotId == removed.id) {
      _expandedSlotId = null;
      if (widget.isPaneFocused) widget.onSetPaneFocused?.call(false);
    }
    if (_hoveredSlotId == removed.id) {
      _hoveredSlotId = null;
    }
    if (!removed.muted && _slots.every((s) => s.muted)) {
      widget.onSetPrimaryMuted?.call(false);
    }
    setState(() {});
    widget.onSlotCountChanged?.call(_slots.length);
    removed.dispose();
  }

  void _toggleExpandSlot(int slotId) {
    widget.chrome?.poke();
    if (_slots.length == 1 && widget.onTogglePaneFocus != null) {
      widget.onTogglePaneFocus!.call();
      return;
    }
    final expanding = _expandedSlotId != slotId;
    setState(() {
      _expandedSlotId = expanding ? slotId : null;
    });
    widget.onSetPaneFocused?.call(expanding);
  }

  void _handleSoloAudio(int slotId, bool unmute) {
    widget.chrome?.poke();
    if (unmute) {
      for (final slot in _slots) {
        if (slot.id != slotId && !slot.muted) {
          slot.muted = true;
          final c = slot.controller;
          if (c != null && c.isAttached) {
            unawaited(c.setVolume(0).catchError((Object _) {}));
          }
        }
      }
      widget.onSetPrimaryMuted?.call(true);
    } else if (_slots.every((s) => s.muted)) {
      widget.onSetPrimaryMuted?.call(false);
    }
    if (mounted) setState(() {});
  }

  void _restoreMainAudio() {
    widget.chrome?.poke();
    for (final slot in _slots) {
      if (!slot.muted) {
        slot.muted = true;
        final c = slot.controller;
        if (c != null && c.isAttached) {
          unawaited(c.setVolume(0).catchError((Object _) {}));
        }
      }
    }
    widget.onSetPrimaryMuted?.call(false);
    if (mounted) setState(() {});
  }

  List<SkyStreamProvider> _liveProviders() {
    final all = ref.watch(extensionManagerProvider);
    final live = all
        .where((p) => p.supportedTypes.contains(ProviderType.livestream))
        .toList(growable: false);
    final preferred = widget.initialProviderPackageName;
    if (preferred == null || live.length <= 1) return live;
    final sorted = List<SkyStreamProvider>.from(live);
    sorted.sort((a, b) {
      final aMatch = a.packageName == preferred || a.name == preferred;
      final bMatch = b.packageName == preferred || b.name == preferred;
      if (aMatch == bMatch) return a.name.compareTo(b.name);
      return aMatch ? -1 : 1;
    });
    return sorted;
  }

  bool get _anyInteractiveOverlayOpen => _slots.any(
    (s) =>
        s.pickingChannel ||
        s.pendingEpisodes != null ||
        s.loadingStream ||
        s.errorMessage != null,
  );

  @override
  Widget build(BuildContext context) {
    final providers = _liveProviders();
    final expandedIndex = _expandedSlotId == null
        ? -1
        : _slots.indexWhere((s) => s.id == _expandedSlotId);
    final hasExpandedSlot = expandedIndex >= 0;
    final fullPaneMode =
        hasExpandedSlot || (widget.isPaneFocused && _slots.length == 1);

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        final grid = MultiStreamGrid.compute(viewport, 1 + _slots.length);

        final content = Stack(
          fit: StackFit.expand,
          children: [
            if (fullPaneMode) const ColoredBox(color: Colors.black),
            for (int i = 0; i < _slots.length; i++) ...[
              () {
                final slot = _slots[i];
                final isThisExpanded =
                    hasExpandedSlot ? i == expandedIndex : widget.isPaneFocused;
                final hidden = fullPaneMode && !isThisExpanded;
                final rect = fullPaneMode
                    ? (Offset.zero & viewport)
                    : grid.cells[i + 1];
                return Positioned.fromRect(
                  key: ValueKey<String>('slot_pos_${slot.id}'),
                  rect: rect,
                  child: Offstage(
                    offstage: hidden,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.black,
                        border: fullPaneMode
                            ? null
                            : Border.all(color: Colors.white12, width: 0.75),
                      ),
                      child: MouseRegion(
                        onEnter: (_) {
                          if (_hoveredSlotId != slot.id && mounted) {
                            setState(() => _hoveredSlotId = slot.id);
                          }
                        },
                        onExit: (_) {
                          if (_hoveredSlotId == slot.id && mounted) {
                            setState(() => _hoveredSlotId = null);
                          }
                        },
                        child: _LiveSlotView(
                          key: ValueKey<int>(slot.id),
                          slot: slot,
                          totalStreams: 1 + _slots.length,
                          providers: providers,
                          homeCache: _homeCache,
                          chrome: widget.chrome,
                          showBarOnChrome:
                              _hoveredSlotId == null || _hoveredSlotId == slot.id,
                          canExpand:
                              _slots.length > 1 || widget.onTogglePaneFocus != null,
                          isExpanded: _slots.length == 1
                              ? widget.isPaneFocused
                              : _expandedSlotId == slot.id,
                          onToggleExpand: () => _toggleExpandSlot(slot.id),
                          onSoloAudio: (unmute) =>
                              _handleSoloAudio(slot.id, unmute),
                          onChanged: () {
                            if (mounted) setState(() {});
                          },
                          onClose: () => _removeSlot(
                            _slots.indexWhere((s) => s.id == slot.id),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }(),
            ],
            // Multi-stream action bar anchored top-right cleanly away from
            // broadcast scoreboards (top-left) and per-slot bottom controls.
            if (!_anyInteractiveOverlayOpen)
              Positioned(
                top: 10,
                right: 12,
                child: _buildFloatingFooter(),
              ),
          ],
        );

        if (widget.chrome == null) return content;
        return MouseRegion(
          onHover: (_) => widget.chrome?.poke(),
          child: content,
        );
      },
    );
  }

  Widget _buildFloatingFooter() {
    Widget wrapOpacity(bool visible, Widget child) => IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: const Duration(milliseconds: 220),
        child: child,
      ),
    );

    final bar = Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: Colors.white12),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.primaryMuted) ...[
              TextButton.icon(
                onPressed: _restoreMainAudio,
                style: TextButton.styleFrom(
                  foregroundColor: Colors.lightBlueAccent,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.volume_up_rounded, size: 16),
                label: const Text(
                  'Listen Main',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
              ),
              const SizedBox(width: 4),
            ],
            if (_slots.length < _kMaxExtraSlots)
              TextButton.icon(
                onPressed: _addSlot,
                style: TextButton.styleFrom(
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                icon: const Icon(Icons.add_rounded, size: 16),
                label: const Text(
                  'Add Stream',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            if (_expandedSlotId != null)
              IconButton(
                tooltip: 'Show Grid',
                icon: const Icon(
                  Icons.close_fullscreen_rounded,
                  color: Colors.white70,
                  size: 18,
                ),
                constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
                padding: EdgeInsets.zero,
                onPressed: () {
                  widget.chrome?.poke();
                  _toggleExpandSlot(_expandedSlotId!);
                },
              ),
            IconButton(
              tooltip: 'Exit Multi-Stream',
              icon: const Icon(
                Icons.close_rounded,
                color: Colors.white70,
                size: 18,
              ),
              constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
              padding: EdgeInsets.zero,
              onPressed: widget.onExitMultiStream,
            ),
          ],
        ),
      ),
    );

    final chrome = widget.chrome;
    if (chrome == null) return bar;
    return ValueListenableBuilder<bool>(
      valueListenable: chrome,
      builder: (context, visible, _) => wrapOpacity(visible, bar),
    );
  }
}

class _LiveSlot {
  _LiveSlot({required this.id, this.selectedProviderId});

  final int id;
  String? selectedProviderId;
  VlcPlayerController? controller;
  VoidCallback? _controllerErrorListener;
  String? streamUrl;
  Uri? resolvedUri;
  Map<String, String> resolvedHeaders = const <String, String>{};
  String? title;
  bool muted = true;
  bool pausedByPip = false;
  bool loadingStream = false;
  bool pickingChannel = true;
  String? errorMessage;

  /// Multi-feed selection when an item exposes multiple streams/servers.
  MultimediaItem? pendingItem;
  List<Episode>? pendingEpisodes;

  /// Resolved candidates for failover and manual source switching.
  List<StreamResult> candidateStreams = const <StreamResult>[];
  int activeStreamIndex = 0;

  void disposeController() {
    final c = controller;
    final listener = _controllerErrorListener;
    controller = null;
    _controllerErrorListener = null;
    if (c != null && listener != null) {
      c.removeListener(listener);
    }
    c?.dispose();
  }

  void dispose() {
    disposeController();
  }
}

class _LiveSlotView extends ConsumerStatefulWidget {
  const _LiveSlotView({
    required this.slot,
    required this.totalStreams,
    required this.providers,
    required this.homeCache,
    required this.chrome,
    this.showBarOnChrome = true,
    required this.canExpand,
    required this.isExpanded,
    required this.onToggleExpand,
    required this.onSoloAudio,
    required this.onChanged,
    required this.onClose,
    super.key,
  });

  final _LiveSlot slot;
  final int totalStreams;
  final List<SkyStreamProvider> providers;
  final Map<String, Map<String, List<MultimediaItem>>> homeCache;
  final ChromeVisibilityController? chrome;
  final bool showBarOnChrome;
  final bool canExpand;
  final bool isExpanded;
  final VoidCallback onToggleExpand;
  final ValueChanged<bool> onSoloAudio;
  final VoidCallback onChanged;
  final VoidCallback onClose;

  @override
  ConsumerState<_LiveSlotView> createState() => _LiveSlotViewState();
}

class _LiveSlotViewState extends ConsumerState<_LiveSlotView> {
  final TextEditingController _searchController = TextEditingController();
  bool _loadingCategories = false;
  String? _categoryError;
  String? _selectedCategory;
  List<MultimediaItem>? _searchResults;
  bool _searching = false;
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    _ensureProviderSelected();
    if (widget.slot.pickingChannel) {
      unawaited(_loadHomeForSelected());
    }
  }

  @override
  void didUpdateWidget(_LiveSlotView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_selectedProvider == null && widget.providers.isNotEmpty) {
      _ensureProviderSelected();
      if (widget.slot.pickingChannel) {
        unawaited(_loadHomeForSelected());
      }
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  SkyStreamProvider? get _selectedProvider {
    final providers = widget.providers;
    if (providers.isEmpty) return null;
    final id = widget.slot.selectedProviderId;
    if (id != null) {
      final match = providers.firstWhereOrNull(
        (p) => p.packageName == id || p.name == id,
      );
      if (match != null) return match;
    }
    return providers.first;
  }

  void _ensureProviderSelected() {
    final p = _selectedProvider;
    if (p != null) {
      widget.slot.selectedProviderId = p.packageName;
    }
  }

  /// For mixed movie+live extensions, prefer items explicitly marked as
  /// livestream whenever any are present, while leaving pure-live or
  /// untyped extensions unfiltered so poorly-typed feeds stay visible.
  Map<String, List<MultimediaItem>> _filterHomeSections(
    SkyStreamProvider provider,
    Map<String, List<MultimediaItem>> raw,
  ) {
    if (provider.supportedTypes.length <= 1) return raw;
    final hasExplicitLive = raw.values
        .expand((list) => list)
        .any((item) => item.contentType == MultimediaContentType.livestream);
    if (!hasExplicitLive) return raw;

    final filtered = <String, List<MultimediaItem>>{};
    for (final entry in raw.entries) {
      final liveOnly = entry.value
          .where((item) => item.contentType == MultimediaContentType.livestream)
          .toList(growable: false);
      if (liveOnly.isNotEmpty) {
        filtered[entry.key] = liveOnly;
      }
    }
    return filtered.isEmpty ? raw : filtered;
  }

  List<MultimediaItem> _filterSearchItems(
    SkyStreamProvider provider,
    List<MultimediaItem> raw,
  ) {
    if (provider.supportedTypes.length <= 1) return raw;
    final liveOnly = raw
        .where((item) => item.contentType == MultimediaContentType.livestream)
        .toList(growable: false);
    return liveOnly.isNotEmpty ? liveOnly : raw;
  }

  Future<void> _loadHomeForSelected({bool forceRefresh = false}) async {
    final provider = _selectedProvider;
    if (provider == null) return;
    if (!forceRefresh && widget.homeCache.containsKey(provider.packageName)) {
      final cached = widget.homeCache[provider.packageName]!;
      if (mounted) {
        setState(() {
          _loadingCategories = false;
          _categoryError = null;
          if (_selectedCategory != null && !cached.containsKey(_selectedCategory)) {
            _selectedCategory = null;
          }
        });
      }
      return;
    }

    final gen = ++_loadGeneration;
    setState(() {
      _loadingCategories = true;
      _categoryError = null;
      _selectedCategory = null;
      _searchResults = null;
    });

    try {
      final rawHome = await provider.getHome();
      if (!mounted || gen != _loadGeneration) return;
      final home = _filterHomeSections(provider, rawHome);
      widget.homeCache[provider.packageName] = home;
      setState(() {
        _loadingCategories = false;
        _categoryError = home.isEmpty ? 'No live categories found.' : null;
      });
    } catch (e) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _loadingCategories = false;
        _categoryError = 'Failed to load channels: $e';
      });
    }
  }

  Future<void> _runSearch(String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _searchResults = null;
        _searching = false;
      });
      return;
    }
    final provider = _selectedProvider;
    if (provider == null || !provider.hasSearch) return;

    final gen = ++_loadGeneration;
    setState(() => _searching = true);
    try {
      final items = await provider.search(trimmed);
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _searchResults = _filterSearchItems(provider, items);
        _searching = false;
      });
    } catch (_) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        _searchResults = const <MultimediaItem>[];
        _searching = false;
      });
    }
  }

  Future<void> _playItem(SkyStreamProvider provider, MultimediaItem item) async {
    final slot = widget.slot;
    final gen = ++_loadGeneration;

    setState(() {
      slot.loadingStream = true;
      slot.pickingChannel = false;
      slot.pendingItem = null;
      slot.pendingEpisodes = null;
      slot.candidateStreams = const <StreamResult>[];
      slot.activeStreamIndex = 0;
      slot.errorMessage = null;
      slot.title = item.title;
    });
    widget.onChanged();

    try {
      MultimediaItem resolvedItem = item.copyWith(provider: provider.packageName);
      if (resolvedItem.episodes == null || resolvedItem.episodes!.isEmpty) {
        try {
          final detailed = await provider.getDetails(item.url);
          resolvedItem = detailed.copyWith(provider: provider.packageName);
        } catch (_) {
          // Some live providers use item.url directly without a details page.
        }
      }
      if (!mounted || gen != _loadGeneration) return;

      final episodes = resolvedItem.episodes ?? item.episodes;
      if (episodes != null && episodes.length > 1) {
        final liveFeeds = episodes
            .where((e) => e.name.trimLeft().toUpperCase().startsWith('LIVE'))
            .toList(growable: false);
        final hasVodOrClip = episodes.any((e) {
          final upper = e.name.trimLeft().toUpperCase();
          return upper.startsWith('VOD') || upper.startsWith('CLIP');
        });
        if (liveFeeds.length == 1 && hasVodOrClip) {
          await _resolveAndOpenUrls(
            resolvedItem: resolvedItem,
            candidateUrls: <String>[liveFeeds.first.url],
            fallbackDirectItem: item,
            title: item.title,
            gen: gen,
          );
          return;
        }
        setState(() {
          slot.loadingStream = false;
          slot.pendingItem = resolvedItem;
          slot.pendingEpisodes = episodes;
        });
        widget.onChanged();
        return;
      }

      final candidateUrls = <String>[];
      if (episodes != null && episodes.isNotEmpty) {
        for (final ep in episodes) {
          if (ep.url.trim().isNotEmpty) {
            candidateUrls.add(ep.url);
          }
        }
      } else if (resolvedItem.url.trim().isNotEmpty) {
        candidateUrls.add(resolvedItem.url);
      }

      await _resolveAndOpenUrls(
        resolvedItem: resolvedItem,
        candidateUrls: candidateUrls,
        fallbackDirectItem: item,
        title: item.title,
        gen: gen,
      );
    } catch (e) {
      if (!mounted || gen != _loadGeneration) return;
      setState(() {
        slot.loadingStream = false;
        slot.errorMessage = 'Could not load stream: $e';
      });
      widget.onChanged();
    }
  }

  Future<void> _playFeedEpisode(Episode episode) async {
    final slot = widget.slot;
    final item = slot.pendingItem;
    if (item == null) return;
    final gen = ++_loadGeneration;
    final feedTitle = episode.name.trim().isNotEmpty
        ? '${item.title} • ${episode.name}'
        : item.title;

    setState(() {
      slot.loadingStream = true;
      slot.pendingEpisodes = null;
      slot.errorMessage = null;
      slot.title = feedTitle;
    });
    widget.onChanged();

    await _resolveAndOpenUrls(
      resolvedItem: item,
      candidateUrls: <String>[episode.url],
      fallbackDirectItem: item,
      title: feedTitle,
      gen: gen,
    );
  }

  Future<void> _resolveAndOpenUrls({
    required MultimediaItem resolvedItem,
    required List<String> candidateUrls,
    required MultimediaItem fallbackDirectItem,
    required String title,
    required int gen,
  }) async {
    final slot = widget.slot;
    final preloaded = resolvedItem.streams;
    if (preloaded != null && preloaded.isNotEmpty) {
      final opened = await _tryOpenCandidates(
        preloaded,
        startIndex: 0,
        title: title,
        gen: gen,
      );
      if (opened) return;
    }

    Object? lastError;
    DrmObstacle? drmObstacle;
    for (final videoUrl in candidateUrls) {
      if (!mounted || gen != _loadGeneration) return;
      try {
        final resolved = await resolvePlayback(
          read: ref.read,
          item: resolvedItem,
          videoUrl: videoUrl,
          probeCandidates: 2,
        );
        if (!mounted || gen != _loadGeneration) return;

        drmObstacle ??= resolved.streams
            .map(drmObstacleFor)
            .whereType<DrmObstacle>()
            .firstOrNull;

        final opened = await _tryOpenCandidates(
          resolved.streams,
          startIndex: resolved.index,
          title: title,
          gen: gen,
        );
        if (opened) return;
      } catch (e) {
        lastError = e;
      }
    }

    // Some live extensions put the playable media URL directly on item.url.
    final directTarget = _parseStreamInput(
      fallbackDirectItem.url,
      fallbackDirectItem.headers ?? const <String, String>{},
    );
    if (directTarget != null && _looksLikeDirectMedia(directTarget.uri)) {
      await _openResolvedUri(
        uri: directTarget.uri,
        headers: directTarget.headers,
        displayUrl: fallbackDirectItem.url,
        title: title,
        gen: gen,
      );
      return;
    }

    if (!mounted || gen != _loadGeneration) return;
    setState(() {
      slot.loadingStream = false;
      slot.errorMessage = _formatResolutionError(
        title: title,
        lastError: lastError,
        drmObstacle: drmObstacle,
      );
    });
    widget.onChanged();
  }

  String _formatResolutionError({
    required String title,
    Object? lastError,
    DrmObstacle? drmObstacle,
  }) {
    if (lastError is StreamResolutionException &&
        lastError.failure == StreamResolutionFailure.extensionScreen) {
      return 'This channel opens an interactive extension screen and cannot play in split view.';
    }
    if (drmObstacle != null) {
      return switch (drmObstacle) {
        DrmObstacle.widevine =>
          'Requires Widevine DRM, which is not supported in SkyStream.',
        DrmObstacle.playready =>
          'Requires PlayReady DRM, which is not supported in SkyStream.',
        DrmObstacle.licenceServer =>
          'ClearKey license server did not return a playable key.',
        DrmObstacle.unknown => 'Encrypted stream is not supported.',
      };
    }
    if (lastError != null) {
      return 'Could not load stream: $lastError';
    }
    return 'No playable stream URL found for $title.';
  }

  Future<bool> _tryOpenCandidates(
    List<StreamResult> streams, {
    required int startIndex,
    required String title,
    required int gen,
  }) async {
    if (streams.isEmpty) return false;
    final slot = widget.slot;
    slot.candidateStreams = List<StreamResult>.unmodifiable(streams);

    for (var offset = 0; offset < streams.length; offset++) {
      final candidateIdx = (startIndex + offset) % streams.length;
      if (!mounted || gen != _loadGeneration) return false;
      final prepared = await _prepareMediaTarget(streams[candidateIdx]);
      if (prepared == null) continue;
      slot.activeStreamIndex = candidateIdx;
      await _openResolvedUri(
        uri: prepared.uri,
        headers: prepared.headers,
        displayUrl: streams[candidateIdx].url,
        title: title,
        gen: gen,
      );
      return true;
    }
    return false;
  }

  Future<void> _switchToNextCandidate({bool fromError = false}) async {
    final slot = widget.slot;
    if (slot.candidateStreams.length <= 1) return;
    final gen = ++_loadGeneration;
    final nextStart = (slot.activeStreamIndex + 1) % slot.candidateStreams.length;

    setState(() {
      slot.loadingStream = true;
      slot.errorMessage = null;
    });
    widget.onChanged();

    final opened = await _tryOpenCandidates(
      slot.candidateStreams,
      startIndex: nextStart,
      title: slot.title ?? 'Live Stream',
      gen: gen,
    );
    if (!opened && mounted && gen == _loadGeneration) {
      setState(() {
        slot.loadingStream = false;
        slot.errorMessage = fromError
            ? 'All backup stream sources failed.'
            : 'No alternative stream source could be opened.';
      });
      widget.onChanged();
    }
  }

  Future<({Uri uri, Map<String, String> headers})?> _prepareMediaTarget(
    StreamResult stream,
  ) async {
    final clearKey = await fetchClearKey(stream);
    if (clearKey == null && drmObstacleFor(stream) != null) {
      return null;
    }
    final playable = await playableUrlFor(read: ref.read, stream: stream);
    if (playable == null) return null;

    final parsed = _parseStreamInput(playable, playbackHeaders(stream));
    if (parsed == null) return null;

    if (clearKey != null) {
      await LocalProxyService.instance.startServer();
      final decryptUri = Uri.parse(
        LocalProxyService.instance.getDecryptingDashUrl(
          parsed.uri.toString(),
          key: clearKey.key,
          keyId: clearKey.keyId,
          headers: parsed.headers,
        ),
      );
      return (uri: decryptUri, headers: parsed.headers);
    }

    if (parsed.uri.scheme.startsWith('http') &&
        unsupportedVlcHeaders(parsed.headers).isNotEmpty) {
      await LocalProxyService.instance.startServer();
      final proxyUri = Uri.parse(
        LocalProxyService.instance.getProxyUrl(
          parsed.uri.toString(),
          headers: parsed.headers,
          options: ProxyOptions(keepCookies: _cookieNames(parsed.headers)),
        ),
      );
      return (uri: proxyUri, headers: parsed.headers);
    }

    return parsed;
  }

  static ({Uri uri, Map<String, String> headers})? _parseStreamInput(
    String raw,
    Map<String, String> baseHeaders,
  ) {
    var value = raw.trim();
    if (value.isEmpty) return null;

    final mergedHeaders = Map<String, String>.from(baseHeaders);
    if (AppUtils.isLocalFile(value)) {
      final normalized = AppUtils.normalizeUrl(value);
      final fileUri = normalized.startsWith('file:')
          ? Uri.tryParse(normalized)
          : Uri.file(value);
      return fileUri == null ? null : (uri: fileUri, headers: mergedHeaders);
    }

    final pipeIndex = value.indexOf('|');
    if (pipeIndex > 0) {
      final tail = value.substring(pipeIndex + 1).trim();
      value = value.substring(0, pipeIndex).trim();
      if (tail.isNotEmpty) {
        try {
          for (final entry in Uri.splitQueryString(tail).entries) {
            if (entry.key.isNotEmpty && entry.value.isNotEmpty) {
              mergedHeaders[entry.key] = entry.value;
            }
          }
        } catch (_) {}
      }
    }

    if (value.startsWith('//')) {
      value = 'https:$value';
    }

    final uri = Uri.tryParse(value) ?? Uri.tryParse(value.replaceAll(' ', '%20'));
    if (uri == null || !uri.hasScheme) return null;
    return (uri: uri, headers: mergedHeaders);
  }

  static bool _looksLikeDirectMedia(Uri uri) {
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'rtmp' ||
        scheme == 'rtsp' ||
        scheme == 'mms' ||
        scheme == 'udp' ||
        scheme == 'rtp') {
      return true;
    }
    final path = uri.path.toLowerCase();
    return path.endsWith('.m3u8') ||
        path.endsWith('.mpd') ||
        path.endsWith('.mp4') ||
        path.endsWith('.ts') ||
        path.endsWith('.mkv');
  }

  static List<String> _cookieNames(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() != 'cookie') continue;
      return entry.value
          .split(';')
          .map((pair) => pair.split('=').first.trim())
          .where((name) => name.isNotEmpty)
          .toList();
    }
    return const <String>[];
  }

  Future<void> _openStreamUrl({
    required String url,
    required Map<String, String> headers,
    required String title,
    required int gen,
  }) async {
    final parsed = _parseStreamInput(url, headers);
    if (parsed == null) {
      setState(() {
        widget.slot.loadingStream = false;
        widget.slot.errorMessage = 'Invalid stream URL: ${url.trim()}';
      });
      widget.onChanged();
      return;
    }
    widget.slot.candidateStreams = const <StreamResult>[];
    widget.slot.activeStreamIndex = 0;
    await _openResolvedUri(
      uri: parsed.uri,
      headers: parsed.headers,
      displayUrl: url,
      title: title,
      gen: gen,
    );
  }

  Future<void> _openResolvedUri({
    required Uri uri,
    required Map<String, String> headers,
    required String displayUrl,
    required String title,
    required int gen,
  }) async {
    final slot = widget.slot;
    slot.disposeController();
    slot.streamUrl = displayUrl;
    slot.resolvedUri = uri;
    slot.resolvedHeaders = headers;
    slot.title = title;
    slot.pickingChannel = false;
    slot.pendingEpisodes = null;
    slot.pausedByPip = false;

    final totalStreams = widget.totalStreams;
    final next = VlcPlayerController(
      mediaSource: VlcMediaSource(
        uri: uri,
        httpHeaders: headers,
        mediaOptions: _secondaryLiveMediaOptions(totalStreams: totalStreams),
        isLive: true,
      ),
      autoPlay: true,
      config: VlcPlayerConfig(
        network: VlcNetworkConfig(
          networkCaching: totalStreams >= 4 ? 3000 : kLiveCachingMs,
          userAgent: kDefaultBrowserUserAgent,
          adaptiveLogic: VlcAdaptiveLogic.predictive,
          adaptiveMaxHeight: _secondaryAdaptiveHeight(totalStreams),
        ),
      ),
      options: playerInstanceOptions(defaultTargetPlatform),
    );

    var failedOver = false;
    var triedCount = 1;
    void onControllerValue() {
      if (!next.isAttached) return;
      if (slot.muted && next.value.volume != 0) {
        unawaited(next.setVolume(0).catchError((Object _) {}));
      }
      if (next.value.hasError && !failedOver) {
        failedOver = true;
        if (slot.candidateStreams.length > triedCount &&
            mounted &&
            gen == _loadGeneration) {
          triedCount++;
          unawaited(_switchToNextCandidate(fromError: true));
        } else if (mounted && gen == _loadGeneration) {
          setState(() {
            slot.errorMessage =
                next.value.errorDescription ?? 'Stream playback failed.';
          });
          widget.onChanged();
        }
      }
    }

    slot._controllerErrorListener = onControllerValue;
    next.addListener(onControllerValue);

    slot.controller = next;
    slot.loadingStream = false;
    slot.errorMessage = null;
    if (!mounted || gen != _loadGeneration) {
      next.removeListener(onControllerValue);
      next.dispose();
      return;
    }
    setState(() {});
    widget.onChanged();
  }

  Future<void> _promptDirectUrl() async {
    final textController = TextEditingController(text: widget.slot.streamUrl ?? '');
    final url = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Enter Live Stream URL'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: textController,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: 'https://... (.m3u8, .mp4, etc.)',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(textController.text.trim()),
            child: const Text('Play'),
          ),
        ],
      ),
    );
    textController.dispose();
    if (url == null || url.isEmpty || !mounted) return;

    final gen = ++_loadGeneration;
    await _openStreamUrl(
      url: url,
      headers: const <String, String>{},
      title: 'Custom Live Stream',
      gen: gen,
    );
  }

  Future<void> _toggleMute() async {
    final controller = widget.slot.controller;
    if (controller == null) return;
    final nextMuted = !widget.slot.muted;
    widget.slot.muted = nextMuted;
    widget.onSoloAudio(!nextMuted);
    setState(() {});
    if (controller.isAttached) {
      await controller.setVolume(nextMuted ? 0 : 100);
    }
  }

  Future<void> _togglePlayPause() async {
    final controller = widget.slot.controller;
    if (controller == null || !controller.isAttached) return;
    widget.chrome?.poke();
    if (controller.value.isPlaying) {
      await controller.pause();
    } else {
      await controller.play();
    }
    if (mounted) setState(() {});
  }

  Future<void> _reloadStream() async {
    final slot = widget.slot;
    final uri = slot.resolvedUri;
    if (uri == null || !mounted) return;
    widget.chrome?.poke();
    setState(() {
      slot.errorMessage = null;
      slot.loadingStream = true;
    });
    final gen = ++_loadGeneration;
    await _openResolvedUri(
      uri: uri,
      headers: slot.resolvedHeaders,
      displayUrl: slot.streamUrl ?? uri.toString(),
      title: slot.title ?? 'Live',
      gen: gen,
    );
    if (mounted && gen == _loadGeneration) {
      setState(() => slot.loadingStream = false);
      widget.onChanged();
    }
  }

  void _openPicker() {
    widget.chrome?.poke();
    setState(() {
      widget.slot.pickingChannel = true;
      widget.slot.pendingEpisodes = null;
      widget.slot.errorMessage = null;
    });
    widget.onChanged();
    unawaited(_loadHomeForSelected());
  }

  @override
  Widget build(BuildContext context) {
    final slot = widget.slot;
    return Container(
      color: Colors.black,
      child: slot.pickingChannel
          ? _buildChannelPicker()
          : slot.pendingEpisodes != null
          ? _buildFeedPicker()
          : _buildVideoSurface(),
    );
  }

  Widget _buildFeedPicker() {
    final slot = widget.slot;
    final episodes = slot.pendingEpisodes ?? const <Episode>[];
    final title = slot.pendingItem?.title ?? slot.title ?? 'Select Feed';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(10, 8, 8, 8),
          color: const Color(0xFF141414),
          child: Row(
            children: [
              IconButton(
                tooltip: 'Back to Channels',
                icon: const Icon(
                  Icons.arrow_back_rounded,
                  color: Colors.white70,
                  size: 18,
                ),
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
                onPressed: _openPicker,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Choose Feed • $title',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close Slot',
                icon: const Icon(
                  Icons.close_rounded,
                  color: Colors.white70,
                  size: 18,
                ),
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
                onPressed: widget.onClose,
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            padding: const EdgeInsets.all(8),
            itemCount: episodes.length,
            separatorBuilder: (_, _) => const SizedBox(height: 6),
            itemBuilder: (context, index) {
              final ep = episodes[index];
              final label = ep.name.trim().isNotEmpty
                  ? ep.name
                  : 'Feed ${index + 1}';
              return Material(
                color: const Color(0xFF1E1E1E),
                borderRadius: BorderRadius.circular(8),
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  dense: true,
                  leading: const Icon(
                    Icons.play_circle_outline_rounded,
                    color: Colors.white70,
                  ),
                  title: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                  ),
                  onTap: () => _playFeedEpisode(ep),
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildVideoSurface() {
    final slot = widget.slot;
    final controller = slot.controller;
    final alwaysShowTopBar = slot.loadingStream || slot.errorMessage != null;

    Widget buildTopBar() {
      if (controller == null) {
        return Row(
          children: [
            if (slot.title != null && slot.title!.isNotEmpty)
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    slot.title!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                  ),
                ),
              ),
            const Spacer(),
            if (widget.canExpand)
              _SlotIconButton(
                tooltip: widget.isExpanded ? 'Restore Split' : 'Expand Slot',
                icon: widget.isExpanded
                    ? Icons.close_fullscreen_rounded
                    : Icons.open_in_full_rounded,
                onPressed: widget.onToggleExpand,
              ),
            _SlotIconButton(
              tooltip: 'Choose Channel',
              icon: Icons.live_tv_rounded,
              onPressed: _openPicker,
            ),
            _SlotIconButton(
              tooltip: 'Close Slot',
              icon: Icons.close_rounded,
              onPressed: widget.onClose,
            ),
          ],
        );
      }

      return ValueListenableBuilder<VlcPlayerValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          return Row(
            children: [
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.68),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '${slot.title ?? 'Live'}${value.isBuffering ? ' (Buffering...)' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _SlotIconButton(
                tooltip: value.isPlaying ? 'Pause' : 'Play',
                icon: value.isPlaying
                    ? Icons.pause_rounded
                    : Icons.play_arrow_rounded,
                onPressed: _togglePlayPause,
              ),
              _SlotIconButton(
                tooltip: slot.muted ? 'Listen (Mute Main)' : 'Mute',
                icon: slot.muted
                    ? Icons.volume_off_rounded
                    : Icons.volume_up_rounded,
                highlight: !slot.muted,
                onPressed: _toggleMute,
              ),
              if (slot.candidateStreams.length > 1)
                _SlotIconButton(
                  tooltip: 'Next Server',
                  icon: Icons.skip_next_rounded,
                  onPressed: _switchToNextCandidate,
                ),
              _SlotIconButton(
                tooltip: 'Reload Stream',
                icon: Icons.refresh_rounded,
                onPressed: _reloadStream,
              ),
              if (widget.canExpand)
                _SlotIconButton(
                  tooltip: widget.isExpanded ? 'Restore Split' : 'Expand Slot',
                  icon: widget.isExpanded
                      ? Icons.close_fullscreen_rounded
                      : Icons.open_in_full_rounded,
                  onPressed: widget.onToggleExpand,
                ),
              _SlotIconButton(
                tooltip: 'Change Channel',
                icon: Icons.swap_horiz_rounded,
                onPressed: _openPicker,
              ),
              _SlotIconButton(
                tooltip: 'Close Slot',
                icon: Icons.close_rounded,
                onPressed: widget.onClose,
              ),
            ],
          );
        },
      );
    }

    final chrome = widget.chrome;

    return Stack(
      fit: StackFit.expand,
      children: [
        if (controller != null)
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => widget.chrome?.toggle(),
            child: VlcPlayer(
              key: ValueKey<String>('extra_vlc_${slot.id}_${slot.streamUrl}'),
              controller: controller,
              fit: VlcVideoFit.contain,
              darwinRenderer: playerDarwinRenderer,
              androidRenderer: playerAndroidRenderer,
              backgroundColor: playerBackdropColor,
            ),
          ),
        if (slot.loadingStream)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CircularProgressIndicator(strokeWidth: 2.5),
                const SizedBox(height: 10),
                Text(
                  'Loading ${slot.title ?? 'stream'}...',
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
        if (slot.errorMessage != null)
          Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.error_outline_rounded,
                    color: Colors.redAccent,
                    size: 32,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    slot.errorMessage!,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      if (slot.candidateStreams.length > 1)
                        OutlinedButton.icon(
                          onPressed: _switchToNextCandidate,
                          icon: const Icon(Icons.skip_next_rounded, size: 16),
                          label: const Text('Next Server'),
                        ),
                      FilledButton.icon(
                        onPressed: _openPicker,
                        icon: const Icon(Icons.list_rounded, size: 16),
                        label: const Text('Pick Another Channel'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        Positioned(
          bottom: 8,
          left: 8,
          right: 8,
          child: (chrome == null || alwaysShowTopBar)
              ? buildTopBar()
              : ValueListenableBuilder<bool>(
                  valueListenable: chrome,
                  builder: (context, visible, _) {
                    final show = visible && widget.showBarOnChrome;
                    return IgnorePointer(
                      ignoring: !show,
                      child: AnimatedOpacity(
                        opacity: show ? 1 : 0,
                        duration: const Duration(milliseconds: 220),
                        child: buildTopBar(),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildChannelPicker() {
    final provider = _selectedProvider;
    final home = provider != null
        ? (widget.homeCache[provider.packageName] ??
              const <String, List<MultimediaItem>>{})
        : const <String, List<MultimediaItem>>{};
    final categories = home.keys.toList(growable: false);

    final List<MultimediaItem> visibleItems;
    if (_searchResults != null) {
      visibleItems = _searchResults!;
    } else if (_selectedCategory != null && home.containsKey(_selectedCategory)) {
      visibleItems = home[_selectedCategory]!;
    } else {
      visibleItems = home.values.expand((list) => list).toList(growable: false);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top extension + search bar
        Container(
          padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
          color: const Color(0xFF141414),
          child: Row(
            children: [
              if (widget.providers.isNotEmpty)
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: provider?.packageName,
                      isExpanded: true,
                      isDense: true,
                      dropdownColor: const Color(0xFF222222),
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                      items: [
                        for (final p in widget.providers)
                          DropdownMenuItem<String>(
                            value: p.packageName,
                            child: Text(
                              p.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (nextId) {
                        if (nextId == null) return;
                        setState(() {
                          widget.slot.selectedProviderId = nextId;
                          _searchController.clear();
                          _searchResults = null;
                        });
                        unawaited(_loadHomeForSelected());
                      },
                    ),
                  ),
                )
              else
                const Expanded(
                  child: Text(
                    'No live extensions loaded',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                ),
              if (provider != null && provider.hasSearch) ...[
                const SizedBox(width: 6),
                SizedBox(
                  width: 110,
                  height: 28,
                  child: TextField(
                    controller: _searchController,
                    style: const TextStyle(color: Colors.white, fontSize: 12),
                    decoration: InputDecoration(
                      hintText: 'Search...',
                      hintStyle: const TextStyle(
                        color: Colors.white38,
                        fontSize: 11,
                      ),
                      filled: true,
                      fillColor: Colors.black45,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: BorderSide.none,
                      ),
                      suffixIcon: _searchController.text.isNotEmpty
                          ? IconButton(
                              icon: const Icon(
                                Icons.clear,
                                size: 14,
                                color: Colors.white54,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () {
                                _searchController.clear();
                                unawaited(_runSearch(''));
                              },
                            )
                          : null,
                    ),
                    onSubmitted: _runSearch,
                  ),
                ),
              ],
              IconButton(
                tooltip: 'Refresh Channels',
                icon: const Icon(
                  Icons.refresh_rounded,
                  color: Colors.white70,
                  size: 17,
                ),
                constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                padding: EdgeInsets.zero,
                onPressed: () => _loadHomeForSelected(forceRefresh: true),
              ),
              IconButton(
                tooltip: 'Paste Stream URL',
                icon: const Icon(
                  Icons.link_rounded,
                  color: Colors.white70,
                  size: 17,
                ),
                constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                padding: EdgeInsets.zero,
                onPressed: _promptDirectUrl,
              ),
              if (widget.slot.controller != null)
                IconButton(
                  tooltip: 'Back to Video',
                  icon: const Icon(
                    Icons.videocam_rounded,
                    color: Colors.white70,
                    size: 17,
                  ),
                  constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                  padding: EdgeInsets.zero,
                  onPressed: () {
                    setState(() => widget.slot.pickingChannel = false);
                    widget.onChanged();
                  },
                ),
              IconButton(
                tooltip: 'Close Slot',
                icon: const Icon(
                  Icons.close_rounded,
                  color: Colors.white70,
                  size: 17,
                ),
                constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                padding: EdgeInsets.zero,
                onPressed: widget.onClose,
              ),
            ],
          ),
        ),
        // Categories + channel grid scroll together cleanly inside 3x2/3x3 tiles.
        Expanded(
          child: CustomScrollView(
            slivers: [
              if (categories.isNotEmpty && _searchResults == null)
                SliverToBoxAdapter(
                  child: SizedBox(
                    height: 34,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      children: [
                        _CategoryChip(
                          label: 'All',
                          selected: _selectedCategory == null,
                          onTap: () =>
                              setState(() => _selectedCategory = null),
                        ),
                        for (final category in categories)
                          _CategoryChip(
                            label: category,
                            selected: _selectedCategory == category,
                            onTap: () =>
                                setState(() => _selectedCategory = category),
                          ),
                      ],
                    ),
                  ),
                ),
              if (_loadingCategories || _searching)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                )
              else if (_categoryError != null && visibleItems.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _categoryError!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white60,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            onPressed: () =>
                                _loadHomeForSelected(forceRefresh: true),
                            icon: const Icon(Icons.refresh_rounded, size: 16),
                            label: const Text('Retry'),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              else if (visibleItems.isEmpty)
                const SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Text(
                      'No channels in this category.',
                      style: TextStyle(color: Colors.white60, fontSize: 12),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.all(6),
                  sliver: SliverGrid(
                    gridDelegate:
                        const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 170,
                          mainAxisSpacing: 6,
                          crossAxisSpacing: 6,
                          childAspectRatio: 1.75,
                        ),
                    delegate: SliverChildBuilderDelegate((context, index) {
                      final item = visibleItems[index];
                      return _ChannelTile(
                        item: item,
                        onTap: provider == null
                            ? null
                            : () => _playItem(provider, item),
                      );
                    }, childCount: visibleItems.length),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        label: Text(label, style: const TextStyle(fontSize: 11)),
        selected: selected,
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onSelected: (_) => onTap(),
      ),
    );
  }
}

class _ChannelTile extends StatelessWidget {
  const _ChannelTile({required this.item, required this.onTap});

  final MultimediaItem item;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFF1D1D1D),
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (item.posterUrl.isNotEmpty)
              Image.network(
                item.posterUrl,
                fit: BoxFit.cover,
                headers: item.headers,
                errorBuilder: (_, _, _) => const ColoredBox(
                  color: Color(0xFF242424),
                  child: Center(
                    child: Icon(
                      Icons.live_tv_rounded,
                      color: Colors.white24,
                      size: 28,
                    ),
                  ),
                ),
              )
            else
              const ColoredBox(
                color: Color(0xFF242424),
                child: Center(
                  child: Icon(
                    Icons.live_tv_rounded,
                    color: Colors.white24,
                    size: 28,
                  ),
                ),
              ),
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.85),
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              left: 6,
              right: 6,
              bottom: 6,
              child: Text(
                item.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SlotIconButton extends StatelessWidget {
  const _SlotIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.highlight = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Material(
        color: highlight
            ? Colors.lightBlueAccent.withValues(alpha: 0.25)
            : Colors.black.withValues(alpha: 0.68),
        borderRadius: BorderRadius.circular(8),
        child: IconButton(
          tooltip: tooltip,
          icon: Icon(
            icon,
            color: highlight ? Colors.lightBlueAccent : Colors.white,
            size: 18,
          ),
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          padding: EdgeInsets.zero,
          onPressed: onPressed,
        ),
      ),
    );
  }
}
