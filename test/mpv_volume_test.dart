import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:oamp/audio/mpv_deck.dart';

/// mpv cubes its volume property (volume / 100) to get the amplitude, so
/// the deck has to take the cube root of a linear level.
void main() {
  double amplitude(double mpvVolume) => math.pow(mpvVolume / 100, 3).toDouble();
  double db(double amp) => 20 * math.log(amp) / math.ln10;

  test('unity stays at 100', () {
    expect(MpvDeck.mpvVolume(1), closeTo(100, 1e-9));
  });

  test('a ReplayGain cut plays at its tagged level', () {
    for (final tag in [-12.0, -8.5, -3.0, 2.0, 6.0]) {
      final level = math.pow(10, tag / 20).toDouble();
      expect(db(amplitude(MpvDeck.mpvVolume(level))), closeTo(tag, 1e-6));
    }
  });

  test('silence and the boost limit', () {
    expect(MpvDeck.mpvVolume(0), 0);
    expect(MpvDeck.mpvVolume(-1), 0);
    expect(MpvDeck.mpvVolume(100), 200);
  });
}
