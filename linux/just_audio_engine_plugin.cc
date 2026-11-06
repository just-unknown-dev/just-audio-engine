#include "just_audio_engine_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <glib.h>

#include <AL/efx.h>
#include <sndfile.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

// ─── GLib plugin boilerplate ─────────────────────────────────────────────────

struct _JustAudioEnginePlugin {
    GObject parent_instance;
    JustAudioPlayerLinux* player;       // managed by the plugin
    FlEventChannel*       event_channel;
};

G_DEFINE_TYPE(JustAudioEnginePlugin, just_audio_engine_plugin, G_TYPE_OBJECT)

static void just_audio_engine_plugin_dispose(GObject* object) {
    auto* self = JUST_AUDIO_ENGINE_PLUGIN(object);
    if (self->player) { self->player->Dispose(); delete self->player; self->player = nullptr; }
    g_clear_object(&self->event_channel);
    G_OBJECT_CLASS(just_audio_engine_plugin_parent_class)->dispose(object);
}

static void just_audio_engine_plugin_class_init(JustAudioEnginePluginClass* klass) {
    G_OBJECT_CLASS(klass)->dispose = just_audio_engine_plugin_dispose;
}
static void just_audio_engine_plugin_init(JustAudioEnginePlugin* self) {
    self->player = nullptr;
    self->event_channel = nullptr;
}

// ─── Argument helpers ─────────────────────────────────────────────────────────

namespace {

FlValue* Arg(FlValue* args, const char* key) {
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) return nullptr;
    return fl_value_lookup_string(args, key);
}

// A number from Dart: a double, or an int where one was written.
bool AsDouble(FlValue* v, double& out) {
    if (!v) return false;
    switch (fl_value_get_type(v)) {
        case FL_VALUE_TYPE_FLOAT: out = fl_value_get_float(v); return true;
        case FL_VALUE_TYPE_INT:   out = (double)fl_value_get_int(v); return true;
        default: return false;
    }
}

// `ids`: a list of strings (anything else in it reads as "", no voice).
std::vector<std::string> StringList(FlValue* v) {
    std::vector<std::string> out;
    if (!v || fl_value_get_type(v) != FL_VALUE_TYPE_LIST) return out;
    const size_t n = fl_value_get_length(v);
    out.reserve(n);
    for (size_t i = 0; i < n; ++i) {
        FlValue* e = fl_value_get_list_value(v, i);
        out.emplace_back(fl_value_get_type(e) == FL_VALUE_TYPE_STRING ? fl_value_get_string(e) : "");
    }
    return out;
}

// `values`: a Float64List, or (defensively) a Float32List or a list of numbers.
std::vector<double> DoubleList(FlValue* v) {
    std::vector<double> out;
    if (!v) return out;
    switch (fl_value_get_type(v)) {
        case FL_VALUE_TYPE_FLOAT_LIST: {
            const double* d = fl_value_get_float_list(v);
            out.assign(d, d + fl_value_get_length(v));
            break;
        }
        case FL_VALUE_TYPE_FLOAT32_LIST: {
            const float* f = fl_value_get_float32_list(v);
            out.assign(f, f + fl_value_get_length(v));
            break;
        }
        case FL_VALUE_TYPE_LIST: {
            const size_t n = fl_value_get_length(v);
            out.resize(n, 0.0);
            for (size_t i = 0; i < n; ++i) AsDouble(fl_value_get_list_value(v, i), out[i]);
            break;
        }
        default: break;
    }
    return out;
}

// Success; the response takes its own reference to [result].
FlMethodResponse* Ok(FlValue* result = nullptr) {
    return FL_METHOD_RESPONSE(fl_method_success_response_new(result));
}

}  // namespace

// ─── Method call handler ──────────────────────────────────────────────────────

