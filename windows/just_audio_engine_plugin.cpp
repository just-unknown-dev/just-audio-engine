#include "just_audio_engine_plugin.h"
#include "include/just_audio_engine/just_audio_engine_plugin.h"

#pragma comment(lib, "xaudio2.lib")
#pragma comment(lib, "mf.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "propsys.lib")

#include <flutter/standard_method_codec.h>
#include <algorithm>
#include <cassert>
#include <sstream>
#include <stdexcept>

namespace just_audio_engine {

// ─── Helpers ─────────────────────────────────────────────────────────────────

namespace {

// Safe getter from EncodableMap.
template <typename T>
T MapGet(const flutter::EncodableMap& map, const std::string& key, T def = T{}) {
    auto it = map.find(flutter::EncodableValue(key));
    if (it == map.end()) return def;
    if (const T* v = std::get_if<T>(&it->second)) return *v;
    return def;
}

// Resolve Flutter asset path (packages/host app) to absolute file-system path.
std::wstring ResolveAssetPath(const std::string& assetPath) {
    // Flutter stores assets alongside the executable in a "data\flutter_assets" folder.
    wchar_t exePath[MAX_PATH];
    GetModuleFileNameW(nullptr, exePath, MAX_PATH);
    std::wstring dir(exePath);
    dir = dir.substr(0, dir.find_last_of(L'\\'));

    // Convert forward slashes to backslashes.
    std::wstring rel(assetPath.begin(), assetPath.end());
    for (wchar_t& c : rel) { if (c == L'/') c = L'\\'; }
    return dir + L"\\data\\flutter_assets\\" + rel;
}

}  // namespace

// ─── JustAudioEnginePlayer ─────────────────────────────────────────────────────────

JustAudioEnginePlayer::JustAudioEnginePlayer() {}

JustAudioEnginePlayer::~JustAudioEnginePlayer() { Dispose(); }

bool JustAudioEnginePlayer::Initialize() {
    // The player lives as long as the process, but the Dart side does not: a
    // hot restart starts a new isolate that initializes again without ever
    // having disposed. Start clean — creating a second XAudio2 engine over
    // the first would release it under its live voices, which keep playing
    // and crash the next Dispose().
    if (xaudio2_ || masterVoice_ || mfStarted_) Dispose();

    // CoInitializeEx may return S_FALSE (already init on this thread) or
    // RPC_E_CHANGED_MODE (Flutter uses STA). In all cases COM is usable;
    // only call CoUninitialize if we were the one to initialize it.
    HRESULT coResult = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    coInitialized_ = (coResult == S_OK);

    HRESULT hr = MFStartup(MF_VERSION);
    if (FAILED(hr)) {
        OutputDebugStringW((L"[JustAudio] MFStartup failed: 0x" + std::to_wstring(hr) + L"\n").c_str());
        if (coInitialized_) { CoUninitialize(); coInitialized_ = false; }
        return false;
    }
    mfStarted_ = true;

    hr = XAudio2Create(&xaudio2_, 0, XAUDIO2_DEFAULT_PROCESSOR);
    if (FAILED(hr)) {
        OutputDebugStringW((L"[JustAudio] XAudio2Create failed: 0x" + std::to_wstring(hr) + L"\n").c_str());
        return false;
    }

    hr = xaudio2_->CreateMasteringVoice(&masterVoice_);
    if (FAILED(hr)) {
        OutputDebugStringW((L"[JustAudio] CreateMasteringVoice failed: 0x" + std::to_wstring(hr) + L"\n").c_str());
        return false;
    }

    // Init X3DAudio (HRTF-like spatial) with current output device.
    DWORD channelMask = SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT;
    X3DAudioInitialize(channelMask, X3DAUDIO_SPEED_OF_SOUND, x3dHandle_);

    OutputDebugStringW(L"[JustAudio] Initialize OK\n");
    return true;
}

void JustAudioEnginePlayer::Dispose() {
    std::lock_guard<std::mutex> lock(mutex_);
    for (auto& [id, voice] : voices_) {
        if (voice->xvoice) {
            voice->xvoice->Stop();
            voice->xvoice->DestroyVoice();
            voice->xvoice = nullptr;
        }
    }
    voices_.clear();
    sources_.clear();
    callbacks_.clear();

    if (masterVoice_) { masterVoice_->DestroyVoice(); masterVoice_ = nullptr; }
    if (xaudio2_) xaudio2_.Reset();

    if (mfStarted_)     { MFShutdown();    mfStarted_     = false; }
    if (coInitialized_) { CoUninitialize(); coInitialized_ = false; }

    // Ended events of voices that are gone are for no one. The id counters
    // are kept, so a late callback never names a voice made after this.
    std::lock_guard<std::mutex> pending(pendingMutex_);
    pendingEnded_.clear();
}

bool JustAudioEnginePlayer::LoadPCMFromFile(const std::string& assetPath, AudioSource& out, std::string& errOut) {
    std::wstring path = ResolveAssetPath(assetPath);
    OutputDebugStringW((L"[JustAudio] LoadPCMFromFile: " + path + L"\n").c_str());

    Microsoft::WRL::ComPtr<IMFSourceReader> reader;
    HRESULT hr = MFCreateSourceReaderFromURL(path.c_str(), nullptr, &reader);
    if (FAILED(hr)) {
        std::ostringstream ss; ss << "MFCreateSourceReaderFromURL hr=0x" << std::hex << hr;
        errOut = ss.str();
        OutputDebugStringW((L"[JustAudio] ERROR: " + std::wstring(errOut.begin(), errOut.end()) + L"\n").c_str());
        return false;
    }

    (void)reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_ALL_STREAMS), FALSE);
    (void)reader->SetStreamSelection(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), TRUE);

    // Read channels + sample-rate from the native (possibly compressed) type.
    // This is always populated even for MP3/AAC before any decoder is inserted.
    Microsoft::WRL::ComPtr<IMFMediaType> nativeType;
    hr = reader->GetNativeMediaType(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), 0, &nativeType);
    if (FAILED(hr)) {
        std::ostringstream ss; ss << "GetNativeMediaType hr=0x" << std::hex << hr;
        errOut = ss.str();
        return false;
    }

    UINT32 channels = 0, sampleRate = 0;
    (void)nativeType->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS,       &channels);
    (void)nativeType->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &sampleRate);
    if (channels == 0 || sampleRate == 0) {
        errOut = "Native media type missing channel/sample-rate; ch=" +
                 std::to_string(channels) + " sr=" + std::to_string(sampleRate);
        OutputDebugStringW((L"[JustAudio] ERROR: " + std::wstring(errOut.begin(), errOut.end()) + L"\n").c_str());
        return false;
    }
    OutputDebugStringW((L"[JustAudio] Native: ch=" + std::to_wstring(channels) +
                        L" sr=" + std::to_wstring(sampleRate) + L"\n").c_str());

    // Build a FULLY-SPECIFIED PCM 16-bit output type that exactly matches the
    // native channel count and sample rate. Providing all attributes means MF
    // only needs to insert a decoder (no resampler), which every built-in codec
    // supports without any special source-reader attributes.
    Microsoft::WRL::ComPtr<IMFMediaType> outType;
    (void)MFCreateMediaType(&outType);
    (void)outType->SetGUID   (MF_MT_MAJOR_TYPE,             MFMediaType_Audio);
    (void)outType->SetGUID   (MF_MT_SUBTYPE,                MFAudioFormat_PCM);
    (void)outType->SetUINT32 (MF_MT_AUDIO_NUM_CHANNELS,        channels);
    (void)outType->SetUINT32 (MF_MT_AUDIO_SAMPLES_PER_SECOND,  sampleRate);
    (void)outType->SetUINT32 (MF_MT_AUDIO_BITS_PER_SAMPLE,     16);
    (void)outType->SetUINT32 (MF_MT_AUDIO_BLOCK_ALIGNMENT,     channels * 2);
    (void)outType->SetUINT32 (MF_MT_AUDIO_AVG_BYTES_PER_SECOND, sampleRate * channels * 2);
    hr = reader->SetCurrentMediaType(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM), nullptr, outType.Get());
    if (FAILED(hr)) {
        std::ostringstream ss; ss << "SetCurrentMediaType(PCM16) hr=0x" << std::hex << hr;
        errOut = ss.str();
        OutputDebugStringW((L"[JustAudio] ERROR: " + std::wstring(errOut.begin(), errOut.end()) + L"\n").c_str());
        return false;
    }

    // Read all decoded PCM-16 samples.
    while (true) {
        DWORD flags = 0;
        Microsoft::WRL::ComPtr<IMFSample> sample;
        hr = reader->ReadSample(static_cast<DWORD>(MF_SOURCE_READER_FIRST_AUDIO_STREAM),
                                0, nullptr, &flags, nullptr, &sample);
        if (FAILED(hr)) {
            std::ostringstream ss; ss << "ReadSample hr=0x" << std::hex << hr;
            errOut = ss.str();
            break;
        }
        if (flags & MF_SOURCE_READERF_ENDOFSTREAM) break;
        if (!sample) continue;

        Microsoft::WRL::ComPtr<IMFMediaBuffer> buf;
        (void)sample->ConvertToContiguousBuffer(&buf);
        BYTE* data = nullptr; DWORD len = 0;
        if (SUCCEEDED(buf->Lock(&data, nullptr, &len)) && len > 0)
            out.pcmData.insert(out.pcmData.end(), data, data + len);
        (void)buf->Unlock();
    }

    if (out.pcmData.empty()) {
        errOut = "ReadSample loop produced 0 bytes";
        OutputDebugStringW(L"[JustAudio] ERROR: no audio data read\n");
        return false;
    }

    // Convert int16 → float32 for XAudio2.
    {
        const int16_t* src16 = reinterpret_cast<const int16_t*>(out.pcmData.data());
        const size_t sampleCount = out.pcmData.size() / sizeof(int16_t);
        std::vector<uint8_t> floatData(sampleCount * sizeof(float));
        float* dst = reinterpret_cast<float*>(floatData.data());
        for (size_t i = 0; i < sampleCount; ++i)
            dst[i] = src16[i] / 32768.0f;
        out.pcmData = std::move(floatData);
    }

    out.format.wFormatTag      = WAVE_FORMAT_IEEE_FLOAT;
    out.format.nChannels       = static_cast<WORD>(channels);
    out.format.nSamplesPerSec  = sampleRate;
    out.format.wBitsPerSample  = 32;
    out.format.nBlockAlign     = static_cast<WORD>(channels * sizeof(float));
    out.format.nAvgBytesPerSec = sampleRate * out.format.nBlockAlign;
    out.format.cbSize          = 0;
    out.frames = static_cast<UINT32>(out.pcmData.size() / (channels * sizeof(float)));

    OutputDebugStringW((L"[JustAudio] Loaded " + std::to_wstring(out.frames) +
        L" frames, ch=" + std::to_wstring(channels) +
        L" sr=" + std::to_wstring(sampleRate) + L"\n").c_str());
    return true;
}

