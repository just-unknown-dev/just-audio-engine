#include "just_audio_engine_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <glib.h>

#include <AL/efx.h>
#include <sndfile.h>

#include <algorithm>
#include <cassert>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <thread>

// ─── GLib plugin boilerplate ─────────────────────────────────────────────────

struct _JustAudioPlugin {
    GObject parent_instance;
    JustAudioPlayerLinux* player;       // managed by the plugin
    FlEventChannel*       event_channel;
    FlMethodChannel*      method_channel;
    FlEventChannelHandler event_handler;
};

G_DEFINE_TYPE(JustAudioEnginePlugin, just_audio_engine_plugin, G_TYPE_OBJECT)

static void just_audio_engine_plugin_dispose(GObject* object) {
    auto* self = JUST_AUDIO_ENGINE_PLUGIN(object);
    if (self->player) { self->player->Dispose(); delete self->player; self->player = nullptr; }
    G_OBJECT_CLASS(just_audio_engine_plugin_parent_class)->dispose(object);
}

static void just_audio_engine_plugin_class_init(JustAudioEnginePluginClass* klass) {
    G_OBJECT_CLASS(klass)->dispose = just_audio_engine_plugin_dispose;
}
static void just_audio_engine_plugin_init(JustAudioEnginePlugin* self) { self->player = nullptr; }

// ─── Method call handler ──────────────────────────────────────────────────────

