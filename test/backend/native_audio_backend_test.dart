// NativeAudioBackend over a mocked method channel: what it sends, what it
// does when the platform's plugin lacks a method or is missing, and how
// two backends share the one native player.

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_engine/just_audio_engine.dart';
import 'package:just_audio_engine/src/backend/native_audio_backend.dart';

const _methods = MethodChannel('com.justunknown.justaudioengine/methods');
const _events = EventChannel('com.justunknown.justaudioengine/events');

/// The event channel as a method channel: `listen` and `cancel` arrive here.
const _eventCalls = MethodChannel('com.justunknown.justaudioengine/events');

TestDefaultBinaryMessenger get _messenger =>
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// A native player that answers every call, recording it.
List<MethodCall> _fakePlayer({bool initializes = true}) {
  final calls = <MethodCall>[];
  _messenger.setMockMethodCallHandler(_methods, (call) async {
    calls.add(call);
    return switch (call.method) {
      'initialize' => initializes,
      'loadSource' => {'sourceId': 'src_1'},
      'play' => {'voiceId': 'v_1'},
      _ => null,
    };
  });
  return calls;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() async {
    await NativeAudioBackend.debugReset();
    _messenger
      ..setMockMethodCallHandler(_methods, null)
      ..setMockMethodCallHandler(_eventCalls, null)
      ..setMockStreamHandler(_events, null);
  });

  test('a method the platform does not have is a no-op', () async {
    final calls = <String>[];
    _messenger.setMockMethodCallHandler(_methods, (call) async {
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
    _messenger.setMockMethodCallHandler(_methods, (call) async {
      throw MissingPluginException();
    });
    final backend = NativeAudioBackend();
    expect(await backend.initialize(), isFalse);
    expect(await backend.loadSource('assets/a.wav'), isNull);
    expect(await backend.playVoice('src_1'), isNull);
    expect(await backend.isVoiceActive('v_1'), isFalse);
    expect(await backend.debugCounts(), isNull);
  });

  test('with no plugin at all, dispose does not throw', () async {
    _messenger.setMockMethodCallHandler(_methods, (call) async {
      throw MissingPluginException();
    });
    final backend = NativeAudioBackend();
    await backend.initialize();
    await expectLater(backend.dispose(), completes);
  });

  test('a plugin without dispose is disposed of quietly', () async {
    _messenger.setMockMethodCallHandler(_methods, (call) async {
      if (call.method == 'dispose') throw MissingPluginException();
      return call.method == 'initialize' ? true : null;
    });
    final backend = NativeAudioBackend();
    expect(await backend.initialize(), isTrue);
    await expectLater(backend.dispose(), completes);
  });

  test('a platform error is still only reported', () async {
    _messenger.setMockMethodCallHandler(_methods, (call) async {
      throw PlatformException(code: 'boom');
    });
    await expectLater(NativeAudioBackend().cancelFade('v_1'), completes);
  });

  test('it listens for events once, and only once the player '
      'started', () async {
    final listens = <String>[];
    _messenger.setMockMethodCallHandler(_eventCalls, (call) async {
      listens.add(call.method);
      return null;
    });
    _fakePlayer(initializes: false);
    final backend = NativeAudioBackend();
    expect(await backend.initialize(), isFalse);
    expect(listens, isEmpty);

    _fakePlayer();
    expect(await backend.initialize(), isTrue);
    expect(await backend.initialize(), isTrue);
    expect(listens, ['listen']);
  });

  test('sends a voice its effects, in order, in one call', () async {
    final calls = _fakePlayer();
    final backend = NativeAudioBackend();
    await backend.initialize();
    await backend.setVoiceEffects('v_1', [
      AudioEffect.reverb(roomSize: 1),
      AudioEffect.highpass(frequency: 300, q: 1),
    ]);
    final call = calls.last;
    expect(call.method, 'setEffects');
    expect(call.arguments, {
      'voiceId': 'v_1',
      'effects': [
        {
          'type': 'reverb',
          'params': {'roomSize': 1, 'damping': 0.5, 'wetLevel': 0.33},
        },
        {
          'type': 'highpass',
          'params': {'frequency': 300, 'q': 1},
        },
      ],
    });
  });

  group('two backends', () {
    late MockStreamHandlerEventSink sink;

    setUp(() {
      _messenger.setMockStreamHandler(
        _events,
        MockStreamHandler.inline(onListen: (_, events) => sink = events),
      );
    });

    test('the one initialized last has the player and its '
        'events', () async {
      final calls = _fakePlayer();
      final first = NativeAudioBackend();
      final second = NativeAudioBackend();
      final heardByFirst = <String>[];
      final heardBySecond = <String>[];
      first.voiceEndedStream.listen(heardByFirst.add);
      second.voiceEndedStream.listen(heardBySecond.add);

      await first.initialize();
      await second.initialize();
      expect(first.isActive, isFalse);
      expect(second.isActive, isTrue);

      sink.success({'type': 'voiceEnded', 'voiceId': 'v_7'});
      await pumpEventQueue();
      expect(heardBySecond, ['v_7']);
      expect(heardByFirst, isEmpty);

      // The first one's calls no longer reach the player.
      calls.clear();
      expect(await first.loadSource('assets/a.wav'), isNull);
      await first.stopVoice('v_1');
      expect(calls, isEmpty);
    });

    test('the one that lost the player leaves it, and its events, '
        'be', () async {
      final calls = _fakePlayer();
      final first = NativeAudioBackend();
      final second = NativeAudioBackend();
      final heard = <String>[];
      second.voiceEndedStream.listen(heard.add);
      await first.initialize();
      await second.initialize();

      calls.clear();
      await first.dispose();
      expect(calls.map((c) => c.method), isNot(contains('dispose')));

      sink.success({'type': 'voiceEnded', 'voiceId': 'v_2'});
      await pumpEventQueue();
      expect(heard, ['v_2']);

      await second.dispose();
      expect(calls.map((c) => c.method), contains('dispose'));
    });
  });
}