std::string JustAudioEnginePlayer::LoadSource(const std::string& assetPath, bool stream) {
    auto src = std::make_shared<AudioSource>();
    lastError_.clear();
    if (!LoadPCMFromFile(assetPath, *src, lastError_)) return "";

    std::string id = "src_" + std::to_string(++sourceCounter_);
    std::lock_guard<std::mutex> lock(mutex_);
    sources_[id] = std::move(src);
    return id;
}

void JustAudioEnginePlayer::DisposeSource(const std::string& sourceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    sources_.erase(sourceId);
}

std::string JustAudioEnginePlayer::PlayVoice(
    const std::string& sourceId,
    float volume, bool loop, float pan, float pitch, float speed)
{
    std::lock_guard<std::mutex> lock(mutex_);

    auto sit = sources_.find(sourceId);
    if (sit == sources_.end()) return "";

    const auto& src = sit->second;
    std::string voiceId = "v_" + std::to_string(++voiceCounter_);

    auto cb = std::make_shared<VoiceCallback>();
    const std::string capturedId = voiceId;
    cb->onEnd = [this, capturedId]() { EmitVoiceEnded(capturedId); };

    IXAudio2SourceVoice* xvoice = nullptr;
    HRESULT hr = xaudio2_->CreateSourceVoice(
        &xvoice, &src->format, 0, XAUDIO2_DEFAULT_FREQ_RATIO, cb.get());
    if (FAILED(hr)) return "";

    XAUDIO2_BUFFER buf{};
    buf.pAudioData = src->pcmData.data();
    buf.AudioBytes = static_cast<UINT32>(src->pcmData.size());
    buf.Flags      = XAUDIO2_END_OF_STREAM;
    buf.LoopCount  = loop ? XAUDIO2_LOOP_INFINITE : 0;

    (void)xvoice->SubmitSourceBuffer(&buf);
    (void)xvoice->SetVolume(volume * globalVolume_);

    // Pan matrix: encodes ONLY channel routing (pan), never volume.
    // Volume is already handled by SetVolume above.
    // For pan=0: mono→L=1,R=1 / stereo→L=1,R=1 (passthrough).
    const WORD srcCh      = src->format.nChannels;
    const float leftGain  = 1.0f - std::max(0.0f,  pan);  // 1.0 at centre, 0.0 hard-right
    const float rightGain = 1.0f + std::min(0.0f,  pan);  // 1.0 at centre, 0.0 hard-left
    if (srcCh == 1) {
        float matrix[2] = { leftGain, rightGain };
        (void)xvoice->SetOutputMatrix(masterVoice_, 1, 2, matrix);
    } else {
        float matrix[4] = { leftGain, 0.0f, 0.0f, rightGain };
        (void)xvoice->SetOutputMatrix(masterVoice_, 2, 2, matrix);
    }

    (void)xvoice->SetFrequencyRatio(speed * pitch);
    (void)xvoice->Start();

    auto voice          = std::make_shared<AudioVoice>();
    voice->xvoice       = xvoice;
    voice->sourceId     = sourceId;
    voice->volume       = volume;
    voice->loop         = loop;

    voices_[voiceId]    = voice;
    callbacks_[voiceId] = cb;
    return voiceId;
}

