import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n/l10n_ext.dart';
import '../services/mp3_cutter.dart';
import '../widgets/empty_state.dart';

/// Lets the user pick an MP3, choose a start and end point while listening,
/// and save the trimmed part as a new file. Trimming is lossless.
class TrimScreen extends StatefulWidget {
  const TrimScreen({super.key});

  @override
  State<TrimScreen> createState() => _TrimScreenState();
}

class _TrimScreenState extends State<TrimScreen> {
  static const _nudge = Duration(milliseconds: 100);

  final AudioPlayer _player = AudioPlayer();
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<PlayerState>? _stateSub;

  String? _name;
  Mp3File? _mp3;
  File? _tempCopy;
  bool _loading = false;
  bool _saving = false;
  bool _playing = false;
  Duration _position = Duration.zero;
  Duration _start = Duration.zero;
  Duration _end = Duration.zero;

  /// Set while previewing the selection: playback pauses here.
  Duration? _stopAt;

  @override
  void initState() {
    super.initState();
    _posSub = _player.positionStream.listen((p) {
      final stopAt = _stopAt;
      if (stopAt != null && p >= stopAt) {
        _stopAt = null;
        _player.pause();
      }
      if (mounted) setState(() => _position = p);
    });
    _stateSub = _player.playerStateStream.listen((s) {
      final playing =
          s.playing && s.processingState != ProcessingState.completed;
      if (s.processingState == ProcessingState.completed) {
        _player.pause();
      }
      if (mounted && playing != _playing) setState(() => _playing = playing);
    });
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _stateSub?.cancel();
    _player.dispose();
    _deleteTemp();
    super.dispose();
  }

  void _deleteTemp() {
    final f = _tempCopy;
    _tempCopy = null;
    if (f != null) f.delete().catchError((_) => f);
  }

  Duration get _duration => _mp3?.duration ?? Duration.zero;

  Duration _clamp(Duration d, Duration min, Duration max) =>
      d < min ? min : (d > max ? max : d);

