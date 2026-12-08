import 'package:flutter/material.dart';
import 'package:vlc_player/vlc_player.dart';

/// Layout modes supported by the Multi-Stream Pilot screen.
enum MultiStreamLayout {
  twoSideBySide('2 Side-by-Side', 2),
  threeSplit('3 Streams', 3),
  fourGrid('2x2 Grid (4)', 4);

  final String label;
  final int slotCount;
  const MultiStreamLayout(this.label, this.slotCount);
}

/// Self-contained pilot screen for testing simultaneous playback of 2-4
/// streams inside a single SkyStream window without modifying the main player.
class MultiStreamPilotScreen extends StatefulWidget {
  const MultiStreamPilotScreen({super.key});

  @override
  State<MultiStreamPilotScreen> createState() => _MultiStreamPilotScreenState();
}

class _MultiStreamPilotScreenState extends State<MultiStreamPilotScreen> {
  static const int _maxSlots = 4;

  MultiStreamLayout _layout = MultiStreamLayout.twoSideBySide;
  int? _focusedSlot;

  final List<_StreamSlotState> _slots = List.generate(
    _maxSlots,
    (index) => _StreamSlotState(index: index),
  );

  @override
  void dispose() {
    for (final slot in _slots) {
      slot.dispose();
    }
    super.dispose();
  }

  void _setLayout(MultiStreamLayout layout) {
    setState(() {
      _layout = layout;
      if (_focusedSlot != null && _focusedSlot! >= layout.slotCount) {
        _focusedSlot = null;
      }
    });
  }

  Future<void> _openUrlDialog(int index) async {
    final slot = _slots[index];
    final controller = TextEditingController(text: slot.url ?? '');

    final result = await showDialog<String>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text('Stream ${index + 1} URL'),
          content: SizedBox(
            width: 480,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                TextField(
                  controller: controller,
                  autofocus: true,
                  decoration: const InputDecoration(
                    hintText: 'https://... (.m3u8, .mp4, .mkv, etc.)',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Quick Test Streams:',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ActionChip(
                      label: const Text('Big Buck Bunny (HLS)'),
                      onPressed: () {
                        controller.text =
                            'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8';
                      },
                    ),
                    ActionChip(
                      label: const Text('Tears of Steel (MP4)'),
                      onPressed: () {
                        controller.text =
                            'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/TearsOfSteel.mp4';
                      },
                    ),
                    ActionChip(
                      label: const Text('Sintel (MP4)'),
                      onPressed: () {
                        controller.text =
                            'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/Sintel.mp4';
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.of(context).pop(controller.text.trim()),
              child: const Text('Load Stream'),
            ),
          ],
        );
      },
    );

    controller.dispose();
    if (result == null || result.isEmpty || !mounted) return;