static FlMethodResponse* handle_method(JustAudioPlayerLinux* p, FlMethodCall* call) {
    const gchar* name = fl_method_call_get_name(call);
    FlValue*     args = fl_method_call_get_args(call);

    auto str = [&](const char* k) -> std::string {
        FlValue* v = Arg(args, k);
        return v && fl_value_get_type(v) == FL_VALUE_TYPE_STRING ? fl_value_get_string(v) : std::string{};
    };
    auto dbl = [&](const char* k, double def = 0.0) -> double {
        double d = def;
        AsDouble(Arg(args, k), d);
        return d;
    };
    auto bln = [&](const char* k, bool def = false) -> bool {
        FlValue* v = Arg(args, k);
        return v && fl_value_get_type(v) == FL_VALUE_TYPE_BOOL ? fl_value_get_bool(v) : def;
    };
    auto itg = [&](const char* k, int def = 0) -> int {
        FlValue* v = Arg(args, k);
        return v && fl_value_get_type(v) == FL_VALUE_TYPE_INT ? (int)fl_value_get_int(v) : def;
    };

    if (strcmp(name, "initialize") == 0) {
        g_autoptr(FlValue) ok = fl_value_new_bool(p->Initialize());
        return Ok(ok);
    }
    if (strcmp(name, "dispose") == 0) { p->Dispose(); return Ok(); }

    if (strcmp(name, "loadSource") == 0) {
        const std::string path = str("path");
        std::string error;
        std::string id = p->LoadSource(path, bln("stream"), error);
        if (id.empty()) {
            const std::string message = "Failed to load: " + path + " — " + error;
            return FL_METHOD_RESPONSE(fl_method_error_response_new("LOAD_FAILED", message.c_str(), nullptr));
        }
        g_autoptr(FlValue) map = fl_value_new_map();
        fl_value_set_string_take(map, "sourceId", fl_value_new_string(id.c_str()));
        return Ok(map);
    }
    if (strcmp(name, "disposeSource") == 0) { p->DisposeSource(str("sourceId")); return Ok(); }

    if (strcmp(name, "play") == 0) {
        std::string id = p->PlayVoice(str("sourceId"),
            (float)dbl("volume", 1.0), bln("loop"), (float)dbl("pan"),
            (float)dbl("pitch", 1.0), (float)dbl("speed", 1.0),
            bln("spatial"), (float)dbl("lowPass"));
        g_autoptr(FlValue) map = fl_value_new_map();
        fl_value_set_string_take(map, "voiceId",
            id.empty() ? fl_value_new_null() : fl_value_new_string(id.c_str()));
        return Ok(map);
    }

    if (strcmp(name, "stop")    == 0) { p->StopVoice(str("voiceId"));   return Ok(); }
    if (strcmp(name, "pause")   == 0) { p->PauseVoice(str("voiceId"));  return Ok(); }
    if (strcmp(name, "resume")  == 0) { p->ResumeVoice(str("voiceId")); return Ok(); }
    if (strcmp(name, "setVolume")   == 0) { p->SetVoiceVolume(str("voiceId"), (float)dbl("volume", 1.0)); return Ok(); }
    if (strcmp(name, "setLoop")     == 0) { p->SetVoiceLoop(str("voiceId"), bln("loop")); return Ok(); }
    if (strcmp(name, "setPan")      == 0) { p->SetVoicePan(str("voiceId"), (float)dbl("pan")); return Ok(); }
    if (strcmp(name, "setPitch")    == 0) { p->SetVoicePitch(str("voiceId"), (float)dbl("pitch", 1.0)); return Ok(); }
    if (strcmp(name, "setSpeed")    == 0) { p->SetVoiceSpeed(str("voiceId"), (float)dbl("speed", 1.0)); return Ok(); }

    if (strcmp(name, "setVoiceMixes") == 0) {
        p->SetVoiceMixes(StringList(Arg(args, "ids")), DoubleList(Arg(args, "values")));
        return Ok();
    }
    if (strcmp(name, "setVolumes") == 0) {
        p->SetVoiceVolumes(StringList(Arg(args, "ids")), DoubleList(Arg(args, "values")));
        return Ok();
    }
    if (strcmp(name, "stopMany") == 0) { p->StopVoices(StringList(Arg(args, "ids"))); return Ok(); }

    if (strcmp(name, "isVoiceActive") == 0) {
        g_autoptr(FlValue) map = fl_value_new_map();
        fl_value_set_string_take(map, "active", fl_value_new_bool(p->IsVoiceActive(str("voiceId"))));
        return Ok(map);
    }
    if (strcmp(name, "setProtected")  == 0) { p->SetVoiceProtected(str("voiceId"), bln("protect")); return Ok(); }
    if (strcmp(name, "fadeVolume")    == 0) { p->FadeVoiceVolume(str("voiceId"), (float)dbl("target"), itg("durationMs", 1000)); return Ok(); }
    if (strcmp(name, "cancelFade")    == 0) { p->CancelVoiceFade(str("voiceId")); return Ok(); }
    if (strcmp(name, "setGlobalVolume") == 0) { p->SetGlobalVolume((float)dbl("volume", 1.0)); return Ok(); }
    if (strcmp(name, "setEffects") == 0) {
        // [{type, params: {name: number}}, ...], in order.
        std::vector<JAEffect> effects;
        FlValue* list = Arg(args, "effects");
        if (list && fl_value_get_type(list) == FL_VALUE_TYPE_LIST) {
            for (size_t i = 0; i < fl_value_get_length(list); ++i) {
                FlValue* item = fl_value_get_list_value(list, i);
                if (fl_value_get_type(item) != FL_VALUE_TYPE_MAP) continue;
                JAEffect effect;
                FlValue* type = fl_value_lookup_string(item, "type");
                if (type && fl_value_get_type(type) == FL_VALUE_TYPE_STRING)
                    effect.type = fl_value_get_string(type);
                FlValue* pm = fl_value_lookup_string(item, "params");
                if (pm && fl_value_get_type(pm) == FL_VALUE_TYPE_MAP) {
                    for (size_t j = 0; j < fl_value_get_length(pm); ++j) {
                        FlValue* k = fl_value_get_map_key(pm, j);
                        double v = 0.0;
                        if (fl_value_get_type(k) == FL_VALUE_TYPE_STRING && AsDouble(fl_value_get_map_value(pm, j), v))
                            effect.params[fl_value_get_string(k)] = v;
                    }
                }
                effects.push_back(std::move(effect));
            }
        }
        p->SetEffects(str("voiceId"), effects);
        return Ok();
    }

    return FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
}

static void method_call_cb(FlMethodChannel*, FlMethodCall* call, gpointer user_data) {
    auto* self = JUST_AUDIO_ENGINE_PLUGIN(user_data);
    g_autoptr(FlMethodResponse) response = self->player
        ? handle_method(self->player, call)
        : FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    fl_method_call_respond(call, response, nullptr);
}

// ─── Plugin registration ──────────────────────────────────────────────────────

// One voiceEnded event on its way to the main loop. It holds the plugin.
struct EndedEvent { JustAudioEnginePlugin* plugin; std::string voiceId; };

static gboolean send_voice_ended(gpointer data) {
    auto* ev = static_cast<EndedEvent*>(data);
    if (ev->plugin->event_channel) {
        g_autoptr(FlValue) map = fl_value_new_map();
        fl_value_set_string_take(map, "type",    fl_value_new_string("voiceEnded"));
        fl_value_set_string_take(map, "voiceId", fl_value_new_string(ev->voiceId.c_str()));
        fl_event_channel_send(ev->plugin->event_channel, map, nullptr, nullptr);
    }
    g_object_unref(ev->plugin);
    delete ev;
    return G_SOURCE_REMOVE;
}

