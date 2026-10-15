#pragma once

#include "include/just_audio_engine/just_audio_engine_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <AL/al.h>
#include <AL/alc.h>
#include <AL/alext.h>   // OpenAL Soft extensions (HRTF, effects, stereo angles)

#include <atomic>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#define JUST_AUDIO_ENGINE_PLUGIN(obj) \
    (G_TYPE_CHECK_INSTANCE_CAST((obj), just_audio_engine_plugin_get_type(), JustAudioEnginePlugin))

// ── C++ impl ──────────────────────────────────────────────────────────────────

struct JASource {
    ALuint buffer   = 0;
    int    channels = 1;            // 1 or 2; more are refused at load
    std::string path;               // the resolved file
    // (L+R)/2 of a stereo buffer, made the first time a spatial voice plays
    // it (see EnsureMonoFold). 0 = not made.
    ALuint monoBuffer = 0;
    bool   foldFailed = false;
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
    // Cutoff in Hz of a 'lowpass' effect. 0 = none.
    float  effectLowPass = 0.0f;
    bool   loop   = false;
    bool   isProtected = false;
    bool   spatial = false;
    // Plays a stereo buffer unspatialized: its pan is a balance.
    bool   stereo  = false;
    ALuint filter = 0;              // EFX direct low-pass. 0 = none
    ALuint effect = 0;              // EFX effect on aux send 0, and its slot
    ALuint effectSlot = 0;
    std::string sourceId;
    // Bumped by each fade, by CancelVoiceFade and by SetVoiceMixes: an
    // older fade stops.
    int    fadeGeneration = 0;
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

    void SetEffect(const std::string& voiceId, const std::string& effectType,
                   const std::map<std::string, double>& params);
    void ClearEffects(const std::string& voiceId);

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

    // Background poller (detects stopped voices).
    std::thread        pollerThread_;
    std::atomic<bool>  pollerRunning_{false};
    void StartPoller();
    void StopPoller();

    // These take a voice whose lock (mutex_) is held.
    void ApplyPan(JAVoice& v);      // and the gain, which carries the pan law
    void ApplyGain(const JAVoice& v);
    void ApplyPitch(const JAVoice& v);
    void ApplyLowPass(const JAVoice& v);
    void ClearVoiceEffects(JAVoice& v);
    void ReleaseEffect(JAVoice& v);
    void ReleaseVoice(JAVoice& v);  // stops it, frees its source, filter, effect
    void BeginBatch();
    void EndBatch();

    void EnsureMonoFold(const std::string& sourceId);   // takes the lock
    static bool Decode(const std::string& file, std::vector<float>& samples,
                       int& channels, int& rate, std::string& error);
    std::string ResolveAssetPath(const std::string& path);
    bool HasEFX();
};
