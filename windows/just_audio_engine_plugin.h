#pragma once

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <xaudio2.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <wrl/client.h>

#include <flutter/method_channel.h>
#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <atomic>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace just_audio_engine {

// ─── Forward declarations ─────────────────────────────────────────────────────

struct AudioSource;
struct AudioVoice;
class  JustAudioEnginePlayer;

// ─── AudioSource ─────────────────────────────────────────────────────────────

struct AudioSource {
    std::vector<BYTE>    pcmData;   // Interleaved 32-bit float PCM
    WAVEFORMATEX         format{};
    UINT32               frames{};
};

// ─── AudioVoice ──────────────────────────────────────────────────────────────

struct AudioVoice {
    IXAudio2SourceVoice* xvoice   = nullptr;
    std::string          sourceId;
    float                volume   = 1.0f;
    float                pan      = 0.0f;
    float                pitch    = 1.0f;
    float                speed    = 1.0f;
    WORD                 channels = 1;
    DWORD                sampleRate = 48000;
    // Placed by SetVoiceMixes: a stereo source folds to a point, and the
    // voice has a low-pass filter for muffling.
    bool                 spatial  = false;
    bool                 loop     = false;
    bool                 isProtected = false;
    bool                 active   = true;
    // Bumped by each fade and by CancelVoiceFade: a fade still stepping
    // with an older number stops.
    int                  fadeGeneration = 0;
};

// ─── Voice callback ──────────────────────────────────────────────────────────

class VoiceCallback : public IXAudio2VoiceCallback {
public:
    std::function<void()> onEnd;
    // Passes that end without ending the voice: one that was playing when
    // the voice was set to loop, with a looping copy queued behind it.
    std::atomic<int> skipEnds{0};
    // Buffers the voice has begun: until the first, a flush would take every
    // buffer queued, the one about to play included.
    std::atomic<int> buffersStarted{0};

    void STDMETHODCALLTYPE OnStreamEnd() override {
        if (skipEnds.load() > 0) {
            --skipEnds;
            return;
        }
        if (onEnd) onEnd();
    }
    void STDMETHODCALLTYPE OnVoiceProcessingPassStart(UINT32) override {}
    void STDMETHODCALLTYPE OnVoiceProcessingPassEnd()           override {}
    void STDMETHODCALLTYPE OnBufferStart(void*)                 override { ++buffersStarted; }
    void STDMETHODCALLTYPE OnBufferEnd(void*)                   override {}
    void STDMETHODCALLTYPE OnLoopEnd(void*)                     override {}
    void STDMETHODCALLTYPE OnVoiceError(void*, HRESULT)         override {}
};

// ─── JustAudioEnginePlayer ─────────────────────────────────────────────────────────

class JustAudioEnginePlayer {
public:
    JustAudioEnginePlayer();
    ~JustAudioEnginePlayer();

    bool Initialize();
    void Dispose();

    // Source
    std::string LoadSource(const std::string& assetPath, bool stream);
    void        DisposeSource(const std::string& sourceId);

    // Voice
    std::string PlayVoice(const std::string& sourceId,
                          float volume, bool loop, float pan, float pitch, float speed,
                          bool spatial, float lowPass);
    void StopVoice(const std::string& voiceId);
    void PauseVoice(const std::string& voiceId);
    void ResumeVoice(const std::string& voiceId);
    void SetVoiceVolume(const std::string& voiceId, float volume);
    void SetVoiceLoop(const std::string& voiceId, bool loop);
    void SetVoicePan(const std::string& voiceId, float pan);
    void SetVoicePitch(const std::string& voiceId, float pitch);
    void SetVoiceSpeed(const std::string& voiceId, float speed);
    bool IsVoiceActive(const std::string& voiceId);
    void SetVoiceProtected(const std::string& voiceId, bool protect);
    void FadeVoiceVolume(const std::string& voiceId, float target, int durationMs);
    void CancelVoiceFade(const std::string& voiceId);
    void SetGlobalVolume(float volume);

    // Batches: each id with its values, in order. SetVoiceMixes takes four
    // per voice — gain, pan, pitch, low-pass cutoff (Hz, 0 = open) — and
    // applies the whole batch in one XAudio2 operation set.
    void SetVoiceMixes(const std::vector<std::string>& ids, const std::vector<double>& values);
    void SetVolumes(const std::vector<std::string>& ids, const std::vector<double>& values);
    void StopVoices(const std::vector<std::string>& ids);

    // Effects
    void SetEffect(const std::string& voiceId, const std::string& effectType,
                   const std::map<std::string, double>& params);
    void ClearEffects(const std::string& voiceId);

    // Event sink (voice ended)
    void SetEventSink(std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink);
    // Drain queued voice-ended events on the platform thread.
    void DrainPendingEvents();

private:
    Microsoft::WRL::ComPtr<IXAudio2>  xaudio2_;
    IXAudio2MasteringVoice*           masterVoice_ = nullptr;
    UINT32                            masterChannels_ = 2;
    // The last XAudio2 operation set used; 0 (commit now) is never one.
    UINT32                            operationSet_ = 0;

    std::map<std::string, std::shared_ptr<AudioSource>>  sources_;
    std::map<std::string, std::shared_ptr<AudioVoice>>   voices_;
    std::map<std::string, std::shared_ptr<VoiceCallback>> callbacks_;

    std::mutex           mutex_;
    float                globalVolume_ = 1.0f;
    int                  sourceCounter_ = 0;
    int                  voiceCounter_  = 0;

    bool coInitialized_ = false;
    bool mfStarted_     = false;

    // Voice-ended events queued from XAudio2 callback thread, drained on platform thread.
    std::mutex              pendingMutex_;
    std::vector<std::string> pendingEnded_;

    std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> eventSink_;

    bool LoadPCMFromFile(const std::string& assetPath, AudioSource& out, std::string& errOut);
    void EmitVoiceEnded(const std::string& voiceId);
    // With mutex_ held: route [voice]'s channels for its pan, set its
    // playback rate, set its low-pass.
    void ApplyPan(AudioVoice& voice, UINT32 operationSet = XAUDIO2_COMMIT_NOW);
    void ApplyRate(AudioVoice& voice, UINT32 operationSet = XAUDIO2_COMMIT_NOW);
    void ApplyLowPass(AudioVoice& voice, float hz, UINT32 operationSet = XAUDIO2_COMMIT_NOW);
    void StopVoiceLocked(const std::string& voiceId);

public:
    std::string lastError_;  // Last error detail from LoadPCMFromFile, sent back to Dart.
};

// ─── Plugin class ─────────────────────────────────────────────────────────────

class JustAudioEnginePlugin : public flutter::Plugin {
public:
    static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);
    JustAudioEnginePlugin(flutter::PluginRegistrarWindows* registrar);
    ~JustAudioEnginePlugin() override;

private:
    void HandleMethodCall(
        const flutter::MethodCall<flutter::EncodableValue>& call,
        std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

    std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel_;
    std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>>  event_channel_;
    std::unique_ptr<JustAudioEnginePlayer>                                  player_;
};

}  // namespace just_audio_engine