static FlMethodResponse* handle_method(FlMethodChannel*, FlMethodCall* call, gpointer user_data) {
    auto* self = JUST_AUDIO_ENGINE_PLUGIN(user_data);
    JustAudioPlayerLinux* p = self->player;

    const gchar* name = fl_method_call_get_name(call);
    FlValue*     args = fl_method_call_get_args(call);

    auto str = [&](const char* k) -> std::string {
        FlValue* v = fl_value_lookup_string(args, k);
        return v ? fl_value_get_string(v) : std::string{};
    };
    auto dbl = [&](const char* k, double def = 0.0) -> double {
        FlValue* v = fl_value_lookup_string(args, k);
        return v ? fl_value_get_float(v) : def;
    };
    auto bln = [&](const char* k, bool def = false) -> bool {
        FlValue* v = fl_value_lookup_string(args, k);
        return v ? fl_value_get_bool(v) : def;
    };
    auto itg = [&](const char* k, int def = 0) -> int {
        FlValue* v = fl_value_lookup_string(args, k);
        return v ? fl_value_get_int(v) : def;
    };

    if (strcmp(name, "initialize") == 0) {
        bool ok = p->Initialize();
        return FL_METHOD_RESPONSE(fl_method_success_response_new(fl_value_new_bool(ok)));
    }
    if (strcmp(name, "dispose") == 0) { p->Dispose(); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }

    if (strcmp(name, "loadSource") == 0) {
        std::string id = p->LoadSource(str("path"), bln("stream"));
        g_autoptr(FlValue) map = fl_value_new_map();
        g_autoptr(FlValue) key = fl_value_new_string("sourceId");
        g_autoptr(FlValue) val = id.empty() ? fl_value_new_null() : fl_value_new_string(id.c_str());
        fl_value_set(map, key, val);
        return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
    }
    if (strcmp(name, "disposeSource") == 0) { p->DisposeSource(str("sourceId")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }

    if (strcmp(name, "play") == 0) {
        std::string id = p->PlayVoice(str("sourceId"),
            (float)dbl("volume", 1.0), bln("loop"), (float)dbl("pan"),
            (float)dbl("pitch", 1.0), (float)dbl("speed", 1.0));
        g_autoptr(FlValue) map = fl_value_new_map();
        g_autoptr(FlValue) key = fl_value_new_string("voiceId");
        g_autoptr(FlValue) val = id.empty() ? fl_value_new_null() : fl_value_new_string(id.c_str());
        fl_value_set(map, key, val);
        return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
    }

    if (strcmp(name, "stop")    == 0) { p->StopVoice(str("voiceId"));   return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "pause")   == 0) { p->PauseVoice(str("voiceId"));  return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "resume")  == 0) { p->ResumeVoice(str("voiceId")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setVolume")   == 0) { p->SetVoiceVolume(str("voiceId"), (float)dbl("volume", 1.0)); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setLoop")     == 0) { p->SetVoiceLoop(str("voiceId"), bln("loop")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setPan")      == 0) { p->SetVoicePan(str("voiceId"), (float)dbl("pan")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setPitch")    == 0) { p->SetVoicePitch(str("voiceId"), (float)dbl("pitch", 1.0)); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setSpeed")    == 0) { p->SetVoiceSpeed(str("voiceId"), (float)dbl("speed", 1.0)); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }

    if (strcmp(name, "isVoiceActive") == 0) {
        g_autoptr(FlValue) map = fl_value_new_map();
        fl_value_set_string_take(map, "active", fl_value_new_bool(p->IsVoiceActive(str("voiceId"))));
        return FL_METHOD_RESPONSE(fl_method_success_response_new(map));
    }
    if (strcmp(name, "setProtected")  == 0) { p->SetVoiceProtected(str("voiceId"), bln("protect")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "fadeVolume")    == 0) { p->FadeVoiceVolume(str("voiceId"), (float)dbl("target"), itg("durationMs", 1000)); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "cancelFade")    == 0) { p->CancelVoiceFade(str("voiceId")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setGlobalVolume") == 0) { p->SetGlobalVolume((float)dbl("volume", 1.0)); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "set3DPosition") == 0) { p->SetVoice3DPosition(str("voiceId"), (float)dbl("x"), (float)dbl("y"), (float)dbl("z")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }
    if (strcmp(name, "setListener3D") == 0) {
        p->SetListener3D((float)dbl("px"),(float)dbl("py"),(float)dbl("pz"),
                         (float)dbl("fx"),(float)dbl("fy"),(float)dbl("fz"),
                         (float)dbl("ux"),(float)dbl("uy"),(float)dbl("uz"));
        return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
    if (strcmp(name, "setEffect") == 0) {
        std::map<std::string, double> params;
        FlValue* pm = fl_value_lookup_string(args, "params");
        if (pm && fl_value_get_type(pm) == FL_VALUE_TYPE_MAP) {
            for (size_t i = 0; i < fl_value_get_length(pm); ++i) {
                const char* k = fl_value_get_string(fl_value_get_map_key(pm, i));
                double v = fl_value_get_float(fl_value_get_map_value(pm, i));
                params[k] = v;
            }
        }
        p->SetEffect(str("voiceId"), str("effectType"), params);
        return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
    if (strcmp(name, "clearEffects") == 0) { p->ClearEffects(str("voiceId")); return FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr)); }

    return FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
}

// ─── Plugin registration ──────────────────────────────────────────────────────

void just_audio_engine_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
    JustAudioEnginePlugin* plugin = JUST_AUDIO_ENGINE_PLUGIN(
        g_object_new(just_audio_engine_plugin_get_type(), nullptr));
    plugin->player = new JustAudioPlayerLinux();

    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();

    plugin->method_channel = fl_method_channel_new(
        fl_plugin_registrar_get_messenger(registrar),
        "com.justunknown.justaudioengine/methods",
        FL_METHOD_CODEC(codec));

    fl_method_channel_set_method_call_handler(
        plugin->method_channel, handle_method, plugin, nullptr);

    // Event channel for voice-ended events.
    plugin->event_channel = fl_event_channel_new(
        fl_plugin_registrar_get_messenger(registrar),
        "com.justunknown.justaudioengine/events",
        FL_METHOD_CODEC(codec));

    FlEventChannelHandler* eh = &plugin->event_handler;
    // Store channel ref in handler struct for emit.
    plugin->player->SetEventCallback([plugin](const std::string& voiceId) {
        // Emit on main thread via g_idle_add.
        struct EventData { JustAudioEnginePlugin* plugin; std::string voiceId; };
        auto* data = new EventData{plugin, voiceId};
        g_idle_add([](gpointer d) -> gboolean {
            auto* ed = static_cast<EventData*>(d);
            g_autoptr(FlValue) map = fl_value_new_map();
            fl_value_set_string_take(map, "type",    fl_value_new_string("voiceEnded"));
            fl_value_set_string_take(map, "voiceId", fl_value_new_string(ed->voiceId.c_str()));
            fl_event_channel_send(ed->plugin->event_channel, map, nullptr, nullptr);
            delete ed;
            return G_SOURCE_REMOVE;
        }, data);
    });

    g_object_unref(plugin);
}

// ─── JustAudioPlayerLinux implementation ─────────────────────────────────────

