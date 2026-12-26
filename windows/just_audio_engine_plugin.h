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
#include <chrono>
#include <condition_variable>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

namespace just_audio_engine {

// ─── AudioSource ─────────────────────────────────────────────────────────────

// A loaded sound. A decoded one holds its PCM; a streamed one only its file,
// which each voice playing it reads as it plays. Voices hold it too (a
// shared_ptr), so disposing of it while one plays frees nothing XAudio2 is
// still reading.
struct AudioSource {
    AudioSource() { ++liveCount; }
    ~AudioSource() { --liveCount; }
    AudioSource(const AudioSource&) = delete;
    AudioSource& operator=(const AudioSource&) = delete;

    // AudioSources alive, for debugCounts.
    inline static std::atomic<int> liveCount{0};

    std::vector<BYTE>    pcmData;   // Interleaved 32-bit float PCM (decoded)
    WAVEFORMATEX         format{};  // 32-bit float, the file's channels and rate
    UINT32               frames{};
    bool                 stream = false;
    std::wstring         path;      // The file (streamed)
};

// ─── StreamFeed ──────────────────────────────────────────────────────────────

// A streamed voice's reader and the buffers XAudio2 still reads, fed by the
// player's worker thread. Only the worker touches [reader]; [queued] is
// touched with the player's mutex held.
struct StreamFeed {
    Microsoft::WRL::ComPtr<IMFSourceReader> reader;
    std::deque<std::vector<float>> queued;
    bool opened   = false;
    bool finished = false;   // its last buffer is queued: no more come
};

// ─── AudioVoice ──────────────────────────────────────────────────────────────

struct AudioVoice {
    IXAudio2SourceVoice*          xvoice   = nullptr;
    // What it plays: kept alive as long as the voice is.
    std::shared_ptr<AudioSource>  source;
    // A streamed voice's feed; null for a decoded one.
    std::shared_ptr<StreamFeed>   feed;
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
    // A fade the worker steps: from [fadeFrom] to [fadeTo] over [fadeMs]
    // from [fadeStart]. Any volume set stops it.
    bool                 fading   = false;
    float                fadeFrom = 0.0f;
    float                fadeTo   = 0.0f;
    int                  fadeMs   = 0;
    std::chrono::steady_clock::time_point fadeStart;
};

// ─── Voice callback ──────────────────────────────────────────────────────────

class VoiceCallback : public IXAudio2VoiceCallback {
public:
    std::function<void()> onEnd;
    // A buffer finished: a streamed voice may want the next.
    std::function<void()> onBufferEnd;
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
    void STDMETHODCALLTYPE OnBufferEnd(void*)                   override { if (onBufferEnd) onBufferEnd(); }
    void STDMETHODCALLTYPE OnLoopEnd(void*)                     override {}
    void STDMETHODCALLTYPE OnVoiceError(void*, HRESULT)         override {}
};

// One effect of a voice's chain, as Dart sent it.
struct EffectSpec {
    std::string type;
    std::map<std::string, double> params;
};

// ─── JustAudioEnginePlayer ───────────────────────────────────────────────────

class JustAudioEnginePlayer {
public:
    // Answers a load, on the platform thread: the source's id, or "" and why.
    using LoadDone = std::function<void(const std::string& id, const std::string& error)>;

    JustAudioEnginePlayer();
    ~JustAudioEnginePlayer();

    // Answers an initialize, on the platform thread: whether audio started.
    using InitDone = std::function<void(bool ok)>;

    // Starts audio here and now.
    bool Initialize();
    // Starts audio on the worker thread and answers [done] on the platform
    // thread: opening the audio device can take half a second, and the
    // game goes on loading meanwhile. Without a notifier (see SetNotifier),
    // starts here and answers at once.
    void InitializeAsync(InitDone done);
    // Stops everything. Loads still waiting are answered (as failed) when
    // [answer] is true; not while the engine itself is going away.
    void Dispose(bool answer = true);

    // Where to post "events are waiting" so they are sent on the platform
    // thread at once: the Flutter view, whose top-level window gets the
    // message, and the message. Without one, events wait for the next
    // call, and loads decode inline.
    void SetNotifier(HWND view, UINT message);

