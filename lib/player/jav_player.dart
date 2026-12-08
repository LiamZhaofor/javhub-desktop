import 'dart:convert';

import 'package:media_kit/media_kit.dart';

import 'stream_proxy.dart' show trace;

/// media_kit's [Player] with a quicker seek for the seek bar (the desktop one is media_kit's
/// own), the phone's swipe and the notification's: a far jump out of what mpv holds in
/// memory goes to the keyframe before the place. A precise seek there first loads and decodes
/// everything from that keyframe on - up to ~8 s of the movie - before its first picture:
/// measured (real libmpv; a 6 Mbps movie with a keyframe every 8 s; 115's ~220 ms to a first
/// byte and ~6 MB/s a connection) ~0.64 s a seek against ~0.43 s.
///
/// Into what is held in memory (no network: as quick either way) and for a near jump (the
/// keyframe before a place just ahead can be behind where it plays now) the seek stays exact,
/// as [exactSeek] always is (the ±N s steps).
class JavPlayer extends Player {
  JavPlayer({super.configuration});

  /// A jump at least this long may land on a keyframe (it lands up to one keyframe
  /// interval, ~2-10 s, before the place).
  static const farJump = Duration(seconds: 30);

  Future<void> exactSeek(Duration to) => super.seek(to);

  @override
  Future<void> seek(Duration duration) async {
    final np = platform;
    if (np is! NativePlayer || state.completed || (duration - state.position).abs() < farJump) {
      return super.seek(duration);
    }
    if (!toKeyframe(state.position, duration, await bufferedRanges())) return super.seek(duration);
    final s = (duration.inMilliseconds / 1000).toStringAsFixed(3);
    trace('seek to $s s (to the keyframe before)');
    try {
      await np.command(['seek', s, 'absolute+keyframes']);
    } catch (_) {
      await super.seek(duration);
    }
  }

  /// Whether a seek from [from] to [to] goes to the keyframe before [to]: a far jump out of
  /// [buffered] (mpv's cache, seconds).
  static bool toKeyframe(Duration from, Duration to, List<(double, double)> buffered) {
    if ((to - from).abs() < farJump) return false;
    final t = to.inMilliseconds / 1000;
    return !buffered.any((r) => t >= r.$1 && t <= r.$2 - 0.5);
  }

  /// The stretches of the movie mpv holds in memory (its demuxer cache), in seconds:
  /// a seek into one of them needs no network.
  Future<List<(double, double)>> bufferedRanges() async {
    final np = platform;
    if (np is! NativePlayer) return const [];
    try {
      return parseRanges(await np.getProperty('demuxer-cache-state'));
    } catch (_) {
      return const [];
    }
  }

  /// The seekable ranges in mpv's `demuxer-cache-state`.
  static List<(double, double)> parseRanges(String json) {
    try {
      final j = jsonDecode(json);
      return [
        for (final r in (j is Map ? j['seekable-ranges'] as List? : null) ?? const [])
          ((r['start'] as num).toDouble(), (r['end'] as num).toDouble()),
      ];
    } catch (_) {
      return const [];
    }
  }
}
