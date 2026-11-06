#pragma once

#include "include/just_audio_engine/just_audio_engine_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <AL/al.h>
#include <AL/alc.h>
#include <AL/alext.h>   // OpenAL Soft extensions (HRTF, effects, stereo angles)

#include <sndfile.h>

#include <atomic>
#include <chrono>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#define JUST_AUDIO_ENGINE_PLUGIN(obj) \
    (G_TYPE_CHECK_INSTANCE_CAST((obj), just_audio_engine_plugin_get_type(), JustAudioEnginePlugin))

// ── C++ impl ──────────────────────────────────────────────────────────────────

struct JASource {
    ALuint buffer   = 0;            // decoded; 0 for a streamed source
    int    channels = 1;            // 1 or 2; more are refused at load
    int    rate     = 0;
    bool   stream   = false;        // read from [path] by each voice as it plays
    std::string path;               // the resolved file
    // (L+R)/2 of a stereo buffer, made the first time a spatial voice plays
    // it (see EnsureMonoFold). 0 = not made.
    ALuint monoBuffer = 0;
    bool   foldFailed = false;
};

// A streamed voice's file and the OpenAL buffers queued from it, refilled
// by the poller as the source plays them.
struct JAStream {
    static constexpr int kBuffers = 4;   // each a quarter of a second
    SNDFILE* file = nullptr;
    int      channels = 1;              // in the file
    int      rate = 0;
    bool     fold = false;              // a spatial voice of a stereo file: (L+R)/2
    bool     finished = false;          // the file is over (and does not loop)
    ALuint   buffers[kBuffers] = {};
    ~JAStream() { if (file) sf_close(file); }
};

// One effect of a voice's chain, as Dart sent it.
struct JAEffect {
    std::string type;
    std::map<std::string, double> params;
};

struct JAVoice {
    ALuint source = 0;
    float  volume = 1.0f;
    float  pan    = 0.0f;
    float  pitch  = 1.0f;
    float  speed  = 1.0f;           // playback rate is pitch x speed
    // Make-up gain of the mono pan law (see MonoPanPlacement); 1 for stereo.
    float  panGain = 1.0f;
    // Low-pass cutoff in Hz from play / setVoiceMixes, spatial voices only.
    // 0 = open.
    float  lowPass = 0.0f;
    // Cutoffs in Hz of a 'lowpass' and a 'highpass' effect. 0 = none.
    float  effectLowPass = 0.0f;
    float  effectHighPass = 0.0f;
    bool   loop   = false;
    bool   paused = false;
    bool   isProtected = false;
    bool   spatial = false;
    // Plays a stereo buffer unspatialized: its pan is a balance.
    bool   stereo  = false;
    ALuint filter = 0;              // EFX direct filter. 0 = none
    ALuint effect = 0;              // EFX effect on aux send 0, and its slot
    ALuint effectSlot = 0;
    std::string sourceId;
    // A streamed voice's file and buffers; null for a decoded one.
    std::shared_ptr<JAStream> stream;
    // A fade the poller steps: from [fadeFrom] to [fadeTo] over [fadeMs]
    // from [fadeStart]. Any volume set stops it.
    bool   fading   = false;
    float  fadeFrom = 0.0f;
    float  fadeTo   = 0.0f;
    int    fadeMs   = 0;
    std::chrono::steady_clock::time_point fadeStart;
};

class JustAudioPlayerLinux {
public:
    JustAudioPlayerLinux();
    ~JustAudioPlayerLinux();

    bool Initialize();
    void Dispose();

    // The new source's id, or "" with [error] set.
    std::string LoadSource(const std::string& path, bool stream, std::string& error);
    void        DisposeSource(const std::string& sourceId);

