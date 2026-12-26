// just_audio_engine in a small app: sound effects, music, a stream, 3-D
// sound and effects, with the channel volumes on sliders.

import 'dart:async';
import 'dart:math' as math;

// Its replacement, material_ui, needs Flutter 3.47; this package runs on 3.44.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:just_audio_engine/just_audio_engine.dart';

void main() => runApp(const AudioDemoApp());

/// The demo app.
class AudioDemoApp extends StatelessWidget {
  /// The demo app.
  const AudioDemoApp({super.key});

  @override
  Widget build(BuildContext context) =>
      const MaterialApp(title: 'just_audio_engine', home: AudioDemo());
}

/// One screen of buttons and sliders over one [AudioEngine].
class AudioDemo extends StatefulWidget {
  /// The demo screen.
  const AudioDemo({super.key});

  @override
  State<AudioDemo> createState() => _AudioDemoState();
}

class _AudioDemoState extends State<AudioDemo>
    with SingleTickerProviderStateMixin {
  // One engine for the app. The first sound starts it if initState's
  // initialize has not finished yet.
  final AudioEngine _audio = AudioEngine();
  late final Ticker _ticker;
  Duration _last = Duration.zero;

  AudioStream? _rain;
  String? _orbit;
  double _angle = 0;
  bool _withEffects = false;

  @override
  void initState() {
    super.initState();
    unawaited(_audio.initialize());
    // update() once a frame: channel volumes and 3-D placement go out here.
    _ticker = createTicker(_tick)..start();
  }

  void _tick(Duration elapsed) {
    final dt = (elapsed - _last).inMicroseconds / 1e6;
    _last = elapsed;
    if (_orbit case final id?) {
      // Round the listener, 4 m away, once every 4 s.
      _angle += dt * math.pi / 2;
      _audio.updateSfxPosition(
        id,
        Audio3DPosition(math.sin(_angle) * 4, 0, -math.cos(_angle) * 4),
      );
    }
    _audio.update(dt: dt);
  }

  @override
  void dispose() {
    _ticker.dispose();
    unawaited(_rain?.dispose());
    unawaited(_audio.dispose());
    super.dispose();
  }

  Future<void> _blip() => _audio.playSfx(
    'assets/audio/blip.wav',
    pitch: 0.8 + math.Random().nextDouble() * 0.4,
    // Applied in order; a platform skips what it cannot do.
    effects: _withEffects
        ? [
            AudioEffect.reverb(roomSize: 0.8, wetLevel: 0.4),
            AudioEffect.lowpass(frequency: 1200),
          ]
        : const [],
  );

  Future<void> _toggleOrbit() async {
    if (_orbit case final id?) {
      _orbit = null;
      await _audio.stopSfx(id);
    } else {
      _orbit = await _audio.playSfx(
        'assets/audio/tone.wav',
        loop: true,
        volume: 0.6,
        position3D: const Audio3DPosition(0, 0, -4),
        settings3D: const Audio3DSettings(maxDistance: 20, farCutoff: 2000),
      );
    }
    setState(() {});
  }

  Future<void> _toggleRain() async {
    final rain = _rain ??= await _audio.openStream(
      'assets/audio/music.wav',
      channel: AudioChannel.ambient,
    );
    if (rain == null) return;
    if (rain.isPlaying) {
      await rain.pause();
    } else if (rain.state == AudioState.paused) {
      await rain.resume();
    } else {
      await rain.play(volume: 0.8);
    }
    setState(() {});
  }

  Widget _slider(String label, AudioChannel channel) => Row(
    children: [
      SizedBox(width: 80, child: Text(label)),
      Expanded(
        child: Slider(
          value: _audio.getChannelVolume(channel),
          onChanged: (v) => setState(() => _audio.setChannelVolume(channel, v)),
        ),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('just_audio_engine')),
    body: ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton(onPressed: _blip, child: const Text('Blip')),
            FilterChip(
              label: const Text('Reverb + low-pass'),
              selected: _withEffects,
              onSelected: (on) => setState(() => _withEffects = on),
            ),
            FilledButton.tonal(
              onPressed: _toggleOrbit,
              child: Text(_orbit == null ? '3-D orbit' : 'Stop orbit'),
            ),
            FilledButton.tonal(
              onPressed: () => _audio.playMusic(
                'assets/audio/music.wav',
                fadeIn: true,
                fadeDuration: const Duration(seconds: 1),
              ),
              child: const Text('Music'),
            ),
            OutlinedButton(
              onPressed: () => _audio.stopMusic(fadeOut: true),
              child: const Text('Stop music'),
            ),
            OutlinedButton(
              onPressed: _toggleRain,
              child: Text(
                _rain?.isPlaying ?? false ? 'Pause stream' : 'Stream',
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        _slider('Master', AudioChannel.master),
        _slider('Music', AudioChannel.music),
        _slider('Effects', AudioChannel.sfx),
        _slider('Ambient', AudioChannel.ambient),
      ],
    ),
  );
}