JustAudioPlayerLinux::JustAudioPlayerLinux() {}

JustAudioPlayerLinux::~JustAudioPlayerLinux() { Dispose(); }

bool JustAudioPlayerLinux::Initialize() {
    // A hot restart initializes again without having disposed. Start clean:
    // a second StartPoller() over the running thread would std::terminate.
    if (device_ || context_ || pollerThread_.joinable()) Dispose();

    device_  = alcOpenDevice(nullptr);
    if (!device_) return false;

    // Request HRTF if available (OpenAL Soft extension).
    ALCint attrs[] = { ALC_HRTF_SOFT, ALC_TRUE, 0 };
    context_ = alcCreateContext(device_, attrs);
    if (!context_) { alcCloseDevice(device_); device_ = nullptr; return false; }

    alcMakeContextCurrent(context_);

    // Load EFX extension functions.
    if (HasEFX()) {
        alGenEffects_    = (LPALGENEFFECTS)alGetProcAddress("alGenEffects");
        alDeleteEffects_ = (LPALDELETEEFFECTS)alGetProcAddress("alDeleteEffects");
        alEffecti_       = (LPALEFFECTI)alGetProcAddress("alEffecti");
        alEffectf_       = (LPALEFFECTF)alGetProcAddress("alEffectf");
        alGenAuxSlots_    = (LPALGENAUXILIARYEFFECTSLOTS)alGetProcAddress("alGenAuxiliaryEffectSlots");
        alDeleteAuxSlots_ = (LPALDELETEAUXILIARYEFFECTSLOTS)alGetProcAddress("alDeleteAuxiliaryEffectSlots");
        alAuxSlotI_       = (LPALAUXILIARYEFFECTSLOTI)alGetProcAddress("alAuxiliaryEffectSloti");
    }

    StartPoller();
    return true;
}

void JustAudioPlayerLinux::Dispose() {
    StopPoller();

    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& [id, v] : voices_) { alSourceStop(v.source); alDeleteSources(1, &v.source); }
    for (auto& [id, s] : sources_) { alDeleteBuffers(1, &s.buffer); }
    voices_.clear(); sources_.clear();

    if (context_) { alcMakeContextCurrent(nullptr); alcDestroyContext(context_); context_ = nullptr; }
    if (device_)  { alcCloseDevice(device_); device_ = nullptr; }
}

std::string JustAudioPlayerLinux::ResolveAssetPath(const std::string& path) {
    // Flutter on Linux stores assets under <exe_dir>/data/flutter_assets/
    char exePath[4096] = {};
    ssize_t len = readlink("/proc/self/exe", exePath, sizeof(exePath) - 1);
    if (len <= 0) return path;
    std::string dir(exePath, len);
    dir = dir.substr(0, dir.rfind('/'));
    std::string base = path.substr(0, 7) == "assets/" ? path.substr(7) : path;
    return dir + "/data/flutter_assets/" + base;
}

bool JustAudioPlayerLinux::LoadPCM(const std::string& assetPath, JASource& out) {
    std::string fspath = ResolveAssetPath(assetPath);
    SF_INFO info{};
    SNDFILE* sf = sf_open(fspath.c_str(), SFM_READ, &info);
    if (!sf) return false;

    std::vector<float> samples(info.frames * info.channels);
    sf_count_t read = sf_readf_float(sf, samples.data(), info.frames);
    sf_close(sf);
    if (read <= 0) return false;

    alGenBuffers(1, &out.buffer);
    out.format    = info.channels == 1 ? AL_FORMAT_MONO_FLOAT32 : AL_FORMAT_STEREO_FLOAT32;
    out.frequency = info.samplerate;
    alBufferData(out.buffer, out.format, samples.data(),
                 (ALsizei)(samples.size() * sizeof(float)), info.samplerate);
    return alGetError() == AL_NO_ERROR;
}

std::string JustAudioPlayerLinux::LoadSource(const std::string& path, bool) {
    JASource src;
    if (!LoadPCM(path, src)) return {};
    std::string id = "src_" + std::to_string(++srcCounter_);
    std::lock_guard<std::mutex> lock(mutex_);
    sources_[id] = src;
    return id;
}

void JustAudioPlayerLinux::DisposeSource(const std::string& sourceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = sources_.find(sourceId); it != sources_.end()) {
        alDeleteBuffers(1, &it->second.buffer);
        sources_.erase(it);
    }
}