void just_audio_engine_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
    JustAudioEnginePlugin* plugin = JUST_AUDIO_ENGINE_PLUGIN(
        g_object_new(just_audio_engine_plugin_get_type(), nullptr));
    plugin->player = new JustAudioPlayerLinux();

    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    FlBinaryMessenger* messenger = fl_plugin_registrar_get_messenger(registrar);

    // The channel's handler keeps the plugin alive while the engine runs.
    g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
        messenger, "com.justunknown.justaudioengine/methods", FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(
        channel, method_call_cb, g_object_ref(plugin), g_object_unref);

    // Event channel for voice-ended events.
    plugin->event_channel = fl_event_channel_new(
        messenger, "com.justunknown.justaudioengine/events", FL_METHOD_CODEC(codec));

    plugin->player->SetEventCallback([plugin](const std::string& voiceId) {
        // Called on the poller thread: emit on the main thread via g_idle_add.
        auto* held = static_cast<JustAudioEnginePlugin*>(g_object_ref(plugin));
        g_idle_add(send_voice_ended, new EndedEvent{held, voiceId});
    });

    g_object_unref(plugin);
}

// ─── Pan law and low-pass ─────────────────────────────────────────────────────

namespace {

constexpr float kPi = 3.14159265358979f;

// OpenAL Soft's stereo output (its default pair-wise panning, HRTF off; the
// same in every release from 1.19 to 1.24) renders a point at virtual angle
// a, positive to the right, as
//   L = 0.5 - 0.5 sin(a) + K cos(a),   R = 0.5 + 0.5 sin(a) + K cos(a)
// with a = 1.5 x the azimuth of a mono source (+-60 degrees is wholly one
// side) and a = 3 x the angle of a stereo buffer's channel (the default
// +-30 degrees is wholly one side). K is the front term of its stereo
// decoder. Checked against 1.23.1 through a loopback device.
constexpr float kDecoderK = 0.0956623f;  // 5.52305643e-2 * sqrt(3)

struct Placement { float x, z, gain; };

// Where a mono voice goes to sound at [pan] by the equal-power law
// (L = cos t, R = sin t, t = (pan + 1) pi/4): the direction whose L:R
// matches, on the unit circle in front of the listener, and the make-up
// gain that brings L and R to cos t and sin t (OpenAL's centre is 0.596 a
// side, equal power's 0.707). Exact on OpenAL Soft's stereo output; on a
// surround output the side is right but the law is OpenAL's.
Placement MonoPanPlacement(float pan) {
    const float u  = std::tan(std::clamp(pan, -1.0f, 1.0f) * kPi / 4.0f);  // tan(t - pi/4)
    const float ku = 2.0f * kDecoderK * u;
    // R/L = tan t  <=>  sin(a) - 2Ku cos(a) = u.
    const float a  = std::atan(ku) + std::asin(u / std::sqrt(1.0f + ku * ku));
    const float az = a / 1.5f;
    const float s = std::sin(a), c = std::cos(a);
    const float l = 0.5f - 0.5f * s + kDecoderK * c;
    const float r = 0.5f + 0.5f * s + kDecoderK * c;
    return { std::sin(az), -std::cos(az), 1.0f / std::sqrt(l * l + r * r) };
}

// Angle (radians, toward its own side) of the far channel of a stereo voice
// balanced by [amount] (0..1) to the other side: its level on its own side
// is 1 - amount, as the balance law wants. Pair-wise panning cannot keep it
// off the near side as well, so the rest of it is heard there (at amount 1
// it is wholly on the near side, where the balance law drops it).
float FarChannelAngle(float amount) {
    const float own = 1.0f - std::clamp(amount, 0.0f, 1.0f);
    const float amp = std::sqrt(0.25f + kDecoderK * kDecoderK);
    // 0.5 + 0.5 sin(a) + K cos(a) = own, on the rising branch.
    const float a = std::asin((own - 0.5f) / amp) - std::atan2(kDecoderK, 0.5f);
    return a / 3.0f;
}

bool LowPassActive(float cutoff) { return cutoff > 0.0f && cutoff < 20000.0f; }

// EFX's low-pass is a high shelf at 5 kHz: give it the gain a one-pole
// low-pass at [cutoff] has there. 0 or >= 20 kHz: open.
float LowPassGainHF(float cutoff) {
    if (!LowPassActive(cutoff)) return 1.0f;
    const float r = 5000.0f / cutoff;
    return std::clamp(1.0f / std::sqrt(1.0f + r * r), 0.0f, 1.0f);
}

// EFX's high-pass is a low shelf at 250 Hz: give it the gain a one-pole
// high-pass at [cutoff] has there. 0: open.
float HighPassGainLF(float cutoff) {
    if (cutoff <= 0.0f) return 1.0f;
    const float r = 250.0f / cutoff;
    return std::clamp(r / std::sqrt(1.0f + r * r), 0.0f, 1.0f);
}

// Room for the pan law's make-up gain (up to 1.19) and for volumes above 1,
// as XAudio2 plays them; OpenAL clamps a source at 1 by default.
constexpr float kMaxSourceGain = 4.0f;

}  // namespace

// ─── JustAudioPlayerLinux implementation ─────────────────────────────────────

JustAudioPlayerLinux::JustAudioPlayerLinux() {}

JustAudioPlayerLinux::~JustAudioPlayerLinux() { Dispose(); }

