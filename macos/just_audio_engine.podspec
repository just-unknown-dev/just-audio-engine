Pod::Spec.new do |s|
  s.name             = 'just_audio_engine'
  s.version          = '1.0.0'
  s.summary          = 'High-performance audio pipeline for just_game_engine'
  s.description      = 'Native macOS audio backend using AVAudioEngine with spatial audio and DSP effects.'
  s.homepage         = 'https://engine.justunknown.com/'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = { 'Just Unknown Dev' => 'dev@justunknown.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'FlutterMacOS'
  s.platform         = :osx, '10.14'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  s.swift_version    = '5.9'
end