    std::string PlayVoice(const std::string& sourceId,
                          float volume, bool loop, float pan,
                          float pitch, float speed,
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

    // Batched updates, one mixer update each; unknown ids are skipped.
    // SetVoiceMixes takes 4 values per id: gain, pan, pitch, lowPass.
    void SetVoiceMixes(const std::vector<std::string>& ids, const std::vector<double>& values);
    void SetVoiceVolumes(const std::vector<std::string>& ids, const std::vector<double>& values);
    void StopVoices(const std::vector<std::string>& ids);

    // The voice's effects, in order, in place of the ones it had.
    void SetEffects(const std::string& voiceId, const std::vector<JAEffect>& effects);

    void SetEventCallback(std::function<void(const std::string&)> cb);

private:
    ALCdevice*  device_  = nullptr;
    ALCcontext* context_ = nullptr;

    std::map<std::string, JASource> sources_;
    std::map<std::string, JAVoice>  voices_;
    std::mutex   mutex_;
    float        globalVolume_ = 1.0f;
    int          srcCounter_   = 0;
    int          vcCounter_    = 0;

    // Extensions found by Initialize.
    bool efx_          = false;     // ALC_EXT_EFX, with every entry point below
    bool stereoAngles_ = false;     // AL_EXT_STEREO_ANGLES

    // Effects and filters (OpenAL Soft EFX extension)
    LPALGENEFFECTS    alGenEffects_    = nullptr;
    LPALDELETEEFFECTS alDeleteEffects_ = nullptr;
    LPALEFFECTI       alEffecti_       = nullptr;
    LPALEFFECTF       alEffectf_       = nullptr;
    LPALGENAUXILIARYEFFECTSLOTS    alGenAuxSlots_    = nullptr;
    LPALDELETEAUXILIARYEFFECTSLOTS alDeleteAuxSlots_ = nullptr;
    LPALAUXILIARYEFFECTSLOTI       alAuxSlotI_       = nullptr;
    LPALGENFILTERS    alGenFilters_    = nullptr;
    LPALDELETEFILTERS alDeleteFilters_ = nullptr;
    LPALFILTERI       alFilteri_       = nullptr;
    LPALFILTERF       alFilterf_       = nullptr;

    // AL_SOFT_deferred_updates: a batch reaches the mixer as one update.
    LPALDEFERUPDATESSOFT   alDeferUpdates_   = nullptr;
    LPALPROCESSUPDATESSOFT alProcessUpdates_ = nullptr;

    std::function<void(const std::string&)> onVoiceEnded_;

    // The poller: finds voices that ended, steps fades and feeds streams,
    // every 16 ms. One thread, joined by Dispose.
    std::thread        pollerThread_;
    std::atomic<bool>  pollerRunning_{false};
    void StartPoller();
    void StopPoller();

    // These take a voice whose lock (mutex_) is held.
    void ApplyPan(JAVoice& v);      // and the gain, which carries the pan law
    void ApplyGain(const JAVoice& v);
    void ApplyPitch(const JAVoice& v);
    void ApplyLowPass(JAVoice& v);  // the direct filter: low-pass, high-pass or both
    void SetVolumeLocked(JAVoice& v, float volume);
    void StepFades();
    bool FillStreamBuffer(JAVoice& v, ALuint buffer);
    void FeedStream(JAVoice& v);
    void ClearVoiceEffects(JAVoice& v);
    void ReleaseEffect(JAVoice& v);
    void ReleaseVoice(JAVoice& v);  // stops it, frees its source, filter, effect, stream

    // Buffers of disposed sources that a voice still played when they were
    // let go: deleted once no voice holds them. With mutex_ held.
    std::vector<ALuint> orphanBuffers_;
    void DeleteBuffer(ALuint buffer);
    void DeleteOrphanBuffers();
    void BeginBatch();
    void EndBatch();

    void EnsureMonoFold(const std::string& sourceId);   // takes the lock
    static bool Decode(const std::string& file, std::vector<float>& samples,
                       int& channels, int& rate, std::string& error);
    std::string ResolveAssetPath(const std::string& path);
    bool HasEFX();
};