bool JustAudioPlayerLinux::Initialize() {
    // A hot restart initializes again without having disposed. Start clean:
    // a second StartPoller() over the running thread would std::terminate.
    if (device_ || context_ || pollerThread_.joinable()) Dispose();

    device_  = alcOpenDevice(nullptr);
    if (!device_) return false;

    // HRTF off and plain stereo panning, so voices pan by the same law as on
    // the other platforms (whatever alsoft.conf asks for).
    std::vector<ALCint> attrs = { ALC_HRTF_SOFT, ALC_FALSE };
#ifdef ALC_OUTPUT_MODE_SOFT
    attrs.insert(attrs.end(), { ALC_OUTPUT_MODE_SOFT, ALC_STEREO_BASIC_SOFT });
#endif
    attrs.push_back(0);
    context_ = alcCreateContext(device_, attrs.data());
    if (!context_) { alcCloseDevice(device_); device_ = nullptr; return false; }

    alcMakeContextCurrent(context_);

    // The listener stays at the origin facing -Z: voices are placed relative
    // to it. Its gain is the global volume, applied only there.
    globalVolume_ = 1.0f;
    alListenerf(AL_GAIN, globalVolume_);

    // Load EFX extension functions.
    if (HasEFX()) {
        alGenEffects_    = (LPALGENEFFECTS)alGetProcAddress("alGenEffects");
        alDeleteEffects_ = (LPALDELETEEFFECTS)alGetProcAddress("alDeleteEffects");
        alEffecti_       = (LPALEFFECTI)alGetProcAddress("alEffecti");
        alEffectf_       = (LPALEFFECTF)alGetProcAddress("alEffectf");
        alGenAuxSlots_    = (LPALGENAUXILIARYEFFECTSLOTS)alGetProcAddress("alGenAuxiliaryEffectSlots");
        alDeleteAuxSlots_ = (LPALDELETEAUXILIARYEFFECTSLOTS)alGetProcAddress("alDeleteAuxiliaryEffectSlots");
        alAuxSlotI_       = (LPALAUXILIARYEFFECTSLOTI)alGetProcAddress("alAuxiliaryEffectSloti");
        alGenFilters_    = (LPALGENFILTERS)alGetProcAddress("alGenFilters");
        alDeleteFilters_ = (LPALDELETEFILTERS)alGetProcAddress("alDeleteFilters");
        alFilteri_       = (LPALFILTERI)alGetProcAddress("alFilteri");
        alFilterf_       = (LPALFILTERF)alGetProcAddress("alFilterf");
        efx_ = alGenEffects_ && alDeleteEffects_ && alEffecti_ && alEffectf_ &&
               alGenAuxSlots_ && alDeleteAuxSlots_ && alAuxSlotI_ &&
               alGenFilters_ && alDeleteFilters_ && alFilteri_ && alFilterf_;
    }
    stereoAngles_ = alIsExtensionPresent("AL_EXT_STEREO_ANGLES") == AL_TRUE;
    if (alIsExtensionPresent("AL_SOFT_deferred_updates") == AL_TRUE) {
        alDeferUpdates_   = (LPALDEFERUPDATESSOFT)alGetProcAddress("alDeferUpdatesSOFT");
        alProcessUpdates_ = (LPALPROCESSUPDATESSOFT)alGetProcAddress("alProcessUpdatesSOFT");
        if (!alDeferUpdates_ || !alProcessUpdates_) alDeferUpdates_ = alProcessUpdates_ = nullptr;
    }

    StartPoller();
    return true;
}

void JustAudioPlayerLinux::Dispose() {
    StopPoller();

    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& [id, v] : voices_) ReleaseVoice(v);
    for (auto& [id, s] : sources_) {
        if (s.buffer) alDeleteBuffers(1, &s.buffer);
        if (s.monoBuffer) alDeleteBuffers(1, &s.monoBuffer);
    }
    voices_.clear(); sources_.clear();
    // No voice holds them now.
    DeleteOrphanBuffers();
    orphanBuffers_.clear();

    if (context_) { alcMakeContextCurrent(nullptr); alcDestroyContext(context_); context_ = nullptr; }
    if (device_)  { alcCloseDevice(device_); device_ = nullptr; }
    efx_ = false;
    stereoAngles_ = false;
    alDeferUpdates_ = nullptr;
    alProcessUpdates_ = nullptr;
}

std::string JustAudioPlayerLinux::ResolveAssetPath(const std::string& path) {
    if (!path.empty() && path[0] == '/') return path;   // a file already
    // Flutter on Linux stores assets under <exe_dir>/data/flutter_assets/,
    // by their whole key ("assets/...", "packages/<name>/...").
    char exePath[4096] = {};
    ssize_t len = readlink("/proc/self/exe", exePath, sizeof(exePath) - 1);
    if (len <= 0) return path;
    std::string dir(exePath, len);
    dir = dir.substr(0, dir.rfind('/'));
    return dir + "/data/flutter_assets/" + path;
}

bool JustAudioPlayerLinux::Decode(const std::string& file, std::vector<float>& samples,
                                  int& channels, int& rate, std::string& error) {
    SF_INFO info{};
    SNDFILE* sf = sf_open(file.c_str(), SFM_READ, &info);
    if (!sf) { error = file + ": " + sf_strerror(nullptr); return false; }
    // Pan and the mono fold are defined for one or two channels.
    if (info.channels < 1 || info.channels > 2) {
        sf_close(sf);
        error = file + " has " + std::to_string(info.channels) +
                " channels; only mono and stereo are supported";
        return false;
    }
    // Read in blocks: a format may not know its frame count up front.
    const int ch = info.channels;
    std::vector<float> block(4096 * ch);
    samples.clear();
    if (info.frames > 0 && info.frames < (sf_count_t(1) << 28)) samples.reserve((size_t)info.frames * ch);
    sf_count_t n;
    while ((n = sf_readf_float(sf, block.data(), 4096)) > 0)
        samples.insert(samples.end(), block.begin(), block.begin() + n * ch);
    sf_close(sf);
    if (samples.empty()) { error = file + ": no audio frames"; return false; }
    channels = ch;
    rate = info.samplerate;
    return true;
}