    // Source. A load decodes (or, streamed, opens) on the worker thread and
    // answers [done] on the platform thread.
    void LoadSource(const std::string& assetPath, bool stream, LoadDone done);
    // Bytes a source holds decoded; 0 for a stream or an unknown one.
    size_t SourceBytes(const std::string& sourceId);
    void DisposeSource(const std::string& sourceId);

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
    // per voice (gain, pan, pitch, low-pass cutoff in Hz, 0 = open) and
    // applies the whole batch in one XAudio2 operation set.
    void SetVoiceMixes(const std::vector<std::string>& ids, const std::vector<double>& values);
    void SetVolumes(const std::vector<std::string>& ids, const std::vector<double>& values);
    void StopVoices(const std::vector<std::string>& ids);

    // The voice's effects, in order, in place of the ones it had.
    void SetEffects(const std::string& voiceId, const std::vector<EffectSpec>& effects);

    // Sources held, AudioSources alive (held or kept by a voice), voices.
    std::map<std::string, int> DebugCounts();
    // A voice's volume and whether a fade runs on it; false if it is gone.
    bool DebugVoice(const std::string& voiceId, float& volume, bool& fading);

    // Event sink (voice ended)
    void SetEventSink(std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink);
    // On the platform thread: sends the voice-ended events and answers the
    // loads that are waiting.
    void DrainPendingEvents();

private:
    struct LoadJob { std::string assetPath; bool stream; LoadDone done; };
    struct LoadResult { LoadDone done; std::string id; std::string error; };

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

    // Where waiting events are announced (see SetNotifier).
    HWND                 notifyView_    = nullptr;
    UINT                 notifyMessage_ = 0;

    // Voice-ended events and answered loads, queued off the platform thread
    // and drained on it.
    std::mutex               pendingMutex_;
    std::vector<std::string> pendingEnded_;
    std::vector<LoadResult>  pendingLoads_;
    // The worker's start, once it has run: whether it worked.
    bool                     startDone_ = false;
    bool                     startOk_ = false;
    // Waiting for the worker's start; platform thread only.
    InitDone                 initDone_;

    std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> eventSink_;

    // The worker: steps fades, feeds streamed voices and decodes loads. One
    // thread, joined by Dispose, so nothing outlives the player. It never
    // waits on the platform thread (it only posts to it), and every read
    // loop it runs checks [workCancel_], so the join is never long.
    std::thread              worker_;
    std::mutex               workMutex_;
    std::condition_variable  workCv_;
    bool                     workStop_ = false;
    // Set by StopWorker before it joins: a decode or a stream read under
    // way gives up at its next sample.
    std::atomic<bool>        workCancel_{false};
    bool                     workWanted_ = false;
    // Set by InitializeAsync: the worker starts audio first.
    bool                     startWanted_ = false;
    std::deque<LoadJob>      loadJobs_;

    void StartWorker();
    void StopWorker();
    void WakeWorker();
    void WorkerLoop();
    bool StepFades();          // with mutex_ held; whether any fade runs
    void FeedStreams();        // takes mutex_ itself
    void RunLoad(LoadJob& job);
    // Media Foundation, XAudio2 and the mastering voice; whether they
    // started. On the platform thread or the worker.
    bool StartAudio();

    // Decodes the whole file. On the worker, [cancel] is its workCancel_:
    // set, the decode stops and fails.
    bool LoadPCMFromFile(const std::wstring& path, AudioSource& out, std::string& errOut,
                         const std::atomic<bool>* cancel = nullptr);
    bool ProbeFile(const std::wstring& path, AudioSource& out, std::string& errOut);
    std::string AddSource(std::shared_ptr<AudioSource> source);
    void Post();               // announces waiting events
    void EmitVoiceEnded(const std::string& voiceId);
    // With mutex_ held: route [voice]'s channels for its pan, set its
    // playback rate, set its low-pass.
    void ApplyPan(AudioVoice& voice, UINT32 operationSet = XAUDIO2_COMMIT_NOW);
    void ApplyRate(AudioVoice& voice, UINT32 operationSet = XAUDIO2_COMMIT_NOW);
    void ApplyLowPass(AudioVoice& voice, float hz, UINT32 operationSet = XAUDIO2_COMMIT_NOW);
    void SetVolumeLocked(AudioVoice& voice, float volume);
    void StopVoiceLocked(const std::string& voiceId);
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

    flutter::PluginRegistrarWindows* registrar_;
    std::optional<int> windowProcId_;
    std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> method_channel_;
    std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>>  event_channel_;
    std::unique_ptr<JustAudioEnginePlayer>                           player_;
};

}  // namespace just_audio_engine