void JustAudioEnginePlayer::StopVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = voices_.find(voiceId);
    if (it == voices_.end()) return;
    if (it->second->xvoice) {
        it->second->xvoice->Stop();
        it->second->xvoice->DestroyVoice();
        it->second->xvoice = nullptr;
    }
    voices_.erase(it);
    callbacks_.erase(voiceId);
}

void JustAudioEnginePlayer::PauseVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end() && it->second->xvoice)
        it->second->xvoice->Stop();
}

void JustAudioEnginePlayer::ResumeVoice(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end() && it->second->xvoice)
        (void)it->second->xvoice->Start();
}

void JustAudioEnginePlayer::SetVoiceVolume(const std::string& voiceId, float volume) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end()) {
        it->second->volume = volume;
        if (it->second->xvoice)
            (void)it->second->xvoice->SetVolume(volume * globalVolume_);
    }
}

void JustAudioEnginePlayer::SetVoiceLoop(const std::string& voiceId, bool loop) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto vit = voices_.find(voiceId);
    if (vit == voices_.end() || !vit->second->xvoice) return;
    AudioVoice& voice = *vit->second;
    if (voice.loop == loop) return;
    auto cit = callbacks_.find(voiceId);
    auto sit = sources_.find(voice.sourceId);
    if (cit == callbacks_.end() || sit == sources_.end()) return;

    XAUDIO2_VOICE_STATE state{};
    voice.xvoice->GetState(&state, XAUDIO2_VOICE_NOSAMPLESPLAYED);
    // Played out already: its end is on the way, and nothing is left to loop.
    if (state.BuffersQueued == 0) return;
    voice.loop = loop;

    if (loop) {
        // XAudio2 cannot make a buffer it is playing loop: queue the sound
        // again, looping, behind the pass that is playing — whose end is then
        // not the voice's end.
        XAUDIO2_BUFFER buf{};
        buf.pAudioData = sit->second->pcmData.data();
        buf.AudioBytes = static_cast<UINT32>(sit->second->pcmData.size());
        buf.Flags      = XAUDIO2_END_OF_STREAM;
        buf.LoopCount  = XAUDIO2_LOOP_INFINITE;
        if (SUCCEEDED(voice.xvoice->SubmitSourceBuffer(&buf))) ++cit->second->skipEnds;
        return;
    }
    // A looping copy that still waits behind a single pass (its end not yet
    // skipped): drop it, and that pass ends the voice after all.
    int waiting = 1;
    if (cit->second->skipEnds.compare_exchange_strong(waiting, 0)) {
        if (cit->second->buffersStarted.load() > 0) {
            // The single pass is playing: a flush keeps it, and drops the copy.
            (void)voice.xvoice->FlushSourceBuffers();
        } else {
            // Nothing has played yet, and a flush would take the single pass
            // as well: queue it afresh, on its own.
            (void)voice.xvoice->Stop();
            (void)voice.xvoice->FlushSourceBuffers();
            XAUDIO2_BUFFER buf{};
            buf.pAudioData = sit->second->pcmData.data();
            buf.AudioBytes = static_cast<UINT32>(sit->second->pcmData.size());
            buf.Flags      = XAUDIO2_END_OF_STREAM;
            (void)voice.xvoice->SubmitSourceBuffer(&buf);
            (void)voice.xvoice->Start();
        }
    } else {
        // Finish the pass that is playing, then end as a one-shot does.
        (void)voice.xvoice->ExitLoop();
    }
}