std::string JustAudioPlayerLinux::LoadSource(const std::string& path, bool stream, std::string& error) {
    JASource src;
    src.path = ResolveAssetPath(path);
    if (stream) {
        // Read by each voice as it plays: only checked now.
        SF_INFO info{};
        SNDFILE* sf = sf_open(src.path.c_str(), SFM_READ, &info);
        if (!sf) { error = src.path + ": " + sf_strerror(nullptr); return {}; }
        sf_close(sf);
        if (info.channels < 1 || info.channels > 2) {
            error = src.path + " has " + std::to_string(info.channels) +
                    " channels; only mono and stereo are supported";
            return {};
        }
        src.stream = true;
        src.channels = info.channels;
        src.rate = info.samplerate;
        std::lock_guard<std::mutex> lock(mutex_);
        std::string id = "src_" + std::to_string(++srcCounter_);
        sources_[id] = src;
        return id;
    }
    std::vector<float> samples;
    int rate = 0;
    if (!Decode(src.path, samples, src.channels, rate, error)) return {};
    src.rate = rate;

    std::lock_guard<std::mutex> lock(mutex_);
    alGetError();
    alGenBuffers(1, &src.buffer);
    alBufferData(src.buffer, src.channels == 2 ? AL_FORMAT_STEREO_FLOAT32 : AL_FORMAT_MONO_FLOAT32,
                 samples.data(), (ALsizei)(samples.size() * sizeof(float)), rate);
    if (ALenum e = alGetError(); e != AL_NO_ERROR) {
        if (src.buffer) alDeleteBuffers(1, &src.buffer);
        error = "OpenAL error " + std::to_string(e) + (context_ ? "" : " (not initialized)");
        return {};
    }
    std::string id = "src_" + std::to_string(++srcCounter_);
    sources_[id] = src;
    return id;
}

void JustAudioPlayerLinux::DisposeSource(const std::string& sourceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = sources_.find(sourceId); it != sources_.end()) {
        // OpenAL refuses to delete a buffer a source still plays: a voice
        // playing it plays on, and the buffer goes once the voice has.
        DeleteBuffer(it->second.buffer);
        DeleteBuffer(it->second.monoBuffer);
        sources_.erase(it);
    }
}

void JustAudioPlayerLinux::DeleteBuffer(ALuint buffer) {
    if (!buffer) return;
    alGetError();
    alDeleteBuffers(1, &buffer);
    if (alGetError() != AL_NO_ERROR) orphanBuffers_.push_back(buffer);
}

void JustAudioPlayerLinux::DeleteOrphanBuffers() {
    std::vector<ALuint> still;
    for (ALuint buffer : orphanBuffers_) {
        alGetError();
        alDeleteBuffers(1, &buffer);
        if (alGetError() != AL_NO_ERROR) still.push_back(buffer);
    }
    orphanBuffers_.swap(still);
}

// A spatial voice pans as a point. The first time one plays a stereo source,
// the source gets a mono fold, (L+R)/2, decoded again from its file, so a
// stereo source no spatial voice plays costs nothing extra. (OpenAL Soft's
// own AL_SOURCE_SPATIALIZE_SOFT downmix is not used: its gain and width
// changed between releases — (L+R)/2 at 1.5x the azimuth in 1.21, L+R at 3x
// in 1.23.)
void JustAudioPlayerLinux::EnsureMonoFold(const std::string& sourceId) {
    std::string file;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = sources_.find(sourceId);
        // A streamed source folds as it is read (JAStream::fold).
        if (it == sources_.end() || it->second.stream || it->second.channels != 2 ||
            it->second.monoBuffer || it->second.foldFailed) return;
        file = it->second.path;
    }

    std::vector<float> samples;
    int channels = 0, rate = 0;
    std::string error;
    const bool decoded = Decode(file, samples, channels, rate, error) && channels == 2;
    if (decoded) {
        const size_t frames = samples.size() / 2;
        for (size_t i = 0; i < frames; ++i)
            samples[i] = 0.5f * (samples[2 * i] + samples[2 * i + 1]);
        samples.resize(frames);
    }

    std::lock_guard<std::mutex> lock(mutex_);
    auto it = sources_.find(sourceId);
    if (it == sources_.end() || it->second.monoBuffer) return;
    ALuint buffer = 0;
    if (decoded) {
        alGetError();
        alGenBuffers(1, &buffer);
        alBufferData(buffer, AL_FORMAT_MONO_FLOAT32, samples.data(),
                     (ALsizei)(samples.size() * sizeof(float)), rate);
        if (alGetError() != AL_NO_ERROR) {
            if (buffer) alDeleteBuffers(1, &buffer);
            buffer = 0;
        }
    }
    it->second.monoBuffer = buffer;
    it->second.foldFailed = buffer == 0;
}

