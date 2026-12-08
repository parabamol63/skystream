import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/router/app_router.dart';
import '../../../../core/utils/responsive_breakpoints.dart';
import '../../../../l10n/generated/app_localizations.dart';
import 'in_app_pip_session.dart';
import 'vlc_player_screen.dart';

enum _MiniCorner { topLeft, topRight, bottomLeft, bottomRight }

class _InAppPipSession {
  const _InAppPipSession({required this.id, required this.extra});

  final int id;
  final PlayerRouteExtra extra;
}

/// Hosts the active [VlcPlayerScreen] above the router [Navigator] so the user
/// can shrink playback into an in-app corner mini-player, keep browsing the app,
/// drag/pause/close it, or expand back to full screen without resetting VLC.
class InAppPipHost extends StatefulWidget {
  const InAppPipHost({
    required this.router,
    required this.child,
    this.playerBuilder,
    this.pushPlayerRoute,
    super.key,
  });

  final GoRouter router;
  final Widget child;

  /// Optional test override for building the hosted player widget.
  @visibleForTesting
  final Widget Function(int sessionId, PlayerRouteExtra extra)? playerBuilder;

  /// Optional test override for pushing `/player` on expand.
  @visibleForTesting
  final Future<void> Function(BuildContext context, PlayerRouteExtra extra)?
  pushPlayerRoute;

  static InAppPipController? maybeOf(BuildContext context) =>
      InAppPipScope.maybeOf(context);

  @override
  State<InAppPipHost> createState() => _InAppPipHostState();
}

class _InAppPipHostState extends State<InAppPipHost> {
  late final _HostPipController _controller = _HostPipController(this);

  _InAppPipSession? _session;
  bool _isMinimized = false;
  int _nextSessionId = 1;
  int? _expandingSessionId;

  InAppPipBridge? _bridge;
  VoidCallback? _bridgeSnapshotListener;
  bool _snapshotSyncScheduled = false;
  final ValueNotifier<MiniPlayerSnapshot> _snapshotNotifier =
      ValueNotifier<MiniPlayerSnapshot>(const MiniPlayerSnapshot());

  _MiniCorner _anchorCorner = _MiniCorner.bottomRight;
  bool _isDragging = false;
  Offset _dragOffset = Offset.zero;
  bool _hovered = false;
  bool _touchControlsVisible = false;
  Timer? _touchHideTimer;

  static const Duration _morphDuration = Duration(milliseconds: 220);
  static const Duration _touchHideDelay = Duration(seconds: 3);
  static const double _edgeMargin = 16.0;
  static const Key miniPlayerCardKey = Key('in-app-pip-mini-card');

  @override
  void dispose() {
    _touchHideTimer?.cancel();
    _detachBridgeListener();
    _snapshotNotifier.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _detachBridgeListener() {
    final bridge = _bridge;
    final listener = _bridgeSnapshotListener;
    if (bridge != null && listener != null) {
      bridge.snapshot.removeListener(listener);
    }
    _bridgeSnapshotListener = null;
  }

  void _registerBridge(int sessionId, InAppPipBridge bridge) {
    if (_session?.id != sessionId) return;
    _detachBridgeListener();
    _bridge = bridge;
    void syncSnapshot() {
      if (!mounted || !identical(_bridge, bridge)) return;
      if (SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks) {
        if (_snapshotSyncScheduled) return;
        _snapshotSyncScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _snapshotSyncScheduled = false;
          syncSnapshot();
        });
        return;
      }
      _snapshotNotifier.value = bridge.snapshot.value;
    }

