// VoicePool: the voices playing, up to a limit, the oldest unprotected one
// stopped to make room.

import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/playback/voice_pool.dart';

import '../support/fake_audio_backend.dart';

void main() {
  late FakeAudioBackend backend;
  late VoicePool pool;
  late List<String> evicted;

  setUp(() {
    backend = FakeAudioBackend();
    evicted = [];
    pool = VoicePool(backend: backend, maxVoices: 3, onEvicted: evicted.add)
      ..attach();
  });

  tearDown(() async => pool.dispose());

  test('registers voices and tracks them', () async {
    await pool.register('v1');
    await pool.register('v2');
    expect(pool.isTracked('v1'), isTrue);
    expect(pool.isTracked('v2'), isTrue);
  });

  test('stops the oldest unprotected voice past the limit, and says '
      'so', () async {
    await pool.register('v1');
    await pool.register('v2');
    await pool.register('v3');
    await pool.register('v4');
    expect(pool.isTracked('v1'), isFalse);
    expect(backend.stoppedVoices, ['v1']);
    expect(evicted, ['v1']);
    expect(pool.isTracked('v4'), isTrue);
  });

  test('skips protected voices', () async {
    await pool.register('v1', protected: true);
    await pool.register('v2');
    await pool.register('v3');
    await pool.register('v4');
    expect(pool.isTracked('v1'), isTrue);
    expect(backend.stoppedVoices, ['v2']);
  });

  test('stops nothing when every voice is protected', () async {
    for (final id in ['v1', 'v2', 'v3', 'v4']) {
      await pool.register(id, protected: true);
    }
    expect(backend.stoppedVoices, isEmpty);
  });

  test('setProtected changes a voice\'s flag', () async {
    await pool.register('v1', protected: true);
    pool.setProtected('v1', protect: false);
    await pool.register('v2');
    await pool.register('v3');
    await pool.register('v4');
    expect(backend.stoppedVoices, ['v1']);
  });

  test('unregister forgets a voice', () async {
    await pool.register('v1');
    await pool.register('v2');
    pool.unregister('v1');
    expect(pool.isTracked('v1'), isFalse);
    expect(pool.isTracked('v2'), isTrue);
  });

  test('forgets a voice that played to its end', () async {
    await pool.register('v1');
    backend.emitVoiceEnded('v1');
    await pumpEventQueue();
    expect(pool.isTracked('v1'), isFalse);
  });

  test('stopAll stops every voice in one call', () async {
    await pool.register('v1');
    await pool.register('v2', protected: true);
    await pool.stopAll();
    expect(backend.log, contains('stopMany v1,v2'));
    expect(pool.isTracked('v1'), isFalse);
    expect(pool.isTracked('v2'), isFalse);
  });

  test('dispose stops what it holds and stops listening', () async {
    final own = VoicePool(backend: backend, maxVoices: 2)..attach();
    await own.register('a');
    await own.dispose();
    expect(backend.log, contains('stopMany a'));
    await own.register('b');
    backend.emitVoiceEnded('b');
    await pumpEventQueue();
    // No longer listening: the ended voice is still on its books.
    expect(own.isTracked('b'), isTrue);
  });
}