std::string JustAudioPlayerLinux::PlayVoice(
    const std::string& sourceId, float volume, bool loop,
    float pan, float pitch, float speed, bool spatial, float lowPass)
{
    if (spatial) EnsureMonoFold(sourceId);

    std::lock_guard<std::mutex> lock(mutex_);
    auto sit = sources_.find(sourceId);
    if (sit == sources_.end()) return {};
    const JASource& src = sit->second;

    JAVoice v;
    v.volume = volume;
    v.pan = std::clamp(pan, -1.0f, 1.0f);
    v.pitch = pitch;
    v.speed = speed;
    v.loop = loop;
    v.spatial = spatial;
    v.sourceId = sourceId;

    alGetError();
    alGenSources(1, &v.source);
    if (alGetError() != AL_NO_ERROR) return {};   // out of sources

    if (src.stream) {
        // Read from its file as it plays: a few buffers queued, refilled by
        // the poller (FeedStream), round again at the end when it loops.
        auto stream = std::make_shared<JAStream>();
        SF_INFO info{};
        stream->file = sf_open(src.path.c_str(), SFM_READ, &info);
        if (!stream->file) { alDeleteSources(1, &v.source); return {}; }
        stream->channels = info.channels;
        stream->rate = info.samplerate;
        // A spatial voice pans as a point: a stereo file is folded as read.
        stream->fold = spatial && info.channels == 2;
        alGenBuffers(JAStream::kBuffers, stream->buffers);
        v.stream = stream;
        v.stereo = !stream->fold && info.channels == 2;
        int queued = 0;
        for (ALuint buffer : stream->buffers) {
            if (!FillStreamBuffer(v, buffer)) break;
            alSourceQueueBuffers(v.source, 1, &buffer);
            ++queued;
        }
        if (queued == 0) { ReleaseVoice(v); return {}; }
    } else {
        // A spatial voice of a stereo source plays its mono fold; without
        // one (the file could not be read again) it pans as a balance.
        const ALuint buffer = spatial && src.monoBuffer ? src.monoBuffer : src.buffer;
        v.stereo = buffer == src.buffer && src.channels == 2;
        alSourcei(v.source, AL_BUFFER, (ALint)buffer);
        alSourcei(v.source, AL_LOOPING, loop ? AL_TRUE : AL_FALSE);
    }
    // Placed relative to the listener, with no distance attenuation of
    // OpenAL's own: distance is worked out in Dart and arrives as gain.
    alSourcei(v.source, AL_SOURCE_RELATIVE, AL_TRUE);
    alSourcef(v.source, AL_ROLLOFF_FACTOR, 0.0f);
    alSourcef(v.source, AL_MAX_GAIN, kMaxSourceGain);
    // A spatial voice can take a low-pass cutoff at any time: its filter is
    // made now.
    if (spatial && efx_) {
        v.lowPass = lowPass;
        alGenFilters_(1, &v.filter);
        alFilteri_(v.filter, AL_FILTER_TYPE, AL_FILTER_LOWPASS);
    }
    ApplyPan(v);
    ApplyPitch(v);
    ApplyLowPass(v);
    alSourcePlay(v.source);

    std::string voiceId = "v_" + std::to_string(++vcCounter_);
    voices_[voiceId] = v;
    return voiceId;
}

void JustAudioPlayerLinux::ApplyPan(JAVoice& v) {
    if (v.stereo) {
        // Balance. At their default +-30 degrees the channels play L on the
        // left and R on the right as they are; a pan moves the far one.
        ALfloat angles[2] = { kPi / 6.0f, -kPi / 6.0f };   // counter-clockwise
        if (v.pan > 0.0f)      angles[0] = FarChannelAngle(v.pan);
        else if (v.pan < 0.0f) angles[1] = -FarChannelAngle(-v.pan);
        if (stereoAngles_) alSourcefv(v.source, AL_STEREO_ANGLES, angles);
        v.panGain = 1.0f;
    } else {
        const Placement p = MonoPanPlacement(v.pan);
        alSource3f(v.source, AL_POSITION, p.x, 0.0f, p.z);
        v.panGain = p.gain;
    }
    ApplyGain(v);
}

void JustAudioPlayerLinux::ApplyGain(const JAVoice& v) {
    // The voice's volume only: the global volume is the listener's gain.
    alSourcef(v.source, AL_GAIN, std::max(0.0f, v.volume) * v.panGain);
}

void JustAudioPlayerLinux::ApplyPitch(const JAVoice& v) {
    alSourcef(v.source, AL_PITCH, std::max(0.0f, v.pitch * v.speed));
}

void JustAudioPlayerLinux::ApplyLowPass(JAVoice& v) {
    if (!efx_) return;
    // The lower of the voice's cutoff and a 'lowpass' effect's; and a
    // 'highpass' effect's.
    float low = v.spatial && LowPassActive(v.lowPass) ? v.lowPass : 0.0f;
    if (LowPassActive(v.effectLowPass) && (low == 0.0f || v.effectLowPass < low))
        low = v.effectLowPass;
    const float high = v.effectHighPass > 0.0f ? v.effectHighPass : 0.0f;
    if (!v.filter) {
        if (low == 0.0f && high == 0.0f) return;   // nothing to filter yet
        alGenFilters_(1, &v.filter);
    }
    // EFX's filters are shelves: a low-pass cuts the highs, a high-pass the
    // lows, a band-pass both.
    if (low > 0.0f && high > 0.0f) {
        alFilteri_(v.filter, AL_FILTER_TYPE, AL_FILTER_BANDPASS);
        alFilterf_(v.filter, AL_BANDPASS_GAINHF, LowPassGainHF(low));
        alFilterf_(v.filter, AL_BANDPASS_GAINLF, HighPassGainLF(high));
    } else if (high > 0.0f) {
        alFilteri_(v.filter, AL_FILTER_TYPE, AL_FILTER_HIGHPASS);
        alFilterf_(v.filter, AL_HIGHPASS_GAINLF, HighPassGainLF(high));
    } else {
        alFilteri_(v.filter, AL_FILTER_TYPE, AL_FILTER_LOWPASS);
        alFilterf_(v.filter, AL_LOWPASS_GAINHF, LowPassGainHF(low));
    }
    // A source copies the filter's settings when it is attached.
    alSourcei(v.source, AL_DIRECT_FILTER, (ALint)v.filter);
}

void JustAudioPlayerLinux::ReleaseVoice(JAVoice& v) {
    alSourceStop(v.source);
    // Unqueue a streamed voice's buffers before they go.
    alSourcei(v.source, AL_BUFFER, 0);
    // The source goes first: an effect slot still in use cannot be deleted.
    alDeleteSources(1, &v.source);
    v.source = 0;
    if (v.filter && alDeleteFilters_) alDeleteFilters_(1, &v.filter);
    v.filter = 0;
    ReleaseEffect(v);
    if (v.stream) {
        alDeleteBuffers(JAStream::kBuffers, v.stream->buffers);
        v.stream.reset();
    }
}

