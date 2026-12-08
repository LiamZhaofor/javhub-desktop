import 'package:flutter_test/flutter_test.dart';
import 'package:javhub_desktop/player/jav_player.dart';

Duration _s(num s) => Duration(milliseconds: (s * 1000).round());

void main() {
  test('a far jump out of what mpv holds goes to a keyframe; a near one, or into the cache, stays exact', () {
    const cached = [(80.0, 140.0), (300.0, 310.0)];
    // far, nothing there: the keyframe before (quick: no stretch to load and decode first)
    expect(JavPlayer.toKeyframe(_s(100), _s(1800), cached), isTrue);
    expect(JavPlayer.toKeyframe(_s(1800), _s(100 - 60), cached), isTrue);
    // into the cache: exact, it needs no network either way
    expect(JavPlayer.toKeyframe(_s(100), _s(305), cached), isFalse);
    expect(JavPlayer.toKeyframe(_s(400), _s(130), cached), isFalse);
    // (its last half second is not quite there yet)
    expect(JavPlayer.toKeyframe(_s(100), _s(309.8), cached), isTrue);
    // near: the keyframe before a place just ahead may be behind where it plays now
    expect(JavPlayer.toKeyframe(_s(100), _s(129), const []), isFalse);
    expect(JavPlayer.toKeyframe(_s(100), _s(71), const []), isFalse);
    expect(JavPlayer.toKeyframe(_s(100), _s(130), const []), isTrue);
  });

  test("mpv's demuxer-cache-state: its seekable ranges", () {
    expect(
      JavPlayer.parseRanges('{"seekable-ranges":[{"start":1.5,"end":20},{"start":300,"end":310.25}],"cache-end":20}'),
      [(1.5, 20.0), (300.0, 310.25)],
    );
    expect(JavPlayer.parseRanges('{"cache-end":20}'), isEmpty);
    expect(JavPlayer.parseRanges(''), isEmpty);
    expect(JavPlayer.parseRanges('null'), isEmpty);
  });
}
