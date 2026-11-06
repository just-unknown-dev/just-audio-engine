// audioAssetKey: what every backend and the engine take a path to be.

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/backend/audio_asset_key.dart';

void main() {
  test('an app asset key is left as it is', () {
    expect(audioAssetKey('assets/sfx/jump.wav'), 'assets/sfx/jump.wav');
  });

  test('a package asset key is left as it is', () {
    expect(audioAssetKey('packages/kit/a.wav'), 'packages/kit/a.wav');
  });

  test('a bare path is taken to be under assets/', () {
    expect(audioAssetKey('sfx/jump.wav'), 'assets/sfx/jump.wav');
  });
}
