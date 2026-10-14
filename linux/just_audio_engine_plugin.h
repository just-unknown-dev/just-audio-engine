#pragma once

#include <flutter_linux/flutter_linux.h>
#include <AL/al.h>
#include <AL/alc.h>
#include <AL/alext.h>   // OpenAL Soft extensions (HRTF, effects)
#include <sndfile.h>

#include <atomic>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

G_BEGIN_DECLS

#define JUST_AUDIO_ENGINE_TYPE_PLUGIN (just_audio_engine_plugin_get_type())
G_DECLARE_FINAL_TYPE(JustAudioEnginePlugin, just_audio_engine_plugin, JUST_AUDIO_ENGINE, PLUGIN, GObject)

void just_audio_engine_plugin_register_with_registrar(FlPluginRegistrar* registrar);

G_END_DECLS

// ── C++ impl ──────────────────────────────────────────────────────────────────

struct JASource {
    ALuint buffer = 0;
    ALenum format = AL_FORMAT_STEREO_FLOAT32;
    ALsizei frequency = 44100;
};

struct JAVoice {
    ALuint source = 0;
    float  volume = 1.0f;
    bool   loop   = false;
    bool   isProtected = false;
    std::string sourceId;
    // Bumped by each fade and by CancelVoiceFade: an older fade stops.
    int    fadeGeneration = 0;
};

class JustAudioPlayerLinux {
public:
    JustAudioPlayerLinux();
    ~JustAudioPlayerLinux();

    bool Initialize();
    void Dispose();

    std::string LoadSource(const std::string& path, bool stream);
    void        DisposeSource(const std::string& sourceId);

    std::string PlayVoice(const std::string& sourceId,
                          float volume, bool loop, float pan,
                          float pitch, float speed);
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

    void SetVoice3DPosition(const std::string& voiceId, float x, float y, float z);
    void SetListener3D(float px, float py, float pz,
                       float fx, float fy, float fz,
                       float ux, float uy, float uz);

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

    // Effects (OpenAL Soft EFX extension)
    LPALGENEFFECTS    alGenEffects_    = nullptr;
    LPALDELETEEFFECTS alDeleteEffects_ = nullptr;
    LPALEFFECTI       alEffecti_       = nullptr;
    LPALEFFECTF       alEffectf_       = nullptr;
    LPALGENAUXILIARYEFFECTSLOTS    alGenAuxSlots_    = nullptr;
    LPALDELETEAUXILIARYEFFECTSLOTS alDeleteAuxSlots_ = nullptr;
    LPALAUXILIARYEFFECTSLOTI       alAuxSlotI_       = nullptr;

    std::map<std::string, ALuint> voiceEffectSlots_;
    std::map<std::string, ALuint> voiceEffects_;

    std::function<void(const std::string&)> onVoiceEnded_;

    // Background poller (detects stopped voices).
    std::thread        pollerThread_;
    std::atomic<bool>  pollerRunning_{false};
    void StartPoller();
    void StopPoller();

    bool LoadPCM(const std::string& path, JASource& out);
    std::string ResolveAssetPath(const std::string& path);
    bool HasEFX();
};
