// AudioEffect: the effects a voice takes, and how they go to the players.

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';

void main() {
  test('the four effects every player knows, and no more', () {
    expect(AudioEffectType.values.map((t) => t.name), [
      'reverb',
      'lowpass',
      'highpass',
      'eq',
    ]);
  });

  test('reverb sets its room', () {
    final fx = AudioEffect.reverb(roomSize: 0.8, damping: 0.3, wetLevel: 0.5);
    expect(fx.type, AudioEffectType.reverb);
    expect(fx.params, {'roomSize': 0.8, 'damping': 0.3, 'wetLevel': 0.5});
  });

  test('lowpass and highpass set frequency and q, Butterworth by '
      'default', () {
    final low = AudioEffect.lowpass(frequency: 400, q: 2.0);
    expect(low.type, AudioEffectType.lowpass);
    expect(low.params, {'frequency': 400, 'q': 2.0});
    expect(AudioEffect.highpass().params['q'], closeTo(0.7071, 1e-4));
  });

  test('eq sets frequency, gain and q', () {
    final fx = AudioEffect.eq(frequency: 2000, gain: -6, q: 2);
    expect(fx.type, AudioEffectType.eq);
    expect(fx.params, {'frequency': 2000, 'gain': -6, 'q': 2});
  });

  test('toMap is what the native players read', () {
    expect(AudioEffect.lowpass(frequency: 500, q: 1).toMap(), {
      'type': 'lowpass',
      'params': {'frequency': 500, 'q': 1},
    });
  });

  test('effects with the same type and settings are equal', () {
    expect(AudioEffect.eq(gain: 3), AudioEffect.eq(gain: 3));
    expect(AudioEffect.eq(gain: 3).hashCode, AudioEffect.eq(gain: 3).hashCode);
    expect(AudioEffect.eq(gain: 3), isNot(AudioEffect.eq(gain: 4)));
  });
}