bool JustAudioPlayerLinux::FillStreamBuffer(JAVoice& v, ALuint buffer) {
    JAStream& s = *v.stream;
    if (s.finished) return false;
    const sf_count_t want = std::max(1, s.rate / 4);
    std::vector<float> data(static_cast<size_t>(want) * s.channels);
    sf_count_t got = sf_readf_float(s.file, data.data(), want);
    if (got <= 0 && v.loop) {
        // Round again, from the start.
        sf_seek(s.file, 0, SEEK_SET);
        got = sf_readf_float(s.file, data.data(), want);
    }
    if (got <= 0) {
        s.finished = true;
        return false;
    }
    int channels = s.channels;
    if (s.fold) {
        for (sf_count_t i = 0; i < got; ++i) data[i] = 0.5f * (data[2 * i] + data[2 * i + 1]);
        channels = 1;
    }
    alBufferData(buffer, channels == 2 ? AL_FORMAT_STEREO_FLOAT32 : AL_FORMAT_MONO_FLOAT32,
                 data.data(), static_cast<ALsizei>(got * channels * sizeof(float)), s.rate);
    return true;
}

void JustAudioPlayerLinux::FeedStream(JAVoice& v) {
    // Each buffer the source has played is refilled and queued again.
    ALint processed = 0;
    alGetSourcei(v.source, AL_BUFFERS_PROCESSED, &processed);
    while (processed-- > 0) {
        ALuint buffer = 0;
        alSourceUnqueueBuffers(v.source, 1, &buffer);
        if (FillStreamBuffer(v, buffer)) alSourceQueueBuffers(v.source, 1, &buffer);
    }
    // Starved (it played every buffer before the poller came round): on.
    ALint state = 0, queued = 0;
    alGetSourcei(v.source, AL_SOURCE_STATE, &state);
    alGetSourcei(v.source, AL_BUFFERS_QUEUED, &queued);
    if (state == AL_STOPPED && queued > 0 && !v.paused) alSourcePlay(v.source);
}

void JustAudioPlayerLinux::SetVolumeLocked(JAVoice& v, float volume) {
    // A volume set takes over from a fade.
    v.fading = false;
    v.volume = volume;
    ApplyGain(v);
}

void JustAudioPlayerLinux::StepFades() {
    const auto now = std::chrono::steady_clock::now();
    for (auto& [id, v] : voices_) {
        if (!v.fading) continue;
        const double elapsed = std::chrono::duration<double, std::milli>(now - v.fadeStart).count();
        float t = v.fadeMs > 0 ? static_cast<float>(elapsed / v.fadeMs) : 1.0f;
        if (t >= 1.0f) {
            t = 1.0f;
            v.fading = false;
        }
        v.volume = v.fadeFrom + (v.fadeTo - v.fadeFrom) * t;
        ApplyGain(v);
    }
}

void JustAudioPlayerLinux::BeginBatch() { if (alDeferUpdates_) alDeferUpdates_(); }
void JustAudioPlayerLinux::EndBatch()   { if (alProcessUpdates_) alProcessUpdates_(); }

void JustAudioPlayerLinux::StopVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        ReleaseVoice(it->second);
        voices_.erase(it);
    }
}

void JustAudioPlayerLinux::StopVoices(const std::vector<std::string>& ids) {
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& id : ids) {
        if (auto it = voices_.find(id); it != voices_.end()) {
            ReleaseVoice(it->second);
            voices_.erase(it);
        }
    }
}

void JustAudioPlayerLinux::PauseVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.paused = true;
        alSourcePause(it->second.source);
    }
}

void JustAudioPlayerLinux::ResumeVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.paused = false;
        alSourcePlay(it->second.source);
    }
}

void JustAudioPlayerLinux::SetVoiceVolume(const std::string& voiceId, float v) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) SetVolumeLocked(it->second, v);
}

void JustAudioPlayerLinux::SetVoiceVolumes(const std::vector<std::string>& ids,
                                           const std::vector<double>& values) {
    std::lock_guard<std::mutex> lock(mutex_);
    BeginBatch();
    const size_t n = std::min(ids.size(), values.size());
    for (size_t i = 0; i < n; ++i) {
        if (auto it = voices_.find(ids[i]); it != voices_.end()) SetVolumeLocked(it->second, (float)values[i]);
    }
    EndBatch();
}

void JustAudioPlayerLinux::SetVoiceMixes(const std::vector<std::string>& ids,
                                         const std::vector<double>& values) {
    std::lock_guard<std::mutex> lock(mutex_);
    BeginBatch();
    const size_t n = std::min(ids.size(), values.size() / 4);
    for (size_t i = 0; i < n; ++i) {
        auto it = voices_.find(ids[i]);
        if (it == voices_.end()) continue;
        JAVoice& v = it->second;
        const double* m = &values[i * 4];
        const float volume = (float)m[0];
        const float pan    = std::clamp((float)m[1], -1.0f, 1.0f);
        const float pitch  = (float)m[2];
        const float lowPass = v.spatial ? (float)m[3] : 0.0f;
        v.fading = false;   // this gain takes over from a fade
        // Only what changed goes to OpenAL.
        if (pan != v.pan) { v.volume = volume; v.pan = pan; ApplyPan(v); }
        else if (volume != v.volume) { v.volume = volume; ApplyGain(v); }
        if (pitch != v.pitch) { v.pitch = pitch; ApplyPitch(v); }
        if (lowPass != v.lowPass) { v.lowPass = lowPass; ApplyLowPass(v); }
    }
    EndBatch();
}