    _bridgeSnapshotListener = syncSnapshot;
    bridge.snapshot.addListener(syncSnapshot);
    WidgetsBinding.instance.addPostFrameCallback((_) => syncSnapshot());
  }

  void _unregisterBridge(int sessionId, InAppPipBridge bridge) {
    if (_session?.id != sessionId || !identical(_bridge, bridge)) return;
    _detachBridgeListener();
    _bridge = null;
  }

  void _activateFromRoute(PlayerRouteExtra extra) {
    if (!mounted) return;
    final expandingId = _expandingSessionId;
    _expandingSessionId = null;

    if (_session != null && expandingId == _session!.id) {
      if (_isMinimized) {
        setState(() => _isMinimized = false);
      }
      return;
    }

    _touchHideTimer?.cancel();
    _detachBridgeListener();
    setState(() {
      _bridge = null;
      _session = _InAppPipSession(id: _nextSessionId++, extra: extra);
      _isMinimized = false;
      _isDragging = false;
      _hovered = false;
      _touchControlsVisible = false;
    });
    _snapshotNotifier.value = const MiniPlayerSnapshot();
  }

  void _minimize() {
    if (!mounted || _session == null || _isMinimized) return;
    _touchHideTimer?.cancel();
    _bridge?.suspendForMiniPlayer();
    setState(() {
      _isMinimized = true;
      _isDragging = false;
      _hovered = false;
      _touchControlsVisible = false;
    });
    _popPlayerRouteIfOnTop();
  }

  void _expand() {
    final session = _session;
    if (!mounted || session == null) return;
    _touchHideTimer?.cancel();
    _expandingSessionId = session.id;
    setState(() {
      _isMinimized = false;
      _isDragging = false;
      _hovered = false;
      _touchControlsVisible = false;
    });
    _bridge?.resumeFromMiniPlayer();

    if (!playerRouteIsOnTop(widget.router)) {
      final navContext =
          widget.router.routerDelegate.navigatorKey.currentContext ?? context;
      final push = widget.pushPlayerRoute;
      if (push != null) {
        unawaited(push(navContext, session.extra));
      } else {
        unawaited(PlayerRoute($extra: session.extra).push<void>(navContext));
      }
    }
  }

  void _closeFromPlayer() {
    if (!mounted) return;
    _clearSessionState();
    _popPlayerRouteIfOnTop();
  }

  void _closeSession() {
    if (!mounted) return;
    if (!_isMinimized) {
      _closeFromPlayer();
      return;
    }
    _clearSessionState();
  }

  void _handleRouteBack() {
    final bridge = _bridge;
    if (bridge != null) {
      bridge.handleBack();
      return;
    }
    _closeFromPlayer();
  }

  void _notifyRouteDisposed(PlayerRouteExtra extra) {
    if (!mounted) return;
    final session = _session;
    if (session == null || _isMinimized) return;
    if (identical(session.extra, extra)) {
      _clearSessionState();
    }
  }

  void _clearSessionState() {
    _touchHideTimer?.cancel();
    _detachBridgeListener();
    setState(() {
      _session = null;
      _bridge = null;
      _isMinimized = false;
      _isDragging = false;
      _hovered = false;
      _touchControlsVisible = false;
      _expandingSessionId = null;
    });
    _snapshotNotifier.value = const MiniPlayerSnapshot();
  }

  void _popPlayerRouteIfOnTop() {
    if (!playerRouteIsOnTop(widget.router) || !widget.router.canPop()) return;
    widget.router.pop();
  }

  EdgeInsets _safeAreaBounds(BuildContext context, Size viewport) {
    final pad = MediaQuery.paddingOf(context);
    final isCompactMobile = viewport.width < ResponsiveBreakpoints.tabletBreakpoint;
    final linuxTitleOffset = !kIsWeb && Platform.isLinux ? 36.0 : 0.0;
    return EdgeInsets.fromLTRB(
      pad.left + _edgeMargin,
      math.max(_edgeMargin, pad.top + linuxTitleOffset),
      pad.right + _edgeMargin,
      math.max(_edgeMargin, pad.bottom + (isCompactMobile ? 72.0 : _edgeMargin)),
    );
  }

  Size _miniSizeFor(Size viewport, Size? videoSize) {
    final isMobile = viewport.width < ResponsiveBreakpoints.tabletBreakpoint;
    final width = isMobile
        ? (viewport.width * 0.46).clamp(176.0, 240.0)
        : (viewport.width * 0.28).clamp(280.0, 380.0);
    double aspect = 16 / 9;
    if (videoSize != null && videoSize.width > 0 && videoSize.height > 0) {
      aspect = (videoSize.width / videoSize.height).clamp(1.33, 2.1);
    }
    final maxWidth = math.max(120.0, viewport.width - _edgeMargin * 2);
    final clampedWidth = math.min(width, maxWidth);
    final height = math.min(
      clampedWidth / aspect,
      math.max(90.0, viewport.height * 0.45),
    );
    return Size(clampedWidth, height);
  }

  Offset _cornerOrigin({
    required _MiniCorner corner,
    required Size viewport,
    required Size cardSize,
    required EdgeInsets safe,
  }) {
    final minX = safe.left;
    final minY = safe.top;
    final maxX = math.max(minX, viewport.width - safe.right - cardSize.width);
    final maxY = math.max(minY, viewport.height - safe.bottom - cardSize.height);
    return switch (corner) {
      _MiniCorner.topLeft => Offset(minX, minY),
      _MiniCorner.topRight => Offset(maxX, minY),
      _MiniCorner.bottomLeft => Offset(minX, maxY),
      _MiniCorner.bottomRight => Offset(maxX, maxY),
    };
  }

  Offset _clampOrigin(
    Offset origin, {
    required Size viewport,
    required Size cardSize,
    required EdgeInsets safe,
  }) {
    final minX = safe.left;
    final minY = safe.top;
    final maxX = math.max(minX, viewport.width - safe.right - cardSize.width);
    final maxY = math.max(minY, viewport.height - safe.bottom - cardSize.height);
    return Offset(
      origin.dx.clamp(minX, maxX).toDouble(),
      origin.dy.clamp(minY, maxY).toDouble(),
    );
  }

  _MiniCorner _nearestCorner(
    Offset origin, {
    required Size viewport,
    required Size cardSize,
  }) {
    final center = Offset(
      origin.dx + cardSize.width / 2,
      origin.dy + cardSize.height / 2,
    );
    final isLeft = center.dx < viewport.width / 2;
    final isTop = center.dy < viewport.height / 2;
    if (isTop && isLeft) return _MiniCorner.topLeft;
    if (isTop) return _MiniCorner.topRight;
    if (isLeft) return _MiniCorner.bottomLeft;
    return _MiniCorner.bottomRight;
  }

  void _showTouchControlsTemporarily() {
    _touchHideTimer?.cancel();
    if (!_touchControlsVisible && mounted) {
      setState(() => _touchControlsVisible = true);
    }
    _touchHideTimer = Timer(_touchHideDelay, () {
      if (!mounted) return;
      setState(() => _touchControlsVisible = false);
    });
  }

  void _onMiniTap() {
    if (_hovered) {
      _expand();
      return;
    }
    if (_touchControlsVisible) {
      _expand();
    } else {
      _showTouchControlsTemporarily();
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;

    return InAppPipScope(
      controller: _controller,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (session != null)
            LayoutBuilder(
              builder: (context, constraints) {
                final viewport = constraints.biggest;
                return ValueListenableBuilder<MiniPlayerSnapshot>(
                  valueListenable: _snapshotNotifier,
                  builder: (context, snapshot, playerSlot) {
                    final safe = _safeAreaBounds(context, viewport);
                    final miniSize = _miniSizeFor(viewport, snapshot.videoSize);
                    final targetRect = _isMinimized
                        ? (() {
                            final origin = _isDragging
                                ? _clampOrigin(
                                    _dragOffset,
                                    viewport: viewport,
                                    cardSize: miniSize,
                                    safe: safe,
                                  )
                                : _cornerOrigin(
                                    corner: _anchorCorner,
                                    viewport: viewport,
                                    cardSize: miniSize,
                                    safe: safe,
                                  );
                            return origin & miniSize;
                          })()
                        : (Offset.zero & viewport);

                    return Stack(
                      fit: StackFit.expand,
                      children: [
                        AnimatedPositioned(
                          duration: _isDragging ? Duration.zero : _morphDuration,
                          curve: Curves.easeOutCubic,
                          left: targetRect.left,
                          top: targetRect.top,
                          width: targetRect.width,
                          height: targetRect.height,
                          child: _buildSessionFrame(
                            context: context,
                            snapshot: snapshot,
                            viewport: viewport,
                            miniSize: miniSize,
                            safe: safe,
                            playerSlot: playerSlot!,
                          ),
                        ),
                      ],
                    );
                  },
                  child: _HostedPlayerNavigator(
                    key: ValueKey<int>(session.id),
                    builder: (context) {
                      final override = widget.playerBuilder;
                      if (override != null) {
                        return override(session.id, session.extra);
                      }
                      return VlcPlayerScreen(
                        item: session.extra.item,
                        videoUrl: session.extra.videoUrl,
                        episode: session.extra.episode,
                        preloadedStreams: session.extra.preloadedStreams,
                        inAppSessionId: session.id,
                      );
                    },
                  ),
                );
              },
            ),
        ],
      ),
    );
  }

  Widget _buildSessionFrame({
    required BuildContext context,
    required MiniPlayerSnapshot snapshot,
    required Size viewport,
    required Size miniSize,
    required EdgeInsets safe,
    required Widget playerSlot,
  }) {
    final radius = _isMinimized
        ? BorderRadius.circular(14)
        : BorderRadius.zero;

    final frame = Stack(
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: _isMinimized,
          child: IgnorePointer(ignoring: _isMinimized, child: playerSlot),
        ),
        if (_isMinimized)
          KeyedSubtree(
            key: miniPlayerCardKey,
            child: _buildMiniChrome(
              context: context,
              snapshot: snapshot,
              viewport: viewport,
              miniSize: miniSize,
              safe: safe,
            ),
          ),
      ],
    );

    return DecoratedBox(
      decoration: _isMinimized
          ? BoxDecoration(
              color: Colors.black,
              borderRadius: radius,
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.16),
                width: 1,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.55),
                  blurRadius: 20,
                  offset: const Offset(0, 8),
                ),
              ],
            )
          : const BoxDecoration(color: Colors.black),
      child: ClipRRect(borderRadius: radius, child: frame),
    );
  }

  Widget _buildMiniChrome({
    required BuildContext context,
    required MiniPlayerSnapshot snapshot,
    required Size viewport,
    required Size miniSize,
    required EdgeInsets safe,
  }) {
    final l10n = AppLocalizations.of(context);
    final showControls =
        _hovered || _touchControlsVisible || snapshot.hasFailed;
    final hasProgress = !snapshot.isLive && snapshot.duration > Duration.zero;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _onMiniTap,
        onDoubleTap: _expand,
        onPanStart: (_) {
          _touchHideTimer?.cancel();
          setState(() {
            _isDragging = true;
            _dragOffset = _cornerOrigin(
              corner: _anchorCorner,
              viewport: viewport,
              cardSize: miniSize,
              safe: safe,
            );
          });
        },
        onPanUpdate: (details) {
          setState(() {
            _dragOffset = _clampOrigin(
              _dragOffset + details.delta,
              viewport: viewport,
              cardSize: miniSize,
              safe: safe,
            );
          });
        },
        onPanEnd: (_) {
          setState(() {
            _anchorCorner = _nearestCorner(
              _dragOffset,
              viewport: viewport,
              cardSize: miniSize,
            );
            _isDragging = false;
          });
        },
        child: Stack(
          fit: StackFit.expand,
          children: [
            AnimatedOpacity(
              duration: const Duration(milliseconds: 150),
              opacity: showControls ? 1.0 : 0.0,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.65),
                      Colors.black.withValues(alpha: 0.28),
                      Colors.black.withValues(alpha: 0.72),
                    ],
                  ),
                ),
              ),
            ),
            if (showControls) ...[
              Positioned(
                top: 6,
                left: 6,
                child: _MiniOverlayButton(
                  key: const Key('in-app-pip-expand'),
                  icon: Icons.open_in_full_rounded,
                  tooltip: 'Expand',
                  onPressed: _expand,
                ),
              ),
              Positioned(
                top: 6,
                right: 6,
                child: _MiniOverlayButton(
                  key: const Key('in-app-pip-close'),
                  icon: Icons.close_rounded,
                  tooltip: l10n?.close ?? 'Close',
                  onPressed: _closeSession,
                ),
              ),
            ],
            if (snapshot.isLoading && !snapshot.hasFailed)
              const Center(
                child: SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    color: Colors.white,
                  ),
                ),
              )
            else if (snapshot.hasFailed)
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.error_outline_rounded,
                      color: Colors.white70,
                      size: 26,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      l10n?.close ?? 'Playback error',
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              )
            else if (showControls)
              Center(
                child: _MiniPlayPauseButton(
                  key: const Key('in-app-pip-play-pause'),
                  isPlaying: snapshot.isPlaying,
                  onPressed: () {
                    if (_touchControlsVisible) _showTouchControlsTemporarily();
                    unawaited(_bridge?.togglePlayPause());
                  },
                ),
              ),
            if (showControls && (snapshot.title.isNotEmpty || snapshot.isLive))
              Positioned(
                left: 10,
                right: 10,
                bottom: 8,
                child: Row(
                  children: [
                    if (snapshot.isLive) ...[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: const BoxDecoration(
                          color: Colors.redAccent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 6),
                    ],
                    if (snapshot.title.isNotEmpty)
                      Expanded(
                        child: Text(
                          snapshot.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            shadows: [
                              Shadow(color: Colors.black, blurRadius: 4),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            if (hasProgress || snapshot.isLive)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 2.5,
                child: snapshot.isLive
                    ? const ColoredBox(color: Colors.redAccent)
                    : LinearProgressIndicator(
                        value: snapshot.progressFraction,
                        backgroundColor: Colors.white.withValues(alpha: 0.2),
                        valueColor: AlwaysStoppedAnimation<Color>(
                          Theme.of(context).colorScheme.primary,
                        ),
                        minHeight: 2.5,
                      ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Hosts a single-route [Navigator] so dialogs, bottom sheets, and player
/// panels opened from [VlcPlayerScreen] work identically above [GoRouter].
class _HostedPlayerNavigator extends StatefulWidget {
  const _HostedPlayerNavigator({required this.builder, super.key});

  final WidgetBuilder builder;

  @override
  State<_HostedPlayerNavigator> createState() => _HostedPlayerNavigatorState();
}

class _HostedPlayerNavigatorState extends State<_HostedPlayerNavigator> {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();

  @override
  Widget build(BuildContext context) {
    return Navigator(
      key: _navKey,
      onGenerateInitialRoutes: (_, _) => <Route<void>>[
        PageRouteBuilder<void>(
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          pageBuilder: (context, _, _) => widget.builder(context),
        ),
      ],
    );
  }
}

class _MiniOverlayButton extends StatelessWidget {
  const _MiniOverlayButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    super.key,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: tooltip,
      button: true,
      child: Material(
        color: Colors.black.withValues(alpha: 0.55),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            width: 30,
            height: 30,
            child: Icon(icon, color: Colors.white, size: 17),
          ),
        ),
      ),
    );
  }
}

class _MiniPlayPauseButton extends StatelessWidget {
  const _MiniPlayPauseButton({
    required this.isPlaying,
    required this.onPressed,
    super.key,
  });

  final bool isPlaying;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black.withValues(alpha: 0.62),
      shape: const CircleBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        child: SizedBox(
          width: 44,
          height: 44,
          child: Icon(
            isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
            color: Colors.white,
            size: 28,
          ),
        ),
      ),
    );
  }
}

class _HostPipController extends InAppPipController {
  _HostPipController(this._state);

  final _InAppPipHostState _state;

  @override
  bool get hasActiveSession => _state._session != null;

  @override
  bool get isMinimized => _state._isMinimized;

  @override
  int? get activeSessionId => _state._session?.id;

  @override
  void registerBridge(int sessionId, InAppPipBridge bridge) =>
      _state._registerBridge(sessionId, bridge);

  @override
  void unregisterBridge(int sessionId, InAppPipBridge bridge) =>
      _state._unregisterBridge(sessionId, bridge);

  @override
  void activateFromRoute(Object extra) =>
      _state._activateFromRoute(extra as PlayerRouteExtra);

  @override
  void minimize() => _state._minimize();

  @override
  void expand() => _state._expand();

  @override
  void closeFromPlayer() => _state._closeFromPlayer();

  @override
  void closeSession() => _state._closeSession();

  @override
  void handleRouteBack() => _state._handleRouteBack();

  @override
  void notifyRouteDisposed(Object extra) =>
      _state._notifyRouteDisposed(extra as PlayerRouteExtra);
}
