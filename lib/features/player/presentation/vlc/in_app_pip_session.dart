import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Live playback state published by [VlcPlayerScreen] for the in-app
/// mini-player overlay.
@immutable
class MiniPlayerSnapshot {
  const MiniPlayerSnapshot({
    this.isPlaying = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.videoSize,
    this.isLive = false,
    this.isLoading = true,
    this.hasFailed = false,
    this.title = '',
    this.subtitle,
  });

  final bool isPlaying;
  final Duration position;
  final Duration duration;
  final Size? videoSize;
  final bool isLive;
  final bool isLoading;
  final bool hasFailed;
  final String title;
  final String? subtitle;

  double get progressFraction {
    if (duration <= Duration.zero) return 0;
    return (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniPlayerSnapshot &&
          isPlaying == other.isPlaying &&
          position == other.position &&
          duration == other.duration &&
          videoSize == other.videoSize &&
          isLive == other.isLive &&
          isLoading == other.isLoading &&
          hasFailed == other.hasFailed &&
          title == other.title &&
          subtitle == other.subtitle;

  @override
  int get hashCode => Object.hash(
    isPlaying,
    position,
    duration,
    videoSize,
    isLive,
    isLoading,
    hasFailed,
    title,
    subtitle,
  );
}

/// Hooks implemented by an active [VlcPlayerScreen] so the enclosing
/// [InAppPipHost] can transition it between full-screen and corner mini-player
/// without recreating the native player.
class InAppPipBridge {
  const InAppPipBridge({
    required this.snapshot,
    required this.togglePlayPause,
    required this.handleBack,
    required this.suspendForMiniPlayer,
    required this.resumeFromMiniPlayer,
  });

  final ValueListenable<MiniPlayerSnapshot> snapshot;
  final Future<void> Function() togglePlayPause;
  final void Function({bool fromChrome}) handleBack;
  final void Function() suspendForMiniPlayer;
  final void Function() resumeFromMiniPlayer;
}

/// Contract exposed to routes and [VlcPlayerScreen] through [InAppPipScope].
abstract class InAppPipController extends ChangeNotifier {
  bool get hasActiveSession;
  bool get isMinimized;
  int? get activeSessionId;

  void registerBridge(int sessionId, InAppPipBridge bridge);
  void unregisterBridge(int sessionId, InAppPipBridge bridge);

  void activateFromRoute(Object extra);
  void minimize();
  void expand();
  void closeFromPlayer();
  void closeSession();
  void handleRouteBack();
  void notifyRouteDisposed(Object extra);
}

/// Exposes the enclosing [InAppPipController] when the app is running inside
/// [InAppPipHost], or null in standalone player tests.
class InAppPipScope extends InheritedWidget {
  const InAppPipScope({
    required this.controller,
    required super.child,
    super.key,
  });

  final InAppPipController controller;

  /// Looks up the active controller without subscribing [context] to rebuilds.
  static InAppPipController? maybeOf(BuildContext context) {
    return context.getInheritedWidgetOfExactType<InAppPipScope>()?.controller;
  }

  @override
  bool updateShouldNotify(InAppPipScope oldWidget) =>
      controller != oldWidget.controller;
}