std::string JustAudioPlayerLinux::PlayVoice(
    const std::string& sourceId, float volume, bool loop,
    float pan, float pitch, float speed)
{
    std::lock_guard<std::mutex> lock(mutex_);
    auto sit = sources_.find(sourceId);
    if (sit == sources_.end()) return {};

    ALuint alSrc;
    alGenSources(1, &alSrc);
    alSourcei(alSrc, AL_BUFFER, (ALint)sit->second.buffer);
    alSourcei(alSrc, AL_LOOPING, loop ? AL_TRUE : AL_FALSE);
    alSourcef(alSrc, AL_GAIN, volume * globalVolume_);
    alSourcef(alSrc, AL_PITCH, pitch * speed);
    // Stereo pan via position (simple horizontal placement on XZ plane)
    alSource3f(alSrc, AL_POSITION, pan * 5.0f, 0.0f, -1.0f);
    alSourcePlay(alSrc);

    std::string voiceId = "v_" + std::to_string(++vcCounter_);
    voices_[voiceId] = JAVoice{alSrc, volume, loop, false, sourceId};
    return voiceId;
}

void JustAudioPlayerLinux::StopVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        alSourceStop(it->second.source);
        alDeleteSources(1, &it->second.source);
        voices_.erase(it);
    }
}

void JustAudioPlayerLinux::PauseVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) alSourcePause(it->second.source);
}

void JustAudioPlayerLinux::ResumeVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) alSourcePlay(it->second.source);
}

void JustAudioPlayerLinux::SetVoiceVolume(const std::string& voiceId, float v) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.volume = v;
        alSourcef(it->second.source, AL_GAIN, v * globalVolume_);
    }
}

void JustAudioPlayerLinux::SetVoiceLoop(const std::string& voiceId, bool l) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.loop = l;
        alSourcei(it->second.source, AL_LOOPING, l ? AL_TRUE : AL_FALSE);
    }
}

void JustAudioPlayerLinux::SetVoicePan(const std::string& voiceId, float pan) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        alSource3f(it->second.source, AL_POSITION, pan * 5.0f, 0.0f, -1.0f);
}

void JustAudioPlayerLinux::SetVoicePitch(const std::string& voiceId, float pitch) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        alSourcef(it->second.source, AL_PITCH, pitch);
}

void JustAudioPlayerLinux::SetVoiceSpeed(const std::string& voiceId, float speed) {
    SetVoicePitch(voiceId, speed);
}

bool JustAudioPlayerLinux::IsVoiceActive(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        ALint state;
        alGetSourcei(it->second.source, AL_SOURCE_STATE, &state);
        return state == AL_PLAYING;
    }
    return false;
}

void JustAudioPlayerLinux::SetVoiceProtected(const std::string& voiceId, bool p) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) it->second.isProtected = p;
}

void JustAudioPlayerLinux::FadeVoiceVolume(
    const std::string& voiceId, float target, int durationMs)
{
    int generation = 0;
    float start = 0;
    { std::lock_guard<std::mutex> lock(mutex_);
      auto it = voices_.find(voiceId);
      if (it == voices_.end()) return;
      // A fade already running on this voice stops where it is.
      generation = ++it->second.fadeGeneration;
      start = it->second.volume; }
    std::thread([this, voiceId, target, durationMs, generation, start]() {
        const int steps  = 50;
        const int sleepMs = durationMs / steps;
        const float delta = (target - start) / steps;
        for (int i = 1; i <= steps; ++i) {
            { std::lock_guard<std::mutex> lock(mutex_);
              auto it = voices_.find(voiceId);
              // Stopped, cancelled, or another fade took over.
              if (it == voices_.end() || it->second.fadeGeneration != generation) return;
              it->second.volume = start + delta * i;
              alSourcef(it->second.source, AL_GAIN, it->second.volume * globalVolume_); }
            std::this_thread::sleep_for(std::chrono::milliseconds(sleepMs));
        }
    }).detach();
}

void JustAudioPlayerLinux::CancelVoiceFade(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) ++it->second.fadeGeneration;
}

void JustAudioPlayerLinux::SetGlobalVolume(float v) {
    std::lock_guard<std::mutex> lock(mutex_);
    globalVolume_ = std::clamp(v, 0.0f, 1.0f);
    alListenerf(AL_GAIN, globalVolume_);
}