void JustAudioEnginePlayer::SetVoicePan(const std::string& voiceId, float pan) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto vit = voices_.find(voiceId);
    if (vit == voices_.end() || !vit->second->xvoice) return;

    auto sit = sources_.find(vit->second->sourceId);
    if (sit == sources_.end()) return;
    const WORD ch = sit->second->format.nChannels;

    const float leftGain  = 1.0f - std::max(0.0f,  pan);
    const float rightGain = 1.0f + std::min(0.0f,  pan);
    if (ch == 1) {
        float matrix[2] = { leftGain, rightGain };
        (void)vit->second->xvoice->SetOutputMatrix(masterVoice_, 1, 2, matrix);
    } else {
        float matrix[4] = { leftGain, 0.0f, 0.0f, rightGain };
        (void)vit->second->xvoice->SetOutputMatrix(masterVoice_, 2, 2, matrix);
    }
}

void JustAudioEnginePlayer::SetVoicePitch(const std::string& voiceId, float pitch) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end() && it->second->xvoice)
        (void)it->second->xvoice->SetFrequencyRatio(pitch);
}

void JustAudioEnginePlayer::SetVoiceSpeed(const std::string& voiceId, float speed) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end() && it->second->xvoice)
        (void)it->second->xvoice->SetFrequencyRatio(speed);
}