  void _showMessage(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _pick() async {
    final l = context.l10n;
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['mp3'],
    );
    if (file == null || !mounted) return;
    setState(() => _loading = true);
    try {
      final bytes = await file.readAsBytes();
      final mp3 = Mp3File.parse(bytes);
      await _player.stop();
      _deleteTemp();
      final dir = await getTemporaryDirectory();
      final temp = File(
        '${dir.path}/trim_${DateTime.now().millisecondsSinceEpoch}.mp3',
      );
      await temp.writeAsBytes(bytes, flush: true);
      await _player.setFilePath(temp.path);
      if (!mounted) return;
      setState(() {
        _name = file.name;
        _mp3 = mp3;
        _tempCopy = temp;
        _position = Duration.zero;
        _start = Duration.zero;
        _end = mp3.duration;
      });
    } on Mp3FormatException {
      if (mounted) _showMessage(l.trimNotMp3);
    } catch (_) {
      if (mounted) _showMessage(l.trimLoadFailed);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _togglePlay() {
    if (_playing) {
      _player.pause();
    } else {
      _stopAt = null;
      _player.play();
    }
  }

  Future<void> _previewSelection() async {
    await _player.seek(_start);
    _stopAt = _end;
    _player.play();
  }

  void _setStart(Duration d) {
    setState(() => _start = _clamp(d, Duration.zero, _end - _nudge));
  }

  void _setEnd(Duration d) {
    setState(() => _end = _clamp(d, _start + _nudge, _duration));
  }

  Future<void> _save() async {
    final mp3 = _mp3;
    if (mp3 == null) return;
    final l = context.l10n;
    await _player.pause();
    setState(() => _saving = true);
    try {
      final Uint8List out = mp3.trim(_start, _end);
      final uri = await FilePicker.saveFile(
        fileName: trimmedFileName(_name ?? 'audio.mp3'),
        bytes: out,
        mimeType: 'audio/mpeg',
      );
      if (uri != null && mounted) _showMessage(l.trimSaved);
    } catch (_) {
      if (mounted) _showMessage(l.trimSaveFailed);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final mp3 = _mp3;
    return Scaffold(
      appBar: AppBar(
        title: Text(l.trimTitle),
        actions: [
          if (mp3 != null)
            IconButton(
              tooltip: l.trimPickOther,
              icon: const Icon(Icons.library_music_outlined),
              onPressed: _loading || _saving ? null : _pick,
            ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : mp3 == null
          ? EmptyState(
              icon: Icons.content_cut_rounded,
              title: l.trimEmptyTitle,
              body: l.trimEmptyBody,
              actions: [
                FilledButton.icon(
                  onPressed: _pick,
                  icon: const Icon(Icons.library_music_outlined),
                  label: Text(l.trimPick),
                ),
              ],
            )
          : _buildEditor(context, mp3),
    );
  }

  Widget _buildEditor(BuildContext context, Mp3File mp3) {
    final l = context.l10n;
    final theme = Theme.of(context);
    final totalMs = _duration.inMilliseconds.toDouble().clamp(1.0, 1e12);
    final selection = _end - _start;
    final estimate =
        mp3.data.length *
        selection.inMicroseconds ~/
        _duration.inMicroseconds.clamp(1, 1 << 62);

    return SafeArea(
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        children: [
          Text(
            _name ?? '',
            style: theme.textTheme.titleMedium,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 4),
          Text(
            '${formatClock(_duration)} · ${context.bytes(mp3.data.length)}',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 20),

          // Playback
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 12, 8, 8),
              child: Column(
                children: [
                  Slider(
                    value: _position.inMilliseconds.toDouble().clamp(
                      0,
                      totalMs,
                    ),
                    max: totalMs,
                    onChanged: (v) =>
                        _player.seek(Duration(milliseconds: v.round())),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        Text(formatClock(_position)),
                        const Spacer(),
                        IconButton.filled(
                          tooltip: _playing ? l.trimPause : l.trimPlay,
                          iconSize: 32,
                          icon: Icon(
                            _playing
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                          ),
                          onPressed: _togglePlay,
                        ),
                        const Spacer(),
                        Text(formatClock(_duration)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // Selection
          Text(l.trimSelection, style: theme.textTheme.titleSmall),
          RangeSlider(
            values: RangeValues(
              _start.inMilliseconds.toDouble(),
              _end.inMilliseconds.toDouble(),
            ),
            max: totalMs,
            onChanged: (v) => setState(() {
              _start = Duration(milliseconds: v.start.round());
              _end = Duration(milliseconds: v.end.round());
            }),
          ),
          _PointRow(
            label: l.trimStart,
            value: _start,
            setLabel: l.trimSetToPlayhead,
            minusLabel: l.trimNudgeBack,
            plusLabel: l.trimNudgeForward,
            onMinus: () => _setStart(_start - _nudge),
            onPlus: () => _setStart(_start + _nudge),
            onSet: () => _setStart(_position),
          ),
          const SizedBox(height: 8),
          _PointRow(
            label: l.trimEnd,
            value: _end,
            setLabel: l.trimSetToPlayhead,
            minusLabel: l.trimNudgeBack,
            plusLabel: l.trimNudgeForward,
            onMinus: () => _setEnd(_end - _nudge),
            onPlus: () => _setEnd(_end + _nudge),
            onSet: () => _setEnd(_position),
          ),
          const SizedBox(height: 16),
          Text(
            l.trimNewLength(formatClock(selection), context.bytes(estimate)),
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 4),
          Text(
            l.trimLosslessNote,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 20),
          OutlinedButton.icon(
            onPressed: _previewSelection,
            icon: const Icon(Icons.play_circle_outline),
            label: Text(l.trimPreview),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _saving || selection < _nudge ? null : _save,
            icon: _saving
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.save_alt_rounded),
            label: Text(l.trimSave),
          ),
        ],
      ),
    );
  }
}

/// Start or end point: time, fine-tune buttons and "set to playhead".
class _PointRow extends StatelessWidget {
  const _PointRow({
    required this.label,
    required this.value,
    required this.setLabel,
    required this.minusLabel,
    required this.plusLabel,
    required this.onMinus,
    required this.onPlus,
    required this.onSet,
  });

  final String label;
  final Duration value;
  final String setLabel;
  final String minusLabel;
  final String plusLabel;
  final VoidCallback onMinus;
  final VoidCallback onPlus;
  final VoidCallback onSet;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        SizedBox(
          width: 64,
          child: Text(label, style: theme.textTheme.labelLarge),
        ),
        IconButton(
          icon: const Icon(Icons.remove_rounded),
          tooltip: minusLabel,
          onPressed: onMinus,
        ),
        Text(
          formatClock(value),
          style: theme.textTheme.titleMedium?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        IconButton(
          icon: const Icon(Icons.add_rounded),
          tooltip: plusLabel,
          onPressed: onPlus,
        ),
        const Spacer(),
        TextButton.icon(
          onPressed: onSet,
          icon: const Icon(Icons.my_location_rounded, size: 18),
          label: Text(setLabel),
        ),
      ],
    );
  }
}
