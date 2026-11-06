#
# One player for iOS and macOS (pubspec.yaml: sharedDarwinSource). The same
# sources build with Swift Package Manager: just_audio_engine/Package.swift.
#
Pod::Spec.new do |s|
  s.name             = 'just_audio_engine'
  s.version          = '2.0.0'
  s.summary          = 'Game audio for Flutter: the iOS and macOS player.'
  s.description      = <<-DESC
The AVAudioEngine player of just_audio_engine: sound effects, music, streams,
3-D sound worked out in Dart, and per-voice effects.
                       DESC
  s.homepage         = 'https://github.com/just-unknown-dev/just-audio-engine'
  s.license          = { :type => 'BSD-3-Clause', :file => '../LICENSE' }
  s.author           = { 'Just Unknown Dev' => 'dev@justunknown.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'just_audio_engine/Sources/just_audio_engine/**/*.swift'

  s.ios.deployment_target = '13.0'
  s.osx.deployment_target = '10.15'

  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'

  # Flutter.framework does not contain a i386 slice.
  s.ios.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.osx.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version = '5.9'
end