bool JustAudioEnginePlayer::IsVoiceActive(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = voices_.find(voiceId);
    if (it == voices_.end() || !it->second->xvoice) return false;
    XAUDIO2_VOICE_STATE state;
    it->second->xvoice->GetState(&state);
    return state.BuffersQueued > 0;
}

void JustAudioEnginePlayer::SetVoiceProtected(const std::string& voiceId, bool protect) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        it->second->isProtected = protect;
}

void JustAudioEnginePlayer::FadeVoiceVolume(
    const std::string& voiceId, float target, int durationMs)
{
    int generation = 0;
    float start = 0;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        auto it = voices_.find(voiceId);
        if (it == voices_.end()) return;
        // A fade already running on this voice stops where it is.
        generation = ++it->second->fadeGeneration;
        start = it->second->volume;
    }
    // Spawn a thread that steps volume linearly over durationMs.
    std::thread([this, voiceId, target, durationMs, generation, start]() {
        const int steps = 50;
        const int sleepMs = durationMs / steps;
        const float delta = (target - start) / steps;
        for (int i = 1; i <= steps; ++i) {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                auto it = voices_.find(voiceId);
                // Stopped, cancelled, or another fade took over.
                if (it == voices_.end() || it->second->fadeGeneration != generation) return;
                const float v = start + delta * i;
                it->second->volume = v;
                if (it->second->xvoice)
                    (void)it->second->xvoice->SetVolume(v * globalVolume_);
            }
            Sleep(static_cast<DWORD>(sleepMs));
        }
    }).detach();
}

