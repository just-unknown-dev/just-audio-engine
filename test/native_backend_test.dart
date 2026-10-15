// What the native backend does when the platform's plugin lacks a method:
// nothing, rather than throw into the game.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/src/backend/native_audio_backend.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.justunknown.justaudioengine/methods');

  tearDown(
    () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null),
  );

  test('a method the platform does not have is a no-op', () async {
    final calls = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          // What a plugin without the method answers.
          throw MissingPluginException();
        });
    final backend = NativeAudioBackend();

    await expectLater(backend.cancelFade('v_1'), completes);
    await expectLater(backend.setVoiceLoop('v_1', loop: true), completes);
    expect(calls, ['cancelFade', 'setLoop']);
  });

  test('with no plugin at all, nothing loads, plays or throws', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          throw MissingPluginException();
        });
    final backend = NativeAudioBackend();
    expect(await backend.initialize(), isFalse);
    expect(await backend.loadSource('assets/a.wav'), isNull);
    expect(await backend.playVoice('src_1'), isNull);
    expect(await backend.isVoiceActive('v_1'), isFalse);
  });

  test('a platform error is still only reported', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'boom');
        });
    await expectLater(NativeAudioBackend().cancelFade('v_1'), completes);
  });
}