    await _loadStream(index, result);
  }

  Future<void> _loadStream(int index, String url) async {
    final slot = _slots[index];
    final previous = slot.controller;
    slot.controller = null;
    slot.url = url;
    slot.muted = index != 0; // Mute secondary streams by default.
    slot.errorMessage = null;
    setState(() {});

    previous?.dispose();
    if (!mounted) return;

    final next = VlcPlayerController(
      mediaSource: VlcMediaSource(uri: Uri.parse(url)),
      autoPlay: true,
    );
    slot.controller = next;
    if (slot.muted) {
      await next.setVolume(0);
    }
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _clearSlot(int index) async {
    final slot = _slots[index];
    final previous = slot.controller;
    slot.controller = null;
    slot.url = null;
    slot.errorMessage = null;
    if (_focusedSlot == index) {
      _focusedSlot = null;
    }
    setState(() {});
    previous?.dispose();
  }

  Future<void> _toggleMute(int index) async {
    final slot = _slots[index];
    final controller = slot.controller;
    if (controller == null) return;
    slot.muted = !slot.muted;
    setState(() {});
    await controller.setVolume(slot.muted ? 0 : 100);
  }

  Future<void> _togglePlayPause(int index) async {
    final controller = _slots[index].controller;
    if (controller == null) return;
    if (controller.value.isPlaying) {
      await controller.pause();
    } else {
      await controller.play();
    }
    if (mounted) {
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: colorScheme.surface,
        title: const Text('Multi-Stream (Pilot)'),
        actions: [
          for (final mode in MultiStreamLayout.values)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: ChoiceChip(
                label: Text(mode.label),
                selected: _layout == mode && _focusedSlot == null,
                onSelected: (_) => _setLayout(mode),
              ),
            ),
          const SizedBox(width: 12),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(6),
        child: _buildGrid(),
      ),
    );
  }

  Widget _buildGrid() {
    if (_focusedSlot != null) {
      return _buildTile(_focusedSlot!);
    }

    switch (_layout) {
      case MultiStreamLayout.twoSideBySide:
        return Row(
          children: [
            Expanded(child: _buildTile(0)),
            const SizedBox(width: 6),
            Expanded(child: _buildTile(1)),
          ],
        );
      case MultiStreamLayout.threeSplit:
        return Row(
          children: [
            Expanded(flex: 3, child: _buildTile(0)),
            const SizedBox(width: 6),
            Expanded(
              flex: 2,
              child: Column(
                children: [
                  Expanded(child: _buildTile(1)),
                  const SizedBox(height: 6),
                  Expanded(child: _buildTile(2)),
                ],
              ),
            ),
          ],
        );
      case MultiStreamLayout.fourGrid:
        return Column(
          children: [
            Expanded(
              child: Row(
                children: [
                  Expanded(child: _buildTile(0)),
                  const SizedBox(width: 6),
                  Expanded(child: _buildTile(1)),
                ],
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: Row(
                children: [
                  Expanded(child: _buildTile(2)),
                  const SizedBox(width: 6),
                  Expanded(child: _buildTile(3)),
                ],
              ),
            ),
          ],
        );
    }
  }

  Widget _buildTile(int index) {
    final slot = _slots[index];
    final controller = slot.controller;
    final isFocused = _focusedSlot == index;

    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF121212),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: controller != null ? Colors.white24 : Colors.white12,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: controller == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.live_tv_rounded,
                    size: 40,
                    color: Colors.white.withValues(alpha: 0.45),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Slot ${index + 1}',
                    style: const TextStyle(color: Colors.white70),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () => _openUrlDialog(index),
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('Add Stream'),
                  ),
                ],
              ),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                VlcPlayer(
                  key: ValueKey('pilot_vlc_${index}_${slot.url}'),
                  controller: controller,
                  fit: VlcVideoFit.contain,
                  backgroundColor: Colors.black,
                ),
                Positioned(
                  top: 8,
                  left: 8,
                  right: 8,
                  child: ValueListenableBuilder<VlcPlayerValue>(
                    valueListenable: controller,
                    builder: (context, value, _) {
                      return Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.65),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'Stream ${index + 1}${value.isBuffering ? ' (Buffering...)' : ''}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                              ),
                            ),
                          ),
                          const Spacer(),
                          _TileIconButton(
                            tooltip: value.isPlaying ? 'Pause' : 'Play',
                            icon: value.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            onPressed: () => _togglePlayPause(index),
                          ),
                          _TileIconButton(
                            tooltip: slot.muted ? 'Unmute' : 'Mute',
                            icon: slot.muted
                                ? Icons.volume_off_rounded
                                : Icons.volume_up_rounded,
                            onPressed: () => _toggleMute(index),
                          ),
                          _TileIconButton(
                            tooltip: isFocused ? 'Exit Focus' : 'Focus Stream',
                            icon: isFocused
                                ? Icons.fullscreen_exit_rounded
                                : Icons.fullscreen_rounded,
                            onPressed: () {
                              setState(() {
                                _focusedSlot = isFocused ? null : index;
                              });
                            },
                          ),
                          _TileIconButton(
                            tooltip: 'Change Stream',
                            icon: Icons.edit_rounded,
                            onPressed: () => _openUrlDialog(index),
                          ),
                          _TileIconButton(
                            tooltip: 'Close Slot',
                            icon: Icons.close_rounded,
                            onPressed: () => _clearSlot(index),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}

class _TileIconButton extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;

  const _TileIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Material(
        color: Colors.black.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(6),
        child: IconButton(
          tooltip: tooltip,
          icon: Icon(icon, color: Colors.white, size: 18),
          constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
          padding: EdgeInsets.zero,
          onPressed: onPressed,
        ),
      ),
    );
  }
}

class _StreamSlotState {
  final int index;
  String? url;
  VlcPlayerController? controller;
  bool muted = false;
  String? errorMessage;

  _StreamSlotState({required this.index});

  void dispose() {
    controller?.dispose();
    controller = null;
  }
}