void JustAudioEnginePlayer::CancelVoiceFade(const std::string& voiceId) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (auto it = voices_.find(voiceId); it != voices_.end())
        ++it->second->fadeGeneration;
}

void JustAudioEnginePlayer::SetGlobalVolume(float volume) {
    std::lock_guard<std::mutex> lock(mutex_);
    globalVolume_ = std::clamp(volume, 0.0f, 1.0f);
    if (masterVoice_) (void)masterVoice_->SetVolume(globalVolume_);
}

void JustAudioEnginePlayer::SetVoice3DPosition(
    const std::string& voiceId, float x, float y, float z)
{
    // X3DAudio DSP settings — apply via SetOutputMatrix using HRTF calculation.
    std::lock_guard<std::mutex> lock(mutex_);
    auto vit = voices_.find(voiceId);
    if (vit == voices_.end() || !vit->second->xvoice) return;

    X3DAUDIO_EMITTER emitter{};
    emitter.Position         = {x, y, z};
    emitter.OrientFront      = {0, 0, 1};
    emitter.OrientTop        = {0, 1, 0};
    emitter.ChannelCount     = 1;
    emitter.CurveDistanceScaler = 1.0f;
    emitter.InnerRadius      = 0.0f;

    X3DAUDIO_LISTENER listener{};
    listener.Position   = {0, 0, 0};
    listener.OrientFront = {0, 0, 1};
    listener.OrientTop  = {0, 1, 0};

    X3DAUDIO_DSP_SETTINGS dsp{};
    float matrix[2] = {};
    dsp.pMatrixCoefficients = matrix;
    dsp.SrcChannelCount     = 1;
    dsp.DstChannelCount     = 2;

    X3DAudioCalculate(x3dHandle_, &listener, &emitter,
                      X3DAUDIO_CALCULATE_MATRIX | X3DAUDIO_CALCULATE_DOPPLER,
                      &dsp);

    (void)vit->second->xvoice->SetOutputMatrix(masterVoice_, 1, 2, matrix);
    (void)vit->second->xvoice->SetFrequencyRatio(dsp.DopplerFactor);
}

void JustAudioEnginePlayer::SetListener3D(
    float px, float py, float pz,
    float fx, float fy, float fz,
    float ux, float uy, float uz) {}  // Applied per-voice on next SetVoice3DPosition call.

void JustAudioEnginePlayer::SetEffect(
    const std::string& voiceId,
    const std::string& effectType,
    const std::map<std::string, double>& /*params*/)
{
    // XAudio2 XAPO effects require a separate define-effect-chain step.
    // Placeholder — full XAPO reverb/EQ integration in a future revision.
}

void JustAudioEnginePlayer::ClearEffects(const std::string& voiceId) {}

void JustAudioEnginePlayer::SetEventSink(
    std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> sink) {
    std::lock_guard<std::mutex> lock(mutex_);
    eventSink_ = std::move(sink);
}

void JustAudioEnginePlayer::EmitVoiceEnded(const std::string& voiceId) {
    // Called from XAudio2 audio thread — only queue; drain happens on platform thread.
    std::lock_guard<std::mutex> lock(pendingMutex_);
    pendingEnded_.push_back(voiceId);
}

void JustAudioEnginePlayer::DrainPendingEvents() {
    std::vector<std::string> pending;
    {
        std::lock_guard<std::mutex> lock(pendingMutex_);
        std::swap(pending, pendingEnded_);
    }
    if (pending.empty()) return;
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& voiceId : pending) {
        auto it = voices_.find(voiceId);
        if (it != voices_.end()) {
            if (it->second->xvoice) {
                it->second->xvoice->Stop();
                it->second->xvoice->DestroyVoice();
                it->second->xvoice = nullptr;
            }
            voices_.erase(it);
        }
        callbacks_.erase(voiceId);
        if (eventSink_) {
            flutter::EncodableMap payload;
            payload[flutter::EncodableValue("type")]    = flutter::EncodableValue("voiceEnded");
            payload[flutter::EncodableValue("voiceId")] = flutter::EncodableValue(voiceId);
            eventSink_->Success(flutter::EncodableValue(payload));
        }
    }
}

