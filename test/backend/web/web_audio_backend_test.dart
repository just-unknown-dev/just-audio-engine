// The web backend in a browser: where it fetches an asset from.
//
// Run with `flutter test --platform chrome test/backend/web/`; the VM run
// skips it.
@TestOn('browser')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/backend/web/web_audio_backend_web.dart';

void main() {
  test('an app asset is fetched from assets/<key>, as Flutter serves '
      'it', () {
    // The key is assets/sfx/jump.wav; Flutter web serves it under assets/.
    expect(
      WebAudioBackend.assetUrl('assets/sfx/jump.wav'),
      endsWith('assets/assets/sfx/jump.wav'),
    );
  });

  test('a bare path is an app asset', () {
    expect(
      WebAudioBackend.assetUrl('sfx/jump.wav'),
      endsWith('assets/assets/sfx/jump.wav'),
    );
  });

  test('a package asset is fetched from assets/packages/…', () {
    expect(
      WebAudioBackend.assetUrl('packages/kit/a.wav'),
      endsWith('assets/packages/kit/a.wav'),
    );
  });

  test('a name with a space is encoded', () {
    expect(
      WebAudioBackend.assetUrl('assets/a b.wav'),
      endsWith('assets/assets/a%20b.wav'),
    );
  });
}