void JustAudioPlayerLinux::SetVoice3DPosition(
    const std::string& voiceId, float x, float y, float z) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        alSource3f(it->second.source, AL_POSITION, x, y, z);
}

void JustAudioPlayerLinux::SetListener3D(
    float px, float py, float pz,
    float fx, float fy, float fz,
    float ux, float uy, float uz)
{
    alListener3f(AL_POSITION, px, py, pz);
    ALfloat orientation[] = {fx, fy, fz, ux, uy, uz};
    alListenerfv(AL_ORIENTATION, orientation);
}

void JustAudioPlayerLinux::SetEffect(
    const std::string& voiceId, const std::string& effectType,
    const std::map<std::string, double>& params)
{
    if (!HasEFX() || !alGenEffects_) return;
    ClearEffects(voiceId);

    std::lock_guard<std::mutex> lock(mutex_);
    auto vit = voices_.find(voiceId);
    if (vit == voices_.end()) return;

    ALuint effect, auxSlot;
    alGenEffects_(1, &effect);
    alGenAuxSlots_(1, &auxSlot);

    if (effectType == "reverb") {
        alEffecti_(effect, AL_EFFECT_TYPE, AL_EFFECT_REVERB);
        float roomSize = (float)(params.count("roomSize") ? params.at("roomSize") : 0.5);
        alEffectf_(effect, AL_REVERB_ROOM_ROLLOFF_FACTOR, roomSize * 10.0f);
        alEffectf_(effect, AL_REVERB_DECAY_TIME, roomSize * 3.0f);
    } else if (effectType == "lowpass") {
        alEffecti_(effect, AL_EFFECT_TYPE, AL_EFFECT_LOWPASS);
    } else {
        alDeleteEffects_(1, &effect);
        alDeleteAuxSlots_(1, &auxSlot);
        return;
    }

    alAuxSlotI_(auxSlot, AL_EFFECTSLOT_EFFECT, (ALint)effect);
    alSource3i(vit->second.source, AL_AUXILIARY_SEND_FILTER, (ALint)auxSlot, 0, AL_FILTER_NULL);

    voiceEffects_[voiceId]    = effect;
    voiceEffectSlots_[voiceId] = auxSlot;
}

void JustAudioPlayerLinux::ClearEffects(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!alDeleteEffects_) return;
    if (voiceEffects_.count(voiceId)) {
        ALuint eff  = voiceEffects_[voiceId];
        ALuint slot = voiceEffectSlots_[voiceId];
        if (auto it = voices_.find(voiceId); it != voices_.end())
            alSource3i(it->second.source, AL_AUXILIARY_SEND_FILTER, AL_EFFECTSLOT_NULL, 0, AL_FILTER_NULL);
        alDeleteAuxSlots_(1, &slot);
        alDeleteEffects_(1, &eff);
        voiceEffects_.erase(voiceId);
        voiceEffectSlots_.erase(voiceId);
    }
}

void JustAudioPlayerLinux::SetEventCallback(std::function<void(const std::string&)> cb) {
    onVoiceEnded_ = std::move(cb);
}

bool JustAudioPlayerLinux::HasEFX() {
    return alcIsExtensionPresent(device_, "ALC_EXT_EFX") == ALC_TRUE;
}

void JustAudioPlayerLinux::StartPoller() {
    pollerRunning_ = true;
    pollerThread_ = std::thread([this]() {
        while (pollerRunning_) {
            std::vector<std::string> ended;
            {
                std::lock_guard<std::mutex> lock(mutex_);
                for (auto& [id, voice] : voices_) {
                    if (voice.loop) continue;
                    ALint state;
                    alGetSourcei(voice.source, AL_SOURCE_STATE, &state);
                    if (state == AL_STOPPED) ended.push_back(id);
                }
                for (const auto& id : ended) {
                    if (auto it = voices_.find(id); it != voices_.end()) {
                        alDeleteSources(1, &it->second.source);
                        voices_.erase(it);
                    }
                }
            }
            for (const auto& id : ended) {
                if (onVoiceEnded_) onVoiceEnded_(id);
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(16));
        }
    });
}

void JustAudioPlayerLinux::StopPoller() {
    pollerRunning_ = false;
    if (pollerThread_.joinable()) pollerThread_.join();
}