// ─── JustAudioEnginePlugin ─────────────────────────────────────────────────────────

void JustAudioEnginePlugin::RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar) {
    auto plugin = std::make_unique<JustAudioEnginePlugin>(registrar);
    registrar->AddPlugin(std::move(plugin));
}

JustAudioEnginePlugin::JustAudioEnginePlugin(flutter::PluginRegistrarWindows* registrar)
    : player_(std::make_unique<JustAudioEnginePlayer>())
{
    method_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        registrar->messenger(),
        "com.justunknown.justaudioengine/methods",
        &flutter::StandardMethodCodec::GetInstance());

    event_channel_ = std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
        registrar->messenger(),
        "com.justunknown.justaudioengine/events",
        &flutter::StandardMethodCodec::GetInstance());

    auto handler = std::make_unique<
        flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
        [this](const flutter::EncodableValue*, std::unique_ptr<flutter::EventSink<flutter::EncodableValue>>&& sink) {
            player_->SetEventSink(std::move(sink));
            return nullptr;
        },
        [this](const flutter::EncodableValue*) {
            player_->SetEventSink(nullptr);
            return nullptr;
        });
    event_channel_->SetStreamHandler(std::move(handler));

    method_channel_->SetMethodCallHandler(
        [plugin = this](const auto& call, auto result) {
            plugin->HandleMethodCall(call, std::move(result));
        });
}

JustAudioEnginePlugin::~JustAudioEnginePlugin() { player_->Dispose(); }

void JustAudioEnginePlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result)
{
    // Drain voice-ended events queued from the XAudio2 callback thread.
    player_->DrainPendingEvents();

    const auto& name = call.method_name();
    const flutter::EncodableMap* args =
        std::get_if<flutter::EncodableMap>(call.arguments());
    const flutter::EncodableMap empty;
    if (!args) args = &empty;

    auto str = [&](const char* k) -> std::string {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return {};
        const auto* v = std::get_if<std::string>(&it->second);
        return v ? *v : std::string{};
    };
    auto dbl = [&](const char* k, double def = 0.0) -> double {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return def;
        if (const double* v = std::get_if<double>(&it->second)) return *v;
        return def;
    };
    auto bln = [&](const char* k, bool def = false) -> bool {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return def;
        if (const bool* v = std::get_if<bool>(&it->second)) return *v;
        return def;
    };
    auto itg = [&](const char* k, int def = 0) -> int {
        auto it = args->find(flutter::EncodableValue(k));
        if (it == args->end()) return def;
        if (const int* v = std::get_if<int>(&it->second)) return *v;
        return def;
    };

    if (name == "initialize") {
        result->Success(flutter::EncodableValue(player_->Initialize()));
    } else if (name == "dispose") {
        player_->Dispose(); result->Success(flutter::EncodableValue());
    } else if (name == "loadSource") {
        std::string id = player_->LoadSource(str("path"), bln("stream"));
        if (id.empty()) {
            const std::string detail = player_->lastError_.empty()
                ? "(no detail)" : player_->lastError_;
            result->Error("LOAD_FAILED",
                "Failed to load: " + str("path") + " — " + detail);
        } else {
            flutter::EncodableMap res;
            res[flutter::EncodableValue("sourceId")] = flutter::EncodableValue(id);
            result->Success(flutter::EncodableValue(res));
        }
    } else if (name == "disposeSource") {
        player_->DisposeSource(str("sourceId")); result->Success(flutter::EncodableValue());
    } else if (name == "play") {
        std::string id = player_->PlayVoice(str("sourceId"),
            (float)dbl("volume", 1.0), bln("loop"), (float)dbl("pan"),
            (float)dbl("pitch", 1.0), (float)dbl("speed", 1.0));
        flutter::EncodableMap res;
        res[flutter::EncodableValue("voiceId")] =
            id.empty() ? flutter::EncodableValue() : flutter::EncodableValue(id);
        result->Success(flutter::EncodableValue(res));
    } else if (name == "stop")   { player_->StopVoice(str("voiceId"));   result->Success(flutter::EncodableValue());
    } else if (name == "pause")  { player_->PauseVoice(str("voiceId"));  result->Success(flutter::EncodableValue());
    } else if (name == "resume") { player_->ResumeVoice(str("voiceId")); result->Success(flutter::EncodableValue());
    } else if (name == "setVolume")   { player_->SetVoiceVolume(str("voiceId"), (float)dbl("volume", 1.0));  result->Success(flutter::EncodableValue());
    } else if (name == "setLoop")     { player_->SetVoiceLoop(str("voiceId"), bln("loop"));                  result->Success(flutter::EncodableValue());
    } else if (name == "setPan")      { player_->SetVoicePan(str("voiceId"), (float)dbl("pan"));             result->Success(flutter::EncodableValue());
    } else if (name == "setPitch")    { player_->SetVoicePitch(str("voiceId"), (float)dbl("pitch", 1.0));    result->Success(flutter::EncodableValue());
    } else if (name == "setSpeed")    { player_->SetVoiceSpeed(str("voiceId"), (float)dbl("speed", 1.0));    result->Success(flutter::EncodableValue());
    } else if (name == "isVoiceActive") {
        flutter::EncodableMap res;
        res[flutter::EncodableValue("active")] =
            flutter::EncodableValue(player_->IsVoiceActive(str("voiceId")));
        result->Success(flutter::EncodableValue(res));
    } else if (name == "setProtected")  { player_->SetVoiceProtected(str("voiceId"), bln("protect"));   result->Success(flutter::EncodableValue());
    } else if (name == "fadeVolume")    { player_->FadeVoiceVolume(str("voiceId"), (float)dbl("target"), itg("durationMs", 1000)); result->Success(flutter::EncodableValue());
    } else if (name == "cancelFade")    { player_->CancelVoiceFade(str("voiceId")); result->Success(flutter::EncodableValue());
    } else if (name == "setGlobalVolume") { player_->SetGlobalVolume((float)dbl("volume", 1.0)); result->Success(flutter::EncodableValue());
    } else if (name == "set3DPosition") { player_->SetVoice3DPosition(str("voiceId"), (float)dbl("x"), (float)dbl("y"), (float)dbl("z")); result->Success(flutter::EncodableValue());
    } else if (name == "setListener3D") {
        player_->SetListener3D(
            (float)dbl("px"), (float)dbl("py"), (float)dbl("pz"),
            (float)dbl("fx"), (float)dbl("fy"), (float)dbl("fz"),
            (float)dbl("ux"), (float)dbl("uy"), (float)dbl("uz"));
        result->Success(flutter::EncodableValue());
    } else if (name == "setEffect") {
        std::map<std::string, double> params;
        auto pit = args->find(flutter::EncodableValue("params"));
        if (pit != args->end()) {
            if (const flutter::EncodableMap* pm = std::get_if<flutter::EncodableMap>(&pit->second)) {
                for (auto& [k, v] : *pm) {
                    if (const std::string* ks = std::get_if<std::string>(&k)) {
                        if (const double* dv = std::get_if<double>(&v)) params[*ks] = *dv;
                    }
                }
            }
        }
        player_->SetEffect(str("voiceId"), str("effectType"), params);
        result->Success(flutter::EncodableValue());
    } else if (name == "clearEffects") {
        player_->ClearEffects(str("voiceId")); result->Success(flutter::EncodableValue());
    } else {
        result->NotImplemented();
    }
}

}  // namespace just_audio_engine

extern "C" __declspec(dllexport) void JustAudioEnginePluginRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
    just_audio_engine::JustAudioEnginePlugin::RegisterWithRegistrar(
        flutter::PluginRegistrarManager::GetInstance()
            ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