void JustAudioPlayerLinux::SetVoiceLoop(const std::string& voiceId, bool l) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        JAVoice& v = it->second;
        v.loop = l;
        if (v.stream) {
            // The feed goes round at the end of the file, or stops there.
            if (l) v.stream->finished = false;
            return;
        }
        alSourcei(v.source, AL_LOOPING, l ? AL_TRUE : AL_FALSE);
    }
}

void JustAudioPlayerLinux::SetVoicePan(const std::string& voiceId, float pan) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.pan = std::clamp(pan, -1.0f, 1.0f);
        ApplyPan(it->second);
    }
}

void JustAudioPlayerLinux::SetVoicePitch(const std::string& voiceId, float pitch) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.pitch = pitch;
        ApplyPitch(it->second);
    }
}

void JustAudioPlayerLinux::SetVoiceSpeed(const std::string& voiceId, float speed) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second.speed = speed;
        ApplyPitch(it->second);
    }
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
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = voices_.find(voiceId);
    if (it == voices_.end()) return;
    JAVoice& v = it->second;
    if (durationMs <= 0) {
        SetVolumeLocked(v, target);
        return;
    }
    // From where it is now: a fade already running stops there. The poller
    // steps it, so nothing outlives the player.
    v.fadeFrom  = v.volume;
    v.fadeTo    = target;
    v.fadeMs    = durationMs;
    v.fadeStart = std::chrono::steady_clock::now();
    v.fading    = true;
}

void JustAudioPlayerLinux::CancelVoiceFade(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) it->second.fading = false;
}

void JustAudioPlayerLinux::SetGlobalVolume(float v) {
    std::lock_guard<std::mutex> lock(mutex_);
    globalVolume_ = std::clamp(v, 0.0f, 1.0f);
    if (context_) alListenerf(AL_GAIN, globalVolume_);
}

void JustAudioPlayerLinux::SetEffects(
    const std::string& voiceId, const std::vector<JAEffect>& effects)
{
    std::lock_guard<std::mutex> lock(mutex_);
    auto vit = voices_.find(voiceId);
    if (vit == voices_.end()) return;
    JAVoice& v = vit->second;
    ClearVoiceEffects(v);
    if (!efx_) return;

    for (const JAEffect& effect : effects) {
        auto param = [&](const char* key, double fallback) {
            auto it = effect.params.find(key);
            return it == effect.params.end() ? fallback : it->second;
        };
        if (effect.type == "lowpass") {
            // EFX has no low-pass or high-pass effect: the voice's direct
            // filter takes them (ApplyLowPass).
            v.effectLowPass = (float)param("frequency", 1000.0);
        } else if (effect.type == "highpass") {
            v.effectHighPass = (float)param("frequency", 1000.0);
        } else if (effect.type == "reverb" && !v.effectSlot) {
            // One reverb, on aux send 0, beside the direct path.
            ALuint reverb = 0, slot = 0;
            alGenEffects_(1, &reverb);
            alGenAuxSlots_(1, &slot);
            alEffecti_(reverb, AL_EFFECT_TYPE, AL_EFFECT_REVERB);
            const float room = (float)std::clamp(param("roomSize", 0.5), 0.0, 1.0);
            const float damping = (float)std::clamp(param("damping", 0.5), 0.0, 1.0);
            alEffectf_(reverb, AL_REVERB_DECAY_TIME, 0.5f + room * 2.5f);
            alEffectf_(reverb, AL_REVERB_DECAY_HFRATIO, 0.1f + (1.0f - damping) * 1.9f);
            alEffectf_(reverb, AL_REVERB_GAIN, (float)std::clamp(param("wetLevel", 0.33), 0.0, 1.0));
            alAuxSlotI_(slot, AL_EFFECTSLOT_EFFECT, (ALint)reverb);
            alSource3i(v.source, AL_AUXILIARY_SEND_FILTER, (ALint)slot, 0, AL_FILTER_NULL);
            v.effect     = reverb;
            v.effectSlot = slot;
        }
        // 'eq': EFX's equaliser works on a send, beside the direct path, not
        // on the sound itself: skipped.
    }
    ApplyLowPass(v);
}

void JustAudioPlayerLinux::ClearVoiceEffects(JAVoice& v) {
    if (v.effectSlot)
        alSource3i(v.source, AL_AUXILIARY_SEND_FILTER, AL_EFFECTSLOT_NULL, 0, AL_FILTER_NULL);
    ReleaseEffect(v);
    if (v.effectLowPass != 0.0f || v.effectHighPass != 0.0f) {
        v.effectLowPass = 0.0f;
        v.effectHighPass = 0.0f;
        ApplyLowPass(v);
    }
}

void JustAudioPlayerLinux::ReleaseEffect(JAVoice& v) {
    if (v.effectSlot && alDeleteAuxSlots_) alDeleteAuxSlots_(1, &v.effectSlot);
    if (v.effect && alDeleteEffects_) alDeleteEffects_(1, &v.effect);
    v.effectSlot = 0;
    v.effect = 0;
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
                StepFades();
                for (auto& [id, voice] : voices_) {
                    if (voice.stream) FeedStream(voice);
                    if (voice.loop) continue;
                    ALint state;
                    alGetSourcei(voice.source, AL_SOURCE_STATE, &state);
                    if (state != AL_STOPPED) continue;
                    if (voice.stream) {
                        // Stopped short of its end (starved) is not ended.
                        ALint queued = 0;
                        alGetSourcei(voice.source, AL_BUFFERS_QUEUED, &queued);
                        if (!voice.stream->finished || queued > 0) continue;
                    }
                    ended.push_back(id);
                }
                for (const auto& id : ended) {
                    if (auto it = voices_.find(id); it != voices_.end()) {
                        ReleaseVoice(it->second);
                        voices_.erase(it);
                    }
                }
                if (!orphanBuffers_.empty()) DeleteOrphanBuffers();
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
